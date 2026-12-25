import Photos
import UIKit

/// RAW offload (Shai, 2026-12-25), the same file in both apps: frees the phone of DNGs.
///
/// Each selected photo with a RAW: its DNG is copied to a folder the user picks in Files (a connected
/// drive, iCloud Drive or another cloud app), into one subfolder per capture day under its original name,
/// with the app's edit saved next to it. The copy is read back and compared byte for byte before anything
/// happens to the photo. A DNG already there (same name, same content) isn't copied again.
/// Then, with "leave a copy" on, the picture with the edit baked in goes into the library as a new photo
/// (same date, place and favourite, in the app's album). The originals are returned to the caller,
/// which deletes them (Photos asks once) without keeping them in the app's own Recently Deleted.
enum Offload {
    struct Item {
        let asset: PHAsset
        /// The library copy: the picture with the edit baked in, and its file extension.
        let picture: () -> (data: Data, ext: String)?
        /// The edit, saved next to the DNG as `<name>.<app>.json`; nil = no edit.
        let sidecar: () -> Data?
    }

    struct Summary {
        var copied = 0
        var alreadyThere = 0
        var failed = 0
        var noRaw = 0
        var firstError: String?

        var text: String {
            var parts: [String] = []
            if copied > 0 { parts.append("\(copied) offloaded") }
            if alreadyThere > 0 { parts.append("\(alreadyThere) already there") }
            if failed > 0 { parts.append("\(failed) failed") }
            if noRaw > 0 { parts.append("\(noRaw) without RAW left as they are") }
            return parts.isEmpty ? "Nothing to offload" : parts.joined(separator: " · ")
        }
    }

    struct Outcome {
        var summary = Summary()
        /// Originals whose DNG is safe on the destination (and whose copy is in the library, if asked).
        var originals: [PHAsset] = []
        /// Original id → its library copy's id.
        var copies: [String: String] = [:]
    }

    /// The photo's DNG, if it has one.
    static func rawResource(_ asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        return resources.first(where: { $0.uniformTypeIdentifier == "com.adobe.raw-image" })
            ?? resources.first(where: { $0.type == .alternatePhoto })
    }

    /// Call off the main thread.
    static func run(_ items: [Item], to folder: URL, keepCopy: Bool, appName: String,
                    album: PHAssetCollection?, progress: @escaping (Int, Int) -> Void) async -> Outcome {
        var out = Outcome()
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        day.locale = Locale(identifier: "en_US_POSIX")

        let total = items.count
        for (i, item) in items.enumerated() {
            progress(i, total)
            guard let res = rawResource(item.asset) else { out.summary.noRaw += 1; continue }
            guard let dng = await data(of: res) else { fail(&out, "couldn't read a DNG from Photos"); continue }

            // <folder>/<capture day>/<original name>.DNG
            let date = item.asset.creationDate ?? Date()
            let dir = folder.appendingPathComponent(day.string(from: date), isDirectory: true)
            var name = res.originalFilename
            if !name.lowercased().hasSuffix(".dng") { name = (name as NSString).deletingPathExtension + ".DNG" }
            let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension

            var target = dir.appendingPathComponent(name)
            var there = false
            var n = 2
            while FileManager.default.fileExists(atPath: target.path) {
                if read(target) == dng { there = true; break }          // offloaded before: don't copy again
                target = dir.appendingPathComponent("\(stem)-\(n).\(ext)")
                n += 1
            }
            if !there {
                guard write(dng, to: target, makingFolder: dir), read(target) == dng else {
                    fail(&out, "couldn't write \(name) to the folder")
                    try? FileManager.default.removeItem(at: target)
                    continue
                }
                // Finder's dates: the capture date (the DNG's EXIF has it anyway).
                try? FileManager.default.setAttributes([.creationDate: date, .modificationDate: date],
                                                       ofItemAtPath: target.path)
            }
            if let side = item.sidecar() {
                let sideURL = target.deletingPathExtension().appendingPathExtension("\(appName.lowercased()).json")
                _ = write(side, to: sideURL, makingFolder: dir)
            }

            if keepCopy {
                guard let pic = item.picture(), let newID = await saveCopy(pic, of: item.asset, album: album) else {
                    fail(&out, "couldn't make the library copy")      // the DNG is out; the photo stays
                    continue
                }
                out.copies[item.asset.localIdentifier] = newID
            }
            if there { out.summary.alreadyThere += 1 } else { out.summary.copied += 1 }
            out.originals.append(item.asset)
        }
        progress(total, total)
        return out
    }

    private static func fail(_ out: inout Outcome, _ why: String) {
        out.summary.failed += 1
        if out.summary.firstError == nil { out.summary.firstError = why }
    }

    private static func data(of res: PHAssetResource) async -> Data? {
        await withCheckedContinuation { cont in
            let buffer = OffloadBuffer()
            let o = PHAssetResourceRequestOptions()
            o.isNetworkAccessAllowed = true
            PHAssetResourceManager.default().requestData(for: res, options: o, dataReceivedHandler: { chunk in
                buffer.data.append(chunk)
            }, completionHandler: { error in
                cont.resume(returning: error == nil ? buffer.data : nil)
            })
        }
    }

    private static func read(_ url: URL) -> Data? {
        var result: Data?
        var err: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &err) { u in
            result = try? Data(contentsOf: u)
        }
        return result
    }

    private static func write(_ data: Data, to url: URL, makingFolder dir: URL) -> Bool {
        var ok = false
        var err: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &err) { u in
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try data.write(to: u, options: .atomic)
                ok = true
            } catch { ok = false }
        }
        return ok && err == nil
    }

    /// The library copy: a new photo with the original's date, place and favourite, in the app's album.
    private static func saveCopy(_ pic: (data: Data, ext: String), of asset: PHAsset,
                                 album: PHAssetCollection?) async -> String? {
        var newID: String?
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = ((Self.rawResource(asset)?.originalFilename ?? "Photo") as NSString)
                    .deletingPathExtension + "." + pic.ext.uppercased()
                request.addResource(with: .photo, data: pic.data, options: options)
                request.creationDate = asset.creationDate
                request.location = asset.location
                request.isFavorite = asset.isFavorite
                newID = request.placeholderForCreatedAsset?.localIdentifier
                if let album, let placeholder = request.placeholderForCreatedAsset,
                   let change = PHAssetCollectionChangeRequest(for: album) {
                    change.addAssets([placeholder] as NSArray)
                }
            }
        } catch { return nil }
        return newID
    }
}

private final class OffloadBuffer: @unchecked Sendable { var data = Data() }
