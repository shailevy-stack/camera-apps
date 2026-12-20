import Foundation
import UIKit

/// Every setting of a non-destructive RAW edit. Sliders are -1...1 unless noted.
struct EditRecipe: Codable, Equatable {
    // Profile
    var profileID: String? = nil
    var profileStrength: Double = 1            // 0...1
    // White balance (nil = as shot)
    var temperature: Double? = nil             // Kelvin
    var tint: Double? = nil                    // -150...150
    // White-balance bias (presets): relative to whatever WB the photo has, like exposure is.
    var tempShift: Double = 0                  // mireds; negative = warmer
    var tintShift: Double = 0
    // Light
    var exposure: Double = 0                   // stops, -4...4
    var contrast: Double = 0
    var highlights: Double = 0
    var shadows: Double = 0
    var whites: Double = 0
    var blacks: Double = 0
    // Color
    var vibrance: Double = 0
    var saturation: Double = 0
    // Curves: control points (x, y) in 0...1, sRGB-encoded. RGB is the master curve.
    var curveRGB: [CurvePoint] = CurvePoint.identity
    var curveR: [CurvePoint] = CurvePoint.identity
    var curveG: [CurvePoint] = CurvePoint.identity
    var curveB: [CurvePoint] = CurvePoint.identity
    // Split toning
    var shadowHue: Double = 220                // degrees
    var shadowAmount: Double = 0               // 0...1
    var highlightHue: Double = 45
    var highlightAmount: Double = 0
    var splitPoint: Double = 0.5               // 0...1, where shadows end and highlights begin
    // Effects
    var mistAmount: Double = 0                 // 0...1
    var mistWhite: Bool = false                // black mist (default) or white mist
    var mistSize: Double = 0.5                 // 0...1
    // Detail
    var sharpness: Double = 0                  // -0.25...1; 0 = no sharpening, below 0 = softer than neutral
    var sharpRadius: Double = 0.5              // 0...1
    /// Apple's Smart HDR local tone mapping stored in ProRAW files (1 = Apple's default, 0 = off).
    /// Mostly lifts shadows (and holds highlights) region by region, like Apple's own photo.
    /// Off by default from 2026-12-20 (Shai, after Apparat Lab's chart runs): with it, ProRAW's white sat
    /// about 1.2 stops lower than sensor RAW's, so a look landed differently on ProRAW. Raising it keeps the
    /// mid grey in place (EditSource) and only compresses: highlights down, shadows up — Apple's HDR look.
    var smartHDR: Double = 0                   // 0...1
    /// The RAW develop the photo was shot with (Shai, 2026-12-20; missing in older edits = 0):
    ///  0 = Core Image's defaults (ProRAW with the ProRAW translation);
    ///  1 = ProRAW flat + the measured curve, sensor RAW still Core Image's default;
    ///  2 = both formats the same: flat, Core Image's automatic black point off, one fixed black point,
    ///      the measured curve (ProRAWBase).
    var proRAWBase: Int = 2
    /// Smart HDR the photo was shot with (its exposure anchor was measured with it). Nil in older edits.
    var asShotSmartHDR: Double? = nil
    // Noise reduction — per photo (depends on its ISO), nil = automatic. Never part of a preset.
    var noiseReduction: Double? = nil          // luminance, 0...1
    var colorNoiseReduction: Double? = nil     // colour, 0...1
    // Crop / reframe — per photo, used for export; never part of a preset.
    var crop: CropRect? = nil
    var cropAspect: String? = nil              // locked ratio, e.g. "4:5"; nil = free
    /// Orientation — per photo, export only, never in a preset. Applied before the crop:
    /// the photo is mirrored (left ⇄ right) first, then turned clockwise in quarter turns.
    var rotation: Int = 0                      // 0...3 quarter turns clockwise
    var mirrored: Bool = false
    /// Straighten, after the quarter turns: degrees, positive = clockwise, −45…45. The picture is
    /// cropped in automatically to the largest rectangle of the same shape (no empty corners).
    var straighten: Double = 0
    // Vignette (Shai, 2026-12-15): post-crop, always centred on the framed photo, an exposure change in stops
    // with highlights protected (as Lightroom's post-crop vignette, Highlight Priority).
    var vignette: Double = 0                   // strength, -1...1 = -2...+2 stops at the corners
    var vignetteMidpoint: Double = 0.5         // 0...1: 0 reaches in to the centre, 1 only the corners
    var vignetteRoundness: Double = 0          // -1...1: below 0 more rectangular, above 0 a circle
    var vignetteFeather: Double = 0.5          // 0...1: hard edge ... soft fade
    /// The look (preset or LUT) a photo was shot with — for display only.
    var lookName: String? = nil
    // As shot — set by the camera at the shutter press, not by a slider: the exposure the develop was
    // anchored to (the live view's metering) and the highlight recovery it applied. Process starts from
    // here, so the RAW opens looking like the photo that was taken. Never part of a preset.
    var baseExposure: Double = 0               // stops
    var baseHighlights: Double = 0             // added to Highlights

