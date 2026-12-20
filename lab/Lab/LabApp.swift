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

/// One test run: the bracket on the main camera (sensor RAW, then ProRAW), then the measuring.
/// Saved in the app's folder (Files › On My iPhone › Apparat Lab › Run …): summary.txt, results.csv, DNG/.
@MainActor
final class BracketRun: ObservableObject {
    @Published var running = false
    @Published var progress = ""
    @Published var summary: String?
    @Published var plain: String?
    @Published var runFolder: URL?
    @Published var keepDNGs = true

    /// −6 … +4 stops from the metered exposure, in half stops.
    static let evs: [Double] = stride(from: -6.0, through: 4.0, by: 0.5).map { $0 }

    private struct Shot { var format: String; var ev: Double; var duration: Double; var url: URL }

    /// The chart's corners in the live view when START was pressed (normalised, origin top left).
    private var hint: [CGPoint]?

    func start(_ test: LabTest, camera: CameraEngine, hint: [CGPoint]? = nil, done: @escaping () -> Void) {
        self.hint = hint?.count == 4 ? hint : nil
        guard !running else { return }
        running = true
        summary = nil; plain = nil; runFolder = nil
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            defer {
                running = false
                UIApplication.shared.isIdleTimerDisabled = false
                camera.unlock()
                done()
            }
            do { try await run(test, camera) } catch {
                progress = "Stopped: \(error.localizedDescription)"
                TestStatus.set(test, passed: false, line: "Stopped: \(error.localizedDescription)")
            }
        }
    }

    private func run(_ test: LabTest, _ camera: CameraEngine) async throws {
        let fm = FileManager.default
        let stamp: String = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH.mm.ss"; return f.string(from: Date()) }()
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let folder = docs.appendingPathComponent("Run \(stamp) \(test.id)", isDirectory: true)
        let dngFolder = folder.appendingPathComponent("DNG", isDirectory: true)
        try fm.createDirectory(at: dngFolder, withIntermediateDirectories: true)

        progress = "Hands off: starting in 3 s"
        try await Task.sleep(nanoseconds: 3_000_000_000)
        progress = "Metering and locking focus, white balance, exposure…"
        let metered = try await camera.meterAndLock()
        let iso = camera.minISO
        let note = String(format: "Metered: %.5f s at ISO %.0f (base). Bracket −6 … +4 EV in half stops by shutter time. Light: %@.",
                          metered, iso, test.light)

        // 1. Shoot.
        var formats: [Bool] = []
        if camera.bayerAvailable { formats.append(false) }
        if camera.proRAWAvailable { formats.append(true) }
        var shots: [Shot] = []
        let total = formats.count * Self.evs.count
        var n = 0
        for pro in formats {
            let name = pro ? "ProRAW" : "sensor RAW"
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
                let data = try await camera.captureRAW(proRAW: pro)
                let url = dngFolder.appendingPathComponent(String(format: "%@ %+05.1f EV.dng", pro ? "ProRAW" : "SensorRAW", ev))
                try data.write(to: url)
                shots.append(Shot(format: name, ev: ev, duration: duration, url: url))
            }
        }
        await camera.setProRAW(false)
        camera.unlock()
        progress = "Shooting done. Measuring…"

        // 2. Measure.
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
            var frames: [ChartFrame] = []
            var evenness: [String: Double] = [:]
            var missing: [String] = []
            var notes: [String] = []
            let hint = self.hint
            for fmt in ["sensor RAW", "ProRAW"] {
                let fs = shots.filter { $0.format == fmt }
                guard let ref = fs.min(by: { abs($0.ev) < abs($1.ev) }) else { continue }
                progress = "Finding the chart (\(fmt))…"
                let pictureBase = folder.appendingPathComponent("chart " + fmt)
                let found = await Task.detached(priority: .userInitiated) { () -> (ChartFit, Double, String)? in
                    guard let data = try? Data(contentsOf: ref.url) else { return nil }
                    var lastNote = "couldn't read the DNG"
                    for v in [Variant.apparat, .flat] {
                        guard let img = Measure.develop(data, variant: v, longSide: 1600) else { continue }
                        let r = Chart.find(in: img, hint: hint, debug: true)
                        if let pic = r.debug { Self.writeJPEG(pic, pictureBase.appendingPathExtension("jpg")) }
                        lastNote = r.note
                        guard let fit = r.fit else { continue }
                        if let sq = Chart.debugChart(img, fit: fit) { Self.writeJPEG(sq, URL(fileURLWithPath: pictureBase.path + " squared.jpg")) }
                        let ev = Chart.canonical(img, fit: fit).flatMap(Chart.render).map { Chart.evenness($0, fit: fit) } ?? 1
                        return (fit, ev, "\(fmt): chart \(r.note) (\(v.rawValue) develop)")
                    }
                    return Self.failed(fmt, lastNote)
                }.value
                guard let hit = found, hit.1 >= 0 else {
                    if let f = found { notes.append(f.2) }
                    missing.append(fmt); continue
                }
                notes.append(hit.2)
                let fit = hit.0
                evenness[fmt] = hit.1
                for (i, s) in fs.enumerated() {
                    progress = "Measuring \(fmt) · frame \(i + 1) of \(fs.count)"
                    frames.append(await Task.detached(priority: .userInitiated) { Self.chartFrame(s.url, s.format, s.ev, s.duration, metered, iso, fit) }.value)
                }
            }
            let r = ChartReport.summary(frames, phone: phone, note: note, light: test.light, evenness: evenness)
            var t = r.text
            t = notes.joined(separator: "\n") + "\n(See the 'chart …' pictures in this folder.)\n\n" + t
            if !missing.isEmpty { t = "Chart not found in: " + missing.joined(separator: ", ") + " (at the metered exposure).\n" + t }
            text = t
            line = missing.isEmpty ? r.plain : "Chart not found in " + missing.joined(separator: ", ")
            passed = r.passed && missing.isEmpty
            csv = ChartReport.csv(frames)
        }
        try csv.write(to: folder.appendingPathComponent("results.csv"), atomically: true, encoding: .utf8)
        try text.write(to: folder.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
        if !keepDNGs { try? fm.removeItem(at: dngFolder) }
        summary = text
        plain = line
        runFolder = folder
        TestStatus.set(test, passed: passed, line: line)
        progress = "Done. Saved in Files › On My iPhone › Apparat Lab › Run \(stamp) \(test.id)"
    }

    /// A "not found" result carrying the reason (evenness −1 marks it).
    nonisolated private static func failed(_ fmt: String, _ note: String) -> (ChartFit, Double, String)? {
        guard let dummy = ChartFit.placeholder else { return nil }
        return (dummy, -1, "\(fmt): chart \(note)")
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

    nonisolated private static func chartFrame(_ url: URL, _ format: String, _ ev: Double, _ duration: Double, _ metered: Double, _ iso: Float, _ fit: ChartFit) -> ChartFrame {
        let data = (try? Data(contentsOf: url)) ?? Data()
        let (t, i, actual) = exifEV(data, duration, metered, iso)
        var patches: [Variant: [(r: Double, g: Double, b: Double)]] = [:]
        for v in Variant.allCases {
            if let img = Measure.develop(data, variant: v, longSide: 1600), let p = Chart.patches(img, fit: fit) { patches[v] = p.rgb }
        }
        return ChartFrame(format: format, evNominal: ev, evActual: actual, exposureTime: t, iso: i, patches: patches)
    }

    static func model() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) } }
    }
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
                if run.summary == nil && !run.running { instructions }
                preview
                if run.running || run.summary != nil {
                    Text(run.progress).font(.system(size: 13, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    checks
                }
                controls
                if let plain = run.plain { Text(plain).font(.callout).padding(.top, 4) }
                if let s = run.summary {
                    ScrollView(.horizontal) {
                        Text(s).font(.system(size: 10, design: .monospaced)).textSelection(.enabled).padding(8)
                    }
                    .background(Color.white.opacity(0.06))
                }
            }
            .padding()
        }
        .navigationTitle("\(test.number). \(test.title)")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { attach() }
        .onDisappear { camera.onFrame = nil }
        .onReceive(checker.$items) { _ in maybeTestFlicker() }
        .sheet(isPresented: Binding(get: { share != nil }, set: { if !$0 { share = nil } })) {
            if let share { ShareSheet(items: share) }
        }
    }

    private func attach() {
        let c = checker
        camera.frameInterval = test.target == .chart ? 0.5 : 0.33
        camera.onFrame = { c.process($0) }
    }

    private func maybeTestFlicker() {
        guard !run.running, checker.readyForFlicker, checker.flicker == nil, !checker.flickerTesting else { return }
        checker.flickerTesting = true
        Task {
            let f = await camera.flickerTest()
            checker.flickerTesting = false
            checker.setFlicker(f ?? 0)
        }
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
                if test.target == .greyCard {
                    let side = min(g.size.width, g.size.height) * 0.2
                    Rectangle().stroke(Color.orange, lineWidth: 2)
                        .frame(width: side, height: side)
                        .position(x: g.size.width / 2, y: g.size.height / 2)
                } else if checker.quad.count == 4 {
                    Path { p in
                        let pts = checker.quad.map { CGPoint(x: $0.x * g.size.width, y: $0.y * g.size.height) }
                        p.move(to: pts[0]); for q in pts.dropFirst() { p.addLine(to: q) }; p.closeSubpath()
                    }
                    .stroke(checker.allPass ? Color.green : Color.orange, lineWidth: 2)
                }
            }
        }
        .aspectRatio(3.0 / 4.0, contentMode: .fit)
        .clipped()
    }

    private var checks: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("CHECKS").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            ForEach(checker.items) { item in
                HStack(alignment: .top, spacing: 8) {
                    Text(item.ok == true ? "✓" : item.ok == false ? "✗" : "…")
                        .foregroundStyle(item.ok == true ? .green : item.ok == false ? .orange : .secondary)
                        .frame(width: 16)
                    Text(item.detail).font(.callout)
                }
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                Toggle("Keep DNGs", isOn: $run.keepDNGs).fixedSize().disabled(run.running)
                Spacer()
                Button(run.running ? "RUNNING…" : (run.summary == nil ? "START" : "RUN AGAIN")) { begin() }
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 22).padding(.vertical, 10)
                    .background(canStart ? Color.orange : Color.gray.opacity(0.4))
                    .foregroundStyle(.black)
                    .disabled(!canStart)
            }
            if !run.running && camera.ready && !checker.allPass && run.summary == nil {
                Button("Start anyway (checks not passed)") { begin() }
                    .font(.footnote)
            }
            if let folder = run.runFolder, !run.running {
                Button("Share summary and results") {
                    share = [folder.appendingPathComponent("summary.txt"), folder.appendingPathComponent("results.csv")]
                }
                .font(.callout)
            }
        }
    }

    private var canStart: Bool { camera.ready && !run.running && (checker.allPass || run.summary != nil) }

    private func begin() {
        camera.onFrame = nil
        run.start(test, camera: camera, hint: checker.quad) { attach() }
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
