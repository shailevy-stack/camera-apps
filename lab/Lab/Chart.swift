import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Vision

/// The Calibrite ColorChecker Classic (21.6 × 27.9 cm, 4 × 6 patches on a black card).
enum ColorChecker {
    static let names = ["dark skin", "light skin", "blue sky", "foliage", "blue flower", "bluish green",
                        "orange", "purplish blue", "moderate red", "purple", "yellow green", "orange yellow",
                        "blue", "green", "red", "yellow", "magenta", "cyan",
                        "white 9.5", "neutral 8", "neutral 6.5", "neutral 5", "neutral 3.5", "black 2"]
    /// Reference CIE L*a*b* (D50), formulation after November 2014, row by row from the top left.
    static let lab: [(L: Double, a: Double, b: Double)] = [
        (37.54, 14.37, 14.92), (64.66, 19.27, 17.50), (49.32, -3.82, -22.54), (43.46, -12.74, 22.72),
        (54.94, 9.61, -24.79), (70.48, -32.26, -0.37), (62.73, 35.83, 56.50), (39.43, 10.75, -45.17),
        (50.57, 48.64, 16.67), (30.10, 22.54, -20.87), (71.77, -24.13, 58.19), (71.51, 18.24, 67.37),
        (28.37, 15.42, -49.80), (54.38, -39.72, 32.27), (42.43, 51.05, 28.62), (81.80, 2.67, 80.41),
        (50.63, 51.28, -14.12), (49.57, -29.71, -28.32), (95.19, -1.03, 2.93), (81.29, -0.57, 0.44),
        (66.89, -0.75, -0.06), (50.76, -0.13, 0.14), (35.63, -0.46, -0.48), (20.64, 0.07, -0.46)]
    /// The six neutrals (bottom row) and the mid grey.
    static let neutrals = Array(18...23)
    static let midGrey = 21
    /// Reference luminance (Y, 0…1) of a patch.
    static func refY(_ i: Int) -> Double {
        let L = lab[i].L
        return L > 8 ? pow((L + 16) / 116, 3) : L / 903.3
    }
    /// Short side ÷ long side of the card.
    static let aspect = 21.6 / 27.9
    /// Canonical, squared-up size the chart is warped to.
    static let width = 900, height = 697
}

/// Where the chart is in an image, and its 24 patch boxes in the squared-up chart.
struct ChartFit {
    /// Corners in the image's own coordinates (Core Image: origin bottom left), ordered so the long
    /// side is horizontal: topLeft → topRight is the long side.
    var topLeft: CGPoint, topRight: CGPoint, bottomRight: CGPoint, bottomLeft: CGPoint
    /// Patch sample boxes in the canonical chart (origin top left), index 0 … 23 in chart order.
    var boxes: [CGRect]
    /// The gaps' crossing points between patches (black card), for the evenness check.
    var gapPoints: [CGPoint]
    var gridScore: Double
}

enum Chart {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    // MARK: Find

