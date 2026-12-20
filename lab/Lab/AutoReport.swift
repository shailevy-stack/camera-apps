import Foundation

/// One frame of test 3 (as Apparat shoots): flat develop, patches with the light falloff taken out.
struct AutoFrame {
    var format: String
    var bias: Double
    var exposureTime: Double
    var iso: Double
    var baselineExposure: Double          // the DNG's own (ProRAW: how much darker the scene was than the data)
    var shadowBias: Double                // Core Image's automatic black point for this photo
    var patches: [(r: Double, g: Double, b: Double)]?
    var noBias: [(r: Double, g: Double, b: Double)]?   // the same, with shadow bias 0
}

/// Test 3's report: per exposure bias, ProRAW against the sensor RAW of the same moment.
/// ProRAW = a × sensor RAW + floor, fitted over all unclipped patch channels; the floor as a share of
/// ProRAW's mid grey (neutral 5) is what lifts its shadows. Also where the black patch and dark grey
/// end up (stops vs sensor RAW, both scaled to the same mid grey), and how much brighter iOS
/// recorded the sensor RAW (log2 a⁻¹: the extra exposure Apparat gives ProRAW in the develop).
enum AutoReport {
    typealias RGB = (r: Double, g: Double, b: Double)
    static func Y(_ c: RGB) -> Double { 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b }

    struct Pair { var bias: Double; var a: Double; var floor: Double; var floorShare: Double
                  var black: Double; var darkGrey: Double; var baseline: Double; var sensorBaseline: Double
                  var pro: AutoFrame; var sensor: AutoFrame }

    static func pairs(_ frames: [AutoFrame]) -> [Pair] {
        var out: [Pair] = []
        for p in frames where p.format == "ProRAW" {
            guard let s = frames.first(where: { $0.format == "sensor RAW" && $0.bias == p.bias }),
                  let pp = p.patches, let sp = s.patches else { continue }
            var xs: [Double] = [], ys: [Double] = []
            for k in 0..<24 where max(sp[k].r, sp[k].g, sp[k].b) < 0.6 && max(pp[k].r, pp[k].g, pp[k].b) < 0.6 {
                xs += [sp[k].r, sp[k].g, sp[k].b]; ys += [pp[k].r, pp[k].g, pp[k].b]
            }
            guard xs.count > 12 else { continue }
            let n = Double(xs.count), mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
            var sxy = 0.0, sxx = 0.0
            for i in xs.indices { sxy += (xs[i] - mx) * (ys[i] - my); sxx += (xs[i] - mx) * (xs[i] - mx) }
            let a = sxy / max(sxx, 1e-12), b = my - a * mx
            let midP = Y(pp[21]), midS = Y(sp[21])
            func rel(_ k: Int) -> Double {      // stops, ProRAW vs sensor RAW, same mid grey
                let q = Y(pp[k]) / max(midP, 1e-9), r = Y(sp[k]) / max(midS, 1e-9)
                return log2(max(q, 1e-9) / max(r, 1e-9))
            }
            out.append(Pair(bias: p.bias, a: a, floor: b, floorShare: b / max(midP, 1e-9),
                            black: rel(23), darkGrey: rel(22), baseline: p.baselineExposure,
                            sensorBaseline: s.baselineExposure, pro: p, sensor: s))
        }
        return out.sorted { $0.bias > $1.bias }
    }

