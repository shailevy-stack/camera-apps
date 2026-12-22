import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins

/// Learns how ShaiCam's RAW develop differs from Apple's live video and turns that into
/// a smooth LUT for the viewfinder, so the live view shows the RAW look.
///
/// It compares the *distribution* of tones in each channel (not pixel against pixel), so the
/// slightly different framing of the live frame and the photo doesn't matter:
/// - per channel, the live frame's tone quantiles are matched to the developed RAW's → three smooth curves
///   (this carries brightness, contrast, black level and colour balance);
/// - one saturation factor from the average colourfulness of both.
/// Quantiles from each shot are averaged, with older shots fading out.
///
/// Overall brightness is NOT learned: the photo's exposure is anchored to the live view's metering
/// at the shutter press, so the viewfinder keeps the camera's own brightness. Before learning, the
/// developed photo is scaled (linear light) so its median brightness equals the live frame's — the
/// match then only carries contrast, tone shape and colour, and can't drift darker shot after shot.
final class PreviewMatcher {
    static let quantiles = 33
    private static let decay: Float = 0.85
    private static let version = "v12"  // v12: Smart HDR on by default; learns shape and colour, not brightness
    /// ProRAW only: v14 = the ProRAW → sensor RAW translation (2026-12-18), so ProRAW's viewfinder relearns
    /// from the new develop; sensor RAW keeps what it has learned. (v13: Smart HDR off, reverted.)
    private static func fileVersion(for key: String) -> String { key.contains("-proraw-") ? "v16" : "v13" }   // v16 / v13: both formats flat + fixed black point + curve (2026-12-20)   // v15: flat ProRAW + sensor RAW's curve, Smart HDR off (2026-12-20)

    let key: String
    private(set) var shots: Int
    private var preview: [Float]   // 3 × quantiles, running weighted average
    private var target: [Float]
    private var saturation: Float = 1
    private var weight: Float = 0
    private let url: URL

    init(key: String) {
        self.key = key
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PreviewMatch", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("\(key)-\(Self.fileVersion(for: key)).bin")
        preview = [Float](repeating: 0, count: 3 * Self.quantiles)
        target = preview
        shots = 0
        load()
    }

    /// `previewPixels` and `targetPixels`: RGBA Float32, sRGB-encoded. Sizes may differ.
    func add(preview previewPixels: [Float], target rawTarget: [Float]) {
        let pMid = MatchSampler.midtone(previewPixels) ?? 0, tMid = MatchSampler.midtone(rawTarget) ?? 0
        let targetPixels = Self.matchingBrightness(rawTarget, from: tMid, to: pMid)
        let gapEV: Double = log2(Double(max(Self.lin(pMid), 1e-4) / max(Self.lin(tMid), 1e-4)))
        MatchDebug.log("\(key) shot \(shots + 1)  live mid " + String(format: "%.3f", Double(pMid))
                       + "  photo mid " + String(format: "%.3f", Double(tMid))
                       + "  gap " + String(format: "%+.2f", gapEV) + " EV (not learned)")
        guard let qp = Self.channelQuantiles(previewPixels), let qt = Self.channelQuantiles(targetPixels) else { return }
        // Colourfulness: mean (max − min) of each image, after mapping the preview through the new curves.
        let satP = Self.meanChroma(previewPixels, curves: (qp, qt))
        let satT = Self.meanChroma(targetPixels, curves: nil)
        let shotSat = satP > 0.01 ? min(max(satT / satP, 0.6), 1.5) : 1

        let w = weight * Self.decay
        let total = w + 1
        for i in 0..<preview.count {
            preview[i] = (preview[i] * w + qp[i]) / total
            target[i] = (target[i] * w + qt[i]) / total
        }
        saturation = (saturation * w + shotSat) / total
        weight = total
        shots += 1
        save()
    }

