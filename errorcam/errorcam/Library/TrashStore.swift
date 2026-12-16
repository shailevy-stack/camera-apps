import Foundation
import Photos
import UIKit
import CoreLocation

/// The app's own "Recently Deleted" (Shai, 2026-12-16). iOS keeps deleted photos in Photos' Recently Deleted,
/// but apps can't see or restore from it, so before a photo is deleted in the app, the app keeps its own copy:
/// every resource as Photos has it (the picture, the DNG, an edit made in Photos), the date, place and
/// favourite, a small thumbnail, and the app's own data for it (edits). Only the last `limit` deleted photos
/// are kept; older ones go for good. RESTORE adds the photo back to Photos as a new photo (same date, EXIF,
/// place and edit) in the app's album.
@MainActor
final class TrashStore: ObservableObject {
    static let limit = 10

    struct Resource: Codable {
        let type: Int            // PHAssetResourceType raw value
        let file: String
        let uti: String
        let name: String         // original filename
    }

    struct Item: Codable, Identifiable {
        let id: String
        let originalID: String
        let deletedAt: Date
        let creationDate: Date?
        let latitude: Double?
        let longitude: Double?
        let favorite: Bool
        var resources: [Resource]
        /// The app's own files for the photo (e.g. its edit), by name.
        var extras: [String]
    }

    @Published private(set) var items: [Item] = []    // newest first

    private let dir: URL
    private static let keptTypes: Set<PHAssetResourceType> = [.photo, .alternatePhoto, .fullSizePhoto,
                                                              .adjustmentData, .adjustmentBasePhoto]

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = support.appendingPathComponent("RecentlyDeleted", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        load()
    }

    private func load() {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        items = folders.compactMap { f in
            guard let data = try? Data(contentsOf: f.appendingPathComponent("item.json")) else { return nil }
            return try? JSONDecoder().decode(Item.self, from: data)
        }
        .sorted { $0.deletedAt > $1.deletedAt }
    }

    private func folder(_ id: String) -> URL { dir.appendingPathComponent(id, isDirectory: true) }

    func thumbnail(_ item: Item) -> UIImage? {
        UIImage(contentsOfFile: folder(item.id).appendingPathComponent("thumb.jpg").path)
    }

    /// Copies the photos before they're deleted (the newest `limit` of them). Returns the kept items' ids,
    /// so they can be dropped again if the delete is cancelled.
    func keep(_ assets: [PHAsset], extras: (String) -> [String: URL]) async -> [String] {
        var kept: [String] = []
        for asset in assets.prefix(Self.limit) {
            if let item = await copy(asset, extras: extras(asset.localIdentifier)) { kept.append(item.id) }
        }
        load()
        trim()
        return kept
    }

    /// The delete was cancelled (or failed): forget the copies.
    func discard(_ ids: [String]) {
        for id in ids { try? FileManager.default.removeItem(at: folder(id)) }
        load()
    }

    func deleteForever(_ item: Item) {
        try? FileManager.default.removeItem(at: folder(item.id))
        load()
    }

    func deleteAllForever() {
        for item in items { try? FileManager.default.removeItem(at: folder(item.id)) }
        load()
    }

