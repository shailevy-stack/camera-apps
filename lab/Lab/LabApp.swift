import SwiftUI
import AVFoundation
import UIKit
import ImageIO

@main
struct LabApp: App {
    @StateObject private var camera = CameraEngine()
    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(camera)
                .preferredColorScheme(.dark)
                .onAppear { camera.start() }
        }
    }
}

// MARK: - Runs

/// The reference photo taken at START: the chart found and checked before the bracket runs.
struct Reference {
    var folder: URL
    var metered: Double            // seconds at base ISO
    var iso: Float
    var flicker: Double?
    var corners: [CGPoint]?        // chart corners as fractions of the image (y up)
    var fit: ChartFit?
    var gradient: (gx: Double, gy: Double)?
    var note: String
    var lines: [String]
    var ok: Bool
    var photo: UIImage?
    var squared: UIImage?
}

/// A test: START takes one reference photo and analyses it (chart, light, exposure, flicker); "Run
/// test" then shoots the bracket on the main camera (sensor RAW, then ProRAW) with the chart's position
/// from the reference photo, and measures. Saved in the app's folder (Files › On My iPhone ›
/// Apparat Lab › Run …): summary.txt, results.csv, the chart pictures, DNG/.
@MainActor
final class BracketRun: ObservableObject {
    enum Phase { case setup, analysing, reference, running, done }
    @Published var phase: Phase = .setup
    @Published var progress = ""
    @Published var ref: Reference?
    @Published var summary: String?
    @Published var plain: String?
    @Published var runFolder: URL?
    @Published var keepDNGs = true

    /// −6 … +4 stops from the metered exposure, in half stops.
    static let evs: [Double] = stride(from: -6.0, through: 4.0, by: 0.5).map { $0 }

    private struct Shot { var format: String; var ev: Double; var duration: Double; var url: URL }

    // MARK: Reference

    func takeReference(_ test: LabTest, camera: CameraEngine) {
        guard phase == .setup || phase == .reference || phase == .done else { return }
        phase = .analysing
        discardUnusedReference()
        summary = nil; plain = nil; runFolder = nil; ref = nil
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            do {
                ref = try await reference(test, camera)
                phase = .reference
            } catch {
                progress = "Stopped: \(error.localizedDescription)"
                camera.unlock()
                phase = .setup
            }
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    /// A reference photo that wasn't run: its folder goes (2026-12-20: every START left one behind).
    private func discardUnusedReference() {
        guard let r = ref else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: r.folder.appendingPathComponent("results.csv").path) { try? fm.removeItem(at: r.folder) }
    }

    func back(camera: CameraEngine) {
        camera.unlock()
        discardUnusedReference()
        ref = nil
        phase = .setup
    }