    static let neutral = EditRecipe()

    var hasCurves: Bool {
        curveRGB != CurvePoint.identity || curveR != CurvePoint.identity
            || curveG != CurvePoint.identity || curveB != CurvePoint.identity
    }

    /// No edit beyond how the photo was shot.
    var isNeutral: Bool {
        var a = self
        a.lookName = nil
        a.baseExposure = 0
        a.baseHighlights = 0
        a.proRAWBase = EditRecipe.neutral.proRAWBase
        a.asShotSmartHDR = nil
        if let s = asShotSmartHDR, abs(a.smartHDR - s) < 0.0001 { a.smartHDR = EditRecipe.neutral.smartHDR }
        if proRAWBase == 0, abs(a.smartHDR - 1) < 0.0001 { a.smartHDR = EditRecipe.neutral.smartHDR }   // older default
        return a == .neutral
    }

    /// Carries the camera's as-shot exposure / highlight settings.
    var hasBase: Bool { baseExposure != 0 || baseHighlights != 0 }

    /// The photo as shot: only the camera's own settings, no edit.
    var asShotOnly: EditRecipe {
        var r = EditRecipe()
        r.baseExposure = baseExposure
        r.baseHighlights = baseHighlights
        r.proRAWBase = proRAWBase
        r.asShotSmartHDR = asShotSmartHDR
        r.smartHDR = asShotSmartHDR ?? (proRAWBase == 0 ? 1 : 0)      // older edits: Smart HDR was on
        return r
    }

    /// This photo's WB differs from as shot (absolute setting or a bias).
    var hasWhiteBalance: Bool { temperature != nil || tint != nil || tempShift != 0 || tintShift != 0 }
    /// A preset's WB bias.
    var hasWBShift: Bool { tempShift != 0 || tintShift != 0 }

    /// Effective white balance for a photo shot at `asShot`.
    func effectiveWB(asShotTemp: Double, asShotTint: Double) -> (temp: Double, tint: Double) {
        let base = temperature ?? asShotTemp
        let temp = 1_000_000 / max(1_000_000 / base + tempShift, 40)
        return (temp.clamped(to: 1500...50000), (tint ?? asShotTint) + tintShift)
    }

    /// The look at a lower amount (like Lightroom's preset Amount): every setting is pulled
    /// toward neutral by the same factor — profile strength, sliders, curves, toning, mist, WB shift.
    func scaled(by s: Double) -> EditRecipe {
        guard s < 0.999 else { return self }
        let k = max(s, 0)
        var r = self
        r.profileStrength *= k
        r.tempShift *= k; r.tintShift *= k
        r.exposure *= k; r.contrast *= k; r.highlights *= k; r.shadows *= k; r.whites *= k; r.blacks *= k
        r.vibrance *= k; r.saturation *= k
        func soften(_ c: [CurvePoint]) -> [CurvePoint] { c.map { CurvePoint(x: $0.x, y: $0.x + ($0.y - $0.x) * k) } }
        r.curveRGB = soften(curveRGB); r.curveR = soften(curveR); r.curveG = soften(curveG); r.curveB = soften(curveB)
        r.shadowAmount *= k; r.highlightAmount *= k
        r.mistAmount *= k
        r.sharpness *= k
        r.smartHDR *= k                             // neutral is off
        r.vignette *= k
        return r
    }