    /// Finds the chart in an image: the card's rectangle, then the patch grid, then which way up it
    /// is (the neutral row: low colour, white → black). Nil when it isn't recognised.
    static func find(in image: CIImage) -> ChartFit? {
        let e = image.extent
        guard e.width > 16, e.height > 16 else { return nil }
        let scale = min(1, 1000 / max(e.width, e.height))
        let small = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let req = VNDetectRectanglesRequest()
        req.minimumAspectRatio = 0.62
        req.maximumAspectRatio = 0.9
        req.minimumSize = 0.15
        req.quadratureTolerance = 25
        req.minimumConfidence = 0.4
        req.maximumObservations = 8
        let handler = VNImageRequestHandler(ciImage: small, options: [:])
        guard (try? handler.perform([req])) != nil, let results = req.results, !results.isEmpty else { return nil }
        let sw = small.extent.width, sh = small.extent.height
        func pt(_ p: CGPoint) -> CGPoint { CGPoint(x: e.minX + p.x * sw / scale, y: e.minY + p.y * sh / scale) }
        // Largest candidates first; the first one whose grid and neutral row check out wins.
        let sorted = results.sorted { area($0) > area($1) }
        for obs in sorted.prefix(4) {
            var tl = pt(obs.topLeft), tr = pt(obs.topRight), br = pt(obs.bottomRight), bl = pt(obs.bottomLeft)
            if dist(tl, bl) > dist(tl, tr) {            // standing upright: turn so the long side is on top
                (tl, tr, br, bl) = (bl, tl, tr, br)
            }
            let ratio = min(dist(tl, tr), dist(tl, bl)) / max(dist(tl, tr), dist(tl, bl), 1)
            guard abs(Double(ratio) - ColorChecker.aspect) < 0.12 else { continue }
            for flipped in [false, true] {
                let c = flipped ? (tr: bl, tl: br, br: tl, bl: tr) : (tr: tr, tl: tl, br: br, bl: bl)
                guard let canon = canonical(image, tl: c.tl, tr: c.tr, br: c.br, bl: c.bl),
                      let px = render(canon) else { continue }
                guard let grid = fitGrid(px) else { continue }
                if neutralRowOK(px, boxes: grid.boxes) {
                    return ChartFit(topLeft: c.tl, topRight: c.tr, bottomRight: c.br, bottomLeft: c.bl,
                                    boxes: grid.boxes, gapPoints: grid.gaps, gridScore: grid.score)
                }
            }
        }
        return nil
    }

    private static func area(_ o: VNRectangleObservation) -> CGFloat {
        let w = dist(o.topLeft, o.topRight), h = dist(o.topLeft, o.bottomLeft)
        return w * h
    }
    static func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    /// The chart squared up to the canonical size, origin at (0, 0).
    static func canonical(_ image: CIImage, tl: CGPoint, tr: CGPoint, br: CGPoint, bl: CGPoint) -> CIImage? {
        let f = CIFilter.perspectiveCorrection()
        f.inputImage = image
        f.topLeft = tl; f.topRight = tr; f.bottomRight = br; f.bottomLeft = bl
        guard let out = f.outputImage else { return nil }
        let oe = out.extent
        guard oe.width > 4, oe.height > 4 else { return nil }
        let sx = CGFloat(ColorChecker.width) / oe.width, sy = CGFloat(ColorChecker.height) / oe.height
        return out.transformed(by: CGAffineTransform(translationX: -oe.minX, y: -oe.minY))
                  .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                  .cropped(to: CGRect(x: 0, y: 0, width: ColorChecker.width, height: ColorChecker.height))
    }

    static func canonical(_ image: CIImage, fit: ChartFit) -> CIImage? {
        canonical(image, tl: fit.topLeft, tr: fit.topRight, br: fit.bottomRight, bl: fit.bottomLeft)
    }

    /// RGBA Float32 of a canonical chart, rows from the TOP (row 0 = top of the chart).
    struct Pixels { var data: [Float]; var w: Int; var h: Int
        func rgb(_ x: Int, _ y: Int) -> (Double, Double, Double) {
            let i = (y * w + x) * 4
            return (Double(data[i]), Double(data[i + 1]), Double(data[i + 2]))
        }
        func lum(_ x: Int, _ y: Int) -> Double {
            let c = rgb(x, y); return 0.2126 * c.0 + 0.7152 * c.1 + 0.0722 * c.2
        }
        /// Mean over a box (top-left origin).
        func mean(_ r: CGRect) -> (r: Double, g: Double, b: Double, n: Int) {
            let x0 = max(0, Int(r.minX)), x1 = min(w, Int(r.maxX)), y0 = max(0, Int(r.minY)), y1 = min(h, Int(r.maxY))
            var sr = 0.0, sg = 0.0, sb = 0.0, n = 0
            if x1 > x0 && y1 > y0 {
                for y in y0..<y1 { for x in x0..<x1 { let c = rgb(x, y); sr += c.0; sg += c.1; sb += c.2; n += 1 } }
            }
            let d = Double(max(n, 1))
            return (sr / d, sg / d, sb / d, n)
        }
    }