    private func reference(_ test: LabTest, _ camera: CameraEngine) async throws -> Reference {
        let fm = FileManager.default
        let stamp: String = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH.mm.ss"; return f.string(from: Date()) }()
        let folder = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Run \(stamp) \(test.id)", isDirectory: true)
        try fm.createDirectory(at: folder.appendingPathComponent("DNG", isDirectory: true), withIntermediateDirectories: true)

        progress = "Hands off: starting in 2 s"
        try await Task.sleep(nanoseconds: 2_000_000_000)
        progress = "Testing the light for flicker…"
        let flicker = await camera.flickerTest()
        progress = "Metering and locking focus, white balance, exposure…"
        let metered = try await camera.meterAndLock()
        let iso = camera.minISO
        try await camera.setExposure(duration: min(max(metered, camera.minDuration), camera.maxDuration), iso: iso)
        try await Task.sleep(nanoseconds: 300_000_000 + UInt64(metered * 2e9))
        progress = "Reference photo…"
        let pro = !camera.bayerAvailable
        await camera.setProRAW(pro)
        let data = try await camera.captureRAW(proRAW: pro)
        try data.write(to: folder.appendingPathComponent("DNG/Reference.dng"))
        progress = "Looking at the reference photo…"

        let analysed = await Task.detached(priority: .userInitiated) { () -> (FindResultBox, CGImage?, (gx: Double, gy: Double)?, [Double]?, CGRect) in
            guard let img = Measure.develop(data, variant: .apparat, longSide: 1600) else { return (FindResultBox(nil, "couldn't develop the photo", nil), nil, nil, nil, .zero) }
            let r = Chart.find(in: img, hint: nil, debug: true)
            guard let fit = r.fit else { return (FindResultBox(nil, r.note, r.debug), nil, nil, nil, img.extent) }
            let px = Chart.canonical(img, fit: fit).flatMap(Chart.render)
            let g = px.flatMap { Chart.lightGradient($0, fit: fit) }
            let flat = Measure.develop(data, variant: .flat, longSide: 1600).flatMap { Chart.patches($0, fit: fit) }
            let maxes = flat.map { $0.rgb.map { max($0.r, $0.g, $0.b) } }
            return (FindResultBox(fit, r.note, r.debug), Chart.debugChart(img, fit: fit), g, maxes, img.extent)
        }.value
        let found = analysed.0
        var lines: [String] = []
        var ok = true
        if found.fit != nil {
            lines.append("✓ Chart found (\(found.note))")
        } else {
            lines.append("✗ Chart not found: \(found.note). Is the whole chart in view, sharp, and not covered?")
            ok = false
        }
        if let f = flicker {
            lines.append(f < 0.03 ? String(format: "✓ No flicker (%.1f %%)", f * 100)
                                  : String(format: "✗ The light flickers (%.0f %%): LED or fluorescent? Halogen or daylight gives clean results", f * 100))
            if f >= 0.03 { ok = false }
        }
        if let g = analysed.2 {
            let loss = 1 - pow(2, -(abs(g.gx) + abs(g.gy)))
            let side = Self.darkerSide(g, fit: found.fit)
            if loss < 0.1 { lines.append(String(format: "✓ Even light (%.0f %% across the chart)", loss * 100)) }
            else if loss < 0.5 { lines.append(String(format: "✓ Light: the %@ of the chart gets %.0f %% less light. Corrected in the results.", side, loss * 100)) }
            else { lines.append(String(format: "! Light: the %@ of the chart gets %.0f %% less light. Corrected, but better: lamp further away, level with the chart's middle.", side, loss * 100)) }
        }
        if let m = analysed.3 {
            let white = m[18], top = m.max() ?? 0
            if top >= 0.98 { lines.append("! Something on the chart is clipped at the metered exposure (glare?)"); ok = false }
            else { lines.append(String(format: "✓ Exposure: white patch at %.0f %% of clipping", white / 0.98 * 100)) }
        }
        let photo = found.debug.map { UIImage(cgImage: $0) }
        let squared = analysed.1.map { UIImage(cgImage: $0) }
        if let p = found.debug { Self.writeJPEG(p, folder.appendingPathComponent("reference chart.jpg")) }
        if let q = analysed.1 { Self.writeJPEG(q, folder.appendingPathComponent("reference squared.jpg")) }
        let corners = found.fit.map { $0.normalised(in: analysed.4) }
        progress = ok ? "Reference checked. Run the test, or go back to adjust." : "Something needs fixing first (see above), or run anyway."
        return Reference(folder: folder, metered: metered, iso: iso, flicker: flicker, corners: corners, fit: found.fit,
                         gradient: analysed.2, note: found.note, lines: lines, ok: ok, photo: photo, squared: squared)
    }

