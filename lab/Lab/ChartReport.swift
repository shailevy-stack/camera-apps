import Foundation

/// One bracket frame of the chart: the 24 patches in each develop.
struct ChartFrame {
    var format: String
    var evNominal: Double
    var evActual: Double
    var exposureTime: Double
    var iso: Double
    var patches: [Variant: [(r: Double, g: Double, b: Double)]]
}

enum ChartReport {
    typealias RGB = (r: Double, g: Double, b: Double)
    static func Y(_ c: RGB) -> Double { 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b }

    // MARK: Tone, from the neutral row across the bracket

    /// Each neutral patch in each frame is one point: x = its exposure in stops relative to the mid
    /// grey at the metered exposure, y = log2 of its measured brightness. Medians per quarter stop.
    static func tonePoints(_ frames: [ChartFrame], _ v: Variant) -> [(x: Double, y: Double)] {
        let mid = log2(ColorChecker.refY(ColorChecker.midGrey))
        var bins: [Int: [Double]] = [:]
        for f in frames {
            guard let p = f.patches[v] else { continue }
            for i in ColorChecker.neutrals {
                let y = Y(p[i])
                guard y > 1e-7 else { continue }
                let x = log2(ColorChecker.refY(i)) - mid + f.evActual
                bins[Int((x * 4).rounded()), default: []].append(log2(y))
            }
        }
        return bins.keys.sorted().map { k in
            let v = bins[k]!.sorted()
            return (x: Double(k) / 4, y: v[v.count / 2])
        }
    }

    struct ToneFit { var slope: Double; var lo: Double; var hi: Double; var clip: Double?; var floor: Double?; var at: (Double) -> Double? }

    static func toneFit(_ frames: [ChartFrame], _ v: Variant) -> ToneFit? {
        let pts = tonePoints(frames, v)
        let core = pts.filter { $0.x >= -3 && $0.x <= 1.5 }
        guard core.count >= 4 else { return nil }
        let n = Double(core.count)
        let mx = core.map(\.x).reduce(0, +) / n, my = core.map(\.y).reduce(0, +) / n
        let sxx = core.map { ($0.x - mx) * ($0.x - mx) }.reduce(0, +)
        let sxy = core.map { ($0.x - mx) * ($0.y - my) }.reduce(0, +)
        guard sxx > 0 else { return nil }
        let slope = sxy / sxx, icept = my - slope * mx
        func res(_ p: (x: Double, y: Double)) -> Double { p.y - (icept + slope * p.x) }
        var lo = 0.0, hi = 0.0
        if let start = pts.firstIndex(where: { $0.x >= 0 }) {
            var i = start
            while i < pts.count, abs(res(pts[i])) <= 0.1 { hi = pts[i].x; i += 1 }
            i = start
            while i >= 0, abs(res(pts[i])) <= 0.1 { lo = pts[i].x; i -= 1 }
        }
        let clip = pts.first(where: { $0.x > 0 && res($0) < -0.1 })?.x
        let floor = pts.last(where: { $0.x < 0 && res($0) > 0.15 })?.x
        let ref = pts.min(by: { abs($0.x) < abs($1.x) })?.y ?? 0
        let at: (Double) -> Double? = { x in
            guard let a = pts.last(where: { $0.x <= x }), let b = pts.first(where: { $0.x >= x }) else { return nil }
            let t = b.x > a.x ? (x - a.x) / (b.x - a.x) : 0
            return a.y + (b.y - a.y) * t - ref
        }
        return ToneFit(slope: slope, lo: lo, hi: hi, clip: clip, floor: floor, at: at)
    }

    // MARK: Colour at the metered exposure

    static func metered(_ frames: [ChartFrame], _ fmt: String) -> ChartFrame? {
        frames.filter { $0.format == fmt }.min(by: { abs($0.evNominal) < abs($1.evNominal) })
    }

    static func deltaEs(_ p: [RGB]) -> [Double] {
        let n = Chart.normalised(p)
        return (0..<24).map { Chart.deltaE(Chart.lab(n[$0]), ColorChecker.lab[$0]) }
    }

    static func between(_ a: [RGB], _ b: [RGB]) -> [Double] {
        let na = Chart.normalised(a), nb = Chart.normalised(b)
        return (0..<24).map { Chart.deltaE(Chart.lab(na[$0]), Chart.lab(nb[$0])) }
    }

    // MARK: Report

