import CoreImage
import Photos
import UIKit
import UniformTypeIdentifiers

/// Library actions on many photos at once: share them as edited, paste an edit (new gallery previews).
/// Work runs on its own queue; callbacks come back on the main thread.
enum BatchEdits {
    struct Job {
        let asset: PHAsset
        /// The photo's edit; nil or neutral = as shot.
        let recipe: EditRecipe?
        let grade: Grade?
    }

    private static let queue = DispatchQueue(label: "ws.shai.cam.batch", qos: .userInitiated)
    static let previewSide: CGFloat = 1400

    // MARK: - Share

    /// Each photo as a file, in order: edited photos rendered at full size (JPEG), others as in Photos.
    static func shareFiles(_ jobs: [Job], done: @escaping ([URL]) -> Void) {
        queue.async {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent("share", isDirectory: true)
            try? fm.removeItem(at: dir)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let stamp = DateFormatter()
            stamp.dateFormat = "yyyyMMdd_HHmmss"
            var used = Set<String>()
            var urls: [URL] = []
            for job in jobs {
                autoreleasepool {
                    let base = "ShaiCam_" + stamp.string(from: job.asset.creationDate ?? Date())
                    var name = base
                    var n = 2
                    while used.contains(name) { name = "\(base)_\(n)"; n += 1 }
                    used.insert(name)

                    var file: (data: Data, ext: String)?
                    if let r = job.recipe, !r.isNeutral, let src = Self.sourceData(job.asset),
                       let data = EditPipeline.export(source: src.data, isRaw: src.isRaw, recipe: r,
                                                      grade: job.grade, format: .jpeg) {
                        file = (data, "jpg")
                    } else if let cur = Self.currentData(job.asset) {
                        let ext = cur.uti.flatMap { UTType($0)?.preferredFilenameExtension } ?? "jpg"
                        file = (cur.data, ext)
                    }
                    guard let file else { return }
                    let url = dir.appendingPathComponent(name).appendingPathExtension(file.ext)
                    if (try? file.data.write(to: url)) != nil { urls.append(url) }
                }
            }
            let result = urls
            DispatchQueue.main.async { done(result) }
        }
    }

    // MARK: - Paste

    /// New gallery previews for photos whose edit was just pasted (the edits are already saved).
    static func renderPreviews(_ jobs: [Job], progress: @escaping (Int) -> Void,
                               preview: @escaping (_ assetID: String, _ jpeg: Data) -> Void,
                               done: @escaping () -> Void) {
        queue.async {
            for (i, job) in jobs.enumerated() {
                DispatchQueue.main.async { progress(i + 1) }
                guard let r = job.recipe, !r.isNeutral || r.hasBase else { continue }
                autoreleasepool {
                    guard let src = Self.sourceData(job.asset),
                          let data = Self.previewJPEG(source: src.data, isRaw: src.isRaw, recipe: r, grade: job.grade)
                    else { return }
                    let id = job.asset.localIdentifier
                    DispatchQueue.main.async { preview(id, data) }
                }
            }
            DispatchQueue.main.async { done() }
        }
    }

    /// The edit at gallery size, as JPEG (like the editor's own snapshot).
    private static func previewJPEG(source: Data, isRaw: Bool, recipe: EditRecipe, grade: Grade?) -> Data? {
        guard let src = EditSource(data: source, isRaw: isRaw, previewSide: previewSide),
              let developed = src.developed(recipe) else { return nil }
        var image = EditPipeline.process(developed, recipe, applier: grade.map { LUTApplier(grade: $0) },
                                         noise: src.noise)
        image = EditPipeline.framed(image.cropped(to: developed.extent), recipe)
        return EditPipeline.context.jpegRepresentation(
            of: image, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.85])
    }

    // MARK: - Reading photos (blocking; never on the main thread)

    /// The file an edit is made from: the RAW if the photo has one, otherwise the photo as in Photos.
    static func sourceData(_ asset: PHAsset) -> (data: Data, isRaw: Bool)? {
        let resources = PHAssetResource.assetResources(for: asset)
        if let res = resources.first(where: { $0.uniformTypeIdentifier == "com.adobe.raw-image" })
            ?? resources.first(where: { $0.type == .alternatePhoto }) {
            let buffer = Box(Data())
            let failed = Box(false)
            let s = DispatchSemaphore(value: 0)
            let o = PHAssetResourceRequestOptions()
            o.isNetworkAccessAllowed = true
            DispatchQueue.main.async {
                PHAssetResourceManager.default().requestData(for: res, options: o, dataReceivedHandler: { chunk in
                    buffer.value.append(chunk)
                }, completionHandler: { error in
                    failed.value = error != nil
                    s.signal()
                })
            }
            s.wait()
            return failed.value ? nil : (buffer.value, true)
        }
        guard let cur = currentData(asset) else { return nil }
        return (cur.data, false)
    }

    /// The photo as it is in Photos.
    static func currentData(_ asset: PHAsset) -> (data: Data, uti: String?)? {
        let o = PHImageRequestOptions()
        o.isNetworkAccessAllowed = true
        o.version = .current
        o.deliveryMode = .highQualityFormat
        let data = Box<Data?>(nil)
        let uti = Box<String?>(nil)
        let s = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: o) { d, u, _, _ in
                data.value = d
                uti.value = u
                s.signal()
            }
        }
        s.wait()
        guard let d = data.value else { return nil }
        return (d, uti.value)
    }
}

/// A value that closures running elsewhere can fill in.
final class Box<T> {
    var value: T
    init(_ value: T) { self.value = value }
}