    /// Adds the photo back to Photos (into `album`) and hands the app's own files to `restoreExtras` under
    /// the new photo's id. Returns that id.
    func restore(_ item: Item, album: PHAssetCollection?,
                 restoreExtras: ([String: URL], String) -> Void) async throws -> String {
        let base = folder(item.id)
        func add(_ resources: [Resource], photoFromFullSize: Bool) async throws -> String? {
            var newID: String?
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.creationDate = item.creationDate
                if let lat = item.latitude, let lon = item.longitude {
                    request.location = CLLocation(latitude: lat, longitude: lon)
                }
                request.isFavorite = item.favorite
                for r in resources {
                    var type = PHAssetResourceType(rawValue: r.type) ?? .photo
                    if photoFromFullSize, type == .fullSizePhoto { type = .photo }
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = r.name
                    options.uniformTypeIdentifier = r.uti
                    request.addResource(with: type, fileURL: base.appendingPathComponent(r.file), options: options)
                }
                newID = request.placeholderForCreatedAsset?.localIdentifier
                if let album, let placeholder = request.placeholderForCreatedAsset,
                   let change = PHAssetCollectionChangeRequest(for: album) {
                    change.addAssets([placeholder] as NSArray)
                }
            }
            return newID
        }
        var newID: String?
        do {
            newID = try await add(item.resources, photoFromFullSize: false)
        } catch {
            // Photos refused the edit's resources: restore the edited picture as the photo instead (the look
            // stays, the edit is baked in), with the DNG beside it.
            let edited = item.resources.contains { $0.type == PHAssetResourceType.fullSizePhoto.rawValue }
            guard edited else { throw error }
            let simple = item.resources.filter {
                $0.type == PHAssetResourceType.fullSizePhoto.rawValue || $0.type == PHAssetResourceType.alternatePhoto.rawValue
            }
            newID = try await add(simple, photoFromFullSize: true)
        }
        guard let newID else { throw CocoaError(.fileWriteUnknown) }
        var extras: [String: URL] = [:]
        for name in item.extras { extras[name] = base.appendingPathComponent("extras").appendingPathComponent(name) }
        restoreExtras(extras, newID)
        try? FileManager.default.removeItem(at: base)
        load()
        return newID
    }

    // MARK: Copying

    private func copy(_ asset: PHAsset, extras: [String: URL]) async -> Item? {
        let id = UUID().uuidString
        let base = folder(id)
        let fm = FileManager.default
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        var resources: [Resource] = []
        let all = PHAssetResource.assetResources(for: asset).filter { Self.keptTypes.contains($0.type) }
        for (i, r) in all.enumerated() {
            let ext = (r.originalFilename as NSString).pathExtension
            let file = "\(i)-\(r.type.rawValue)" + (ext.isEmpty ? "" : ".\(ext)")
            let url = base.appendingPathComponent(file)
            let ok: Bool = await withCheckedContinuation { cont in
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = true
                PHAssetResourceManager.default().writeData(for: r, toFile: url, options: options) { error in
                    cont.resume(returning: error == nil)
                }
            }
            if ok { resources.append(Resource(type: r.type.rawValue, file: file, uti: r.uniformTypeIdentifier,
                                              name: r.originalFilename)) }
        }
        guard resources.contains(where: { $0.type == PHAssetResourceType.photo.rawValue
                                            || $0.type == PHAssetResourceType.fullSizePhoto.rawValue }) else {
            try? fm.removeItem(at: base)
            return nil
        }
        var extraNames: [String] = []
        if !extras.isEmpty {
            let ex = base.appendingPathComponent("extras", isDirectory: true)
            try? fm.createDirectory(at: ex, withIntermediateDirectories: true)
            for (name, url) in extras where (try? fm.copyItem(at: url, to: ex.appendingPathComponent(name))) != nil {
                extraNames.append(name)
            }
        }
        if let thumb = await thumbnail(of: asset), let jpg = thumb.jpegData(compressionQuality: 0.8) {
            try? jpg.write(to: base.appendingPathComponent("thumb.jpg"))
        }
        let item = Item(id: id, originalID: asset.localIdentifier, deletedAt: Date(),
                        creationDate: asset.creationDate,
                        latitude: asset.location?.coordinate.latitude, longitude: asset.location?.coordinate.longitude,
                        favorite: asset.isFavorite, resources: resources, extras: extraNames)
        if let data = try? JSONEncoder().encode(item) { try? data.write(to: base.appendingPathComponent("item.json")) }
        return item
    }

    private func thumbnail(of asset: PHAsset) async -> UIImage? {
        await withCheckedContinuation { cont in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            options.isSynchronous = false
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 400, height: 400),
                                                  contentMode: .aspectFill, options: options) { image, _ in
                cont.resume(returning: image)
            }
        }
    }

    /// Only the newest `limit` stay.
    private func trim() {
        guard items.count > Self.limit else { return }
        for item in items.dropFirst(Self.limit) { try? FileManager.default.removeItem(at: folder(item.id)) }
        load()
    }
}
