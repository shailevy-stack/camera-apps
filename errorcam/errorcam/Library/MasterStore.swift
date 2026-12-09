import Foundation
import Photos

/// What a master needs to be developed again the way the shot was.
struct MasterInfo: Codable {
    /// "dng" (single frame), "stack" (CONFETTI, linear EXR) or "video" (LIVE ND, EXR of toned video frames)
    var kind: String
    var push: Double
    var mode: String
    var crop: Double
    var mirror: Bool
}

/// Masters and edits live in the app (Documents/Masters, Documents/Edits), keyed by the Photos asset.
enum MasterStore {
    private static let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    static let masters = docs.appendingPathComponent("Masters", isDirectory: true)
    static let edits = docs.appendingPathComponent("Edits", isDirectory: true)

    static func key(_ assetID: String) -> String {
        assetID.replacingOccurrences(of: "/", with: "_")
    }

    static func save(assetID: String, data: Data, info: MasterInfo) {
        try? FileManager.default.createDirectory(at: masters, withIntermediateDirectories: true)
        let ext = info.kind == "dng" ? "dng" : "exr"
        let base = masters.appendingPathComponent(key(assetID))
        try? data.write(to: base.appendingPathExtension(ext))
        if let json = try? JSONEncoder().encode(info) { try? json.write(to: base.appendingPathExtension("json")) }
    }

    static func load(assetID: String) -> (url: URL, info: MasterInfo)? {
        let base = masters.appendingPathComponent(key(assetID))
        guard let json = try? Data(contentsOf: base.appendingPathExtension("json")),
              let info = try? JSONDecoder().decode(MasterInfo.self, from: json) else { return nil }
        let url = base.appendingPathExtension(info.kind == "dng" ? "dng" : "exr")
        return FileManager.default.fileExists(atPath: url.path) ? (url, info) : nil
    }

    static func hasMaster(_ assetID: String) -> Bool { load(assetID: assetID) != nil }

    static func remove(assetID: String) { remove(key: key(assetID)) }

    private static func remove(key k: String) {
        let fm = FileManager.default
        let base = masters.appendingPathComponent(k)
        for ext in ["dng", "exr", "json"] { try? fm.removeItem(at: base.appendingPathExtension(ext)) }
        try? fm.removeItem(at: edits.appendingPathComponent(k + ".json"))
        try? fm.removeItem(at: edits.appendingPathComponent(k + ".applied.json"))
    }

    // MARK: Storage

    /// Bytes the masters take.
    static func mastersSize() -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: masters, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        var total: Int64 = 0
        for f in files {
            total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    /// Every master and the editor's recipes. The photos keep their edits in Photos;
    /// PROCESS starts again from the JPG.
    static func clearAll() {
        try? FileManager.default.removeItem(at: masters)
        try? FileManager.default.removeItem(at: edits)
    }

    /// Masters and recipes of photos that are gone from Photos. Only with full library access:
    /// with limited access, photos outside the selection would look deleted.
    static func removeOrphans() {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        let fm = FileManager.default
        var keys = Set<String>()
        for dir in [masters, edits] {
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
                // "<key>.dng", "<key>.json", "<key>.applied.json" — identifiers have no dots.
                if let k = name.split(separator: ".").first { keys.insert(String(k)) }
            }
        }
        guard !keys.isEmpty else { return }
        // Keys are Photos identifiers with "/" written as "_".
        let ids = keys.map { $0.replacingOccurrences(of: "_", with: "/") }
        let found = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        // Safety: an empty answer from an empty-looking library isn't trusted.
        if found.count == 0 && PHAsset.fetchAssets(with: nil).count == 0 { return }
        var alive = Set<String>()
        found.enumerateObjects { a, _, _ in alive.insert(key(a.localIdentifier)) }
        for k in keys where !alive.contains(k) { remove(key: k) }
    }

    // MARK: Edits

    /// The edit that's actually in the photo (written when leaving the editor).
    static func appliedRecipe(for assetID: String) -> EditRecipe? {
        guard let d = try? Data(contentsOf: edits.appendingPathComponent(key(assetID) + ".applied.json")) else { return nil }
        return try? JSONDecoder().decode(EditRecipe.self, from: d)
    }

    static func saveApplied(_ recipe: EditRecipe, for assetID: String) {
        try? FileManager.default.createDirectory(at: edits, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(recipe) {
            try? d.write(to: edits.appendingPathComponent(key(assetID) + ".applied.json"))
        }
    }

    static func recipe(for assetID: String) -> EditRecipe? {
        guard let d = try? Data(contentsOf: edits.appendingPathComponent(key(assetID) + ".json")) else { return nil }
        return try? JSONDecoder().decode(EditRecipe.self, from: d)
    }

    static func save(_ recipe: EditRecipe, for assetID: String) {
        try? FileManager.default.createDirectory(at: edits, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(recipe) {
            try? d.write(to: edits.appendingPathComponent(key(assetID) + ".json"))
        }
    }
}