    static func render(_ canon: CIImage) -> Pixels? {
        let w = ColorChecker.width, h = ColorChecker.height
        var px = [Float](repeating: 0, count: w * h * 4)
        context.render(canon, toBitmap: &px, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                       format: .RGBAf, colorSpace: nil)
        // Core Image's rows start at the bottom: flip so row 0 is the top of the chart.
        var flipped = [Float](repeating: 0, count: px.count)
        let row = w * 4
        for y in 0..<h {
            let src = (h - 1 - y) * row
            flipped.replaceSubrange((y * row)..<((y + 1) * row), with: px[src..<(src + row)])
        }
        return Pixels(data: flipped, w: w, h: h)
    }

    /// Patch grid from the brightness profiles: patches bright, the black gaps between them dark.
    private static func fitGrid(_ px: Pixels) -> (boxes: [CGRect], gaps: [CGPoint], score: Double)? {
        var colProf = [Double](repeating: 0, count: px.w), rowProf = [Double](repeating: 0, count: px.h)
        for y in 0..<px.h { for x in 0..<px.w { let l = px.lum(x, y); colProf[x] += l; rowProf[y] += l } }
        colProf = colProf.map { $0 / Double(px.h) }
        rowProf = rowProf.map { $0 / Double(px.w) }
        guard let cols = fit1D(colProf, n: 6, pitch: 0.13...0.19, start: 0.0...0.10),
              let rows = fit1D(rowProf, n: 4, pitch: 0.19...0.27, start: 0.0...0.14) else { return nil }
        var boxes: [CGRect] = []
        for r in 0..<4 {
            for c in 0..<6 {
                let x = cols.start + Double(c) * cols.pitch, y = rows.start + Double(r) * rows.pitch
                // Centre half of each patch, away from its edges.
                boxes.append(CGRect(x: x + cols.cell * 0.25, y: y + rows.cell * 0.25, width: cols.cell * 0.5, height: rows.cell * 0.5))
            }
        }
        var gaps: [CGPoint] = []
        for r in 1..<4 {
            for c in 1..<6 {
                let gx = cols.start + Double(c) * cols.pitch - (cols.pitch - cols.cell) / 2
                let gy = rows.start + Double(r) * rows.pitch - (rows.pitch - rows.cell) / 2
                gaps.append(CGPoint(x: gx, y: gy))
            }
        }
        return (boxes, gaps, min(cols.score, rows.score))
    }

    private static func fit1D(_ prof: [Double], n: Int, pitch: ClosedRange<Double>, start: ClosedRange<Double>)
        -> (start: Double, pitch: Double, cell: Double, score: Double)? {
        let L = prof.count
        var cs = [Double](repeating: 0, count: L + 1)
        for i in 0..<L { cs[i + 1] = cs[i] + prof[i] }
        func mean(_ a: Double, _ b: Double) -> Double {
            let ia = max(0, Int(a)), ib = min(L, Int(b))
            return ib > ia ? (cs[ib] - cs[ia]) / Double(ib - ia) : 0
        }
        var best: (Double, Double, Double, Double)? = nil
        var p = pitch.lowerBound * Double(L)
        while p <= pitch.upperBound * Double(L) {
            let cell = 0.86 * p
            var s = start.lowerBound * Double(L)
            while s <= start.upperBound * Double(L) {
                if s + Double(n - 1) * p + cell > Double(L) { break }
                var inc = 0.0, gap = 0.0
                for k in 0..<n { inc += mean(s + Double(k) * p, s + Double(k) * p + cell) }
                for k in 0..<(n - 1) { gap += mean(s + Double(k) * p + cell, s + Double(k + 1) * p) }
                let score = inc / Double(n) - gap / Double(n - 1)
                if best == nil || score > best!.3 { best = (s, p, cell, score) }
                s += 1
            }
            p += 1
        }
        guard let b = best, b.3 > 0.02 else { return nil }
        return (b.0, b.1, b.2, b.3)
    }

    /// Bottom row: little colour, brightness falling from white to black.
    private static func neutralRowOK(_ px: Pixels, boxes: [CGRect]) -> Bool {
        var lums: [Double] = [], chromas: [Double] = []
        for i in ColorChecker.neutrals {
            let m = px.mean(boxes[i])
            let mx = max(m.r, m.g, m.b), mn = min(m.r, m.g, m.b)
            lums.append(0.2126 * m.r + 0.7152 * m.g + 0.0722 * m.b)
            chromas.append(mx > 1e-6 ? (mx - mn) / mx : 0)
        }
        var falling = 0
        for k in 1..<lums.count where lums[k] < lums[k - 1] { falling += 1 }
        let neutralEnough = (chromas.prefix(5).max() ?? 1) < 0.45
        return falling >= 5 && neutralEnough && lums[0] > lums[5] * 4
    }

