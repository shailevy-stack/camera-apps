import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

/// ProRAW → sensor RAW translation (Shai, 2026-12-18), applied to every ProRAW develop before the look.
///
/// Why: Apparat's LUTs are built on the sensor-RAW develop. ProRAW is several frames merged by Apple,
/// already tone mapped inside its "linear" data: measured on Shai's cup scene (same exposure, both
/// matched at the midtone), its highlights sat ~0.7 stops lower than sensor RAW's while staying fully
/// coloured, and nothing clipped (sensor RAW clipped 0.4 %). A film LUT then can't lift them to clean
/// white: grey-yellow highlights. ProRAW also carries Apple's own tone curve, which Core Image applies.
///
/// What it does: one luminance curve plus a colour amount per brightness, learned from pairs of shots
/// of the same scene (ProRAW and sensor RAW, back to back), both compared after Apparat's develop at
/// their anchored exposure, before the look. The midtone stays where the exposure anchor put it.
/// Above the brightest tones learned, the curve keeps its last gain, so ProRAW's extra range (what sensor
/// RAW would have clipped) continues above white into the highlight shoulder instead of being cut.
///
/// Tones are compared as distributions (quantiles), not pixel by pixel, so the slight shift between the
/// two shots doesn't matter. Values are linear, unclamped (Core Image's working space).
///
/// Built-in default: `ProRAWMatchDefault.bin` in the bundle (same format as the stored file), used until
/// this phone has its own pairs. Without either, ProRAW develops unchanged.
final class ProRAWTranslation {
    static let shared = ProRAWTranslation()

    // Curve grid: stops from the photo's own midtone (median luminance), −6 … +6 in quarter stops.
    // Relative to the midtone because scenes differ: in Shai's first 6 pairs the midtones spread over
    // 4 stops, and on an absolute scale their highlights landed on different nodes (v1 fit, 2026-12-18).
    static let x0: Float = -6
    static let step: Float = 0.25
    static let nodes = 49
    /// Below this (stops from the midtone) sensor RAW is mostly noise: not learned, the value there is held.
    static let lowestLearned: Float = -4
    /// A node needs this many pairs; their middle value is used, so one odd pair can't pull the curve.
    static let minPairsPerNode = 2
    /// Quantiles stored per pair.
    static let quantiles = 64
    /// Brightness bands for the colour amount.
    static let bands = 8
    static let maxPairs = 30
    private static let pairFloats = quantiles * 2 + bands * 2

    private let lock = NSLock()
    private var pairs: [[Float]] = []
    private let defaults: [[Float]]
    private var delta = [Float](repeating: 0, count: ProRAWTranslation.nodes)   // stops added at each node
    private var chroma = [Float](repeating: 1, count: ProRAWTranslation.nodes)  // colour amount at each node
    private var curveImage: CIImage?
    private let url: URL

