import Foundation
import CoreImage
import UIKit

enum Target { case greyCard, chart }

/// One calibration test, as listed on the Lab's home screen.
struct LabTest: Identifiable, Hashable {
    let id: String
    let number: Int
    let title: String
    let subtitle: String
    let target: Target
    let light: String
    let need: [String]
    let setup: [String]
    let avoid: [String]

    static let all: [LabTest] = [
        LabTest(id: "chart-tungsten", number: 1, title: "Chart · tungsten",
                subtitle: "Tone and colour of sensor RAW and ProRAW, main camera, under a lamp",
                target: .chart, light: "tungsten",
                need: ["ColorChecker Classic", "Tripod", "One halogen or classic incandescent lamp, nothing else on"],
                setup: ["Put the chart against something light (a white wall or paper), so its black edge stands out.",
                        "Light it from one side at about 45°, level with the middle of the chart, at least 1 m away (closer, the light falls off across the chart). No glare on the patches.",
                        "Phone on the tripod, square to the chart, about 60–80 cm away.",
                        "The chart fills about half the frame, not reaching the edges."],
                avoid: ["LED or fluorescent light (it can flicker)", "Mixed light (lamp plus window)",
                        "Shadows or glare across the chart", "Touching the phone during the run"]),
        LabTest(id: "chart-daylight", number: 2, title: "Chart · daylight",
                subtitle: "The same in daylight: colour depends on the light",
                target: .chart, light: "daylight",
                need: ["ColorChecker Classic", "Tripod", "Steady daylight: open shade on a bright overcast day, or north-facing window light"],
                setup: ["Put the chart against something light, facing the light, without direct sun on it.",
                        "Wait for a moment when the sky is steady: no clouds passing.",
                        "Phone on the tripod, square to the chart, about 60–80 cm away.",
                        "The chart fills about half the frame, not reaching the edges."],
                avoid: ["Direct sun, moving clouds", "Coloured surfaces nearby reflecting onto the chart (a red wall, green leaves)",
                        "Touching the phone during the run"]),
        LabTest(id: "chart-auto", number: 3, title: "Chart · as Apparat shoots",
                subtitle: "ProRAW's black floor at iOS auto exposure, 0 / −1.5 / −3 EV, against sensor RAW",
                target: .chart, light: "any steady light",
                need: ["ColorChecker Classic", "Tripod", "The same steady light as test 1 or 2 (halogen, daylight, or a flicker-free LED panel)"],
                setup: ["Same setup as test 1 or 2: chart against something light, even light, no glare.",
                        "Phone on the tripod, square to the chart, about 60–80 cm away.",
                        "The chart fills about half the frame, not reaching the edges.",
                        "The run lets iOS expose by itself, like Apparat, at +1, 0, −1.5 and −3 EV, a sensor RAW and a ProRAW at each (about a minute)."],
                avoid: ["Light that changes during the run", "Touching the phone during the run"]),
        // The grey-card test (quick tone) is gone (Shai, 2026-12-20): the chart's six greys give the
        // same and more in every chart run. Its code stays (Target.greyCard) for later use.
    ]
}

/// The last result of each test (shown on the home screen).
enum TestStatus {
    static func set(_ test: LabTest, passed: Bool, line: String) {
        let f = DateFormatter(); f.dateFormat = "d MMM, HH:mm"
        UserDefaults.standard.set(["date": f.string(from: Date()), "passed": passed, "line": line], forKey: "test." + test.id)
    }
    static func get(_ test: LabTest) -> (date: String, passed: Bool, line: String)? {
        guard let d = UserDefaults.standard.dictionary(forKey: "test." + test.id),
              let date = d["date"] as? String, let passed = d["passed"] as? Bool else { return nil }
        return (date, passed, d["line"] as? String ?? "")
    }
}

/// Live checks on the camera's preview before a run may start.
final class LiveChecker: ObservableObject {
    struct Item: Identifiable { let id: String; var ok: Bool?; var detail: String }

    @Published var items: [Item] = []
    /// Chart corners in the preview, normalised (0…1, origin top left), for the overlay.
    @Published var quad: [CGPoint] = []
    @Published var flicker: Double?            // spread at 1/2000 s; nil = not tested yet
    @Published var flickerTesting = false

