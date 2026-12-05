import Foundation

/// One non-destructive edit. Sliders are -1…1 unless noted.
struct EditRecipe: Codable, Equatable {
    // LIGHT
    var exposure: Double = 0          // stops, -4…4
    var contrast: Double = 0
    var highlights: Double = 0
    var shadows: Double = 0
    var whites: Double = 0
    var blacks: Double = 0
    // COLOR
    var temperature: Double = 0       // -1 cooler … +1 warmer
    var tint: Double = 0              // -1 green … +1 magenta
    var vibrance: Double = 0
    var saturation: Double = 0
    /// "COL", "B&W" or "NONE"; nil = as shot.
    var look: String? = nil
    var lookStrength: Double = 1      // 0…1
    // CURVE (sRGB-encoded 0…1 points)
    var curveRGB: [CurvePoint] = CurvePoint.identity
    var curveR: [CurvePoint] = CurvePoint.identity
    var curveG: [CurvePoint] = CurvePoint.identity
    var curveB: [CurvePoint] = CurvePoint.identity
    // TEXTURE
    var halation: Double = 0          // 0…1
    var halationSize: Double = 0.5    // 0…1
    var melt: Double = 0              // 0…1
    var meltSize: Double = 0.5        // 0…1
    // CROP
    var crop: CropRect? = nil
    var cropAspect: String? = nil     // "1:1", "4:5" … nil = free

    var hasCurves: Bool {
        curveRGB != CurvePoint.identity || curveR != CurvePoint.identity
            || curveG != CurvePoint.identity || curveB != CurvePoint.identity
    }

    init() {}

    /// Tolerant decoding, so later versions can add settings.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ d: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? d }
        let d = EditRecipe()
        exposure = v(.exposure, d.exposure); contrast = v(.contrast, d.contrast)
        highlights = v(.highlights, d.highlights); shadows = v(.shadows, d.shadows)
        whites = v(.whites, d.whites); blacks = v(.blacks, d.blacks)
        temperature = v(.temperature, d.temperature); tint = v(.tint, d.tint)
        vibrance = v(.vibrance, d.vibrance); saturation = v(.saturation, d.saturation)
        look = (try? c.decodeIfPresent(String.self, forKey: .look)) ?? nil
        lookStrength = v(.lookStrength, d.lookStrength)
        curveRGB = v(.curveRGB, d.curveRGB); curveR = v(.curveR, d.curveR)
        curveG = v(.curveG, d.curveG); curveB = v(.curveB, d.curveB)
        halation = v(.halation, d.halation); halationSize = v(.halationSize, d.halationSize)
        melt = v(.melt, d.melt); meltSize = v(.meltSize, d.meltSize)
        crop = (try? c.decodeIfPresent(CropRect.self, forKey: .crop)) ?? nil
        cropAspect = (try? c.decodeIfPresent(String.self, forKey: .cropAspect)) ?? nil
    }
}

/// Crop in normalised image coordinates (0…1, origin top-left).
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
