import SwiftUI
import AVFoundation
import UIKit

@main
struct LabApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

/// Phase 0 (2026-12-19): a grey-card exposure bracket on the main camera, in sensor RAW and ProRAW,
/// measured in several develops. Everything is saved in the app's folder (Files › On My iPhone ›
/// Apparat Lab › Run …): results.csv, summary.txt and the DNGs.
@MainActor
final class BracketRun: ObservableObject {
    @Published var running = false
    @Published var progress = ""
    @Published var summary: String?
    @Published var runFolder: URL?
    @Published var keepDNGs = true

    /// −6 … +4 stops from the metered exposure, in half stops.
    static let evs: [Double] = stride(from: -6.0, through: 4.0, by: 0.5).map { $0 }

    func start(camera: CameraEngine) {
        guard !running else { return }
        running = true
        summary = nil
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            defer {
                running = false
                UIApplication.shared.isIdleTimerDisabled = false
                camera.unlock()
            }
            do { try await run(camera) } catch {
                progress = "Stopped: \(error.localizedDescription)"
            }
        }
    }

    private func run(_ camera: CameraEngine) async throws {
        let fm = FileManager.default
        let stamp: String = {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH.mm.ss"; return f.string(from: Date())
        }()
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let folder = docs.appendingPathComponent("Run \(stamp)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let dngFolder = folder.appendingPathComponent("DNG", isDirectory: true)
        if keepDNGs { try fm.createDirectory(at: dngFolder, withIntermediateDirectories: true) }

        progress = "Hands off: starting in 3 s"
        try await Task.sleep(nanoseconds: 3_000_000_000)
        progress = "Metering and locking focus, white balance, exposure…"
        let metered = try await camera.meterAndLock()          // seconds at base ISO
        let iso = camera.minISO
        let note = String(format: "Metered: %.5f s at ISO %.0f (base). Bracket −6 … +4 EV in half stops by shutter time.", metered, iso)

        var formats: [Bool] = []
        if camera.bayerAvailable { formats.append(false) }
        if camera.proRAWAvailable { formats.append(true) }
        var frames: [Frame] = []
        let total = formats.count * Self.evs.count
        var done = 0
        for pro in formats {
            let name = pro ? "ProRAW" : "sensor RAW"
            await camera.setProRAW(pro)
            try await Task.sleep(nanoseconds: 500_000_000)
            var lastDuration = -1.0
            for ev in Self.evs {
                done += 1
                let wanted = metered * pow(2, ev)
                let duration = min(max(wanted, camera.minDuration), camera.maxDuration)
                if abs(duration - lastDuration) < duration * 0.01 {       // the shutter can't go further: skip
                    progress = String(format: "%@ %+.1f EV: beyond the shutter's range, skipped", name, ev)
                    continue
                }
                lastDuration = duration
                progress = String(format: "%@ · %+.1f EV · %d of %d", name, ev, done, total)
                try await camera.setExposure(duration: duration, iso: iso)
                try await Task.sleep(nanoseconds: 250_000_000 + UInt64(duration * 2e9))   // a few frames at the new exposure
                let data = try await camera.captureRAW(proRAW: pro)
                if keepDNGs {
                    let file = dngFolder.appendingPathComponent(String(format: "%@ %+05.1f EV.dng", pro ? "ProRAW" : "SensorRAW", ev))
                    try? data.write(to: file)
                }
                let frame: Frame = await Task.detached(priority: .userInitiated) {
                    let ex = Measure.exif(data)
                    let t = ex?.time ?? duration, i = ex?.iso ?? Double(iso)
                    var patches: [Variant: Patch] = [:]
                    for v in Variant.allCases { if let p = Measure.patch(data, variant: v) { patches[v] = p } }
                    let actual = log2((t * max(i, 1)) / (metered * Double(iso)))
                    return Frame(format: name, evNominal: ev, exposureTime: t, iso: i, evActual: actual, patches: patches)
                }.value
                frames.append(frame)
            }
        }
        await camera.setProRAW(false)
        let phone = "Phone: \(Self.model()) · iOS \(UIDevice.current.systemVersion) · main camera"
        let text = Measure.summary(frames, phone: phone, note: note)
        try Measure.csv(frames).write(to: folder.appendingPathComponent("results.csv"), atomically: true, encoding: .utf8)
        try text.write(to: folder.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
        summary = text
        runFolder = folder
        progress = "Done. Saved in Files › On My iPhone › Apparat Lab › Run \(stamp)"
    }

    static func model() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }
}

struct ContentView: View {
    @StateObject private var camera = CameraEngine()
    @StateObject private var run = BracketRun()
    @State private var share: [URL]?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 12) {
                Text("APPARAT LAB · GREY CARD BRACKET")
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.top, 8)
                ZStack {
                    PreviewView(session: camera.session)
                    // The measured patch: 20 % of the short side, in the centre.
                    GeometryReader { g in
                        let side = min(g.size.width, g.size.height) * 0.2
                        Rectangle()
                            .stroke(Color.orange, lineWidth: 2)
                            .frame(width: side, height: side)
                            .position(x: g.size.width / 2, y: g.size.height / 2)
                    }
                }
                .aspectRatio(3.0 / 4.0, contentMode: .fit)
                .clipped()

                Text(run.running ? run.progress : (run.progress.isEmpty ? camera.status : run.progress))
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .frame(minHeight: 36)
                    .padding(.horizontal)

                if let s = run.summary {
                    ScrollView([.vertical, .horizontal]) {
                        Text(s)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.9))
                            .textSelection(.enabled)
                            .padding(8)
                    }
                    .frame(maxHeight: 220)
                    .background(Color.white.opacity(0.06))
                }

                HStack(spacing: 16) {
                    Toggle("Keep DNGs", isOn: $run.keepDNGs)
                        .toggleStyle(.switch)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(.white)
                        .fixedSize()
                        .disabled(run.running)
                    Button(run.running ? "RUNNING…" : "START") { run.start(camera: camera) }
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 22).padding(.vertical, 10)
                        .background(run.running || !camera.ready ? Color.gray.opacity(0.4) : Color.orange)
                        .foregroundStyle(.black)
                        .disabled(run.running || !camera.ready)
                    if let folder = run.runFolder, !run.running {
                        Button("SHARE") {
                            share = [folder.appendingPathComponent("summary.txt"), folder.appendingPathComponent("results.csv")]
                        }
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .onAppear { camera.start() }
        .sheet(isPresented: Binding(get: { share != nil }, set: { if !$0 { share = nil } })) {
            if let share { ShareSheet(items: share) }
        }
    }
}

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