    /// Which side of the chart, as seen in the photo, gets less light.
    nonisolated static func darkerSide(_ g: (gx: Double, gy: Double), fit: ChartFit?) -> String {
        guard let fit else { return "one side" }
        let ux = Double(fit.topRight.x - fit.topLeft.x), uy = Double(fit.topRight.y - fit.topLeft.y)
        let vx = Double(fit.bottomLeft.x - fit.topLeft.x), vy = Double(fit.bottomLeft.y - fit.topLeft.y)
        let lu = max(hypot(ux, uy), 1), lv = max(hypot(vx, vy), 1)
        let Gx = g.gx * ux / lu + g.gy * vx / lv, Gy = g.gx * uy / lu + g.gy * vy / lv
        if abs(Gy) >= abs(Gx) { return Gy > 0 ? "bottom" : "top" }
        return Gx > 0 ? "left" : "right"
    }

    // MARK: The bracket

    func runTest(_ test: LabTest, camera: CameraEngine) {
        guard phase == .reference, let ref else { return }
        phase = .running
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            defer {
                UIApplication.shared.isIdleTimerDisabled = false
                camera.unlock()
            }
            do {
                try await run(test, camera, ref)
                phase = .done
            } catch {
                progress = "Stopped: \(error.localizedDescription)"
                TestStatus.set(test, passed: false, line: "Stopped: \(error.localizedDescription)")
                phase = .done
            }
        }
    }

    private func run(_ test: LabTest, _ camera: CameraEngine, _ ref: Reference) async throws {
        if test.id == "chart-auto" { try await runAuto(test, camera, ref); return }
        let fm = FileManager.default
        let folder = ref.folder
        let dngFolder = folder.appendingPathComponent("DNG", isDirectory: true)
        let metered = ref.metered, iso = ref.iso
        let note = String(format: "Metered: %.5f s at ISO %.0f (base). Bracket −6 … +4 EV in half stops by shutter time. Light: %@.",
                          metered, iso, test.light)

        // sensor RAW; ProRAW as Apparat shoots it; ProRAW at the fastest quality (maybe one unmerged frame).
        var formats: [(pro: Bool, fast: Bool)] = []
        if camera.bayerAvailable { formats.append((false, false)) }
        if camera.proRAWAvailable { formats.append((true, false)); formats.append((true, true)) }
        var shots: [Shot] = []
        let total = formats.count * Self.evs.count
        var n = 0
        for (pro, fast) in formats {
            let name = pro ? (fast ? "ProRAW fast" : "ProRAW") : "sensor RAW"
            await camera.setProRAW(pro)
            try await Task.sleep(nanoseconds: 500_000_000)
            var last = -1.0
            for ev in Self.evs {
                n += 1
                let duration = min(max(metered * pow(2, ev), camera.minDuration), camera.maxDuration)
                if abs(duration - last) < duration * 0.01 { continue }      // beyond the shutter's range
                last = duration
                progress = String(format: "Shooting · %@ %+.1f EV · %d of %d · hands off", name, ev, n, total)
                try await camera.setExposure(duration: duration, iso: iso)
                try await Task.sleep(nanoseconds: 250_000_000 + UInt64(duration * 2e9))
                let data = try await camera.captureRAW(proRAW: pro, fast: fast)
                let url = dngFolder.appendingPathComponent(String(format: "%@ %+05.1f EV.dng", pro ? (fast ? "ProRAWfast" : "ProRAW") : "SensorRAW", ev))
                try data.write(to: url)
                shots.append(Shot(format: name, ev: ev, duration: duration, url: url))
            }
        }
        await camera.setProRAW(false)
        camera.unlock()
        progress = "Shooting done. Measuring…"

        let phone = "Phone: \(Self.model()) · iOS \(UIDevice.current.systemVersion) · main camera"
        let text: String, line: String, passed: Bool, csv: String
        switch test.target {
        case .greyCard:
            var frames: [Frame] = []
            for (i, s) in shots.enumerated() {
                progress = "Measuring frame \(i + 1) of \(shots.count)"
                frames.append(await Task.detached(priority: .userInitiated) { Self.greyFrame(s.url, s.format, s.ev, s.duration, metered, iso) }.value)
            }
            text = Measure.summary(frames, phone: phone, note: note)
            line = Measure.plain(frames) ?? "No result"
            passed = Measure.fit(frames.filter { $0.format == "sensor RAW" }, variant: .flat) != nil
            csv = Measure.csv(frames)
        case .chart:
            guard let fit = ref.fit, let corners = ref.corners else {
                throw NSError(domain: "Lab", code: 1, userInfo: [NSLocalizedDescriptionKey: "No chart in the reference photo"])
            }
            let light = ref.gradient.map { fit.lightAtPatches($0) } ?? [Double](repeating: 0, count: 24)
            var frames: [ChartFrame] = []
            for fmt in ChartReport.formats {
                let fs = shots.filter { $0.format == fmt }
                for (i, s) in fs.enumerated() {
                    progress = "Measuring \(fmt) · frame \(i + 1) of \(fs.count)"
                    frames.append(await Task.detached(priority: .userInitiated) {
                        Self.chartFrame(s.url, s.format, s.ev, s.duration, metered, iso, fit, corners, light)
                    }.value)
                }
            }
            var evenness: [String: Double] = [:]
            if let g = ref.gradient { evenness["reference"] = 1 - pow(2, -(abs(g.gx) + abs(g.gy))) }
            let r = ChartReport.summary(frames, phone: phone, note: note, light: test.light, evenness: evenness)
            let lightNote = ref.gradient.map { g in
                String(format: "Light falloff measured on the reference photo (%@ darker) and taken out of every patch.",
                       Self.darkerSide(g, fit: fit))
            } ?? "Light falloff not measured."
            text = "Reference photo: chart \(ref.note).\n\(lightNote)\n\n" + r.text
            line = r.plain
            passed = r.passed
            csv = ChartReport.csv(frames)
        }
        try csv.write(to: folder.appendingPathComponent("results.csv"), atomically: true, encoding: .utf8)
        try text.write(to: folder.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
        if !keepDNGs { try? fm.removeItem(at: dngFolder) }
        summary = text
        plain = line
        runFolder = folder
        TestStatus.set(test, passed: passed, line: line)
        progress = "Done. Saved in Files › On My iPhone › Apparat Lab › \(folder.lastPathComponent)"
    }

    // MARK: Measure a saved run again (2026-12-20)

    /// The newest run of this test that has its DNGs and a result.
    static func lastRun(_ test: LabTest) -> URL? {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let runs = ((try? fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("Run ") && $0.lastPathComponent.hasSuffix(test.id) }
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("DNG/Reference.dng").path)
                   && fm.fileExists(atPath: $0.appendingPathComponent("results.csv").path) }
        return runs.sorted { $0.lastPathComponent > $1.lastPathComponent }.first
    }

    /// Test 3 measured again from a saved run's DNGs, with this build's measurements: the chart found
    /// again in the reference photo. Writes "summary (measured again).txt" and "results (measured again).csv".
    func remeasure(_ test: LabTest) {
        guard phase == .setup || phase == .done, let folder = Self.lastRun(test) else { return }
        phase = .running
        progress = "Measuring \(folder.lastPathComponent) again…"
        Task {
            do {
                let refData = try Data(contentsOf: folder.appendingPathComponent("DNG/Reference.dng"))
                let found = await Task.detached(priority: .userInitiated) { () -> (ChartFit, [CGPoint], (gx: Double, gy: Double)?, String)? in
                    guard let img = Measure.develop(refData, variant: .apparat, longSide: 1600) else { return nil }
                    let r = Chart.find(in: img, hint: nil, debug: false)
                    guard let fit = r.fit else { return nil }
                    let g = Chart.canonical(img, fit: fit).flatMap(Chart.render).flatMap { Chart.lightGradient($0, fit: fit) }
                    return (fit, fit.normalised(in: img.extent), g, r.note)
                }.value
                guard let f = found else {
                    throw NSError(domain: "Lab", code: 2, userInfo: [NSLocalizedDescriptionKey: "Chart not found in that run's reference photo"])
                }
                let (fit, corners, gradient, note) = f
                let light = gradient.map { fit.lightAtPatches($0) } ?? [Double](repeating: 0, count: 24)
                let fm = FileManager.default
                let dngs = ((try? fm.contentsOfDirectory(at: folder.appendingPathComponent("DNG"), includingPropertiesForKeys: nil)) ?? [])
                    .filter { $0.pathExtension.lowercased() == "dng" && $0.lastPathComponent.contains(" bias ") }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                var frames: [AutoFrame] = []
                for (i, url) in dngs.enumerated() {
                    let name = url.deletingPathExtension().lastPathComponent        // "ProRAW bias -1.5"
                    let format = name.hasPrefix("ProRAW") ? "ProRAW" : "sensor RAW"
                    let bias = Float(name.components(separatedBy: " bias ").last ?? "0") ?? 0
                    progress = "Measuring frame \(i + 1) of \(dngs.count) again"
                    frames.append(await Task.detached(priority: .userInitiated) {
                        Self.autoFrame(url, format, bias, 0, 0, fit, corners, light)
                    }.value)
                }
                let phone = "Phone: \(Self.model()) · iOS \(UIDevice.current.systemVersion) · main camera"
                let r = AutoReport.summary(frames, phone: phone, light: test.light)
                let text = "Measured again from the saved DNGs of \(folder.lastPathComponent). Reference photo: chart \(note).\n\n" + r.text
                try AutoReport.csv(frames).write(to: folder.appendingPathComponent("results (measured again).csv"), atomically: true, encoding: .utf8)
                try text.write(to: folder.appendingPathComponent("summary (measured again).txt"), atomically: true, encoding: .utf8)
                summary = text
                plain = r.plain
                runFolder = folder
                progress = "Done. Saved in \(folder.lastPathComponent): summary (measured again).txt"
            } catch {
                progress = "Stopped: \(error.localizedDescription)"
            }
            phase = .done
        }
    }

    // MARK: Test 3: as Apparat shoots (2026-12-20)

    /// iOS auto exposure at a few exposure biases, a sensor RAW (one frame) and a ProRAW (balanced, as
    /// Apparat) at each, focus and white balance locked. Measures how far ProRAW's black floor sits
    /// above sensor RAW's in the same frame, against how dark iOS recorded the ProRAW (its DNG's
    /// BaselineExposure) — the rule Apparat needs to take ProRAW's floor out per photo.
    static let biases: [Float] = [1, 0, -1.5, -3]

    private func runAuto(_ test: LabTest, _ camera: CameraEngine, _ ref: Reference) async throws {
        let fm = FileManager.default
        let folder = ref.folder
        let dngFolder = folder.appendingPathComponent("DNG", isDirectory: true)
        guard let fit = ref.fit, let corners = ref.corners else {
            throw NSError(domain: "Lab", code: 1, userInfo: [NSLocalizedDescriptionKey: "No chart in the reference photo"])
        }
        let light = ref.gradient.map { fit.lightAtPatches($0) } ?? [Double](repeating: 0, count: 24)
        var shots: [(format: String, bias: Float, url: URL, t: Double, iso: Float)] = []
        var n = 0
        let total = Self.biases.count * 2
        for bias in Self.biases {
            for pro in [false, true] {
                if pro && !camera.proRAWAvailable { continue }
                if !pro && !camera.bayerAvailable { continue }
                n += 1
                let name = pro ? "ProRAW" : "sensor RAW"
                progress = String(format: "Shooting · %@ at %+.1f EV · %d of %d · hands off", name, bias, n, total)
                await camera.setProRAW(pro)
                let e = try await camera.autoExpose(bias: bias)
                let data = try await camera.captureRAW(proRAW: pro)
                let url = dngFolder.appendingPathComponent(String(format: "%@ bias %+04.1f.dng", pro ? "ProRAW" : "SensorRAW", bias))
                try data.write(to: url)
                shots.append((name, bias, url, e.duration, e.iso))
            }
        }
        await camera.setProRAW(false)
        camera.unlock()
        progress = "Shooting done. Measuring…"
        var frames: [AutoFrame] = []
        for (i, s) in shots.enumerated() {
            progress = "Measuring frame \(i + 1) of \(shots.count)"
            frames.append(await Task.detached(priority: .userInitiated) {
                Self.autoFrame(s.url, s.format, s.bias, s.t, s.iso, fit, corners, light)
            }.value)
        }
        let phone = "Phone: \(Self.model()) · iOS \(UIDevice.current.systemVersion) · main camera"
        let r = AutoReport.summary(frames, phone: phone, light: test.light)
        let text = "Reference photo: chart \(ref.note).\n\n" + r.text
        try AutoReport.csv(frames).write(to: folder.appendingPathComponent("results.csv"), atomically: true, encoding: .utf8)
        try text.write(to: folder.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
        if !keepDNGs { try? fm.removeItem(at: dngFolder) }
        summary = text
        plain = r.plain
        runFolder = folder
        TestStatus.set(test, passed: r.passed, line: r.plain)
        progress = "Done. Saved in Files › On My iPhone › Apparat Lab › \(folder.lastPathComponent)"
    }

    nonisolated private static func autoFrame(_ url: URL, _ format: String, _ bias: Float, _ t: Double, _ iso: Float,
                                              _ fit: ChartFit, _ corners: [CGPoint], _ light: [Double]) -> AutoFrame {
        let data = (try? Data(contentsOf: url)) ?? Data()
        let ex = Measure.exif(data)
        let probe = CIRAWFilter(imageData: data, identifierHint: nil)
        let baseline = probe.map { Double($0.baselineExposure) } ?? 0
        let shadowBias = probe.map { Double($0.shadowBias) } ?? 0
        func measure(_ noBias: Bool) -> [(r: Double, g: Double, b: Double)]? {
            guard let img = Measure.develop(data, variant: .flat, longSide: 1600, shadowBias: noBias ? 0 : nil),
                  let p = Chart.patches(img, fit: fit.placed(in: img.extent, corners: corners)) else { return nil }
            return p.rgb.enumerated().map { k, c in
                let f = pow(2, -light[k])
                return (r: c.r * f, g: c.g * f, b: c.b * f)
            }
        }
        return AutoFrame(format: format, bias: Double(bias), exposureTime: ex?.time ?? t, iso: ex?.iso ?? Double(iso),
                         baselineExposure: baseline, shadowBias: shadowBias, patches: measure(false), noBias: measure(true))
    }

    nonisolated private static func writeJPEG(_ cg: CGImage, _ url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }

    nonisolated private static func exifEV(_ data: Data, _ duration: Double, _ metered: Double, _ iso: Float) -> (Double, Double, Double) {
        let ex = Measure.exif(data)
        let t = ex?.time ?? duration, i = ex?.iso ?? Double(iso)
        return (t, i, log2((t * max(i, 1)) / (metered * Double(iso))))
    }

    nonisolated private static func greyFrame(_ url: URL, _ format: String, _ ev: Double, _ duration: Double, _ metered: Double, _ iso: Float) -> Frame {
        let data = (try? Data(contentsOf: url)) ?? Data()
        let (t, i, actual) = exifEV(data, duration, metered, iso)
        var patches: [Variant: Patch] = [:]
        for v in Variant.allCases { if let p = Measure.patch(data, variant: v) { patches[v] = p } }
        return Frame(format: format, evNominal: ev, exposureTime: t, iso: i, evActual: actual, patches: patches)
    }

    /// One frame: the chart at the reference photo's position, each patch with the lamp's falloff taken out.
    nonisolated private static func chartFrame(_ url: URL, _ format: String, _ ev: Double, _ duration: Double, _ metered: Double,
                                               _ iso: Float, _ fit: ChartFit, _ corners: [CGPoint], _ light: [Double]) -> ChartFrame {
        let data = (try? Data(contentsOf: url)) ?? Data()
        let (t, i, actual) = exifEV(data, duration, metered, iso)
        var patches: [Variant: [(r: Double, g: Double, b: Double)]] = [:]
        for v in Variant.allCases {
            guard let img = Measure.develop(data, variant: v, longSide: 1600) else { continue }
            let here = fit.placed(in: img.extent, corners: corners)
            guard let p = Chart.patches(img, fit: here) else { continue }
            patches[v] = p.rgb.enumerated().map { k, c in
                let f = pow(2, -light[k])
                return (r: c.r * f, g: c.g * f, b: c.b * f)
            }
        }
        return ChartFrame(format: format, evNominal: ev, evActual: actual, exposureTime: t, iso: i, patches: patches)
    }

    static func model() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) } }
    }
}

