import CoreImage
import ImageIO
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

    /// Settings › Look profiles for non-RAW photos (Shai, 2026-12-17): off by default. Off = PROCESS on a
    /// HEIC/JPEG has the edit tools only, and a pasted edit leaves the photo's look alone.
    static let nonRawLooksKey = "nonRawLooks"
    static var nonRawLooks: Bool { UserDefaults.standard.bool(forKey: nonRawLooksKey) }

    /// Settings › Share pictures as: JPEG (default) or HEIC.
    static let pictureFormatKey = "shareFormat"
    static var pictureFormat: EditPipeline.Format {
        EditPipeline.Format(rawValue: UserDefaults.standard.string(forKey: pictureFormatKey) ?? "") ?? .jpeg
    }

    /// What a share sends.
    enum ShareFormat {
        /// The picture, through the export pipeline.
        case picture(EditPipeline.Format)
        /// The DNG as shot (photos without one send a JPEG).
        case raw
    }

    /// Each photo as a file, in order, as Export would make it: an edited photo rendered at full size
    /// from its RAW (or photo) with its edit; an unedited RAW-only shot developed as PROCESS shows it;
    /// an unedited photo with its captured HEIC/JPEG, that picture (re-encoded only if the format differs).
    /// `.raw`: photos that have a DNG send the DNG itself.
    static func shareFiles(_ jobs: [Job], as format: ShareFormat = .picture(.jpeg), done: @escaping ([URL]) -> Void) {
        queue.async {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent("share", isDirectory: true)
            try? fm.removeItem(at: dir)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let stamp = DateFormatter()
            stamp.dateFormat = "yyyyMMdd_HHmmss"
            var used = Set<String>()
            var urls: [URL] = []
            let picture: EditPipeline.Format
            if case .picture(let f) = format { picture = f } else { picture = .jpeg }
            let ext = picture == .heic ? "heic" : "jpg"
            for job in jobs {
                autoreleasepool {
                    let base = "Apparat_" + stamp.string(from: job.asset.creationDate ?? Date())
                    var name = base
                    var n = 2
                    while used.contains(name) { name = "\(base)_\(n)"; n += 1 }
                    used.insert(name)

                    var file: (data: Data, ext: String)?
                    let edited = job.recipe.map { !$0.isNeutral } ?? false
                    if case .raw = format, let dng = Self.rawData(job.asset) {
                        file = (dng, "dng")
                    } else if edited, let r = job.recipe, let src = Self.sourceData(job.asset),
                              let data = EditPipeline.export(source: src.data, isRaw: src.isRaw, recipe: r,
                                                             grade: job.grade, format: picture) {
                        file = (data, ext)
                    } else if let cur = Self.currentData(job.asset) {
                        let isRaw = cur.uti.flatMap { UTType($0) }.map { $0.conforms(to: .rawImage) } ?? false
                        if isRaw {
                            // RAW only: develop it as PROCESS shows it — with the photo's as-shot exposure
                            // and framing (2026-12-20: a blank recipe left ProRAW at −1.5 EV 0.7 stops dark).
                            var asShot = job.recipe?.asShotOnly ?? EditRecipe()
                            asShot.crop = job.recipe?.crop
                            asShot.cropAspect = job.recipe?.cropAspect
                            if let data = EditPipeline.export(source: cur.data, isRaw: true, recipe: asShot,
                                                              grade: nil, format: picture) {
                                file = (data, ext)
                            }
                        } else if let uti = cur.uti, let t = UTType(uti),
                                  t.conforms(to: picture == .heic ? .heic : .jpeg) {
                            file = (cur.data, ext)
                        } else if let data = Self.reencoded(cur.data, as: picture) {
                            file = (data, ext)
                        }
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

    /// The photo's DNG as shot, if it has one.
    static func rawData(_ asset: PHAsset) -> Data? {
        guard let src = sourceData(asset), src.isRaw else { return nil }
        return src.data
    }

    /// A captured photo in the other format, keeping its metadata.
    private static func reencoded(_ data: Data, as format: EditPipeline.Format) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        var props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] ?? [:]
        props[kCGImageDestinationLossyCompressionQuality as String] = format == .heic ? 0.92 : 0.93
        let type = format == .heic ? UTType.heic : UTType.jpeg
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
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
