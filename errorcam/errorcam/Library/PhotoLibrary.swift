import Photos
import UIKit
import ImageIO
import UniformTypeIdentifiers

/// Writes shots into Photos (in an "errorcam" album).
/// The developed JPEG (plus, if kept, the DNG as one asset — the same pairing Photos uses for RAW+JPEG).
/// For a stack, the DNG is its first frame.
enum PhotoSaver {
    static let albumTitle = "KORN"
    /// Album name before the 2026-12-15 rename; found and renamed so existing photos stay in the app.
    static let oldAlbumTitle = "errorcam"

    /// Returns the new photo's identifier.
    @discardableResult
    static func save(dng: Data?, graded: Data) async throws -> String? {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else { throw CamError.photosAccessDenied }

        let dngURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("dng")
        if let dng { try dng.write(to: dngURL) }
        defer { try? FileManager.default.removeItem(at: dngURL) }

        let album = try? await findOrCreateAlbum()

        var newID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            newID = request.placeholderForCreatedAsset?.localIdentifier
            request.addResource(with: .photo, data: graded, options: nil)
            if dng != nil {
                let move = PHAssetResourceCreationOptions()
                move.shouldMoveFile = true
                request.addResource(with: .alternatePhoto, fileURL: dngURL, options: move)
            }
            if let album, let placeholder = request.placeholderForCreatedAsset,
               let albumChange = PHAssetCollectionChangeRequest(for: album) {
                albumChange.addAssets([placeholder] as NSArray)
            }
        }
        return newID
    }

    static func existingAlbum() -> PHAssetCollection? {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title IN %@", [albumTitle, oldAlbumTitle])
        let found = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options)
        var old: PHAssetCollection?
        var current: PHAssetCollection?
        found.enumerateObjects { c, _, _ in
            if c.localizedTitle == albumTitle { current = current ?? c } else { old = old ?? c }
        }
        return current ?? old
    }

    static func findOrCreateAlbum() async throws -> PHAssetCollection? {
        if let album = existingAlbum() {
            if album.localizedTitle == oldAlbumTitle {
                try? await PHPhotoLibrary.shared().performChanges {
                    PHAssetCollectionChangeRequest(for: album)?.title = albumTitle
                }
            }
            return album
        }
        var identifier: String?
        try await PHPhotoLibrary.shared().performChanges {
            identifier = PHAssetCollectionChangeRequest
                .creationRequestForAssetCollection(withTitle: albumTitle)
                .placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let identifier else { return nil }
        return PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [identifier], options: nil).firstObject
    }
}