/// Chart.FindResult's parts, carried out of a detached task.
struct FindResultBox {
    var fit: ChartFit?; var note: String; var debug: CGImage?
    init(_ fit: ChartFit?, _ note: String, _ debug: CGImage?) { self.fit = fit; self.note = note; self.debug = debug }
}

// MARK: - Home

struct HomeView: View {
    @EnvironmentObject var camera: CameraEngine
    @State private var refresh = 0

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Each test measures the main camera with a bracket of exposures, in sensor RAW and ProRAW. Phone on a tripod, steady light. Results are saved in Files › On My iPhone › Apparat Lab.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Tests") {
                    ForEach(LabTest.all) { test in
                        NavigationLink(value: test) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(test.number). \(test.title)").font(.headline)
                                Text(test.subtitle).font(.caption).foregroundStyle(.secondary)
                                if let s = TestStatus.get(test) {
                                    Text("\(s.passed ? "✓" : "✗") \(s.date) · \(s.line)")
                                        .font(.caption2).foregroundStyle(s.passed ? .green : .orange).lineLimit(3)
                                } else {
                                    Text("Not run yet").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
                .id(refresh)
            }
            .navigationTitle("Apparat Lab")
            .navigationDestination(for: LabTest.self) { test in
                TestView(test: test, target: test.target)
                    .onDisappear { refresh += 1 }
            }
        }
    }
}