    static func summary(_ frames: [AutoFrame], phone: String, light: String) -> (text: String, plain: String, passed: Bool) {
        let ps = pairs(frames)
        var t: [String] = ["Apparat Lab · test 3 · chart as Apparat shoots", phone, "Light: \(light)",
                           "iOS auto exposure, focus and white balance locked. Flat develops (no curve, no Smart HDR, baseline exposure 0).", ""]
        t.append("Per exposure bias, ProRAW against the sensor RAW shot right after it:")
        t.append("  bias   ProRAW ISO/shutter      sensor ISO/shutter      ProRAW BaselineExp  darker by   floor (% of mid grey)  dark grey  black")
        for p in ps {
            t.append(String(format: "  %+4.1f   ISO %4.0f 1/%-6.0f     ISO %4.0f 1/%-6.0f     %+5.2f (sensor %+5.2f)  %+5.2f st   %5.2f %%               %+5.2f st  %+5.2f st",
                            p.bias, p.pro.iso, 1 / max(p.pro.exposureTime, 1e-6), p.sensor.iso, 1 / max(p.sensor.exposureTime, 1e-6),
                            p.baseline, p.sensorBaseline, -log2(max(p.a, 1e-9)), p.floorShare * 100, p.darkGrey, p.black))
        }
        t.append("")
        t.append("Greys against the chart's own values (stops, each frame scaled to its mid grey; 0 = exactly the chart):")
        t.append("  format       bias   shadow bias   light grey  dark grey  black   |  shadow bias 0: dark grey  black")
        for f in frames.sorted(by: { ($0.format, -$0.bias) < ($1.format, -$1.bias) }) {
            guard let g = vsChart(f.patches) else { continue }
            var line = String(format: "  %-11@  %+4.1f   %8.4f      %+5.2f      %+5.2f     %+5.2f", f.format, f.bias, f.shadowBias, g[1], g[4], g[5])
            if let n = vsChart(f.noBias) { line += String(format: "   |                %+5.2f     %+5.2f", n[4], n[5]) }
            t.append(line)
        }
        t.append("")
        t.append("darker by: how much darker iOS recorded the ProRAW data than the sensor RAW (Apparat adds it back in the develop).")
        t.append("floor: ProRAW = a × sensor RAW + floor over all unclipped patches; the share of ProRAW's mid grey is what lifts its shadows.")
        let plain: String
        if let lo = ps.min(by: { $0.bias < $1.bias }), let hi = ps.max(by: { $0.bias < $1.bias }) {
            plain = String(format: "ProRAW floor %.1f %% of mid grey at %+.1f EV, %.1f %% at %+.1f EV; black %+.2f / %+.2f st vs sensor RAW.",
                           hi.floorShare * 100, hi.bias, lo.floorShare * 100, lo.bias, hi.black, lo.black)
        } else { plain = "No ProRAW / sensor RAW pairs measured" }
        return (t.joined(separator: "\n") + "\n", plain, ps.count >= 2)
    }

    /// The six greys (white → black) vs the chart's reference, in stops, normalised at neutral 5.
    static func vsChart(_ p: [(r: Double, g: Double, b: Double)]?) -> [Double]? {
        guard let p, p.count == 24 else { return nil }
        func refY(_ k: Int) -> Double {
            let L = ColorChecker.lab[k].L, f = (L + 16) / 116
            return L > 8 ? f * f * f : L / 903.3
        }
        let mid = Y(p[21]), refMid = refY(21)
        guard mid > 0 else { return nil }
        return (18..<24).map { k in log2(max(Y(p[k]) / mid, 1e-6) / (refY(k) / refMid)) }
    }

    static func csv(_ frames: [AutoFrame]) -> String {
        var lines = ["format,develop,bias,exposure_time,iso,baseline_exposure,shadow_bias,patch,name,R,G,B"]
        for f in frames {
            for (dev, pp) in [("flat", f.patches), ("flat shadow bias 0", f.noBias)] {
                guard let p = pp else { continue }
                for i in 0..<p.count {
                    lines.append(String(format: "%@,%@,%.1f,%.6f,%.0f,%.4f,%.5f,%d,%@,%.6f,%.6f,%.6f", f.format, dev, f.bias, f.exposureTime, f.iso,
                                        f.baselineExposure, f.shadowBias, i + 1, ColorChecker.names[i], p[i].r, p[i].g, p[i].b))
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