    /// Debug: live view vs developed photo at five tone levels (luma quantiles, sRGB-encoded), the photo
    /// first matched to the live view's midtone as in `add`; the difference in stops per level.
    static func shapeLine(preview: [Float], target raw: [Float]) -> String {
        let pMid = MatchSampler.midtone(preview) ?? 0, tMid = MatchSampler.midtone(raw) ?? 0
        let target = matchingBrightness(raw, from: tMid, to: pMid)
        func lumas(_ px: [Float]) -> [Float] {
            var l: [Float] = []
            var i = 0
            while i + 2 < px.count { l.append(0.2126 * px[i] + 0.7152 * px[i + 1] + 0.0722 * px[i + 2]); i += 4 }
            return l.sorted()
        }
        let lp = lumas(preview), lt = lumas(target)
        guard !lp.isEmpty, lp.count == lt.count else { return "no sample" }
        return [0.05, 0.25, 0.5, 0.75, 0.95].map { q -> String in
            let k = min(lp.count - 1, Int(q * Double(lp.count - 1)))
            let a = lp[k], b = lt[k]
            let st = log2(max(lin(b), 1e-4) / max(lin(a), 1e-4))
            return String(format: "%02d%% live %.3f photo %.3f (%+.2f st)", Int(q * 100), a, b, st)
        }.joined(separator: " · ")
    }

    func reset() {
        for i in 0..<preview.count { preview[i] = 0; target[i] = 0 }
        saturation = 1
        weight = 0
        shots = 0
        try? FileManager.default.removeItem(at: url)
    }

    /// nil until there is something to correct.
    func makeLUT(size: Int = 33) -> CubeLUT? {
        guard shots > 0 else { return nil }
        // Few shots → apply partially, so early guesses don't overshoot.
        let strength = min(Float(shots) / 4, 1)
        var cube = [Float](repeating: 1, count: size * size * size * 4)
        let last = Float(size - 1)
        for b in 0..<size { for g in 0..<size { for r in 0..<size {
            let input: [Float] = [Float(r) / last, Float(g) / last, Float(b) / last]
            var out = [Self.curve(input[0], channel: 0, preview, target),
                       Self.curve(input[1], channel: 1, preview, target),
                       Self.curve(input[2], channel: 2, preview, target)]
            let luma = 0.2126 * out[0] + 0.7152 * out[1] + 0.0722 * out[2]
            for c in 0..<3 { out[c] = luma + (out[c] - luma) * saturation }
            let node = ((b * size + g) * size + r) * 4
            for c in 0..<3 {
                let v = input[c] + strength * (out[c] - input[c])
                cube[node + c] = min(max(v, 0), 1)
            }
        }}}
        let data = cube.withUnsafeBufferPointer { Data(buffer: $0) }
        return CubeLUT(title: "Preview match", size: size, data: data)
    }

    // MARK: - Maths

