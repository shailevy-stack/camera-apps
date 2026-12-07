import Foundation

enum RawMode: String, CaseIterable, Identifiable {
    case proRAW = "ProRAW"     // 48 MP, Apple's multi-frame processing, still a DNG
    case bayer = "RAW"         // single-frame sensor RAW (12 MP)
    var id: String { rawValue }
}

enum SaveMode: String, CaseIterable, Identifiable {
    case rawPlusGraded = "RAW + HEIC"
    case gradedOnly = "HEIC only"
    case rawOnly = "RAW only"
    var id: String { rawValue }
}

enum Param: String, CaseIterable, Identifiable {
    case iso, shutter, wb, focus, ev
    var id: String { rawValue }

    var title: String {
        switch self {
        case .iso: "ISO"
        case .shutter: "SHUTTER"
        case .wb: "WB"
        case .focus: "FOCUS"
        case .ev: "EV"
        }
    }
}

/// A focal length in the lens row: a physical camera plus an optional crop (2× on the main camera = 48 mm).
struct Lens: Identifiable, Equatable {
    let id: String          // "<deviceID>@<zoom>"
    let deviceID: String    // AVCaptureDevice.uniqueID
    let zoom: CGFloat       // videoZoomFactor / crop on that camera
    let focal: Int          // 35 mm equivalent: 13, 24, 48, 100
}

/// Output size of the graded HEIC (the DNG is always full size).
enum HeicSize: String, CaseIterable, Identifiable {
    case mp12 = "12 MP", mp24 = "24 MP", mp48 = "48 MP"
    var id: String { rawValue }
    var megapixels: Double {
        switch self {
        case .mp12: 12
        case .mp24: 24
        case .mp48: 48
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
    case noCamera, rawUnavailable, noRawData, developFailed, photosAccessDenied

    var errorDescription: String? {
        switch self {
        case .noCamera: "Camera not available."
        case .rawUnavailable: "This camera can't shoot RAW, and multiple exposure needs RAW. Try another lens."
        case .noRawData: "The camera returned no RAW data."
        case .developFailed: "Couldn't develop the RAW file."
        case .photosAccessDenied: "No access to Photos. Allow it in Settings › ShaiCam."
        }
    }
}
