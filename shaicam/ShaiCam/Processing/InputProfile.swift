import Foundation
import CoreImage
import UIKit

/// The bridge from Apple's processed photo to ShaiCam's own sensor-RAW develop.
///
/// Cameras without RAW (the selfie camera, some lenses) only give Apple's finished photo: already tone
/// mapped, saturated and display-encoded. A LUT made for the RAW develop lands too contrasty and too
/// colourful on it. This learns how the two differ, so the processed photo can be turned back into
/// (about) what the RAW develop would have been, and the look then goes on unchanged.
///
/// How it learns: on cameras that do have sensor RAW, a shot now and then also asks for Apple's
/// processed photo of the *same frame*. Both are sampled small (so slight geometry differences don't
/// matter) and kept as pixel pairs, the last `maxShots` shots. From all pairs:
/// 1. per channel, a tone curve from the processed photo's tone distribution to the RAW develop's
///    (contrast, black level, highlight shape);
/// 2. after the curves, a 3 × 3 colour matrix in linear light, fitted pixel against pixel
///    (saturation and hue: what the curves can't carry), with neutrals kept neutral.
/// Overall brightness is not learned: the RAW develop is scaled to the processed photo's midtone first
/// (exposure is anchored to the live view separately, as for RAW).
///
/// What it can't give back: clipped highlights, and texture Apple's noise reduction and sharpening
/// removed. It learns Apple's single-frame rendering ("speed" quality), which is how fallback shots are taken.
///
/// Built-in default: the app can ship pairs learned on Shai's phone (`RawMatchDefault-<look>-<RAW format>.bin`
/// in the bundle, same format as the stored file). A phone that hasn't learned yet uses them, so a camera
/// without RAW never gets the look straight on Apple's photo. As the phone learns, its own shots take the
/// default's place one by one: from `blendShots` own shots on, the match is the phone's own.
final class InputProfile {
    static let version = "v1"
    static let maxShots = 30
    static let quantiles = 33
    /// Pixels per stored shot (the 48 × 64 match sample, averaged 2 × 2).
    static let pairPixels = 24 * 32
    /// Own shots after which the built-in default is no longer mixed in.
    static let blendShots = 10

    let key: String
    private var pairs: [[Float]] = []      // per shot: pairPixels × (src r g b, dst r g b), sRGB-encoded
    private let defaults: [[Float]]        // the built-in default's shots (may be empty)
    private var src: [Float] = []          // fitted model
    private var dst: [Float] = []
    private var matrix: [Float] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
    private(set) var lut: CubeLUT?
    private var fitShots = 0               // shots the current fit is made from (own + default)
    private let url: URL

    /// Shots learned on this phone.
    var shots: Int { pairs.count }
    /// The built-in default is (partly) in use.
    var usesDefault: Bool { !defaults.isEmpty && pairs.count < Self.blendShots }