// MARK: - A test

struct TestView: View {
    let test: LabTest
    @EnvironmentObject var camera: CameraEngine
    @StateObject private var checker: LiveChecker
    @StateObject private var run = BracketRun()
    @State private var share: [URL]?

    init(test: LabTest, target: Target) {
        self.test = test
        _checker = StateObject(wrappedValue: LiveChecker(target: target))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                switch run.phase {
                case .setup:
                    instructions
                    preview
                    if let found = checker.items.first(where: { $0.id == "found" }), test.target == .chart {
                        Text(found.ok == true ? "Chart in view." : "Framing aid: the outline appears when the chart is in view.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if !run.progress.isEmpty { Text(run.progress).font(.footnote).foregroundStyle(.orange) }
                    HStack {
                        Toggle("Keep DNGs", isOn: $run.keepDNGs).fixedSize()
                        Spacer()
                        bigButton("START") { begin() }.disabled(!camera.ready)
                    }
                    Text("START takes one reference photo and checks it: chart, light, exposure, flicker. Then you decide.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if test.id == "chart-auto", BracketRun.lastRun(test) != nil {
                        Button("Measure the last run again (no new photos)") { run.remeasure(test) }
                            .font(.callout)
                    }
                case .analysing:
                    preview
                    Text(run.progress).font(.system(size: 13, design: .monospaced))
                case .reference:
                    if let r = run.ref { referenceView(r) }
                case .running:
                    preview
                    Text(run.progress).font(.system(size: 13, design: .monospaced))
                case .done:
                    Text(run.progress).font(.system(size: 13, design: .monospaced))
                    if let plain = run.plain { Text(plain).font(.callout) }
                    if let s = run.summary {
                        ScrollView(.horizontal) {
                            Text(s).font(.system(size: 10, design: .monospaced)).textSelection(.enabled).padding(8)
                        }
                        .background(Color.white.opacity(0.06))
                    }
                    HStack {
                        if let folder = run.runFolder {
                            Button("Share summary and results") {
                                share = [folder.appendingPathComponent("summary.txt"), folder.appendingPathComponent("results.csv")]
                            }
                        }
                        Spacer()
                        bigButton("NEW RUN") { run.back(camera: camera); attach() }
                    }
                }
            }
            .padding()
        }
        .navigationTitle("\(test.number). \(test.title)")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { attach() }
        .onDisappear { camera.onFrame = nil; if run.phase == .reference { run.back(camera: camera) } }
        .sheet(isPresented: Binding(get: { share != nil }, set: { if !$0 { share = nil } })) {
            if let share { ShareSheet(items: share) }
        }
    }