    /// A preset version of this edit: white balance becomes a bias (how far it was moved from
    /// as shot), never an absolute value. Which settings it carries is decided by `PresetGroup`.
    func asPreset(asShotTemp: Double, asShotTint: Double) -> EditRecipe {
        var r = self
        r.lookName = nil
        let eff = effectiveWB(asShotTemp: asShotTemp, asShotTint: asShotTint)
        r.tempShift = 1_000_000 / eff.temp - 1_000_000 / asShotTemp
        r.tintShift = eff.tint - asShotTint
        r.temperature = nil
        r.tint = nil
        r.crop = nil
        r.cropAspect = nil
        r.rotation = 0
        r.mirrored = false
        r.straighten = 0
        r.proRAWBase = EditRecipe.neutral.proRAWBase
        r.asShotSmartHDR = nil
        r.baseExposure = 0
        r.baseHighlights = 0
        r.noiseReduction = nil
        r.colorNoiseReduction = nil
        return r
    }

    /// Applying a preset changes only what the preset carries; everything else stays as it is.
    func applying(_ preset: EditPreset) -> EditRecipe {
        var r = self
        for g in preset.groups { g.copy(from: preset.recipe, to: &r) }
        return r
    }
}

extension EditRecipe {
    /// Turn the photo a quarter turn clockwise; the crop frame turns with it.
    mutating func rotateClockwise() {
        rotation = (rotation + 1) % 4
        if let c = crop { crop = CropRect(x: 1 - c.y - c.h, y: c.x, w: c.h, h: c.w) }
        if let a = cropAspect, a.contains(":") { cropAspect = a.split(separator: ":").reversed().joined(separator: ":") }
    }

    /// Mirror the photo as it's shown (left ⇄ right); the crop frame mirrors with it.
    mutating func mirror() {
        // Mirroring after a turn = mirroring first and turning the other way; a tilt mirrors too.
        mirrored.toggle()
        rotation = (4 - rotation) % 4
        straighten = -straighten
        if let c = crop { crop = CropRect(x: 1 - c.x - c.w, y: c.y, w: c.w, h: c.h) }
    }

    /// The photo's orientation is changed (turned or mirrored).
    var isReoriented: Bool { rotation % 4 != 0 || mirrored || abs(straighten) > 0.01 }
}

/// Crop in normalised image coordinates (0…1, origin top-left), on the photo as turned/mirrored/straightened.
struct CropRect: Codable, Equatable {
    var x: Double, y: Double, w: Double, h: Double
    static let full = CropRect(x: 0, y: 0, w: 1, h: 1)
    var isFull: Bool { x < 0.0005 && y < 0.0005 && w > 0.999 && h > 0.999 }
}

struct CurvePoint: Codable, Equatable, Hashable {
    var x: Double
    var y: Double
    static let identity = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 1)]
}

