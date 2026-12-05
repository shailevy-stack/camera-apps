import Foundation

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

    static func remove(assetID: String) {
        let base = masters.appendingPathComponent(key(assetID))
        for ext in ["dng", "exr", "json"] { try? FileManager.default.removeItem(at: base.appendingPathExtension(ext)) }
        try? FileManager.default.removeItem(at: edits.appendingPathComponent(key(assetID) + ".json"))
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