    private func referenceView(_ r: Reference) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("REFERENCE PHOTO").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            if let p = r.photo { Image(uiImage: p).resizable().scaledToFit() }
            if let q = r.squared { Image(uiImage: q).resizable().scaledToFit() }
            ForEach(Array(r.lines.enumerated()), id: \.offset) { _, l in
                Text(l).font(.callout).foregroundStyle(l.hasPrefix("✗") ? .orange : l.hasPrefix("!") ? .yellow : .primary)
            }
            Text(run.progress).font(.footnote).foregroundStyle(.secondary)
            HStack {
                Button("Back") { run.back(camera: camera); attach() }
                Spacer()
                bigButton(r.ok ? "RUN TEST" : "RUN ANYWAY") { run.runTest(test, camera: camera) }
                    .disabled(r.fit == nil && test.target == .chart)
            }
            Text("The test shoots about 60 frames (3–5 minutes). Don't touch the phone or the chart.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func bigButton(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.system(size: 15, weight: .bold, design: .monospaced))
            .padding(.horizontal, 22).padding(.vertical, 10)
            .background(Color.orange)
            .foregroundStyle(.black)
    }

    private func attach() {
        let c = checker
        camera.frameInterval = 0.5
        camera.onFrame = test.target == .chart ? { c.process($0) } : nil
    }

