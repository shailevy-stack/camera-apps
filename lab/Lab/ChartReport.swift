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

    // MARK: Exposure and tone within a frame

    static let formats = ["sensor RAW", "ProRAW", "ProRAW fast"]

    /// How the mid grey's brightness follows the bracket's exposure (stops of output per stop of
    /// exposure, from −3 to +1 EV; 1 = it follows). ProRAW at Apparat's quality: Apple merges frames
    /// and evens out the brightness, so it stays near 0.
    static func follows(_ frames: [ChartFrame], _ v: Variant) -> Double? {
        let pts: [(x: Double, y: Double)] = frames.compactMap { f in
            guard f.evNominal >= -3, f.evNominal <= 1, let p = f.patches[v] else { return nil }
            let y = Y(p[ColorChecker.midGrey]); return y > 1e-7 ? (f.evActual, log2(y)) : nil
        }
        guard pts.count >= 4 else { return nil }
        let n = Double(pts.count)
        let mx = pts.map(\.x).reduce(0, +) / n, my = pts.map(\.y).reduce(0, +) / n
        let sxx = pts.map { ($0.x - mx) * ($0.x - mx) }.reduce(0, +)
        let sxy = pts.map { ($0.x - mx) * ($0.y - my) }.reduce(0, +)
        return sxx > 0 ? sxy / sxx : nil
    }

    /// The six greys within one frame, in stops from the mid grey (the median over the frames from
    /// −2 to +1 EV): the tone shape a develop gives, whatever the exposure, which is what Apparat's
    /// exposure anchor leaves for the look. Nil per grey where it isn't measurable.
    static func withinFrame(_ frames: [ChartFrame], _ v: Variant) -> [Double?] {
        var per = [[Double]](repeating: [], count: 6)
        for f in frames where f.evNominal >= -2 && f.evNominal <= 1 {
            guard let p = f.patches[v] else { continue }
            let mid = Y(p[ColorChecker.midGrey])
            guard mid > 1e-7 else { continue }
            for (k, i) in ColorChecker.neutrals.enumerated() {
                let y = Y(p[i]); if y > 1e-8 { per[k].append(log2(y / mid)) }
            }
        }
        return per.map { v in v.isEmpty ? nil : v.sorted()[v.count / 2] }
    }

    static func chartGreys() -> [Double] {
        ColorChecker.neutrals.map { log2(ColorChecker.refY($0) / ColorChecker.refY(ColorChecker.midGrey)) }
    }

    // MARK: Report

    static func summary(_ frames: [ChartFrame], phone: String, note: String, light: String, evenness: [String: Double]) -> (text: String, plain: String, passed: Bool) {
        var out: [String] = []
        var plain: [String] = []
        let formats = Self.formats.filter { f in frames.contains { $0.format == f } }
        func fs(_ f: String) -> [ChartFrame] { frames.filter { $0.format == f } }
        func followsOK(_ f: String) -> Bool { (follows(fs(f), .flat) ?? 0) > 0.7 }

        for fmt in formats {
            var line = fmt + ":"
            if !followsOK(fmt) {
                line += String(format: " doesn't follow the bracket's exposure (%.2f stops per stop): Apple evens out its brightness, so only the tone within a frame counts",
                               follows(fs(fmt), .flat) ?? 0)
            } else if let t = toneFit(fs(fmt), .flat) {
                line += String(format: " straight from %+.1f to %+.1f stops around mid grey", t.lo, t.hi)
                if let c = t.clip { line += String(format: ", clips at %+.1f", c) }
            }
            if let m = metered(frames, fmt), let p = m.patches[.flat] {
                line += String(format: "; colour vs the chart ΔE %.1f (flat)", deltaEs(p).reduce(0, +) / 24)
            }
            plain.append(line + ".")
        }
        let wfSensor = withinFrame(fs("sensor RAW"), .apparat)
        for pf in ["ProRAW", "ProRAW fast"] where formats.contains(pf) && formats.contains("sensor RAW") {
            guard let s = metered(frames, "sensor RAW"), let p = metered(frames, pf),
                  let sf = s.patches[.flat], let pfl = p.patches[.flat] else { continue }
            let d = between(pfl, sf).reduce(0, +) / 24
            let wf = withinFrame(fs(pf), .apparat)
            var line = String(format: "%@ vs sensor RAW: colour ΔE %.1f (flat)", pf, d)
            if let w = wf[0], let ws = wfSensor[0], let b = wf[4], let bs = wfSensor[4] {
                line += String(format: "; within a frame, as Apparat develops it: white %+.2f, dark grey %+.2f stops vs sensor RAW", w - ws, b - bs)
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
            out.append(String(format: "Light across the chart (%@, inside the patches): the darkest corner gets %.0f %% less light than the brightest (taken out of every patch)", k, v * 100))
        }
        out.append("")

        for fmt in formats {
            let f = fs(fmt)
            out.append("== \(fmt) (\(f.count) frames)")
            for v in Variant.allCases {
                guard let fl = follows(f, v) else { continue }
                out.append(String(format: "  follows the exposure (%@): %.2f stops per stop (1 = follows)", v.rawValue, fl))
            }
            if followsOK(fmt) {
                for v in Variant.allCases {
                    guard let t = toneFit(f, v) else { continue }
                    let clip = t.clip.map { String(format: "%+.1f", $0) } ?? "not reached"
                    let floor = t.floor.map { String(format: "%+.1f", $0) } ?? "not reached"
                    out.append(String(format: "  bracket tone %@: slope %.3f · straight ±0.1 st from %+.1f to %+.1f · top leaves the line at %@ · bottom lifts at %@",
                                      v.rawValue, t.slope, t.lo, t.hi, clip, floor))
                }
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

        // Tone within a frame: the shape each develop gives (what's left for the look after Apparat's
        // exposure anchor), the six greys in stops from the mid grey.
        out.append("== Tone within a frame (six greys, stops from mid grey; median of the frames −2 … +1 EV)")
        var cols: [(String, [Double?])] = [("chart", chartGreys().map { Optional($0) })]
        for fmt in formats {
            for v in Variant.allCases {
                let w = withinFrame(fs(fmt), v)
                if w.contains(where: { $0 != nil }) { cols.append(("\(fmt) \(v.rawValue)", w)) }
            }
        }
        out.append("grey        " + cols.map { $0.0 }.joined(separator: " | "))
        let greyNames = ["white", "neutral 8", "neutral 6.5", "neutral 5", "neutral 3.5", "black"]
        for k in 0..<6 {
            out.append(greyNames[k].padding(toLength: 12, withPad: " ", startingAt: 0)
                       + cols.map { c in c.1[k].map { String(format: "%+.2f", $0) } ?? "  –  " }.joined(separator: " | "))
        }
        out.append("")

        for pf in ["ProRAW", "ProRAW fast"] where formats.contains(pf) && formats.contains("sensor RAW") {
            guard let s = metered(frames, "sensor RAW"), let p = metered(frames, pf) else { continue }
            out.append("== \(pf) vs sensor RAW (the reference camera), at the metered exposure")
            for v in [Variant.apparat, .flat] {
                guard let sa = s.patches[v], let pa = p.patches[v] else { continue }
                let d = between(pa, sa)
                out.append(String(format: "  colour %@: ΔE2000 average %.2f, max %.2f", v.rawValue, d.reduce(0, +) / 24, d.max() ?? 0))
            }
            if let sf = s.patches[.flat], let pfl = p.patches[.flat], let m = Chart.fitMatrix(pfl, sf) {
                let d = between(pfl.map { Chart.apply(m, $0) }, sf)
                out.append(String(format: "  with a 3×3 matrix (flat → flat): ΔE2000 average %.2f, max %.2f", d.reduce(0, +) / 24, d.max() ?? 0))
                out.append(String(format: "  matrix: [%.4f %.4f %.4f; %.4f %.4f %.4f; %.4f %.4f %.4f]", m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8]))
            }
            for v in [Variant.apparat, .flat] {
                let a = withinFrame(fs(pf), v), b = withinFrame(fs("sensor RAW"), v)
                let diffs = (0..<6).map { k -> String in
                    guard let x = a[k], let y = b[k] else { return "–" }
                    return String(format: "%@ %+.2f", greyNames[k], x - y)
                }
                out.append("  within a frame, \(v.rawValue), \(pf) − sensor RAW (stops): " + diffs.joined(separator: ", "))
            }
            out.append("")
        }

        if formats.contains("sensor RAW"), followsOK("sensor RAW") {
            out.append("Bracket tone by stop, sensor RAW (relative to mid grey; each column relative to itself at 0):")
            out.append("stops   flat    apparat")
            let a = toneFit(fs("sensor RAW"), .flat), b = toneFit(fs("sensor RAW"), .apparat)
            var x = -8.0
            while x <= 5.0 {
                func s7(_ d: Double?) -> String { d.map { String(format: "%+6.2f", $0) } ?? "   –  " }
                out.append(String(format: "%+5.1f  ", x) + s7(a?.at(x)) + "  " + s7(b?.at(x)))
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