    static func lin(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
    static func enc(_ v: Float) -> Float { v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055 }

    /// The sample scaled in linear light so its median (sRGB-encoded luma) moves from `from` to `to`.
    private static func matchingBrightness(_ px: [Float], from: Float, to: Float) -> [Float] {
        guard from > 0.01, to > 0.01 else { return px }
        let gain = min(max(lin(to) / lin(from), 0.125), 8)
        guard abs(gain - 1) > 0.005 else { return px }
        var out = px
        var i = 0
        while i + 3 < out.count {
            for c in 0..<3 { out[i + c] = min(enc(lin(max(out[i + c], 0)) * gain), 1) }
            i += 4
        }
        return out
    }

    /// Piecewise-linear, monotone map from preview quantiles to target quantiles.
    private static func curve(_ x: Float, channel c: Int, _ p: [Float], _ t: [Float]) -> Float {
        let n = quantiles, o = c * n
        // Extend the ends towards (0,0) and (1,1) so extreme tones stay sane.
        if x <= p[o] { return p[o] > 0.001 ? x * (t[o] / p[o]) : t[o] }
        if x >= p[o + n - 1] {
            let span = 1 - p[o + n - 1]
            return span > 0.001 ? t[o + n - 1] + (x - p[o + n - 1]) * ((1 - t[o + n - 1]) / span) : t[o + n - 1]
        }
        var lo = 0
        while lo < n - 2 && p[o + lo + 1] < x { lo += 1 }
        let x0 = p[o + lo], x1 = p[o + lo + 1]
        let f = x1 - x0 > 1e-5 ? (x - x0) / (x1 - x0) : 0
        return t[o + lo] + f * (t[o + lo + 1] - t[o + lo])
    }

    /// 33 quantiles per channel (2 % … 98 %), strictly increasing.
    private static func channelQuantiles(_ px: [Float]) -> [Float]? {
        let count = px.count / 4
        guard count > 32 else { return nil }
        var result = [Float](repeating: 0, count: 3 * quantiles)
        for c in 0..<3 {
            var values = [Float](repeating: 0, count: count)
            for i in 0..<count { values[i] = min(max(px[i * 4 + c], 0), 1) }
            values.sort()
            var prev: Float = -1
            for k in 0..<quantiles {
                let q = 0.02 + 0.96 * Float(k) / Float(quantiles - 1)
                var v = values[min(count - 1, Int(q * Float(count - 1)))]
                if v <= prev { v = prev + 1e-4 }
                result[c * quantiles + k] = v
                prev = v
            }
        }
        return result
    }

    private static func meanChroma(_ px: [Float], curves: ([Float], [Float])?) -> Float {
        let count = px.count / 4
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<count {
            var r = px[i * 4], g = px[i * 4 + 1], b = px[i * 4 + 2]
            if let cv = curves {
                r = curve(r, channel: 0, cv.0, cv.1); g = curve(g, channel: 1, cv.0, cv.1); b = curve(b, channel: 2, cv.0, cv.1)
            }
            sum += max(r, g, b) - min(r, g, b)
        }
        return sum / Float(count)
    }

    // MARK: - Storage

    private func save() {
        var floats = preview + target + [saturation, weight, Float(shots)]
        let blob = floats.withUnsafeMutableBufferPointer { Data(buffer: $0) }
        try? blob.write(to: url, options: .atomic)
    }

    private func load() {
        let n = preview.count
        guard let blob = try? Data(contentsOf: url), blob.count == (2 * n + 3) * 4 else { return }
        let floats = blob.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        preview = Array(floats[0..<n])
        target = Array(floats[n..<(2 * n)])
        saturation = floats[2 * n]
        weight = floats[2 * n + 1]
        shots = Int(floats[2 * n + 2])
    }
}

/// Renders an image to a small RGBA Float32 sample (sRGB-encoded) for matching.
enum MatchSampler {
    static let shortSide = 48, longSide = 64
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    static func sample(_ image: CIImage) -> [Float]? {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return nil }
        let portrait = e.height >= e.width
        let w = portrait ? shortSide : longSide, h = portrait ? longSide : shortSide
        let f = CIFilter.lanczosScaleTransform()
        f.inputImage = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        f.scale = Float(CGFloat(h) / e.height)
        f.aspectRatio = Float((CGFloat(w) / e.width) / (CGFloat(h) / e.height))
        guard let small = f.outputImage else { return nil }
        var buf = [Float](repeating: 0, count: w * h * 4)
        context.render(small, toBitmap: &buf, rowBytes: w * 16,
                       bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: srgb)
        return buf
    }

    /// Median luma of a sample (sRGB-encoded values).
    static func midtone(_ buf: [Float]) -> Float? {
        var l: [Float] = []
        l.reserveCapacity(buf.count / 4)
        var i = 0
        while i + 2 < buf.count {
            l.append(0.2126 * buf[i] + 0.7152 * buf[i + 1] + 0.0722 * buf[i + 2])
            i += 4
        }
        guard !l.isEmpty else { return nil }
        l.sort()
        return l[l.count / 2]
    }
}

/// Small PNG dumps of each shot's live frame / matched live view / developed RAW (Documents/Debug),
/// so the matching can be checked off-device.
enum MatchDebug {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    static var folder: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Debug", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func write(_ image: CIImage?, name: String) {
        guard let image else { return }
        let e = image.extent
        guard e.width > 0 else { return }
        let s = 512 / max(e.width, e.height)
        let small = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: s, y: s))
        try? context.writePNGRepresentation(of: small, to: folder.appendingPathComponent(name + ".png"),
                                            format: .RGBA8, colorSpace: srgb)
    }

    /// One line per shot in Documents/Debug/match-log.txt (visible in the Files app), last ~400 lines.
    static func log(_ line: String) {
        let url = folder.appendingPathComponent("match-log.txt")
        let stamp = ISO8601DateFormatter().string(from: Date())
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        lines.append(stamp + "  " + line)
        if lines.count > 400 { lines.removeFirst(lines.count - 400) }
        try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    static func writeText(_ text: String, name: String) {
        try? text.write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
    }
}