    private func begin() {
        camera.onFrame = nil
        run.takeReference(test, camera: camera)
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(test.subtitle).font(.subheadline).foregroundStyle(.secondary)
            block("You need", test.need, numbered: false)
            block("Setup", test.setup, numbered: true)
            block("Avoid", test.avoid, numbered: false)
        }
    }

    private func block(_ title: String, _ lines: [String], numbered: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.orange)
            ForEach(Array(lines.enumerated()), id: \.offset) { i, l in
                HStack(alignment: .top, spacing: 6) {
                    Text(numbered ? "\(i + 1)." : "•").font(.callout).frame(width: 18, alignment: .leading)
                    Text(l).font(.callout)
                }
            }
        }
    }

    private var preview: some View {
        ZStack {
            PreviewView(session: camera.session)
            GeometryReader { g in
                if run.phase == .setup, checker.quad.count == 4 {
                    Path { p in
                        let pts = checker.quad.map { CGPoint(x: $0.x * g.size.width, y: $0.y * g.size.height) }
                        p.move(to: pts[0]); for q in pts.dropFirst() { p.addLine(to: q) }; p.closeSubpath()
                    }
                    .stroke(Color.green, lineWidth: 2)
                }
            }
        }
        .aspectRatio(3.0 / 4.0, contentMode: .fit)
        .clipped()
    }
}

// MARK: - Views

struct PreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    func makeUIView(context: Context) -> PreviewUIView {
        let v = PreviewUIView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspectFill
        return v
    }
    func updateUIView(_ uiView: PreviewUIView, context: Context) {}
}

final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