    // MARK: Measure

    struct PatchValues { var rgb: [(r: Double, g: Double, b: Double)] }

    /// Mean linear RGB of the 24 patches.
    static func patches(_ image: CIImage, fit: ChartFit) -> PatchValues? {
        guard let canon = canonical(image, fit: fit), let px = render(canon) else { return nil }
        return PatchValues(rgb: fit.boxes.map { let m = px.mean($0); return (m.r, m.g, m.b) })
    }

    /// Light evenness across the card from the black gaps (the same material everywhere): the spread
    /// between the 10th and 90th percentile ÷ the median. Glare also shows here.
    static func evenness(_ px: Pixels, fit: ChartFit) -> Double {
        let r = 4.0
        let vals = fit.gapPoints.map { p -> Double in
            let m = px.mean(CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
            return 0.2126 * m.r + 0.7152 * m.g + 0.0722 * m.b
        }.sorted()
        guard vals.count >= 5 else { return 1 }
        let lo = vals[vals.count / 10], hi = vals[(vals.count * 9) / 10], med = vals[vals.count / 2]
        return med > 1e-6 ? (hi - lo) / med : 1
    }

    // MARK: Colour

    /// Linear sRGB (D65, Core Image's working space) → CIE L*a*b* (D50).
    static func lab(_ c: (r: Double, g: Double, b: Double)) -> (L: Double, a: Double, b: Double) {
        let X = 0.4124564 * c.r + 0.3575761 * c.g + 0.1804375 * c.b
        let Y = 0.2126729 * c.r + 0.7151522 * c.g + 0.0721750 * c.b
        let Z = 0.0193339 * c.r + 0.1191920 * c.g + 0.9503041 * c.b
        let X5 = 1.0478112 * X + 0.0228866 * Y - 0.0501270 * Z     // Bradford D65 → D50
        let Y5 = 0.0295424 * X + 0.9904844 * Y - 0.0170491 * Z
        let Z5 = -0.0092345 * X + 0.0150436 * Y + 0.7521316 * Z
        func f(_ t: Double) -> Double { t > 0.008856 ? cbrt(t) : 7.787 * t + 16.0 / 116.0 }
        let fx = f(X5 / 0.96422), fy = f(Y5 / 1.0), fz = f(Z5 / 0.82521)
        return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    /// Balanced on the mid grey (neutral 5: R = G = B) and scaled to its reference brightness, so a
    /// source's colour is compared and not its exposure or white balance.
    static func normalised(_ v: [(r: Double, g: Double, b: Double)]) -> [(r: Double, g: Double, b: Double)] {
        let m = v[ColorChecker.midGrey]
        guard m.r > 1e-9, m.g > 1e-9, m.b > 1e-9 else { return v }
        let gr = m.g / m.r, gb = m.g / m.b
        let balanced = v.map { (r: $0.r * gr, g: $0.g, b: $0.b * gb) }
        let mb = balanced[ColorChecker.midGrey]
        let y = 0.2126 * mb.r + 0.7152 * mb.g + 0.0722 * mb.b
        let k = ColorChecker.refY(ColorChecker.midGrey) / max(y, 1e-9)
        return balanced.map { (r: $0.r * k, g: $0.g * k, b: $0.b * k) }
    }

    /// CIE ΔE 2000.
    static func deltaE(_ p: (L: Double, a: Double, b: Double), _ q: (L: Double, a: Double, b: Double)) -> Double {
        let rad = Double.pi / 180
        let C1 = hypot(p.a, p.b), C2 = hypot(q.a, q.b), Cb = (C1 + C2) / 2
        let Cb7 = pow(Cb, 7), G = 0.5 * (1 - sqrt(Cb7 / (Cb7 + pow(25, 7))))
        let a1 = (1 + G) * p.a, a2 = (1 + G) * q.a
        let C1p = hypot(a1, p.b), C2p = hypot(a2, q.b)
        func hue(_ b: Double, _ a: Double) -> Double {
            if a == 0 && b == 0 { return 0 }
            let h = atan2(b, a) / rad
            return h < 0 ? h + 360 : h
        }
        let h1 = hue(p.b, a1), h2 = hue(q.b, a2)
        let dL = q.L - p.L, dC = C2p - C1p
        var dh = 0.0
        if C1p * C2p != 0 {
            dh = h2 - h1
            if dh > 180 { dh -= 360 } else if dh < -180 { dh += 360 }
        }
        let dH = 2 * sqrt(C1p * C2p) * sin(dh / 2 * rad)
        let Lb = (p.L + q.L) / 2, Cbp = (C1p + C2p) / 2
        var hb = h1 + h2
        if C1p * C2p != 0 {
            if abs(h1 - h2) > 180 { hb = (h1 + h2 < 360) ? (h1 + h2 + 360) / 2 : (h1 + h2 - 360) / 2 }
            else { hb = (h1 + h2) / 2 }
        }
        let T = 1 - 0.17 * cos((hb - 30) * rad) + 0.24 * cos(2 * hb * rad) + 0.32 * cos((3 * hb + 6) * rad) - 0.20 * cos((4 * hb - 63) * rad)
        let dTheta = 30 * exp(-pow((hb - 275) / 25, 2))
        let Cbp7 = pow(Cbp, 7)
        let Rc = 2 * sqrt(Cbp7 / (Cbp7 + pow(25, 7)))
        let Lm = (Lb - 50) * (Lb - 50)
        let Sl = 1 + 0.015 * Lm / sqrt(20 + Lm), Sc = 1 + 0.045 * Cbp, Sh = 1 + 0.015 * Cbp * T
        let Rt = -sin(2 * dTheta * rad) * Rc
        let tl = dL / Sl, tc = dC / Sc, th = dH / Sh
        return sqrt(tl * tl + tc * tc + th * th + Rt * tc * th)
    }

    /// Least-squares 3 × 3 matrix M with source · M ≈ target (rows = patches). Row-major result.
    static func fitMatrix(_ src: [(r: Double, g: Double, b: Double)], _ dst: [(r: Double, g: Double, b: Double)]) -> [Double]? {
        var ata = [Double](repeating: 0, count: 9), atb = [Double](repeating: 0, count: 9)
        for (s, d) in zip(src, dst) {
            let a = [s.r, s.g, s.b], b = [d.r, d.g, d.b]
            for i in 0..<3 { for j in 0..<3 { ata[i * 3 + j] += a[i] * a[j]; atb[i * 3 + j] += a[i] * b[j] } }
        }
        guard let inv = invert3(ata) else { return nil }
        var m = [Double](repeating: 0, count: 9)
        for i in 0..<3 { for j in 0..<3 { var s = 0.0; for k in 0..<3 { s += inv[i * 3 + k] * atb[k * 3 + j] }; m[i * 3 + j] = s } }
        return m
    }

    static func apply(_ m: [Double], _ c: (r: Double, g: Double, b: Double)) -> (r: Double, g: Double, b: Double) {
        (c.r * m[0] + c.g * m[3] + c.b * m[6], c.r * m[1] + c.g * m[4] + c.b * m[7], c.r * m[2] + c.g * m[5] + c.b * m[8])
    }

    private static func invert3(_ m: [Double]) -> [Double]? {
        let a = m[0], b = m[1], c = m[2], d = m[3], e = m[4], f = m[5], g = m[6], h = m[7], i = m[8]
        let A = e * i - f * h, B = -(d * i - f * g), C = d * h - e * g
        let det = a * A + b * B + c * C
        guard abs(det) > 1e-15 else { return nil }
        let D = -(b * i - c * h), E = a * i - c * g, F = -(a * h - b * g)
        let G = b * f - c * e, H = -(a * f - c * d), I = a * e - b * d
        return [A / det, D / det, G / det, B / det, E / det, H / det, C / det, F / det, I / det]
    }
}