extension EditRecipe {
    /// Tolerant decoding: edits and presets saved by older versions just get defaults for new settings.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = EditRecipe()
        func v<T: Decodable>(_ k: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? fallback }
        self.init()
        profileID = (try? c.decodeIfPresent(String.self, forKey: .profileID)) ?? nil
        profileStrength = v(.profileStrength, d.profileStrength)
        temperature = (try? c.decodeIfPresent(Double.self, forKey: .temperature)) ?? nil
        tint = (try? c.decodeIfPresent(Double.self, forKey: .tint)) ?? nil
        tempShift = v(.tempShift, d.tempShift)
        tintShift = v(.tintShift, d.tintShift)
        exposure = v(.exposure, d.exposure)
        contrast = v(.contrast, d.contrast)
        highlights = v(.highlights, d.highlights)
        shadows = v(.shadows, d.shadows)
        whites = v(.whites, d.whites)
        blacks = v(.blacks, d.blacks)
        vibrance = v(.vibrance, d.vibrance)
        saturation = v(.saturation, d.saturation)
        curveRGB = v(.curveRGB, d.curveRGB)
        curveR = v(.curveR, d.curveR)
        curveG = v(.curveG, d.curveG)
        curveB = v(.curveB, d.curveB)
        shadowHue = v(.shadowHue, d.shadowHue)
        shadowAmount = v(.shadowAmount, d.shadowAmount)
        highlightHue = v(.highlightHue, d.highlightHue)
        highlightAmount = v(.highlightAmount, d.highlightAmount)
        splitPoint = v(.splitPoint, d.splitPoint)
        mistAmount = v(.mistAmount, d.mistAmount)
        mistWhite = v(.mistWhite, d.mistWhite)
        mistSize = v(.mistSize, d.mistSize)
        lookName = (try? c.decodeIfPresent(String.self, forKey: .lookName)) ?? nil
        sharpness = v(.sharpness, d.sharpness)
        sharpRadius = v(.sharpRadius, d.sharpRadius)
        proRAWBase = (try? c.decodeIfPresent(Int.self, forKey: .proRAWBase)) ?? 0
        smartHDR = v(.smartHDR, proRAWBase == 0 ? 1 : d.smartHDR)    // older edits: Smart HDR was on
        asShotSmartHDR = (try? c.decodeIfPresent(Double.self, forKey: .asShotSmartHDR)) ?? nil
        rotation = v(.rotation, d.rotation)
        baseExposure = v(.baseExposure, d.baseExposure)
        baseHighlights = v(.baseHighlights, d.baseHighlights)
        mirrored = v(.mirrored, d.mirrored)
        straighten = v(.straighten, d.straighten)
        crop = (try? c.decodeIfPresent(CropRect.self, forKey: .crop)) ?? nil
        cropAspect = (try? c.decodeIfPresent(String.self, forKey: .cropAspect)) ?? nil
        noiseReduction = (try? c.decodeIfPresent(Double.self, forKey: .noiseReduction)) ?? nil
        colorNoiseReduction = (try? c.decodeIfPresent(Double.self, forKey: .colorNoiseReduction)) ?? nil
        vignette = v(.vignette, d.vignette)
        vignetteMidpoint = v(.vignetteMidpoint, d.vignetteMidpoint)
        vignetteRoundness = v(.vignetteRoundness, d.vignetteRoundness)
        vignetteFeather = v(.vignetteFeather, d.vignetteFeather)
    }
}

struct EditPreset: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var recipe: EditRecipe
    /// The settings this preset carries (the ones that were changed when it was saved).
    /// nil = saved by an older version: carries everything.
    var carried: [String]? = nil

    var groups: [PresetGroup] {
        guard let carried else { return PresetGroup.allCases }
        return carried.compactMap(PresetGroup.init(rawValue:))
    }
}

/// The settings a preset can carry. Only the ones changed from neutral are saved into a preset,
/// so applying it leaves everything else on the photo alone (like Lightroom's preset checkboxes).
enum PresetGroup: String, CaseIterable {
    case profile, whiteBalance, exposure, contrast, highlights, shadows, whites, blacks
    case vibrance, saturation, curves, splitToning, mist, sharpening, smartHDR, vignette

    var label: String {
        switch self {
        case .profile: "Profile"
        case .whiteBalance: "WB shift"
        case .exposure: "Exposure"
        case .contrast: "Contrast"
        case .highlights: "Highlights"
        case .shadows: "Shadows"
        case .whites: "Whites"
        case .blacks: "Blacks"
        case .vibrance: "Vibrance"
        case .saturation: "Saturation"
        case .curves: "Curve"
        case .splitToning: "Split tone"
        case .mist: "Mist"
        case .sharpening: "Sharpening"
        case .smartHDR: "Smart HDR"
        case .vignette: "Vignette"
        }
    }

    func isModified(_ r: EditRecipe) -> Bool {
        let n = EditRecipe()
        switch self {
        case .profile: return r.profileID != nil
        case .whiteBalance: return r.hasWhiteBalance
        case .exposure: return r.exposure != n.exposure
        case .contrast: return r.contrast != n.contrast
        case .highlights: return r.highlights != n.highlights
        case .shadows: return r.shadows != n.shadows
        case .whites: return r.whites != n.whites
        case .blacks: return r.blacks != n.blacks
        case .vibrance: return r.vibrance != n.vibrance
        case .saturation: return r.saturation != n.saturation
        case .curves: return r.hasCurves
        case .splitToning: return r.shadowAmount > 0 || r.highlightAmount > 0
        case .mist: return r.mistAmount > 0
        case .sharpening: return r.sharpness != 0
        case .smartHDR: return r.smartHDR != n.smartHDR
        case .vignette: return r.vignette != n.vignette
        }
    }