    static var directory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("InputProfile", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// `defaultName`: "<look>-<RAW format>", the built-in default to start from.
    init(key: String, defaultName: String) {
        self.key = key
        url = Self.directory.appendingPathComponent("\(key)-\(Self.version).bin")
        defaults = Bundle.main.url(forResource: "RawMatchDefault-\(defaultName)", withExtension: "bin")
            .map(Self.readPairs) ?? []
        pairs = Self.readPairs(url)
        refit()
    }

    /// Copies of every learned RAW match on this phone, plus a note on the phone, for building the default.
    static func exportFiles() -> [URL] {
        let fm = FileManager.default
        let stamp = ISO8601DateFormatter().string(from: Date()).prefix(10)
        let out = fm.temporaryDirectory.appendingPathComponent("ShaiCam RAW match \(stamp)", isDirectory: true)
        try? fm.removeItem(at: out)
        try? fm.createDirectory(at: out, withIntermediateDirectories: true)
        var urls: [URL] = []
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var lines: [String] = []
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file.pathExtension == "bin" {
            let n = readPairs(file).count
            guard n > 0 else { continue }
            let dest = out.appendingPathComponent(file.lastPathComponent)
            if (try? fm.copyItem(at: file, to: dest)) != nil {
                urls.append(dest)
                lines.append("\(file.lastPathComponent): \(n) shots")
            }
        }
        var info = utsname()
        uname(&info)
        let model = withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let note = (["ShaiCam RAW match export", "Phone: \(model)",
                     "iOS: \(UIDevice.current.systemVersion)", ""] + lines).joined(separator: "\n")
        let noteURL = out.appendingPathComponent("about.txt")
        if (try? note.write(to: noteURL, atomically: true, encoding: .utf8)) != nil, !urls.isEmpty {
            urls.insert(noteURL, at: 0)
        }
        return urls
    }

    /// `processed` and `developed`: match samples (RGBA Float32, sRGB-encoded, same size) of Apple's
    /// processed photo and the RAW develop (before the look) of one frame.
    /// Returns false when the pair was unusable.
    @discardableResult
    func add(processed: [Float], developed: [Float]) -> Bool {
        guard processed.count == developed.count, processed.count == 48 * 64 * 4,
              let pMid = MatchSampler.midtone(processed), let dMid = MatchSampler.midtone(developed),
              pMid > 0.03, dMid > 0.03 else { return false }
        let gain = min(max(PreviewMatcher.lin(pMid) / PreviewMatcher.lin(dMid), 0.125), 8)
        let p = Self.pooled(processed), d = Self.pooled(developed)
        var pair = [Float](repeating: 0, count: Self.pairPixels * 6)
        for i in 0..<Self.pairPixels {
            for c in 0..<3 {
                pair[i * 6 + c] = min(max(p[i * 3 + c], 0), 1)
                pair[i * 6 + 3 + c] = min(PreviewMatcher.enc(PreviewMatcher.lin(max(d[i * 3 + c], 0)) * gain), 1)
            }
        }
        pairs.append(pair)
        if pairs.count > Self.maxShots { pairs.removeFirst(pairs.count - Self.maxShots) }
        save()
        refit()
        MatchDebug.log("input \(key) shot \(shots)  matrix " + matrix.map { String(format: "%.3f", Double($0)) }.joined(separator: " "))
        return true
    }

    func reset() {
        pairs = []    // back to the built-in default, if there is one
        try? FileManager.default.removeItem(at: url)
        refit()
    }

    // MARK: - Fit

    /// This phone's shots, topped up with the built-in default's (spread across it) up to `blendShots`.
    private var pool: [[Float]] {
        let missing = min(Self.blendShots - pairs.count, defaults.count)
        guard missing > 0 else { return pairs }
        let picked = (0..<missing).map { defaults[$0 * defaults.count / missing] }
        return pairs + picked
    }

    private func refit() {
        let pairs = pool
        fitShots = pairs.count
        guard !pairs.isEmpty else { lut = nil; matrix = [1, 0, 0, 0, 1, 0, 0, 0, 1]; return }
        let n = pairs.count * Self.pairPixels
        // 1. Tone curves: quantiles of each channel, processed → developed.
        src = [Float](repeating: 0, count: 3 * Self.quantiles)
        dst = src
        for c in 0..<3 {
            var a = [Float](), b = [Float]()
            a.reserveCapacity(n); b.reserveCapacity(n)
            for pair in pairs {
                for i in 0..<Self.pairPixels { a.append(pair[i * 6 + c]); b.append(pair[i * 6 + 3 + c]) }
            }
            a.sort(); b.sort()
            var pa: Float = -1, pb: Float = -1
            for k in 0..<Self.quantiles {
                let q = 0.01 + 0.98 * Float(k) / Float(Self.quantiles - 1)
                let idx = min(n - 1, Int(q * Float(n - 1)))
                var va = a[idx], vb = b[idx]
                if va <= pa { va = pa + 1e-4 }
                if vb <= pb { vb = pb + 1e-4 }
                src[c * Self.quantiles + k] = va
                dst[c * Self.quantiles + k] = vb
                pa = va; pb = vb
            }
        }
        // 2. Colour matrix in linear light, on pixels that are neither clipped nor near black.
        var A = [Double](repeating: 0, count: 9), B = [Double](repeating: 0, count: 9)
        var used = 0
        for pair in pairs {
            for i in 0..<Self.pairPixels {
                let s = (0..<3).map { pair[i * 6 + $0] }, t = (0..<3).map { pair[i * 6 + 3 + $0] }
                if s.max()! > 0.96 || t.max()! > 0.98 { continue }
                let luma = 0.2126 * s[0] + 0.7152 * s[1] + 0.0722 * s[2]
                if luma < 0.04 { continue }
                let x = (0..<3).map { Double(PreviewMatcher.lin(curve(s[$0], channel: $0))) }
                let y = t.map { Double(PreviewMatcher.lin($0)) }
                for r in 0..<3 { for k in 0..<3 { A[r * 3 + k] += x[r] * x[k]; B[r * 3 + k] += x[r] * y[k] } }
                used += 1
            }
        }
        matrix = [1, 0, 0, 0, 1, 0, 0, 0, 1]
        if used > 200 {
            // Ridge towards "no change", so a few odd shots can't produce a wild matrix.
            let lambda = 0.02 * (A[0] + A[4] + A[8]) / 3
            for d in [0, 4, 8] { A[d] += lambda; B[d] += lambda }
            if let inv = Self.inverse3(A) {
                // Solve A · Mᵀ = B  →  Mᵀ = A⁻¹ B
                var mt = [Double](repeating: 0, count: 9)
                for r in 0..<3 {
                    for c in 0..<3 {
                        var v = 0.0
                        for k in 0..<3 { v += inv[r * 3 + k] * B[k * 3 + c] }
                        mt[r * 3 + c] = v
                    }
                }
                var m = [Float](repeating: 0, count: 9)
                for r in 0..<3 { for c in 0..<3 { m[r * 3 + c] = Float(mt[c * 3 + r]) } }
                // Keep neutrals neutral: each row sums to 1.
                var sane = true
                for r in 0..<3 {
                    let sum = m[r * 3] + m[r * 3 + 1] + m[r * 3 + 2]
                    if sum < 0.5 || sum > 2 { sane = false; break }
                    for c in 0..<3 { m[r * 3 + c] /= sum }
                    if m[r * 3 + r] < 0.4 || m[r * 3 + r] > 2.5 { sane = false }
                }
                if sane { matrix = m }
            }
        }
        lut = makeLUT()
    }

    private func makeLUT(size: Int = 33) -> CubeLUT {
        // Few shots → apply partially, so early guesses don't overshoot.
        let strength = min(Float(fitShots) / 5, 1)
        var cube = [Float](repeating: 1, count: size * size * size * 4)
        let last = Float(size - 1)
        for b in 0..<size { for g in 0..<size { for r in 0..<size {
            let input: [Float] = [Float(r) / last, Float(g) / last, Float(b) / last]
            let lin = (0..<3).map { PreviewMatcher.lin(curve(input[$0], channel: $0)) }
            let node = ((b * size + g) * size + r) * 4
            for c in 0..<3 {
                let mixed = matrix[c * 3] * lin[0] + matrix[c * 3 + 1] * lin[1] + matrix[c * 3 + 2] * lin[2]
                let out = PreviewMatcher.enc(min(max(mixed, 0), 1))
                cube[node + c] = min(max(input[c] + strength * (out - input[c]), 0), 1)
            }
        }}}
        let data = cube.withUnsafeBufferPointer { Data(buffer: $0) }
        return CubeLUT(title: "RAW match", size: size, data: data)
    }

    /// Piecewise-linear, monotone; ends run towards (0,0) and (1,1).
    private func curve(_ x: Float, channel c: Int) -> Float {
        let n = Self.quantiles, o = c * n
        guard src.count == 3 * n else { return x }
        if x <= src[o] { return src[o] > 0.001 ? x * (dst[o] / src[o]) : dst[o] }
        if x >= src[o + n - 1] {
            let span = 1 - src[o + n - 1]
            return span > 0.001 ? dst[o + n - 1] + (x - src[o + n - 1]) * ((1 - dst[o + n - 1]) / span) : dst[o + n - 1]
        }
        var lo = 0
        while lo < n - 2 && src[o + lo + 1] < x { lo += 1 }
        let x0 = src[o + lo], x1 = src[o + lo + 1]
        let f = x1 - x0 > 1e-5 ? (x - x0) / (x1 - x0) : 0
        return dst[o + lo] + f * (dst[o + lo + 1] - dst[o + lo])
    }

    // MARK: - Helpers

    /// 48 × 64 (or 64 × 48) RGBA sample → 2 × 2 averages, RGB.
    private static func pooled(_ px: [Float]) -> [Float] {
        let total = px.count / 4
        let w = total == 48 * 64 ? 48 : 64               // either orientation: only pixel order matters
        let h = total / w
        var out = [Float](repeating: 0, count: (w / 2) * (h / 2) * 3)
        for y in 0..<(h / 2) { for x in 0..<(w / 2) {
            for c in 0..<3 {
                var s: Float = 0
                for dy in 0..<2 { for dx in 0..<2 { s += px[((y * 2 + dy) * w + x * 2 + dx) * 4 + c] } }
                out[(y * (w / 2) + x) * 3 + c] = s / 4
            }
        }}
        return out
    }

    private static func inverse3(_ m: [Double]) -> [Double]? {
        let a = m[0], b = m[1], c = m[2], d = m[3], e = m[4], f = m[5], g = m[6], h = m[7], i = m[8]
        let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        guard abs(det) > 1e-12 else { return nil }
        let k = 1 / det
        return [(e * i - f * h) * k, (c * h - b * i) * k, (b * f - c * e) * k,
                (f * g - d * i) * k, (a * i - c * g) * k, (c * d - a * f) * k,
                (d * h - e * g) * k, (b * g - a * h) * k, (a * e - b * d) * k]
    }

    // MARK: - Storage

    private func save() {
        var floats: [Float] = [Float(pairs.count)]
        for p in pairs { floats += p }
        let blob = floats.withUnsafeMutableBufferPointer { Data(buffer: $0) }
        try? blob.write(to: url, options: .atomic)
    }

    private static func readPairs(_ url: URL) -> [[Float]] {
        guard let blob = try? Data(contentsOf: url), blob.count >= 4 else { return [] }
        let floats = blob.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let count = Int(floats[0]), size = Self.pairPixels * 6
        guard count > 0, floats.count == 1 + count * size else { return [] }
        return (0..<count).map { Array(floats[(1 + $0 * size)..<(1 + ($0 + 1) * size)]) }
    }
}
