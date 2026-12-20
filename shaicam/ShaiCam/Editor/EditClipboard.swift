import Foundation

/// A copied edit, kept until the next copy (survives quitting the app).
/// Pasting takes the look only: each photo keeps its own crop, ratio, turns, mirror, straighten,
/// as-shot exposure and noise reduction (the per-photo settings a preset never carries either).
final class EditClipboard: ObservableObject {
    static let shared = EditClipboard()
    private static let key = "copiedEdit"

    @Published private(set) var recipe: EditRecipe?

    private init() {
        if let d = UserDefaults.standard.data(forKey: Self.key) {
            recipe = try? JSONDecoder().decode(EditRecipe.self, from: d)
        }
    }

    func copy(_ r: EditRecipe) {
        recipe = r
        if let d = try? JSONEncoder().encode(r) { UserDefaults.standard.set(d, forKey: Self.key) }
    }

    /// The copied look over `target`'s own per-photo settings.
    static func merge(_ copied: EditRecipe, onto target: EditRecipe, isRaw: Bool = true) -> EditRecipe {
        var r = copied
        // A non-RAW photo takes no look unless Settings › Look profiles for non-RAW photos is on.
        if !isRaw && !BatchEdits.nonRawLooks {
            r.profileID = target.profileID
            r.profileStrength = target.profileStrength
            r.lookName = target.lookName
        }
        r.crop = target.crop
        r.cropAspect = target.cropAspect
        r.rotation = target.rotation
        r.mirrored = target.mirrored
        r.straighten = target.straighten
        r.baseExposure = target.baseExposure
        r.baseHighlights = target.baseHighlights
        r.proRAWBase = target.proRAWBase            // each photo keeps the develop it was shot with
        r.asShotSmartHDR = target.asShotSmartHDR
        r.noiseReduction = target.noiseReduction
        r.colorNoiseReduction = target.colorNoiseReduction
        return r
    }
}