    func copy(from p: EditRecipe, to r: inout EditRecipe) {
        switch self {
        case .profile: r.profileID = p.profileID; r.profileStrength = p.profileStrength
        case .whiteBalance: r.tempShift = p.tempShift; r.tintShift = p.tintShift
        case .exposure: r.exposure = p.exposure
        case .contrast: r.contrast = p.contrast
        case .highlights: r.highlights = p.highlights
        case .shadows: r.shadows = p.shadows
        case .whites: r.whites = p.whites
        case .blacks: r.blacks = p.blacks
        case .vibrance: r.vibrance = p.vibrance
        case .saturation: r.saturation = p.saturation
        case .curves: r.curveRGB = p.curveRGB; r.curveR = p.curveR; r.curveG = p.curveG; r.curveB = p.curveB
        case .splitToning:
            r.shadowHue = p.shadowHue; r.shadowAmount = p.shadowAmount
            r.highlightHue = p.highlightHue; r.highlightAmount = p.highlightAmount; r.splitPoint = p.splitPoint
        case .mist: r.mistAmount = p.mistAmount; r.mistWhite = p.mistWhite; r.mistSize = p.mistSize
        case .sharpening: r.sharpness = p.sharpness; r.sharpRadius = p.sharpRadius
        case .smartHDR: r.smartHDR = p.smartHDR
        case .vignette:
            r.vignette = p.vignette; r.vignetteMidpoint = p.vignetteMidpoint
            r.vignetteRoundness = p.vignetteRoundness; r.vignetteFeather = p.vignetteFeather
        }
    }

    /// What a recipe would carry as a preset.
    static func modified(in r: EditRecipe) -> [PresetGroup] { allCases.filter { $0.isModified(r) } }
}

/// Edits (per photo) and presets, kept inside the app. The originals in Photos are never changed.
@MainActor
/// How a photo was shot: the RAW it was developed from ("ProRAW", "Sensor RAW"; nil = Apple's photo,
/// no RAW) and the look's name at the press.
struct ShotInfo: Codable, Equatable {
    var source: String?
    var look: String?
}

final class EditStore: ObservableObject {
    @Published private(set) var presets: [EditPreset] = []
    /// Bumps when any photo's edit is saved, so the gallery can refresh its badges.
    @Published private(set) var revision = 0
    /// Each look's strength (0…1), set on the camera by long-press-and-slide on its tile.
    @Published var lookStrength: [String: Double] =
        (UserDefaults.standard.dictionary(forKey: "lookStrength") as? [String: Double]) ?? [:] {
        didSet { UserDefaults.standard.set(lookStrength, forKey: "lookStrength") }
    }

    func strength(_ lookID: String) -> Double { lookStrength[lookID] ?? 1 }

    func setStrength(_ lookID: String, _ v: Double) {
        lookStrength[lookID] = min(max(v, 0), 1)
    }

