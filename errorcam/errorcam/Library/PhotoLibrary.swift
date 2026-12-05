import Photos
import UIKit
import ImageIO

/// Writes shots into Photos (in an "errorcam" album).
/// The developed JPEG (plus, if kept, the DNG as one asset — the same pairing Photos uses for RAW+JPEG).
/// For a stack, the DNG is its first frame.
enum PhotoSaver {
    static let albumTitle = "errorcam"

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
        options.predicate = NSPredicate(format: "title = %@", albumTitle)
        return PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options).firstObject
    }

    private static func findOrCreateAlbum() async throws -> PHAssetCollection? {
        if let album = existingAlbum() { return album }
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
        case app = "errorcam", all = "all"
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

    /// Photos shows its own confirmation dialog.
    func delete(_ asset: PHAsset) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.deleteAssets([asset] as NSArray)
        }, completionHandler: nil)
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
    func loadInfo(for asset: PHAsset, completion: @escaping (PhotoInfo) -> Void) {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.version = .current
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
            var info = PhotoInfo()
            let mp = Double(asset.pixelWidth * asset.pixelHeight) / 1_000_000
            info.size = String(format: "%.0f MP", mp)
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