    static func summary(_ frames: [ChartFrame], phone: String, note: String, light: String, evenness: [String: Double]) -> (text: String, plain: String, passed: Bool) {
        var out: [String] = []
        var plain: [String] = []
        let formats = ["sensor RAW", "ProRAW"].filter { f in frames.contains { $0.format == f } }
        for fmt in formats {
            let fs = frames.filter { $0.format == fmt }
            var line = fmt + ":"
            if let t = toneFit(fs, .flat) {
                line += String(format: " straight from %+.1f to %+.1f stops around mid grey", t.lo, t.hi)
                if let c = t.clip { line += String(format: ", clips at %+.1f", c) }
            }
            if let m = metered(frames, fmt), let p = m.patches[.apparat] {
                let d = deltaEs(p)
                line += String(format: "; colour vs the chart ΔE %.1f average (as Apparat develops it)", d.reduce(0, +) / 24)
            }
            plain.append(line + ".")
        }
        if formats.count == 2, let s = metered(frames, "sensor RAW"), let p = metered(frames, "ProRAW"),
           let sa = s.patches[.apparat], let pa = p.patches[.apparat] {
            let d = between(pa, sa)
            var line = String(format: "ProRAW vs sensor RAW: colour ΔE %.1f average", d.reduce(0, +) / 24)
            let st = toneFit(frames.filter { $0.format == "sensor RAW" }, .apparat), pt = toneFit(frames.filter { $0.format == "ProRAW" }, .apparat)
            if let st, let pt {
                let diffs = [1.0, 2.0, 3.0].compactMap { x -> String? in
                    guard let a = pt.at(x), let b = st.at(x) else { return nil }
                    return String(format: "%+.2f at +%.0f", a - b, x)
                }
                if !diffs.isEmpty { line += "; tone " + diffs.joined(separator: ", ") + " stops" }
            }
            plain.append(line + ".")
        }

        out.append("Apparat Lab · ColorChecker Classic · \(light)")
        out.append(phone)
        out.append(note)
        out.append("")
        out.append(contentsOf: plain)
        out.append("")
        for (k, v) in evenness.sorted(by: { $0.key < $1.key }) {
            out.append(String(format: "Light across the chart (%@, inside the patches): the darkest corner gets %.0f %% less light than the brightest%@", k, v * 100, v > 0.2 ? "  ← uneven: the tone results include this falloff" : ""))
        }
        out.append("")

        for fmt in formats {
            let fs = frames.filter { $0.format == fmt }
            out.append("== \(fmt) (\(fs.count) frames)")
            for v in Variant.allCases {
                guard let t = toneFit(fs, v) else { continue }
                let clip = t.clip.map { String(format: "%+.1f", $0) } ?? "not reached"
                let floor = t.floor.map { String(format: "%+.1f", $0) } ?? "not reached"
                out.append(String(format: "  tone %@: slope %.3f · straight ±0.1 st from %+.1f to %+.1f · top leaves the line at %@ · bottom lifts at %@",
                                  v.rawValue, t.slope, t.lo, t.hi, clip, floor))
            }
            if let m = metered(frames, fmt) {
                for v in Variant.allCases {
                    guard let p = m.patches[v] else { continue }
                    let d = deltaEs(p)
                    let worst = d.enumerated().sorted { $0.element > $1.element }.prefix(3)
                        .map { String(format: "%@ %.1f", ColorChecker.names[$0.offset], $0.element) }.joined(separator: ", ")
                    out.append(String(format: "  colour %@ vs chart: ΔE2000 average %.2f, max %.2f (worst: %@)",
                                      v.rawValue, d.reduce(0, +) / 24, d.max() ?? 0, worst))
                }
            }
            out.append("")
        }

        if formats.count == 2, let s = metered(frames, "sensor RAW"), let p = metered(frames, "ProRAW") {
            out.append("== ProRAW vs sensor RAW (the reference camera), at the metered exposure")
            for v in [Variant.apparat, .flat] {
                guard let sa = s.patches[v], let pa = p.patches[v] else { continue }
                let d = between(pa, sa)
                out.append(String(format: "  colour %@: ΔE2000 average %.2f, max %.2f", v.rawValue, d.reduce(0, +) / 24, d.max() ?? 0))
            }
            if let sf = s.patches[.flat], let pf = p.patches[.flat], let m = Chart.fitMatrix(pf, sf) {
                let corrected = pf.map { Chart.apply(m, $0) }
                let d = between(corrected, sf)
                out.append(String(format: "  with a 3×3 matrix (flat ProRAW → flat sensor RAW): ΔE2000 average %.2f, max %.2f", d.reduce(0, +) / 24, d.max() ?? 0))
                out.append(String(format: "  matrix: [%.4f %.4f %.4f; %.4f %.4f %.4f; %.4f %.4f %.4f]", m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8]))
            }
            out.append("")
            out.append("Tone by stop (relative to mid grey; each column relative to itself at 0):")
            out.append("stops   sensor flat  sensor appar   pro flat   pro appar  pro SmartHDR | pro−sensor flat  pro−sensor appar")
            let sFs = frames.filter { $0.format == "sensor RAW" }, pFs = frames.filter { $0.format == "ProRAW" }
            let fits: [ToneFit?] = [toneFit(sFs, .flat), toneFit(sFs, .apparat), toneFit(pFs, .flat), toneFit(pFs, .apparat), toneFit(pFs, .flatSmartHDR)]
            func s7(_ d: Double?) -> String { d.map { String(format: "%+8.2f", $0) } ?? "     –  " }
            var x = -8.0
            while x <= 5.0 {
                let vals = fits.map { $0?.at(x) }
                let df: Double? = (vals[2] != nil && vals[0] != nil) ? vals[2]! - vals[0]! : nil
                let da: Double? = (vals[3] != nil && vals[1] != nil) ? vals[3]! - vals[1]! : nil
                out.append(String(format: "%+5.1f  ", x) + vals.map(s7).joined(separator: "    ") + "  |  " + s7(df) + "        " + s7(da))
                x += 0.5
            }
        }
        let passed = !formats.isEmpty && formats.allSatisfy { f in metered(frames, f)?.patches[.flat] != nil }
        return (out.joined(separator: "\n") + "\n", plain.joined(separator: " "), passed)
    }

    static func csv(_ frames: [ChartFrame]) -> String {
        var lines = ["format,variant,ev_nominal,ev_actual,exposure_time,iso,patch,name,R,G,B"]
        for f in frames {
            for v in Variant.allCases {
                guard let p = f.patches[v] else { continue }
                for i in 0..<p.count {
                    lines.append(String(format: "%@,%@,%.2f,%.3f,%.6f,%.0f,%d,%@,%.6f,%.6f,%.6f", f.format, v.rawValue, f.evNominal,
                                        f.evActual, f.exposureTime, f.iso, i + 1, ColorChecker.names[i], p[i].r, p[i].g, p[i].b))
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