    /// Pairs learned on this phone.
    var pairCount: Int { lock.withLock { pairs.count } }
    /// The built-in default is in use (no own pairs yet).
    var usesDefault: Bool { lock.withLock { pairs.isEmpty && !defaults.isEmpty } }
    /// Apply to ProRAW (Developer switch, for comparing; on by default).
    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "proRAWTranslation") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "proRAWTranslation") }
    }

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ProRAWTranslation", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("pairs-v1.bin")
        defaults = Bundle.main.url(forResource: "ProRAWMatchDefault", withExtension: "bin").map(Self.readPairs) ?? []
        pairs = Self.readPairs(url)
        lock.withLock { refit() }
    }

    // MARK: - Apply

    /// The develop of a ProRAW file, translated towards the sensor-RAW develop. Anything else unchanged.
    /// `midtone`: log2 of the develop's median luminance, when the caller has it (else measured here).
    static func apply(_ image: CIImage, raw: CIRAWFilter, midtone: Float? = nil) -> CIImage {
        // From 2026-12-20 both formats are developed flat and given the black point and curve
        // (ProRAWBase); the translation only stays for ProRAW photos edited before.
        if ProRAWBase.isFlat(raw) { return ProRAWBase.apply(image) }
        guard raw.isLocalToneMapSupported else { return image }    // ProRAW only (sensor RAW has no Smart HDR map)
        return shared.translate(image, midtone: midtone)
    }

    /// Whether a ProRAW develop would be changed at all (so callers can skip measuring).
    var active: Bool { enabled && lock.withLock { curveImage != nil } }

    func translate(_ image: CIImage, midtone: Float? = nil) -> CIImage {
        guard enabled, let curve = lock.withLock({ curveImage }), let k = Self.kernel else { return image }
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return image }
        guard let mid = midtone ?? Self.midtone(of: image) else { return image }
        let ce = curve.extent
        let out = k.apply(extent: e, roiCallback: { i, r in i == 0 ? r : ce },
                          arguments: [image, curve.samplingLinear(), Self.x0 + mid, Self.step, Float(Self.nodes)])
        return out?.cropped(to: e) ?? image
    }

    /// log2 of the median luminance of a RAW's develop, measured on a small develop (the filter's scale is
    /// set low for it and put back), so it costs no full-size decode. `framed` crops it like the photo.
    static func midtone(raw: CIRAWFilter, framed: (CIImage) -> CIImage = { $0 }) -> Float? {
        guard raw.isLocalToneMapSupported, shared.active, !ProRAWBase.isFlat(raw) else { return nil }
        let keep = raw.scaleFactor
        let native = raw.nativeSize
        // 1,400 px (was 320 until 2026-12-19): a much smaller develop renders Smart HDR differently.
        raw.scaleFactor = Float(min(1, RawDeveloper.measureSide / max(native.width, native.height, 1)))
        defer { raw.scaleFactor = keep }
        guard let img = raw.outputImage else { return nil }
        return midtone(of: framed(img))
    }

    /// log2 of the median luminance of a develop (one small render).
    static func midtone(of image: CIImage) -> Float? {
        guard let px = sample(image) else { return nil }
        var y: [Float] = []
        y.reserveCapacity(px.count / 4)
        var i = 0
        while i + 3 < px.count {
            let l = 0.2126 * px[i] + 0.7152 * px[i + 1] + 0.0722 * px[i + 2]
            if l > 1e-5 { y.append(l) }
            i += 4
        }
        guard y.count > 100 else { return nil }
        y.sort()
        return log2(y[y.count / 2])
    }

    private static let kernel = CIKernel(source: """
        kernel vec4 shaiProRAWTranslate(sampler src, sampler curve, float x0, float step, float n) {
            vec4 p = sample(src, samplerCoord(src));
            float Y = dot(p.rgb, vec3(0.2126, 0.7152, 0.0722));
            if (Y <= 0.000001) { return p; }
            float x = clamp((log2(Y) - x0) / step, 0.0, n - 1.0);
            vec2 c = sample(curve, samplerTransform(curve, vec2(x + 0.5, 0.5))).rg;
            float g = exp2(c.r);
            float Yo = Y * g;
            vec3 rgb = p.rgb * g;
            rgb = vec3(Yo) + (rgb - vec3(Yo)) * c.g;
            return vec4(rgb, p.a);
        }
        """)

    // MARK: - Learn

    /// Small linear, unclamped sample of a develop (RGBA Float32, Core Image's working space).
    static func sample(_ image: CIImage) -> [Float]? {
        let e = image.extent
        guard e.width > 0, e.height > 0, !e.isInfinite else { return nil }
        let long: CGFloat = 160
        let s = long / max(e.width, e.height)
        let w = max(Int((e.width * s).rounded()), 8), h = max(Int((e.height * s).rounded()), 8)
        let f = CIFilter.lanczosScaleTransform()
        f.inputImage = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        f.scale = Float(CGFloat(h) / e.height)
        f.aspectRatio = Float((CGFloat(w) / e.width) / (CGFloat(h) / e.height))
        guard let small = f.outputImage else { return nil }
        var buf = [Float](repeating: 0, count: w * h * 4)
        sampleContext.render(small, toBitmap: &buf, rowBytes: w * 16,
                             bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: nil)
        return buf
    }
    private static let sampleContext = CIContext(options: [.cacheIntermediates: false])

    /// One pair: samples of the ProRAW develop and the sensor-RAW develop of the same scene (before the
    /// look, at their anchored exposures). Returns a one-line summary, or nil when the pair was unusable.
    @discardableResult
    func add(pro: [Float], sensor: [Float]) -> String? {
        guard let pair = Self.makePair(pro: pro, sensor: sensor) else {
            MatchDebug.log("proraw translation: pair unusable (too dark, or too few tones)")
            return nil
        }
        let summary: String = lock.withLock {
            pairs.append(pair)
            if pairs.count > Self.maxPairs { pairs.removeFirst(pairs.count - Self.maxPairs) }
            save()
            refit()
            return describe()
        }
        MatchDebug.log("proraw translation pair \(pairCount): " + summary)
        return summary
    }

    func reset() {
        lock.withLock {
            pairs = []
            try? FileManager.default.removeItem(at: url)
            refit()
        }
    }

    /// What the curve does from 3 stops below to 3 stops above the midtone: stops added, colour amount.
    func describe() -> String {
        return [-3, -2, -1, 0, 1, 2, 3].map { k -> String in
            let i = Self.node(Float(k))
            return String(format: "mid%+d: %+.2f st, colour %.2f", k, Double(delta[i]), Double(chroma[i]))
        }.joined(separator: " · ")
    }

    private static func node(_ x: Float) -> Int { min(max(Int(((x - x0) / step).rounded()), 0), nodes - 1) }

    /// Per pair: `quantiles` × (ProRAW log2 Y, stops to add; NaN = not usable), then `bands` × (log2 Y, colour ratio).
    private static func makePair(pro: [Float], sensor: [Float]) -> [Float]? {
        func lumas(_ px: [Float]) -> (y: [Float], c: [Float]) {
            var y: [Float] = [], c: [Float] = []
            y.reserveCapacity(px.count / 4); c.reserveCapacity(px.count / 4)
            var i = 0
            while i + 3 < px.count {
                let r = px[i], g = px[i + 1], b = px[i + 2]
                let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
                if l > 1e-5 {
                    let mx = max(r, g, b), mn = min(r, g, b)
                    y.append(l); c.append(mx > 1e-5 ? (mx - mn) / mx : 0)
                }
                i += 4
            }
            return (y, c)
        }
        let p = lumas(pro), s = lumas(sensor)
        guard p.y.count > 2000, s.y.count > 2000 else { return nil }
        let py = p.y.sorted(), sy = s.y.sorted()
        let pMid = py[py.count / 2], sMid = sy[sy.count / 2]
        guard pMid > 0.002, sMid > 0.002 else { return nil }
        let shift = log2(pMid) - log2(sMid)               // match the midtones
        let sTop = log2(sy[sy.count - 1]) + shift          // sensor's brightest: clipped or noisy, not used
        var out = [Float](repeating: .nan, count: pairFloats)
        for k in 0..<quantiles {
            let t = Float(k) / Float(quantiles - 1)
            let u: Float = (1 - t) * (1 - t)
            let q: Float = 0.005 + 0.993 * (1 - u)              // denser towards the highlights
            let ip: Int = min(py.count - 1, Int(q * Float(py.count - 1)))
            let iS: Int = min(sy.count - 1, Int(q * Float(sy.count - 1)))
            let xp: Float = log2(py[ip])
            let xs: Float = log2(sy[iS]) + shift
            out[k * 2] = xp
            out[k * 2 + 1] = xs < sTop - 0.4 ? xs - xp : .nan
        }
        // Colour amount per brightness band (each image's own bands), sensor ÷ ProRAW.
        func bandChroma(_ v: (y: [Float], c: [Float]), _ sorted: [Float]) -> [(x: Float, c: Float)] {
            let edges = (0...bands).map { sorted[min(sorted.count - 1, $0 * (sorted.count - 1) / bands)] }
            var sum = [Float](repeating: 0, count: bands), n = [Float](repeating: 0, count: bands)
            for i in 0..<v.y.count {
                var b = 0
                while b < bands - 1 && v.y[i] > edges[b + 1] { b += 1 }
                sum[b] += v.c[i]; n[b] += 1
            }
            var result: [(x: Float, c: Float)] = []
            for b in 0..<bands {
                let idx: Int = min(sorted.count - 1, (2 * b + 1) * (sorted.count - 1) / (2 * bands))
                let x: Float = log2(max(sorted[idx], 1e-6))
                let c: Float = n[b] > 0 ? sum[b] / n[b] : 0
                result.append((x: x, c: c))
            }
            return result
        }
        let pc = bandChroma(p, py), sc = bandChroma(s, sy)
        for b in 0..<bands {
            out[quantiles * 2 + b * 2] = pc[b].x
            // The sensor's top band is partly clipped (clipped = white = no colour): not used.
            let usable = pc[b].c > 0.02 && b < bands - 1
            out[quantiles * 2 + b * 2 + 1] = usable ? min(max(sc[b].c / pc[b].c, 0.6), 1.5) : .nan
        }
        return out
    }

    // MARK: - Fit (under lock)

    private var pool: [[Float]] { pairs.isEmpty ? defaults : pairs }

    private func refit() {
        let src = pool
        delta = Self.fitted(src, offset: 0, count: Self.quantiles, neutral: 0, range: -1...1)
        chroma = Self.fitted(src, offset: Self.quantiles * 2, count: Self.bands, neutral: 1, range: 0.75...1.3)
        // The curve must keep tones in order: x + delta never goes down.
        for i in 1..<Self.nodes {
            let prev = Float(i - 1) * Self.step + delta[i - 1]
            let cur = Float(i) * Self.step + delta[i]
            if cur < prev + 0.02 { delta[i] = prev + 0.02 - Float(i) * Self.step }
        }
        if src.isEmpty { curveImage = nil; return }
        var px = [Float](repeating: 0, count: Self.nodes * 4)
        for i in 0..<Self.nodes { px[i * 4] = delta[i]; px[i * 4 + 1] = chroma[i]; px[i * 4 + 3] = 1 }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
        curveImage = CIImage(bitmapData: data, bytesPerRow: Self.nodes * 16,
                             size: CGSize(width: Self.nodes, height: 1), format: .RGBAf, colorSpace: nil)
    }

    /// Index of the median quantile in a stored pair (q = 0.5 on the pair's quantile spacing).
    private static let medianQuantile: Int = {
        let a: Double = (0.5 - 0.005) / 0.993
        let t: Double = 1 - (1 - a).squareRoot()
        return Int((t * Double(ProRAWTranslation.quantiles - 1)).rounded())
    }()

    /// Per node: each pair's value there (stops from that pair's own midtone, only inside the range it
    /// really has data for, never below `lowestLearned`), the middle value across pairs; then the ends
    /// held, gaps filled in a straight line, lightly smoothed.
    private static func fitted(_ src: [[Float]], offset: Int, count: Int,
                               neutral: Float, range: ClosedRange<Float>) -> [Float] {
        var perNode = [[Float]](repeating: [], count: nodes)
        for pair in src {
            let mid = pair[medianQuantile * 2]
            guard mid.isFinite else { continue }
            var pts: [(x: Float, v: Float)] = []
            for k in 0..<count {
                let x = pair[offset + k * 2] - mid, v = pair[offset + k * 2 + 1]
                if x.isFinite, v.isFinite, x >= lowestLearned { pts.append((x: x, v: v)) }
            }
            guard pts.count >= 2 else { continue }
            pts.sort { $0.x < $1.x }
            guard let lo = pts.first?.x, let hi = pts.last?.x else { continue }
            var j = 0
            for i in 0..<nodes {
                let g = x0 + Float(i) * step
                guard g >= lo, g <= hi else { continue }
                while j < pts.count - 2 && pts[j + 1].x < g { j += 1 }
                let a = pts[j], b = pts[j + 1]
                let f: Float = b.x - a.x > 1e-5 ? (g - a.x) / (b.x - a.x) : 0
                perNode[i].append(a.v + (b.v - a.v) * min(max(f, 0), 1))
            }
        }
        var out = [Float](repeating: .nan, count: nodes)
        for i in 0..<nodes where perNode[i].count >= minPairsPerNode {
            let v = perNode[i].sorted()
            let n = v.count
            out[i] = n % 2 == 1 ? v[n / 2] : (v[n / 2 - 1] + v[n / 2]) / 2
        }
        guard let first = out.firstIndex(where: { $0.isFinite }), let last = out.lastIndex(where: { $0.isFinite }) else {
            return [Float](repeating: neutral, count: nodes)
        }
        for i in 0..<first { out[i] = out[first] }
        for i in (last + 1)..<nodes { out[i] = out[last] }
        var i = first
        while i < last {           // interior gaps: straight line between the known nodes
            if out[i + 1].isFinite { i += 1; continue }
            var j = i + 1
            while !out[j].isFinite { j += 1 }
            for k in (i + 1)..<j { out[k] = out[i] + (out[j] - out[i]) * Float(k - i) / Float(j - i) }
            i = j
        }
        for _ in 0..<3 {
            var s = out
            for k in 1..<(nodes - 1) { s[k] = 0.25 * out[k - 1] + 0.5 * out[k] + 0.25 * out[k + 1] }
            out = s
        }
        return out.map { min(max($0, range.lowerBound), range.upperBound) }
    }

    // MARK: - Export / storage

    /// The learned pairs (to build a built-in default from) and a text summary of the curve.
    func exportFiles() -> [URL] {
        let fm = FileManager.default
        let stamp = ISO8601DateFormatter().string(from: Date()).prefix(10)
        let out = fm.temporaryDirectory.appendingPathComponent("Apparat ProRAW match \(stamp)", isDirectory: true)
        try? fm.removeItem(at: out)
        try? fm.createDirectory(at: out, withIntermediateDirectories: true)
        var urls: [URL] = []
        let (lines, hasPairs): ([String], Bool) = lock.withLock {
            var l = ["Apparat ProRAW → sensor RAW match", "Pairs: \(pairs.count)", "iOS: \(UIDevice.current.systemVersion)", "",
                     "stops from midtone · stops added · colour amount"]
            for i in 0..<Self.nodes {
                l.append(String(format: "%+.2f\t%+.3f\t%.3f", Double(Self.x0 + Float(i) * Self.step), Double(delta[i]), Double(chroma[i])))
            }
            return (l, !pairs.isEmpty)
        }
        if hasPairs, (try? fm.copyItem(at: url, to: out.appendingPathComponent("ProRAWMatchDefault.bin"))) != nil {
            urls.append(out.appendingPathComponent("ProRAWMatchDefault.bin"))
        }
        let note = out.appendingPathComponent("curve.txt")
        if (try? lines.joined(separator: "\n").write(to: note, atomically: true, encoding: .utf8)) != nil { urls.insert(note, at: 0) }
        return urls
    }

    private func save() {
        var floats: [Float] = [Float(pairs.count)]
        for p in pairs { floats += p }
        let blob = floats.withUnsafeMutableBufferPointer { Data(buffer: $0) }
        try? blob.write(to: url, options: .atomic)
    }

    private static func readPairs(_ url: URL) -> [[Float]] {
        guard let blob = try? Data(contentsOf: url), blob.count >= 4 else { return [] }
        let floats = blob.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let count = Int(floats[0])
        guard count > 0, floats.count == 1 + count * pairFloats else { return [] }
        return (0..<count).map { Array(floats[(1 + $0 * pairFloats)..<(1 + ($0 + 1) * pairFloats)]) }
    }
}
