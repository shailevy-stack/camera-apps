import Foundation
import CoreGraphics

/// The three controls of version 1.
enum Control: String, CaseIterable, Identifiable {
    case depth, shutter, ev
    var id: String { rawValue }

    var title: String {
        switch self {
        case .depth: "PUSH"     // was DEPTH (Shai, 2026-12-13: push is the accurate term)
        case .shutter: "SHUTTER · ISO"   // the shutter trades against ISO at PUSH's exposure (Shai, 2026-12-16)
        case .ev: "EXP.COMP"
        }
    }
}

/// How a shutter longer than one frame allows is built.
enum LongMode: String, CaseIterable, Identifiable {
    /// Short sensor-RAW frames over the shutter time; each pixel from one random frame. Starved, gritty.
    case confetti = "CONFETTI"
    /// Consecutive video frames, averaged (like OM System's Live ND). Continuous blur, cleaner.
    case liveND = "LIVE ND"
    var id: String { rawValue }
}

/// Colour or black & white, each with one of Shai's LUTs.
enum FilmMode: String, CaseIterable, Identifiable {
    case colour = "COL"
    case mono = "B&W"
    var id: String { rawValue }

    var lutResource: String {
        switch self {
        case .colour: "Kodak_E100G"
        case .mono: "Ilford_Delta_800"
        }
    }

    var stock: String {
        switch self {
        case .colour: "E100G"
        case .mono: "DELTA 800"
        }
    }
}

/// A LUT ready to be applied, plus how strongly.
struct Grade {
    let lutID: String
    let lut: CubeLUT
    let space: LUTInputSpace
    let intensity: Float
}

enum CamError: LocalizedError {
    case noCamera, rawUnavailable, noRawData, developFailed, photosAccessDenied, busy

    var errorDescription: String? {
        switch self {
        case .noCamera: "ERR camera not available"
        case .rawUnavailable: "ERR sensor RAW not available on this camera"
        case .noRawData: "ERR the camera returned no RAW data"
        case .developFailed: "ERR develop failed"
        case .photosAccessDenied: "ERR no access to Photos. Settings › KORN"
        case .busy: "ERR still exposing"
        }
    }
}

/// A focal length in the lens row: a physical camera plus an optional centre crop (2× = 48 mm / 200 mm).
struct Lens: Identifiable, Equatable {
    let id: String          // "<deviceID>@<zoom>"
    let deviceID: String
    let zoom: CGFloat
    let focal: Int          // 35 mm equivalent
    /// MACRO (Shai, 2026-12-16, like Apparat): the ultra-wide cropped to the 24 mm view, focus held close.
    var macro = false
}

/// How the frames of a multiple exposure are combined, in linear light before the look
/// (like light landing on one piece of film). Same four as ShaiCam.
enum MultiBlend: String, CaseIterable, Identifiable {
    /// Each frame counts 1/N and they add up: brightness stays as metered.
    case average = "AVG"
    /// Every frame at full exposure, added: brighter, highlights pile up.
    case add = "ADD"
    /// Per channel, the brightest frame wins.
    case lighten = "LIGHT"
    /// Per channel, the darkest frame wins: silhouettes cut into each other.
    case darken = "DARK"
    var id: String { rawValue }
}
