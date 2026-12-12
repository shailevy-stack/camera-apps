import Foundation
import UniformTypeIdentifiers

struct LUTEntry: Identifiable, Codable, Hashable {
    var fileName: String
    var title: String
    var inputSpace: LUTInputSpace
    var id: String { fileName }
}

/// Your LUT library. Files live in Documents/LUTs, which shows up in the
/// Files app under On My iPhone › ShaiCam › LUTs.
@MainActor
final class LUTStore: ObservableObject {
    static let cubeType: UTType = UTType(filenameExtension: "cube") ?? .data

    @Published private(set) var entries: [LUTEntry] = []
    @Published private(set) var selectedID: String?
    @Published var intensity: Double = (UserDefaults.standard.object(forKey: "lutIntensity") as? Double) ?? 1 {
        didSet {
            UserDefaults.standard.set(intensity, forKey: "lutIntensity")
            revision += 1
        }
    }
    /// Bumps on any change that affects the grade.
    @Published private(set) var revision = 0
    @Published var lastError: String?

    let folder: URL
    private let manifestURL: URL
    private var cache: [String: CubeLUT] = [:]

    /// Bump to replace the whole library with the LUTs bundled in the app.
    static let starterSet = 4

    /// Bundled LUTs added after the starter set: each is copied into the library once,
    /// keeping the user's other LUTs and looks. Append new file names here.
    static let additions = ["Kodak_Portra_800.cube"]

    init() {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        folder = docs.appendingPathComponent("LUTs", isDirectory: true)
        manifestURL = support.appendingPathComponent("luts.json")
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try? fm.createDirectory(at: support, withIntermediateDirectories: true)

        if let data = try? Data(contentsOf: manifestURL),
           let saved = try? JSONDecoder().decode([LUTEntry].self, from: data) {
            entries = saved
        }
        selectedID = UserDefaults.standard.string(forKey: "selectedLUT")

        // The LUT set that ships inside the app. When it changes (a new series), the library is
        // cleared once and the new set copied in.
        var seededFirst: String?
        if UserDefaults.standard.integer(forKey: "starterLUTSet") < Self.starterSet {
            for url in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            where url.pathExtension.lowercased() == "cube" {
                try? fm.removeItem(at: url)
            }
            entries = []
            selectedID = nil
            UserDefaults.standard.removeObject(forKey: "selectedLUT")
            for url in (Bundle.main.urls(forResourcesWithExtension: "cube", subdirectory: nil) ?? []).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let dest = folder.appendingPathComponent(url.lastPathComponent)
                try? fm.copyItem(at: url, to: dest)
                if seededFirst == nil { seededFirst = url.lastPathComponent }
            }
            UserDefaults.standard.set(Self.starterSet, forKey: "starterLUTSet")
            // A full reseed already copied every bundled LUT, additions included.
            UserDefaults.standard.set(Self.additions, forKey: "addedLUTs")
        }
        // LUTs added to the bundle later: copied in once, without touching the rest of the
        // library. Deleting one afterwards keeps it deleted.
        var added = UserDefaults.standard.stringArray(forKey: "addedLUTs") ?? []
        for name in Self.additions where !added.contains(name) {
            let dest = folder.appendingPathComponent(name)
            if let src = Bundle.main.url(forResource: (name as NSString).deletingPathExtension, withExtension: "cube"),
               !fm.fileExists(atPath: dest.path) {
                try? fm.copyItem(at: src, to: dest)
            }
            added.append(name)
        }
        UserDefaults.standard.set(added, forKey: "addedLUTs")
        rescan()
        if selectedID == nil, let seededFirst, entries.contains(where: { $0.id == seededFirst }) {
            select(seededFirst)
        }
    }

    var selected: LUTEntry? { entries.first { $0.id == selectedID } }

    func select(_ id: String?) {
        selectedID = id
        UserDefaults.standard.set(id, forKey: "selectedLUT")
        revision += 1
    }

    func setSpace(_ space: LUTInputSpace, for id: String) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].inputSpace = space
        save()
        revision += 1
    }

    func delete(_ id: String) {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(id))
        entries.removeAll { $0.id == id }
        cache[id] = nil
        if selectedID == id { select(nil) }
        save()
    }

    func importFiles(_ urls: [URL]) {
        var imported: String?
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let lut = try CubeLUT(contentsOf: url)
                let dest = uniqueDestination(for: url.lastPathComponent)
                try FileManager.default.copyItem(at: url, to: dest)
                let entry = LUTEntry(fileName: dest.lastPathComponent, title: lut.title, inputSpace: .sRGB)
                entries.append(entry)
                cache[entry.id] = lut
                imported = entry.id
            } catch {
                lastError = "\(url.lastPathComponent): \(error.localizedDescription)"
            }
        }
        sortEntries()
        save()
        if let imported { select(imported) }
    }

    /// Picks up .cube files dropped into the folder via Files / Finder.
    func rescan() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let cubes = files.filter { $0.pathExtension.lowercased() == "cube" }
        let names = Set(cubes.map(\.lastPathComponent))
        entries.removeAll { !names.contains($0.fileName) }
        let known = Set(entries.map(\.fileName))
        for url in cubes where !known.contains(url.lastPathComponent) {
            if let lut = try? CubeLUT(contentsOf: url) {
                entries.append(LUTEntry(fileName: url.lastPathComponent, title: lut.title, inputSpace: .sRGB))
                cache[url.lastPathComponent] = lut
            }
        }
        sortEntries()
        if let s = selectedID, !names.contains(s) { selectedID = nil }
        save()
        revision += 1
    }

    func currentGrade() -> Grade? {
        guard let e = selected else { return nil }
        return grade(for: e)
    }

    /// Any library LUT as a grade (at the current strength) — used by the LUT strip.
    func grade(for e: LUTEntry) -> Grade? {
        let lut: CubeLUT
        if let cached = cache[e.id] {
            lut = cached
        } else {
            guard let loaded = try? CubeLUT(contentsOf: folder.appendingPathComponent(e.fileName)) else { return nil }
            cache[e.id] = loaded
            lut = loaded
        }
        return Grade(lutID: e.id, lut: lut, space: e.inputSpace, intensity: Float(intensity))
    }

    // MARK: - Private

    private func sortEntries() {
        entries.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: manifestURL) }
    }

    private func uniqueDestination(for name: String) -> URL {
        var dest = folder.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = folder.appendingPathComponent("\(base) \(n).\(ext)")
            n += 1
        }
        return dest
    }
}