    let target: Target
    private var history: [[CGPoint]] = []        // last chart corners (normalised)
    private var brightness: [Double] = []        // last centre brightness (grey card)
    private let context = CIContext(options: [.cacheIntermediates: false])

    init(target: Target) {
        self.target = target
        items = target == .chart
            ? [Item(id: "found", ok: nil, detail: "Chart"), Item(id: "size", ok: nil, detail: "Size in frame"),
               Item(id: "square", ok: nil, detail: "Square to the camera"), Item(id: "even", ok: nil, detail: "Even light, no glare"),
               Item(id: "steady", ok: nil, detail: "Steady"), Item(id: "flicker", ok: nil, detail: "No flicker")]
            : [Item(id: "exposure", ok: nil, detail: "Card in the square"), Item(id: "even", ok: nil, detail: "Even light"),
               Item(id: "steady", ok: nil, detail: "Steady"), Item(id: "flicker", ok: nil, detail: "No flicker")]
    }

    /// All checks but flicker pass (the flicker test runs then).
    var readyForFlicker: Bool { items.filter { $0.id != "flicker" }.allSatisfy { $0.ok == true } }
    var allPass: Bool { items.allSatisfy { $0.ok == true } }

    /// Video queue.
    func process(_ image: CIImage) {
        var results: [String: (Bool, String)] = [:]
        var quadOut: [CGPoint] = []
        let e = image.extent
        switch target {
        case .chart:
            if let fit = Chart.find(in: image) {
                let corners = [fit.topLeft, fit.topRight, fit.bottomRight, fit.bottomLeft]
                let norm = corners.map { CGPoint(x: ($0.x - e.minX) / e.width, y: 1 - ($0.y - e.minY) / e.height) }
                quadOut = norm
                results["found"] = (true, "Chart found")
                let areaFrac = Double(polygonArea(norm))
                let margin = norm.map { min($0.x, 1 - $0.x, $0.y, 1 - $0.y) }.min() ?? 0
                if areaFrac < 0.15 { results["size"] = (false, String(format: "Chart too small (%.0f %% of the frame): move closer", areaFrac * 100)) }
                else if areaFrac > 0.65 || margin < 0.04 { results["size"] = (false, "Chart too big or at the edge: move back") }
                else { results["size"] = (true, String(format: "Size in frame: %.0f %%", areaFrac * 100)) }
                let top = Chart.dist(fit.topLeft, fit.topRight), bottom = Chart.dist(fit.bottomLeft, fit.bottomRight)
                let left = Chart.dist(fit.topLeft, fit.bottomLeft), right = Chart.dist(fit.topRight, fit.bottomRight)
                let skew = max(abs(Double(top / max(bottom, 1)) - 1), abs(Double(left / max(right, 1)) - 1))
                results["square"] = skew < 0.08 ? (true, "Square to the camera")
                                                : (false, String(format: "Tilted (%.0f %%): turn the phone or chart until they face each other", skew * 100))
                if let canon = Chart.canonical(image, fit: fit), let px = Chart.render(canon), let g = Chart.lightGradient(px, fit: fit) {
                    let loss = 1 - pow(2, -(abs(g.gx) + abs(g.gy)))
                    // Which side of the chart, as seen on screen, gets less light: the gradient in the
                    // squared-up chart turned back into the picture (y up there, so + y = top).
                    let ux = Double(fit.topRight.x - fit.topLeft.x), uy = Double(fit.topRight.y - fit.topLeft.y)
                    let vx = Double(fit.bottomLeft.x - fit.topLeft.x), vy = Double(fit.bottomLeft.y - fit.topLeft.y)
                    let lu = max(hypot(ux, uy), 1), lv = max(hypot(vx, vy), 1)
                    let Gx = g.gx * ux / lu + g.gy * vx / lv, Gy = g.gx * uy / lu + g.gy * vy / lv
                    let darker: String, brighter: String
                    if abs(Gy) >= abs(Gx) { (darker, brighter) = Gy > 0 ? ("bottom", "top") : ("top", "bottom") }
                    else { (darker, brighter) = Gx > 0 ? ("left", "right") : ("right", "left") }
                    let advice = darker == "bottom" || darker == "top"
                        ? "move the lamp further away, level with the middle of the chart"
                        : "move the lamp further away, or more in front of the chart"
                    results["even"] = loss < 0.2
                        ? (true, String(format: "Even light (%.0f %% across the chart)", loss * 100))
                        : (false, String(format: "The %@ of the chart gets %.0f %% less light than the %@: %@", darker, loss * 100, brighter, advice))
                }
                history.append(norm)
                if history.count > 5 { history.removeFirst() }
                if history.count >= 4 {
                    var move = 0.0
                    for k in 1..<history.count { for j in 0..<4 { move = max(move, Double(Chart.dist(history[k][j], history[k - 1][j]))) } }
                    results["steady"] = move < 0.006 ? (true, "Steady") : (false, "Moving: is the phone on the tripod?")
                } else {
                    results["steady"] = (false, "Checking steadiness…")
                }
            } else {
                history.removeAll()
                results["found"] = (false, "Chart not found: whole chart in view, against a light background")
            }
        case .greyCard:
            let side = min(e.width, e.height) * 0.2
            let rect = CGRect(x: e.midX - side / 2, y: e.midY - side / 2, width: side, height: side)
            let n = 30
            let small = image.cropped(to: rect)
                .transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
                .transformed(by: CGAffineTransform(scaleX: CGFloat(n) / side, y: CGFloat(n) / side))
            var px = [Float](repeating: 0, count: n * n * 4)
            context.render(small, toBitmap: &px, rowBytes: n * 16, bounds: CGRect(x: 0, y: 0, width: n, height: n), format: .RGBAf, colorSpace: nil)
            var cells = [Double](repeating: 0, count: 9)
            for y in 0..<n { for x in 0..<n {
                let i = (y * n + x) * 4
                let l = 0.2126 * Double(px[i]) + 0.7152 * Double(px[i + 1]) + 0.0722 * Double(px[i + 2])
                cells[(y * 3 / n) * 3 + (x * 3 / n)] += l / Double(n * n / 9)
            } }
            let mean = cells.reduce(0, +) / 9
            let spread = mean > 1e-6 ? ((cells.max() ?? 0) - (cells.min() ?? 0)) / mean : 1
            results["exposure"] = (mean > 0.02 && mean < 0.7) ? (true, "Card in the square")
                                                              : (false, "Not a grey card in the square? Point the square at the card")
            results["even"] = spread < 0.05 ? (true, String(format: "Even light (%.1f %%)", spread * 100))
                                            : (false, String(format: "Uneven (%.0f %%): card edge in the square, or a shadow", spread * 100))
            brightness.append(mean)
            if brightness.count > 6 { brightness.removeFirst() }
            if brightness.count >= 5, let mx = brightness.max(), let mn = brightness.min(), mx > 0 {
                results["steady"] = (mx - mn) / mx < 0.03 ? (true, "Steady") : (false, "Light or picture changing")
            } else {
                results["steady"] = (false, "Checking steadiness…")
            }
        }
        DispatchQueue.main.async {
            self.quad = quadOut
            for (k, v) in results {
                if let i = self.items.firstIndex(where: { $0.id == k }) { self.items[i].ok = v.0; self.items[i].detail = v.1 }
            }
            if self.target == .chart, results["found"]?.0 == false {
                for k in ["size", "square", "even", "steady"] {
                    if let i = self.items.firstIndex(where: { $0.id == k }) { self.items[i].ok = nil }
                }
            }
            self.updateFlickerItem()
        }
    }

    func setFlicker(_ value: Double?) {
        flicker = value
        updateFlickerItem()
    }

    private func updateFlickerItem() {
        guard let i = items.firstIndex(where: { $0.id == "flicker" }) else { return }
        if flickerTesting { items[i].ok = nil; items[i].detail = "Testing the light for flicker…"; return }
        guard let f = flicker else { items[i].ok = nil; items[i].detail = "Flicker: tested once the rest is ready"; return }
        items[i].ok = f < 0.03
        items[i].detail = f < 0.03 ? String(format: "No flicker (%.1f %%)", f * 100)
                                   : String(format: "The light flickers (%.0f %%): LED or fluorescent? Use a halogen lamp or daylight", f * 100)
    }

    private func polygonArea(_ p: [CGPoint]) -> CGFloat {
        guard p.count >= 3 else { return 0 }
        var s: CGFloat = 0
        for i in 0..<p.count { let j = (i + 1) % p.count; s += p[i].x * p[j].y - p[j].x * p[i].y }
        return abs(s) / 2
    }
}
