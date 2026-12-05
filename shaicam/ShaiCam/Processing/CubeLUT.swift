import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins

/// The colour encoding the LUT expects as input.
/// For LUTs built on developed (display-referred) iPhone photos this is usually
/// sRGB or Display P3 — whichever space the source images were in when the LUT was made.
enum LUTInputSpace: String, Codable, CaseIterable, Identifiable {
    case sRGB, displayP3, linear
    var id: String { rawValue }

    var label: String {
        switch self {
        case .sRGB: "sRGB / Rec.709"
        case .displayP3: "Display P3"
        case .linear: "Linear sRGB"
        }
    }

    var colorSpace: CGColorSpace {
        switch self {
        case .sRGB: CGColorSpace(name: CGColorSpace.sRGB)!
        case .displayP3: CGColorSpace(name: CGColorSpace.displayP3)!
        case .linear: CGColorSpace(name: CGColorSpace.linearSRGB)!
        }
    }
}

/// A parsed Adobe/Resolve-style .cube 3D LUT.
struct CubeLUT {
    let title: String
    let size: Int
    /// RGBA Float32, red varying fastest — the layout CIColorCube expects.
    let data: Data

    enum ParseError: LocalizedError {
        case unreadable, oneDimensional, missingSize, wrongCount(expected: Int, got: Int)
        var errorDescription: String? {
            switch self {
            case .unreadable: "Couldn't read the file."
            case .oneDimensional: "This is a 1D LUT. Only 3D LUTs are supported."
            case .missingSize: "No LUT_3D_SIZE found."
            case .wrongCount(let e, let g): "Expected \(e) entries, found \(g)."
            }
        }
    }

    /// A LUT built in code (e.g. the preview match). `data` is RGBA Float32, red fastest.
    init(title: String, size: Int, data: Data) {
        self.title = title
        self.size = size
        self.data = data
    }

    init(contentsOf url: URL) throws {
        let text: String
        if let s = try? String(contentsOf: url, encoding: .utf8) { text = s }
        else if let s = try? String(contentsOf: url, encoding: .isoLatin1) { text = s }
        else { throw ParseError.unreadable }
        try self.init(text: text, fallbackTitle: url.deletingPathExtension().lastPathComponent)
    }

    init(text: String, fallbackTitle: String) throws {
        var title = fallbackTitle
        var size = 0
        var values: [Float] = []

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first else { continue }

            switch first.uppercased() {
            case "TITLE":
                let t = line.dropFirst(5).trimmingCharacters(in: CharacterSet(charactersIn: " \t\""))
                if !t.isEmpty { title = t }
            case "LUT_3D_SIZE":
                if parts.count > 1 { size = Int(parts[1]) ?? 0 }
            case "LUT_1D_SIZE":
                throw ParseError.oneDimensional
            default:
                // Data rows: three floats. Unknown keywords (DOMAIN_MIN etc.) are skipped.
                if parts.count >= 3, let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) {
                    values.append(contentsOf: [r, g, b, 1])
                }
            }
        }

        guard size >= 2 else { throw ParseError.missingSize }
        let expected = size * size * size
        guard values.count == expected * 4 else { throw ParseError.wrongCount(expected: expected, got: values.count / 4) }

        self.title = title
        self.size = size
        self.data = values.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

/// Applies a LUT (with intensity) to a CIImage. One instance per thread.
final class LUTApplier {
    let lutID: String
    let space: LUTInputSpace
    var intensity: Float
    private let filter = CIFilter.colorCubeWithColorSpace()

    init(grade: Grade) {
        lutID = grade.lutID
        space = grade.space
        intensity = grade.intensity
        filter.cubeDimension = Float(grade.lut.size)
        filter.cubeData = grade.lut.data
        filter.colorSpace = grade.space.colorSpace
    }

    func apply(_ image: CIImage) -> CIImage {
        guard intensity > 0.001 else { return image }
        filter.inputImage = image
        guard let graded = filter.outputImage else { return image }
        if intensity >= 0.999 { return graded }
        let mix = CIFilter.dissolveTransition()
        mix.inputImage = image
        mix.targetImage = graded
        mix.time = intensity
        return mix.outputImage ?? graded
    }
}
