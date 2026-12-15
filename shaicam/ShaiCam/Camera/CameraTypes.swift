import Foundation

enum RawMode: String, CaseIterable, Identifiable {
    case proRAW = "ProRAW"     // Apple's multi-frame processing, still a DNG (size: see CaptureResolution)
    case bayer = "RAW"         // single-frame sensor RAW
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

/// A focal length in the lens row: a physical camera plus an optional crop (2× on the main camera = 48 mm,
/// 35/24 = 35 mm).
struct Lens: Identifiable, Equatable {
    let id: String          // "<deviceID>@<focal>"
    let deviceID: String    // AVCaptureDevice.uniqueID
    let zoom: CGFloat       // centre crop on that camera
    let focal: Int          // 35 mm equivalent: 13, 24, 35, 48, 100, 200
    /// Lenses sharing a slot share one button in the lens row; tapping the selected one switches to the
    /// next in the slot (48 ↔ 35).
    var slot: String = ""
    /// The ultra-wide cropped to the 24 mm view, close focus (Apple's macro): left of 13 in the row.
    var macro: Bool = false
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

/// What the selected camera really delivers, as this phone's hardware reports it — and, once a shot has
/// been taken with that camera and RAW format, the size that shot actually came out at. Nothing here
/// is assumed from the iPhone model, so the labels are true on any phone and any lens.
struct CaptureResolution: Equatable {
    /// Whole-sensor megapixels of the selected camera; nil = this camera can't shoot that format.
    var proRAW: Double?
    var sensorRAW: Double?
    /// Apple's processed photo at full size (the source when there's no RAW, or with the Apple look).
    var processed: Double = 12
    /// 2 on the 48 / 200 mm crops: the frame is a quarter of the sensor.
    var zoom: Double = 1
    /// The source menu's sizes: this iPhone's main camera, whole sensor, fixed — not the selected lens,
    /// its crop or the size a past shot came out at (Shai, 2026-12-14: always "ProRAW · 48 MP",
    /// "Sensor RAW · 12 MP" on his phone).
    var sourceProRAW: Double = 48
    var sourceSensorRAW: Double = 12

    enum Kind { case proRAW, sensorRAW, heic }

    /// What a shot will really be with the chosen RAW format — the same fallbacks the capture uses
    /// (ProRAW → sensor RAW; sensor RAW → Apple's photo as HEIC).
    func kind(for mode: RawMode) -> Kind {
        switch mode {
        case .proRAW: proRAW != nil ? .proRAW : (sensorRAW != nil ? .sensorRAW : .heic)
        case .bayer: sensorRAW != nil ? .sensorRAW : .heic
        }
    }

    /// Megapixels of the framed picture (the crop on 48 / 200 mm; the DNG itself keeps the whole sensor).
    func framed(_ kind: Kind) -> Double {
        let whole: Double
        switch kind {
        case .proRAW: whole = proRAW ?? processed
        case .sensorRAW: whole = sensorRAW ?? processed
        case .heic: whole = processed
        }
        return whole / (zoom * zoom)
    }

    func wholeSensor(_ kind: Kind) -> Double {
        switch kind {
        case .proRAW: proRAW ?? processed
        case .sensorRAW: sensorRAW ?? processed
        case .heic: processed
        }
    }

    /// The largest graded HEIC this gives: ShaiCam scales down, never up.
    func heicSource(for mode: RawMode, appleLook: Bool) -> Double {
        let k = kind(for: mode)
        return framed(appleLook ? .heic : k)
    }

    /// The HEIC that really comes out: the preferred size when the source allows it, else the largest fixed
    /// size it does, else the frame's own size (never upscaled).
    func heicOut(preferred: HeicSize, mode: RawMode, appleLook: Bool) -> Double {
        let src = heicSource(for: mode, appleLook: appleLook)
        if preferred.megapixels <= src * 1.05 { return preferred.megapixels }
        return HeicSize.allCases.last { $0.megapixels <= src * 1.05 }?.megapixels ?? src
    }

    /// "48 MP", "12 MP", "3.0 MP" — whole megapixels rounded down, as Apple counts them (8064 × 6048 = 48.8 → 48).
    static func text(_ mp: Double) -> String {
        mp >= 9.5 ? "\(Int(mp)) MP" : String(format: "%.1f MP", mp)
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
        case .photosAccessDenied: "No access to Photos. Allow it in Settings › Apparat."
        }
    }
}