/// Backs the in-app gallery: browse, favorite, delete.
@MainActor
final class GalleryModel: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    enum Scope: String, CaseIterable, Identifiable {
        case app = "KORN", all = "all"
        var id: String { rawValue }
    }

    @Published var scope: Scope = .app { didSet { reload() } }
    @Published var favoritesOnly = false { didSet { reload() } }
    @Published private(set) var assets: [PHAsset] = []
    @Published private(set) var authorized = false
    /// Bumps whenever Photos changes (e.g. a processed edit was written): pictures reload.
    @Published private(set) var revision = 0

    private let imageManager = PHCachingImageManager()

    override init() {
        super.init()
        PHPhotoLibrary.shared().register(self)
    }

    func requestAccess() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        authorized = status == .authorized || status == .limited
        reload()
        cleanUpKept()
    }

    func reload() {
        guard authorized else { assets = []; return }
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let imageType = PHAssetMediaType.image.rawValue
        options.predicate = favoritesOnly
            ? NSPredicate(format: "mediaType == %d AND favorite == YES", imageType)
            : NSPredicate(format: "mediaType == %d", imageType)

        let result: PHFetchResult<PHAsset>
        switch scope {
        case .all:
            result = PHAsset.fetchAssets(with: options)
        case .app:
            guard let album = PhotoSaver.existingAlbum() else { assets = []; return }
            result = PHAsset.fetchAssets(in: album, options: options)
        }
        assets = result.objects(at: IndexSet(integersIn: 0..<result.count))
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            self.reload()
            self.revision += 1
        }
    }

    func toggleFavorite(_ asset: PHAsset) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest(for: asset).isFavorite = !asset.isFavorite
        }, completionHandler: nil)
    }

    func delete(_ asset: PHAsset) { delete([asset]) }

    /// Photos shows its own confirmation dialog. What errorcam kept for those photos goes too.
    /// `keepCopies` false (RAW offload): not kept in KORN's Recently Deleted — the DNGs are on the drive.
    func delete(_ assets: [PHAsset], keepCopies: Bool = true, done: ((Bool) -> Void)? = nil) {
        let ids = assets.map { $0.localIdentifier }
        // A copy goes to KORN's Recently Deleted first (Shai, 2026-12-16); a cancelled delete drops it again.
        Task { @MainActor in
            let kept = keepCopies ? await trash.keep(assets, extras: { _ in [:] }) : []
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.deleteAssets(assets as NSArray)
            }, completionHandler: { ok, _ in
                if ok { ids.forEach { MasterStore.remove(assetID: $0) } }
                Task { @MainActor in
                    if !ok { self.trash.discard(kept) }
                    self.refreshKeptSize()
                    done?(ok)
                }
            })
        }
    }

    /// KORN's own Recently Deleted (Shai, 2026-12-16): the last 10 photos deleted here.
    let trash = TrashStore()

    /// Back into Photos and KORN's album, with its edit.
    func restore(_ item: TrashStore.Item) async -> Bool {
        let album = try? await PhotoSaver.findOrCreateAlbum()
        let ok = (try? await trash.restore(item, album: album, restoreExtras: { _, _ in })) != nil
        reload()
        return ok
    }

    // MARK: Kept RAW (masters)

    /// Bytes errorcam keeps for PROCESS (masters).
    @Published private(set) var keptBytes: Int64 = 0

    func refreshKeptSize() {
        DispatchQueue.global(qos: .utility).async {
            let bytes = MasterStore.mastersSize()
            Task { @MainActor in self.keptBytes = bytes }
        }
    }

    /// Masters of photos deleted elsewhere (e.g. in Photos) go.
    func cleanUpKept() {
        DispatchQueue.global(qos: .utility).async {
            MasterStore.removeOrphans()
            let bytes = MasterStore.mastersSize()
            Task { @MainActor in self.keptBytes = bytes }
        }
    }

    func clearKept() {
        DispatchQueue.global(qos: .utility).async {
            MasterStore.clearAll()
            Task { @MainActor in
                self.keptBytes = 0
                self.revision += 1
            }
        }
    }

    // MARK: Share

    /// Files for the share sheet, in order. By default each photo as errorcam exports it: the JPG as it
    /// looks now (its edit included — errorcam writes edits into Photos with the export render).
    /// `raw`: photos that have a DNG send the DNG (the original as shot) instead; the rest send the JPG.
    func shareFiles(_ assets: [PHAsset], raw: Bool = false, done: @escaping ([URL]) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("share", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd_HHmmss"
        var used = Set<String>()
        let names: [String] = assets.map { a in
            let base = "KORN_" + stamp.string(from: a.creationDate ?? Date())
            var name = base
            var n = 2
            while used.contains(name) { name = "\(base)_\(n)"; n += 1 }
            used.insert(name)
            return name
        }
        let group = DispatchGroup()
        let lock = NSLock()
        let urls = Box([Int: URL]())
        func keep(_ data: Data, _ name: String, _ ext: String, _ i: Int) {
            let url = dir.appendingPathComponent(name).appendingPathExtension(ext)
            guard (try? data.write(to: url)) != nil else { return }
            lock.lock()
            urls.value[i] = url
            lock.unlock()
        }
        for (i, asset) in assets.enumerated() {
            group.enter()
            let name = names[i]
            if raw, let res = Self.rawResource(asset) {
                let buffer = Box(Data())
                let o = PHAssetResourceRequestOptions()
                o.isNetworkAccessAllowed = true
                PHAssetResourceManager.default().requestData(for: res, options: o, dataReceivedHandler: { chunk in
                    buffer.value.append(chunk)
                }, completionHandler: { error in
                    if error == nil { keep(buffer.value, name, "dng", i) }
                    group.leave()
                })
                continue
            }
            let o = PHImageRequestOptions()
            o.isNetworkAccessAllowed = true
            o.version = .current
            o.deliveryMode = .highQualityFormat
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: o) { data, uti, _, _ in
                defer { group.leave() }
                guard let data else { return }
                if let uti, UTType(uti)?.conforms(to: .jpeg) == true {
                    keep(data, name, "jpg", i)
                } else if let jpeg = Self.jpeg(from: data) {
                    keep(jpeg, name, "jpg", i)              // anything else becomes the JPG errorcam exports
                }
            }
        }
        group.notify(queue: .main) {
            let found = urls.value
            done(found.keys.sorted().compactMap { found[$0] })
        }
    }

    /// The photo as it looks now (its edit included), as a JPG — the RAW offload's library copy.
    /// Call off the main thread.
    nonisolated static func currentJPG(_ asset: PHAsset) -> Data? {
        let o = PHImageRequestOptions()
        o.isNetworkAccessAllowed = true
        o.version = .current
        o.deliveryMode = .highQualityFormat
        o.isSynchronous = true
        var out: Data?
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: o) { data, uti, _, _ in
            guard let data else { return }
            out = (uti.flatMap { UTType($0) }?.conforms(to: .jpeg) == true) ? data : Self.jpeg(from: data)
        }
        return out
    }

    /// The photo's DNG, if it has one.
    nonisolated static func rawResource(_ asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        return resources.first(where: { $0.uniformTypeIdentifier == "com.adobe.raw-image" })
            ?? resources.first(where: { $0.type == .alternatePhoto })
    }

    /// Re-encoded as JPEG, keeping its metadata.
    nonisolated private static func jpeg(from data: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] ?? [:]
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        var p = props
        p[kCGImageDestinationLossyCompressionQuality as String] = 0.93
        CGImageDestinationAddImage(dest, image, p as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    func hasRaw(_ asset: PHAsset) -> Bool {
        PHAssetResource.assetResources(for: asset).contains {
            $0.type == .alternatePhoto || $0.uniformTypeIdentifier == "com.adobe.raw-image"
        }
    }

    @discardableResult
    func requestImage(for asset: PHAsset, size: CGSize, contentMode: PHImageContentMode = .aspectFill,
                      handler: @escaping (UIImage) -> Void) -> PHImageRequestID {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.isNetworkAccessAllowed = true
        return imageManager.requestImage(for: asset, targetSize: size, contentMode: contentMode, options: options) { image, _ in
            if let image { handler(image) }
        }
    }

    func cancel(_ id: PHImageRequestID) {
        imageManager.cancelImageRequest(id)
    }

    /// ISO, shutter, lens and size from the photo's EXIF.
    /// What the photo weighs on the phone: its picture, DNG and an edit's rendered copy. (PhotoKit's
    /// `fileSize` per resource; works today though Apple doesn't document it.)
    nonisolated static func weightText(_ asset: PHAsset) -> String {
        let kept: Set<PHAssetResourceType> = [.photo, .alternatePhoto, .fullSizePhoto]
        let bytes = PHAssetResource.assetResources(for: asset)
            .filter { kept.contains($0.type) }
            .reduce(Int64(0)) { $0 + (($1.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? 0) }
        guard bytes > 0 else { return "" }
        let mb = Double(bytes) / 1_000_000
        return mb < 10 ? String(format: "%.1f MB", mb) : String(format: "%.0f MB", mb)
    }

    func loadInfo(for asset: PHAsset, completion: @escaping (PhotoInfo) -> Void) {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.version = .current
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
            var info = PhotoInfo()
            let mp = Double(asset.pixelWidth * asset.pixelHeight) / 1_000_000
            info.size = String(format: "%.0f MP", mp)
            info.weight = Self.weightText(asset)
            if let data,
               let source = CGImageSourceCreateWithData(data as CFData, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
               let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] {
                if let isos = exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Int], let iso = isos.first {
                    info.iso = "\(iso)"
                }
                if let t = exif[kCGImagePropertyExifExposureTime as String] as? Double {
                    info.shutter = ErrorCamera.shutterText(t)
                }
                if let f = exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? Int {
                    info.lens = "\(f) mm"
                }
                if let note = exif[kCGImagePropertyExifUserComment as String] as? String { info.note = note }
            }
            DispatchQueue.main.async { completion(info) }
        }
    }
}
