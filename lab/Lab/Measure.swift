import Foundation
import CoreImage
import ImageIO

/// How a DNG is developed for measuring.
enum Variant: String, CaseIterable {
    /// Core Image's defaults, as Apparat develops (Apple's tone curve; ProRAW with Smart HDR at full).
    case apparat
    /// As flat as Core Image allows: no tone curve (boost 0), no baseline exposure, no Smart HDR.
    case flat
    /// ProRAW only: flat, but with Smart HDR at full (what Smart HDR alone does).
    case flatSmartHDR
}

struct Patch {
    var r: Double, g: Double, b: Double
    /// Luminance (linear).
    var y: Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }
    /// Standard deviation of luminance across the patch ÷ its mean (noise, plus any unevenness).
    var noise: Double
}

struct Frame {
    var format: String          // "sensor RAW" / "ProRAW"
    var evNominal: Double       // stops from the metered exposure, as asked
    var exposureTime: Double    // from the DNG's EXIF
    var iso: Double
    var evActual: Double        // log2(time × ISO) relative to the metered exposure
    var patches: [Variant: Patch]
}

enum Measure {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// Exposure time and ISO as written in the DNG.
    static func exif(_ data: Data) -> (time: Double, iso: Double)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any],
              let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any],
              let t = exif[kCGImagePropertyExifExposureTime as String] as? Double else { return nil }
        let isoList = exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Double]
        return (t, isoList?.first ?? 0)
    }

    /// The centre patch (the square shown on screen: 20 % of the short side), developed one way.
    /// Linear, unclamped (Core Image's working space).
    /// A develop of a DNG, `longSide` pixels on its long side (same size → same geometry for every
    /// frame of a format). Linear, unclamped.
    /// `shadowBias`: nil keeps Core Image's own (estimated per photo); a value overrides it.
    static func develop(_ data: Data, variant: Variant, longSide: CGFloat = 1200, shadowBias: Float? = nil) -> CIImage? {
        guard let raw = CIRAWFilter(imageData: data, identifierHint: nil) else { return nil }
        let native = raw.nativeSize
        guard native.width > 0, native.height > 0 else { return nil }
        raw.scaleFactor = Float(min(1, longSide / max(native.width, native.height)))
        raw.extendedDynamicRangeAmount = 1
        switch variant {
        case .apparat:
            break
        case .flat:
            raw.boostAmount = 0
            raw.boostShadowAmount = 0          // 2026-12-20: shadows fell off too steeply without this
            raw.baselineExposure = 0
            if raw.isLocalToneMapSupported { raw.localToneMapAmount = 0 }
        case .flatSmartHDR:
            guard raw.isLocalToneMapSupported else { return nil }
            raw.boostAmount = 0
            raw.boostShadowAmount = 0
            raw.baselineExposure = 0
            raw.localToneMapAmount = 1
        }
        if let s = shadowBias { raw.shadowBias = s }
        return raw.outputImage
    }

    static func patch(_ data: Data, variant: Variant) -> Patch? {
        guard let image = develop(data, variant: variant) else { return nil }
        let e = image.extent
        let side = (min(e.width, e.height) * 0.2).rounded()
        let rect = CGRect(x: (e.midX - side / 2).rounded(), y: (e.midY - side / 2).rounded(), width: side, height: side)
        let w = Int(side), h = Int(side)
        guard w > 4, h > 4 else { return nil }
        var px = [Float](repeating: 0, count: w * h * 4)
        let cropped = image.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        context.render(cropped, toBitmap: &px, rowBytes: w * 16,
                       bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: nil)
        var sr = 0.0, sg = 0.0, sb = 0.0, sy = 0.0, syy = 0.0
        let n = Double(w * h)
        var i = 0
        while i + 3 < px.count {
            let r = Double(px[i]), g = Double(px[i + 1]), b = Double(px[i + 2])
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            sr += r; sg += g; sb += b; sy += y; syy += y * y
            i += 4
        }
        let my = sy / n
        let sd = max(syy / n - my * my, 0).squareRoot()
        return Patch(r: sr / n, g: sg / n, b: sb / n, noise: my > 1e-9 ? sd / my : 0)
    }

    // MARK: - Analysis

    struct Fit {
        var slope: Double, intercept: Double
        var range: (lo: Double, hi: Double)      // EV range where it stays within ±0.1 stop of the line
        var clip: Double?                         // first EV above the metered exposure that falls 0.1 stop below
        var maxResidual: Double                   // in the range, stops
    }

    /// log2(Y) against the actual EV: a line fitted around the metered exposure (−3 … +1 EV), then
    /// how far it holds.
    static func fit(_ frames: [Frame], variant: Variant) -> Fit? {
        let pts: [(x: Double, y: Double)] = frames.compactMap { f in
            guard let p = f.patches[variant], p.y > 1e-7 else { return nil }
            return (x: f.evActual, y: log2(p.y))
        }.sorted { $0.x < $1.x }
        let core = pts.filter { $0.x >= -3 && $0.x <= 1 }
        guard core.count >= 3 else { return nil }
        let n = Double(core.count)
        let mx = core.map(\.x).reduce(0, +) / n, my = core.map(\.y).reduce(0, +) / n
        let sxx = core.map { ($0.x - mx) * ($0.x - mx) }.reduce(0, +)
        let sxy = core.map { ($0.x - mx) * ($0.y - my) }.reduce(0, +)
        guard sxx > 0 else { return nil }
        let slope = sxy / sxx, icept = my - slope * mx
        func res(_ p: (x: Double, y: Double)) -> Double { p.y - (icept + slope * p.x) }
        var lo = 0.0, hi = 0.0, maxR = 0.0
        if let start = pts.firstIndex(where: { $0.x >= 0 }) {
            var i = start
            while i < pts.count, abs(res(pts[i])) <= 0.1 { hi = pts[i].x; maxR = max(maxR, abs(res(pts[i]))); i += 1 }
            i = start
            while i >= 0, abs(res(pts[i])) <= 0.1 { lo = pts[i].x; maxR = max(maxR, abs(res(pts[i]))); i -= 1 }
        }
        let clip = pts.first(where: { $0.x > 0 && res($0) < -0.1 })?.x
        return Fit(slope: slope, intercept: icept, range: (lo, hi), clip: clip, maxResidual: maxR)
    }

    /// One plain sentence for the home screen and the top of the summary.
    static func plain(_ frames: [Frame]) -> String? {
        var parts: [String] = []
        for fmt in ["sensor RAW", "ProRAW"] {
            let fs = frames.filter { $0.format == fmt }
            guard let f = fit(fs, variant: .flat) else { continue }
            let clip = f.clip.map { String(format: ", leaves the line at %+.1f", $0) } ?? ""
            parts.append(String(format: "%@ straight from %+.1f to %+.1f stops%@", fmt, f.range.lo, f.range.hi, clip))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func csv(_ frames: [Frame]) -> String {
        var lines = ["format,variant,ev_nominal,ev_actual,exposure_time,iso,R,G,B,Y,noise"]
        for f in frames {
            for v in Variant.allCases {
                guard let p = f.patches[v] else { continue }
                lines.append(String(format: "%@,%@,%.2f,%.3f,%.6f,%.0f,%.6f,%.6f,%.6f,%.6f,%.4f",
                                    f.format, v.rawValue, f.evNominal, f.evActual, f.exposureTime, f.iso,
                                    p.r, p.g, p.b, p.y, p.noise))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func summary(_ frames: [Frame], phone: String, note: String) -> String {
        var out = ["Apparat Lab · grey card · quick tone", phone, note, ""]
        if let line = plain(frames) { out.insert(line, at: 1); out.insert("", at: 2) }
        let formats = ["sensor RAW", "ProRAW"]
        for fmt in formats {
            let fs = frames.filter { $0.format == fmt }
            guard !fs.isEmpty else { continue }
            out.append("== \(fmt) (\(fs.count) frames)")
            for v in Variant.allCases {
                guard let f = fit(fs, variant: v) else { continue }
                let clip = f.clip.map { String(format: "%+.1f EV", $0) } ?? "not reached"
                out.append(String(format: "  %@: slope %.3f (1 = linear) · straight within ±0.1 st from %+.1f to %+.1f EV · leaves the line at %@",
                                  v.rawValue, f.slope, f.range.lo, f.range.hi, clip))
            }
            if let z = fs.min(by: { abs($0.evActual) < abs($1.evActual) }), let p = z.patches[.flat] {
                out.append(String(format: "  noise at the metered exposure (flat): %.1f %% · card colour R/G %.3f B/G %.3f", p.noise * 100, p.r / p.g, p.b / p.g))
            }
            out.append("")
        }
        // Per EV: what each step does, in stops, relative to the metered exposure of the same develop.
        out.append("== Stops by EV (each column relative to its own value at the metered exposure)")
        out.append("EV      sensor flat  sensor appar  pro flat  pro appar  pro SmartHDR  | pro flat − sensor flat")
        let sensor = frames.filter { $0.format == "sensor RAW" }, pro = frames.filter { $0.format == "ProRAW" }
        func ref(_ fs: [Frame], _ v: Variant) -> Double? {
            fs.min(by: { abs($0.evActual) < abs($1.evActual) })?.patches[v].map { log2(max($0.y, 1e-9)) }
        }
        let evs = Set(frames.map { ($0.evNominal * 2).rounded() / 2 }).sorted()
        for ev in evs {
            func val(_ fs: [Frame], _ v: Variant) -> Double? {
                guard let f = fs.first(where: { abs($0.evNominal - ev) < 0.01 }), let p = f.patches[v], let r = ref(fs, v) else { return nil }
                return log2(max(p.y, 1e-9)) - r
            }
            func s(_ d: Double?) -> String { d.map { String(format: "%+7.2f", $0) } ?? "    –  " }
            let sf = val(sensor, .flat), pf = val(pro, .flat)
            let diff: Double? = (sf != nil && pf != nil) ? pf! - sf! : nil
            out.append(String(format: "%+5.1f  ", ev) + [s(sf), s(val(sensor, .apparat)), s(pf), s(val(pro, .apparat)), s(val(pro, .flatSmartHDR))].joined(separator: "      ") + "  |  " + s(diff))
        }
        return out.joined(separator: "\n") + "\n"
    }
}
