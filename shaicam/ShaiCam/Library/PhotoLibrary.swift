import Photos
import UIKit
import ImageIO

/// Writes shots into Photos (in a "ShaiCam" album).
/// RAW + HEIC is saved as one asset — the same pairing Photos uses for RAW+JPEG.
enum PhotoSaver {
    static let albumTitle = "Apparat"
    /// Album name before the 2026-12-15 rename; found and renamed so existing photos stay in the app.
    static let oldAlbumTitle = "ShaiCam"

    /// Returns the new photo's identifier.
    @discardableResult
    static func save(dng: Data?, graded: Data?, mode: SaveMode) async throws -> String? {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else { throw CamError.photosAccessDenied }

        let dngURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("dng")
        if mode != .gradedOnly {                                  // HEIC-only skips the RAW write
            guard let dng else { throw CamError.noRawData }
            try dng.write(to: dngURL)
        }
        defer { try? FileManager.default.removeItem(at: dngURL) }

        let album = try? await findOrCreateAlbum()

        var newID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            newID = request.placeholderForCreatedAsset?.localIdentifier
            let move = PHAssetResourceCreationOptions()
            move.shouldMoveFile = true
            switch mode {
            case .rawOnly:
                request.addResource(with: .photo, fileURL: dngURL, options: move)
            case .gradedOnly:
                if let graded { request.addResource(with: .photo, data: graded, options: nil) }
            case .rawPlusGraded:
                if let graded { request.addResource(with: .photo, data: graded, options: nil) }
                request.addResource(with: .alternatePhoto, fileURL: dngURL, options: move)
            }
            if let album, let placeholder = request.placeholderForCreatedAsset,
               let albumChange = PHAssetCollectionChangeRequest(for: album) {
                albumChange.addAssets([placeholder] as NSArray)
            }
        }
        return newID
    }

    /// A processed export (HEIC or JPEG) as a new photo in the ShaiCam album; the original stays as it is.
    static func saveExport(_ data: Data) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else { throw CamError.photosAccessDenied }
        let album = try? await findOrCreateAlbum()
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: data, options: nil)
            if let album, let placeholder = request.placeholderForCreatedAsset,
               let albumChange = PHAssetCollectionChangeRequest(for: album) {
                albumChange.addAssets([placeholder] as NSArray)
            }
        }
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
        case app = "Apparat", all = "All Photos"
        var id: String { rawValue }
    }

    @Published var scope: Scope = .app { didSet { reload() } }
    @Published var favoritesOnly = false { didSet { reload() } }
    @Published private(set) var assets: [PHAsset] = []
    @Published private(set) var authorized = false

    private let imageManager = PHCachingImageManager()

    override init() {
        super.init()
        PHPhotoLibrary.shared().register(self)
    }

    func requestAccess() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        authorized = status == .authorized || status == .limited
        reload()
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
        Task { @MainActor in self.reload() }
    }

    func toggleFavorite(_ asset: PHAsset) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest(for: asset).isFavorite = !asset.isFavorite
        }, completionHandler: nil)
    }

    /// Photos deleted in the app this session: the viewfinder thumbnail drops a deleted last shot.
    @Published private(set) var deletedIDs = Set<String>()

    /// The app's own Recently Deleted (Shai, 2026-12-16): the last 10 photos deleted here.
    let trash = TrashStore()
    /// The app's own files for a photo (its edit…), kept with it in Recently Deleted.
    var trashExtras: (String) -> [String: URL] = { _ in [:] }
    /// A restored photo's files, under its new id.
    var trashRestored: ([String: URL], String) -> Void = { _, _ in }

    /// Photos shows its own confirmation dialog (once for all of them). `done` runs on the main thread.
    /// A copy goes to the app's Recently Deleted first; a cancelled delete drops it again.
    /// `keepCopies` false (RAW offload): not kept in the app's Recently Deleted — the DNGs are on the drive.
    func delete(_ assets: [PHAsset], keepCopies: Bool = true, done: ((Bool) -> Void)? = nil) {
        Task { @MainActor in
            let kept = keepCopies ? await trash.keep(assets, extras: trashExtras) : []
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.deleteAssets(assets as NSArray)
            }, completionHandler: { ok, _ in
                Task { @MainActor in
                    if !ok { self.trash.discard(kept) }
                    if ok { self.deletedIDs.formUnion(assets.map(\.localIdentifier)) }
                    done?(ok)
                }
            })
        }
    }

    /// Back into Photos and the app's album.
    func restore(_ item: TrashStore.Item) async -> Bool {
        let album = try? await PhotoSaver.findOrCreateAlbum()
        let ok = (try? await trash.restore(item, album: album, restoreExtras: trashRestored)) != nil
        reload()
        return ok
    }

    func hasRaw(_ asset: PHAsset) -> Bool {
        PHAssetResource.assetResources(for: asset).contains {
            $0.type == .alternatePhoto || $0.uniformTypeIdentifier == "com.adobe.raw-image"
        }
    }

    /// What the photo holds, as saved: "RAW", "RAW · HEIC", "HEIC", "JPG"…
    /// RAW only = the DNG is the photo itself; RAW + HEIC = a HEIC photo with the DNG alongside.
    func formatLabel(_ asset: PHAsset) -> String {
        let resources = PHAssetResource.assetResources(for: asset)
        let isRaw: (PHAssetResource) -> Bool = { $0.uniformTypeIdentifier == "com.adobe.raw-image" }
        let raw = resources.contains { isRaw($0) || $0.type == .alternatePhoto }
        let picture = resources.first { ($0.type == .photo || $0.type == .fullSizePhoto) && !isRaw($0) }
        let pictureName: String? = picture.map {
            switch $0.uniformTypeIdentifier {
            case "public.heic", "public.heif": return "HEIC"
            case "public.jpeg": return "JPG"
            case "public.png": return "PNG"
            default: return "PHOTO"
            }
        }
        switch (raw, pictureName) {
        case (true, let p?): return "RAW · " + p
        case (true, nil): return "RAW"
        case (false, let p?): return p
        default: return ""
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
                    info.shutter = CameraController.shutterText(t)
                }
                if let f = exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? Int {
                    info.lens = "\(f) mm"
                }
            }
            DispatchQueue.main.async { completion(info) }
        }
    }
}
