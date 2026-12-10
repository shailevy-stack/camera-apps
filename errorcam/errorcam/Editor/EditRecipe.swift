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
    /// The picture as a negative (applied after the colour sliders, before the curve).
    /// Solarize towards a negative, 0…1: 0 = off, 1 = a full negative. In between, tones above a
    /// threshold flip (the darkroom Sabattier effect). Older recipes stored a switch: on = 1.
    var invert: Double = 0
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
    /// Orientation, applied before the crop: mirrored (left ⇄ right) first, then quarter turns
    /// clockwise, then straightened by a few degrees (cropped in automatically: no empty corners).
    var rotation: Int = 0             // 0…3 quarter turns clockwise
    var mirrored: Bool = false
    var straighten: Double = 0        // degrees, −45…45, positive = clockwise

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
        if let amount = try? c.decodeIfPresent(Double.self, forKey: .invert) {
            invert = amount
        } else if let on = try? c.decodeIfPresent(Bool.self, forKey: .invert) {
            invert = on ? 1 : 0
        }
        rotation = v(.rotation, d.rotation)
        mirrored = v(.mirrored, d.mirrored)
        straighten = v(.straighten, d.straighten)
    }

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

    var isReoriented: Bool { rotation % 4 != 0 || mirrored || abs(straighten) > 0.01 }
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