    /// Looks switched off in the Look Manager (hidden from the camera's strip).
    @Published var hiddenLooks: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "hiddenLooks") ?? []) {
        didSet { UserDefaults.standard.set(Array(hiddenLooks), forKey: "hiddenLooks") }
    }
    /// Your order of the LUTs (ids); new LUTs go to the end.
    @Published var lutOrder: [String] = UserDefaults.standard.stringArray(forKey: "lutOrder") ?? [] {
        didSet { UserDefaults.standard.set(lutOrder, forKey: "lutOrder") }
    }

    func ordered(_ entries: [LUTEntry]) -> [LUTEntry] {
        let rank = Dictionary(uniqueKeysWithValues: lutOrder.enumerated().map { ($1, $0) })
        return entries.enumerated().sorted { a, b in
            (rank[a.element.id] ?? Int.max / 2 + a.offset) < (rank[b.element.id] ?? Int.max / 2 + b.offset)
        }.map(\.element)
    }

    func moveLUTs(_ entries: [LUTEntry], from: IndexSet, to: Int) {
        var ids = ordered(entries).map(\.id)
        ids.move(fromOffsets: from, toOffset: to)
        lutOrder = ids
    }

    func movePresets(from: IndexSet, to: Int) {
        presets.move(fromOffsets: from, toOffset: to)
        savePresets()
    }

    func isActive(_ lookID: String) -> Bool { !hiddenLooks.contains(lookID) }

    func setActive(_ lookID: String, _ on: Bool) {
        if on { hiddenLooks.remove(lookID) } else { hiddenLooks.insert(lookID) }
    }

    /// The look shot with: "none", "p:<preset id>" or "l:<LUT id>".
    @Published var selectedLook: String = UserDefaults.standard.string(forKey: "selectedLook") ?? "" {
        didSet { UserDefaults.standard.set(selectedLook, forKey: "selectedLook") }
    }

    private let editsDir: URL
    private let previewsDir: URL
    private let presetsURL: URL
    private let shotsDir: URL

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        editsDir = support.appendingPathComponent("Edits", isDirectory: true)
        previewsDir = support.appendingPathComponent("EditPreviews", isDirectory: true)
        try? FileManager.default.createDirectory(at: previewsDir, withIntermediateDirectories: true)
        presetsURL = support.appendingPathComponent("Presets.json")
        shotsDir = support.appendingPathComponent("Shots", isDirectory: true)
        try? FileManager.default.createDirectory(at: shotsDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: editsDir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: presetsURL),
           let list = try? JSONDecoder().decode([EditPreset].self, from: data) {
            presets = list
            // Older versions allowed two presets with one name: make them unique once.
            let before = presets.map(\.name)
            for i in presets.indices { presets[i].name = uniqueName(presets[i].name, except: presets[i].id) }
            if presets.map(\.name) != before { savePresets() }
        }
    }

    // MARK: Edits

    private func url(for assetID: String) -> URL {
        let safe = assetID.replacingOccurrences(of: "/", with: "_")
        return editsDir.appendingPathComponent(safe).appendingPathExtension("json")
    }

    func recipe(for assetID: String) -> EditRecipe? {
        guard let data = try? Data(contentsOf: url(for: assetID)) else { return nil }
        return try? JSONDecoder().decode(EditRecipe.self, from: data)
    }

    func hasEdit(_ assetID: String) -> Bool {
        FileManager.default.fileExists(atPath: url(for: assetID).path)
    }

    // MARK: Previews (how the edited RAW looks, for the gallery — Photos only knows the original)

    private func previewURL(for assetID: String) -> URL {
        previewsDir.appendingPathComponent(assetID.replacingOccurrences(of: "/", with: "_")).appendingPathExtension("jpg")
    }

    func previewImage(for assetID: String) -> UIImage? {
        UIImage(contentsOfFile: previewURL(for: assetID).path)
    }

    func savePreview(_ data: Data, for assetID: String) {
        guard hasEdit(assetID) else { return }
        try? data.write(to: previewURL(for: assetID), options: .atomic)
        revision += 1
    }

    func save(_ recipe: EditRecipe, for assetID: String) {
        if recipe.isNeutral && !recipe.hasBase {
            try? FileManager.default.removeItem(at: previewURL(for: assetID))
            try? FileManager.default.removeItem(at: url(for: assetID))
        } else if let data = try? JSONEncoder().encode(recipe) {
            try? data.write(to: url(for: assetID), options: .atomic)
        }
        revision += 1
    }

    /// A deleted photo's edit and gallery preview.
    // MARK: How each photo was shot (Shai, 2026-12-15): its source and look, for the photo view. Kept apart
    // from the edit, so a HEIC-only photo (look baked in) shows its look without PROCESS applying it again.

    private func shotURL(for assetID: String) -> URL {
        shotsDir.appendingPathComponent(assetID.replacingOccurrences(of: "/", with: "_")).appendingPathExtension("json")
    }

    func shotInfo(for assetID: String) -> ShotInfo? {
        guard let data = try? Data(contentsOf: shotURL(for: assetID)) else { return nil }
        return try? JSONDecoder().decode(ShotInfo.self, from: data)
    }

    func saveShotInfo(_ info: ShotInfo, for assetID: String) {
        if let data = try? JSONEncoder().encode(info) { try? data.write(to: shotURL(for: assetID), options: .atomic) }
        revision += 1
    }

    /// Recently Deleted (Shai, 2026-12-16): this photo's edit, preview and shot record, by name.
    func trashFiles(for assetID: String) -> [String: URL] {
        var out: [String: URL] = [:]
        let fm = FileManager.default
        let candidates: [(String, URL)] = [("edit.json", url(for: assetID)), ("preview.jpg", previewURL(for: assetID)),
                                           ("shot.json", shotURL(for: assetID))]
        for (name, file) in candidates where fm.fileExists(atPath: file.path) { out[name] = file }
        return out
    }

    /// A restored photo gets its edit, preview and shot record back under its new id.
    func adoptTrashFiles(_ files: [String: URL], for assetID: String) {
        let fm = FileManager.default
        for (name, src) in files {
            let dest: URL
            switch name {
            case "edit.json": dest = url(for: assetID)
            case "preview.jpg": dest = previewURL(for: assetID)
            case "shot.json": dest = shotURL(for: assetID)
            default: continue
            }
            try? fm.removeItem(at: dest)
            try? fm.copyItem(at: src, to: dest)
        }
        revision += 1
    }

    func remove(_ assetID: String) {
        try? FileManager.default.removeItem(at: shotURL(for: assetID))
        try? FileManager.default.removeItem(at: url(for: assetID))
        try? FileManager.default.removeItem(at: previewURL(for: assetID))
        revision += 1
    }

    // MARK: Presets

    /// A name no other preset has ("Warm", "Warm 2", …).
    func uniqueName(_ name: String, except id: UUID? = nil) -> String {
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = base.isEmpty ? "Preset" : base
        let taken = Set(presets.filter { $0.id != id }.map { $0.name.lowercased() })
        if !taken.contains(root.lowercased()) { return root }
        var n = 2
        while taken.contains("\(root) \(n)".lowercased()) { n += 1 }
        return "\(root) \(n)"
    }

    /// Only what was changed on the photo is kept; everything else goes back to neutral,
    /// so the preset changes only what it carries.
    private func presetContent(_ recipe: EditRecipe, asShotTemp: Double, asShotTint: Double)
        -> (recipe: EditRecipe, carried: [String]) {
        let groups = PresetGroup.modified(in: recipe)
        var stored = recipe.asPreset(asShotTemp: asShotTemp, asShotTint: asShotTint)
        let neutral = EditRecipe()
        for g in PresetGroup.allCases where !groups.contains(g) { g.copy(from: neutral, to: &stored) }
        return (stored, groups.map(\.rawValue))
    }

    /// Saves a new preset; returns its id.
    @discardableResult
    func addPreset(name: String, from recipe: EditRecipe, asShotTemp: Double, asShotTint: Double) -> UUID {
        let c = presetContent(recipe, asShotTemp: asShotTemp, asShotTint: asShotTint)
        let p = EditPreset(name: uniqueName(name), recipe: c.recipe, carried: c.carried)
        presets.append(p)
        savePresets()
        return p.id
    }

    /// Overwrites a preset's settings with this edit (name and place stay).
    func updatePreset(_ id: UUID, from recipe: EditRecipe, asShotTemp: Double, asShotTint: Double) {
        guard let i = presets.firstIndex(where: { $0.id == id }) else { return }
        let c = presetContent(recipe, asShotTemp: asShotTemp, asShotTint: asShotTint)
        presets[i].recipe = c.recipe
        presets[i].carried = c.carried
        savePresets()
    }

    func deletePreset(_ id: UUID) {
        presets.removeAll { $0.id == id }
        if selectedLook == "p:\(id.uuidString)" { selectedLook = "none" }
        savePresets()
    }

    func renamePreset(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = presets.firstIndex(where: { $0.id == id }) else { return }
        presets[i].name = uniqueName(trimmed, except: id)
        savePresets()
    }

    private func savePresets() {
        if let data = try? JSONEncoder().encode(presets) { try? data.write(to: presetsURL, options: .atomic) }
    }
}
