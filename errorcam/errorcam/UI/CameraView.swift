import SwiftUI
import Photos
import AVKit

struct CameraView: View {
    @EnvironmentObject private var camera: ErrorCamera
    @EnvironmentObject private var gallery: GalleryModel

    @AppStorage("activeControl") private var active: Control = .depth
    @State private var showGallery = false
    @State private var showLatest = false
    @State private var focusMark: CGPoint?
    @State private var markTick = 0
    /// The multiple-exposure panel takes the place of the controls.
    @State private var showMulti = false
    /// Away for 3 minutes or more (in the background): back on the viewfinder. Edits stay with their photo.
    @Environment(\.scenePhase) private var scenePhase
    @State private var leftAt: Date?
    /// [X] on a FREE multiple exposure: keep what's taken or discard.
    /// Drag up / down on the viewfinder: exposure compensation, from where the drag began.
    @State private var evDragStart: Double?
    /// The first-launch guide (Shai, 2026-12-17): over the real screen; again after every update.
    @State private var showGuide = false
    /// The guide's long-exposure step: the [CONFETTI] / [LIVE ND] switch shows even with the shutter on AUTO.
    @State private var guideShowsLongMode = false

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                Header()
                Telemetry(forceLongMode: guideShowsLongMode)
                    .guideAnchor("telemetry")

                ZStack {
                    PreviewView(renderer: camera.renderer, onTap: { imagePoint, viewPoint in
                        camera.focusAndMeter(atPortraitPoint: imagePoint)
                        focusMark = viewPoint
                        markTick += 1
                    }, onPan: { began, ended, dy in
                        // Drag up = brighter: 120 pt per stop, snapped to 1/3 like the EV dial (±3).
                        if began { evDragStart = camera.ev }
                        if let start = evDragStart { camera.setDial(.ev, start - Double(dy) / 120) }
                        if ended { evDragStart = nil }
                    }, blockedBottom: camera.isFront ? 0 : 56)
                    ViewfinderOverlay().allowsHitTesting(false)
                    if let p = focusMark {
                        Crosshair(focusing: camera.isFocusing)
                            .position(p)
                            .allowsHitTesting(false)
                            .task(id: markTick) {
                                try? await Task.sleep(for: .seconds(1.6))
                                focusMark = nil
                            }
                    }
                    if evDragStart != nil {
                        Text(String(format: "EV %+.1f", camera.ev))
                            .font(Mono.font(18, bold: true))
                            .foregroundStyle(Theme.bg)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Theme.accent)
                            .allowsHitTesting(false)
                    }
                    if camera.shutterBlink { Color.black }
                    if camera.freeCount > 0 {
                        FreeCounter(taken: camera.freeTaken, count: camera.freeCount,
                                    done: { camera.stopFree(keep: true) })
                            .frame(maxHeight: .infinity, alignment: .top)
                            .padding(.top, 52)
                    }
                    if let review = camera.reviewImage {
                        ZStack(alignment: .topLeading) {
                            Color.black
                            Image(uiImage: review).resizable().scaledToFit()
                            Text("RESULT")
                                .font(Mono.font(10, bold: true))
                                .foregroundStyle(Theme.bg)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(Theme.text)
                                .padding(10)
                        }
                        .onTapGesture { camera.reviewImage = nil }
                        .task(id: review) {
                            try? await Task.sleep(for: .seconds(2.5))
                            if camera.reviewImage === review { camera.reviewImage = nil }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .aspectRatio(3.0 / 4.0, contentMode: .fit)
                .clipped()
                .overlay(Rectangle().stroke(Theme.line, lineWidth: 1))
                .overlay(alignment: .bottom) {
                    if !camera.isFront { LensRow().padding(.bottom, 10) }
                }
                .layoutPriority(1)

                if showMulti {
                    MultiPanel(close: { showMulti = false })
                } else {
                    ControlCells(active: $active)
                    Dial(control: active)
                }

                BottomBar(showLatest: $showLatest, showGallery: $showGallery, showMulti: $showMulti)
                    .frame(minHeight: 84, maxHeight: .infinity)
            }

            if let message = camera.errorMessage {
                VStack {
                    Text(message)
                        .font(Mono.font(12, bold: true))
                        .foregroundStyle(Theme.bg)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Theme.accent)
                        .padding(.top, 96)
                    Spacer()
                }
                .task(id: message) {
                    try? await Task.sleep(for: .seconds(3))
                    camera.errorMessage = nil
                }
            }
        }
        .preferredColorScheme(.dark)
        .overlayPreferenceValue(GuideAnchorKey.self) { anchors in
            if showGuide {
                GuideOverlay(steps: KornGuide.steps, style: KornGuide.style, anchors: anchors,
                             onStep: { i in guideShowsLongMode = KornGuide.steps[i].targets.contains("longmode") }) {
                    GuideGate.done(KornGuide.seenKey)
                    guideShowsLongMode = false
                    withAnimation(.easeOut(duration: 0.2)) { showGuide = false }
                }
            }
        }
        .onChange(of: showGuide) { _, on in if on { showMulti = false } }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                if leftAt == nil { leftAt = Date() }
                // Also kept on disk: if iOS closes the app meanwhile, the next launch still knows.
                UserDefaults.standard.set(leftAt, forKey: "leftAt")
            case .active:
                // Away 1 minute or more: back on the viewfinder; 3 minutes or more: MULTI and flash off
                // too (Shai, 2026-12-25; was 3 minutes for everything).
                if let t = leftAt, Date().timeIntervalSince(t) >= 60 {
                    showLatest = false; showGallery = false
                }
                if let t = leftAt, Date().timeIntervalSince(t) >= 180 {
                    camera.flashOn = false
                    camera.multiCount = 1
                    showMulti = false
                }
                leftAt = nil
                UserDefaults.standard.removeObject(forKey: "leftAt")
            default: break
            }
        }
        .onChange(of: showLatest || showGallery) { _, away in
            if away {
                Task {
                    try? await Task.sleep(for: .seconds(0.8))
                    if showLatest || showGallery { camera.pause() }
                }
            } else {
                Task { await camera.start() }
            }
        }
        .task {
            await camera.start()
            await gallery.requestAccess()
            // After the camera and Photos permissions, so the real screen is behind it.
            if GuideGate.due(KornGuide.seenKey) { showGuide = true }
        }
        // Camera Control button and volume buttons fire the shutter.
        .onCameraCaptureEvent { event in
            if event.phase == .ended { camera.capture() }
        }
        .fullScreenCover(isPresented: $showLatest) {
            LatestPhotoFlow().environmentObject(gallery)
                .environment(\.goToCamera, backToCamera)
        }
        .fullScreenCover(isPresented: $showGallery) {
            GalleryView().environmentObject(gallery)
                .environment(\.goToCamera, backToCamera)
        }
    }

    private var backToCamera: () -> Void {
        { showLatest = false; showGallery = false }
    }
}

/// Thumbnail → the latest photo; its grid button swaps to the library in the same screen.
private struct LatestPhotoFlow: View {
    @State private var showGrid = false
    var body: some View {
        if showGrid {
            GalleryView()
        } else {
            AssetPager(index: 0, onShowAll: { showGrid = true })
        }
    }
}

// MARK: - Header

private struct Header: View {
    @EnvironmentObject private var camera: ErrorCamera

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("KORN").font(Mono.font(17, bold: true)).foregroundStyle(Theme.text)
            Text("v\(Self.version) LAB").font(Mono.font(10)).foregroundStyle(Theme.secondary)
            Spacer()
            Text(camera.sceneK == nil ? "METERING…" : sceneText)
                .font(Mono.font(10))
                .foregroundStyle(camera.sceneK == nil ? Theme.accent : Theme.muted)
            // RAW = a real DNG, which only a single frame has. A multiple exposure or a long-shutter
            // stack is baked into the JPG, whatever the switch says (the switch itself is kept).
            let multi = camera.multiCount > 1
            let stacked = camera.plan?.stacked ?? false
            let baked = multi || (stacked && !FrameStack.stacksKeepMaster)
            let raw = camera.saveRaw && !baked
            Button { camera.saveRaw.toggle() } label: {
                Text(raw ? "[RAW+JPG]" : "[JPG]")
                    .font(Mono.font(11, bold: true))
                    .foregroundStyle(raw ? Theme.text : (baked && camera.saveRaw ? Theme.accent : Theme.muted))
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(baked)
            .guideAnchor("save")
            .accessibilityLabel(raw ? "Saving RAW and JPG" : (baked ? "This shot is merged: saving JPG only" : "Saving JPG only"))
            Button { camera.toggleFront() } label: {
                Text(camera.isFront ? "[FRONT]" : "[BACK]")
                    .font(Mono.font(11, bold: true))
                    .foregroundStyle(camera.isFront ? Theme.accent : Theme.muted)
                    .frame(minWidth: 52, minHeight: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(camera.isFront ? "Switch to back camera" : "Switch to selfie camera")
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(height: 40)
    }

    /// Scene brightness as EV at ISO 100 through the main lens (f/1.78).
    private var sceneText: String {
        guard let k = camera.sceneK else { return "" }
        let ev100 = log2(100 * 1.78 * 1.78 / k)
        return String(format: "EV%+.1f", ev100)
    }

    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }
}

// MARK: - Telemetry: what the sensor really does, and what errorcam adds

private struct Telemetry: View {
    @EnvironmentObject private var camera: ErrorCamera
    /// Shown by the guide while it explains long exposures, whatever the shutter.
    var forceLongMode = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let p = camera.plan {
                line([
                    ("SNS", Theme.secondary),
                    ("ISO \(ErrorCamera.isoText(p.iso))", Theme.text),
                    (ErrorCamera.shutterText(p.duration), Theme.text),
                    (p.stacked ? "×\(p.frames) / \(ErrorCamera.shutterText(p.span))" : "×1", p.stacked ? Theme.accent : Theme.muted),
                ])
                line([
                    ("GAIN", Theme.secondary),      // the push actually applied (the PUSH control is the one asked for)
                    (String(format: "%+.1f", p.push), Theme.text),
                    ("EFF ISO \(ErrorCamera.isoText(p.effectiveISO))", Theme.text),
                    warning(p),
                ])
            } else {
                line([("SNS", Theme.secondary), ("— waiting for the meter", Theme.muted)])
                line([("GAIN", Theme.secondary), ("—", Theme.muted)])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topTrailing) {
            // How a long shutter is built — tap to switch. Only matters once the shutter is set.
            if camera.shutter != nil || forceLongMode {
                Button {
                    camera.longMode = camera.longMode == .confetti ? .liveND : .confetti
                } label: {
                    Text("[\(camera.longMode.rawValue)]")
                        .font(Mono.font(11, bold: true))
                        .foregroundStyle(camera.plan?.stacked == true ? Theme.accent : Theme.secondary)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .guideAnchor("longmode")
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    private func warning(_ p: ExposurePlan) -> (String, Color) {
        if p.floorStops > 0.05 { return (String(format: "FLOOR -%.1f", p.floorStops), Theme.accent) }
        if p.extraPush > 0.05 { return (String(format: "UNDER +%.1f", p.extraPush), Theme.accent) }
        return (camera.mode.stock, Theme.muted)
    }

    private func line(_ parts: [(String, Color)]) -> some View {
        HStack(spacing: 10) {
            ForEach(Array(parts.enumerated()), id: \.offset) { i, part in
                Text(part.0)
                    .font(Mono.font(11, bold: i > 0))
                    .foregroundStyle(part.1)
                    .lineLimit(1)
                    .fixedSize()
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Viewfinder overlays

private struct ViewfinderOverlay: View {
    @EnvironmentObject private var camera: ErrorCamera

    var body: some View {
        ZStack {
            VStack {
                HStack(alignment: .top) {
                    Text(liveText)
                        .font(Mono.font(10, bold: true))
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color.black.opacity(0.55))
                    Spacer()
                    Histogram(bins: camera.histogram)
                        .frame(width: 96, height: 34)
                }
                Spacer()
            }
            .padding(10)

            if let s = camera.status {
                Text(s)
                    .font(Mono.font(14, bold: true))
                    .foregroundStyle(Theme.bg)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Theme.text)
            }
        }
    }

    private var liveText: String { "LIVE VIEW" }   // was VIEWFINDER (Shai, 2026-12-16)
}

private struct Histogram: View {
    let bins: [Float]
    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            ForEach(Array(bins.enumerated()), id: \.offset) { _, v in
                Rectangle()
                    .fill(Theme.text.opacity(0.8))
                    .frame(maxWidth: .infinity)
                    .frame(height: max(1, CGFloat(v) * 28))
            }
        }
        .padding(3)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .background(Color.black.opacity(0.55))
        .opacity(bins.isEmpty ? 0 : 1)
    }
}

private struct Crosshair: View {
    var focusing = false
    var body: some View {
        ZStack {
            Rectangle().fill(focusing ? Theme.text : Theme.accent).frame(width: 1, height: 30)
            Rectangle().fill(focusing ? Theme.text : Theme.accent).frame(width: 30, height: 1)
            Rectangle().stroke(focusing ? Theme.text : Theme.accent, lineWidth: 1).frame(width: 12, height: 12)
        }
        .frame(width: 44, height: 44)
    }
}

// MARK: - PUSH · SHUTTER · EXP.COMP

private struct ControlCells: View {
    @EnvironmentObject private var camera: ErrorCamera
    @Binding var active: Control

    /// SHUTTER · ISO gets one and a half times the room (Shai, 2026-12-16).
    private func weight(_ c: Control) -> CGFloat { c == .shutter ? 1.5 : 1 }

    var body: some View {
        GeometryReader { geo in
        let total = Control.allCases.reduce(CGFloat(0)) { $0 + weight($1) }
        let unit = (geo.size.width - CGFloat(Control.allCases.count - 1)) / total
        HStack(spacing: 0) {
            ForEach(Control.allCases) { c in
                let on = active == c
                Button { active = c } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        CapsLabel(text: c.title, color: on ? Theme.accent : Theme.secondary)
                        if c == .shutter {
                            shutterISO
                        } else {
                            Text(camera.valueText(c))
                                .font(Mono.font(19, bold: true))
                                // Orange while set by hand, until it's back on its default (Shai, 2026-12-24).
                                .foregroundStyle(camera.isDefault(c) ? (c == .depth ? Theme.text : Theme.muted) : Theme.accent)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                    }
                    .padding(.leading, 14)
                    .frame(width: unit * weight(c), alignment: .leading)
                    .frame(maxHeight: .infinity, alignment: .leading)
                    .background(on ? Theme.surface : Color.clear)
                    .overlay(alignment: .top) {
                        Rectangle().fill(on ? Theme.accent : Color.clear).frame(height: 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Double-tap a cell: back to its default — PUSH zero, SHUTTER · ISO AUTO, EXP.COMP ±0.
                .simultaneousGesture(TapGesture(count: 2).onEnded { camera.reset(c) })
                .guideAnchor(c == .depth ? "push" : (c == .shutter ? "shutter" : "expcomp"))
                if c != Control.allCases.last {
                    Rectangle().fill(Theme.hairline).frame(width: 1)
                }
            }
        }
        }
        .frame(height: 54)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    /// The shutter and the ISO the next shot gets, moving together: "1/125 · 800". On AUTO the shutter
    /// KORN picked, marked A. A stack shows each frame's ISO.
    private var shutterISO: some View {
        let auto = camera.shutter == nil
        let shutter = camera.shutter.map(ErrorCamera.shutterText)
            ?? camera.plan.map { "A " + ErrorCamera.shutterText($0.duration) } ?? "AUTO"
        let iso = camera.plan.map { ErrorCamera.isoText($0.iso) }
        return HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(shutter)
                .font(Mono.font(19, bold: true))
                .foregroundStyle(auto ? Theme.muted : Theme.accent)
            if let iso {
                Text(" · ").font(Mono.font(13)).foregroundStyle(Theme.secondary)
                Text(iso)
                    .font(Mono.font(19, bold: true))
                    .foregroundStyle(auto ? Theme.muted : Theme.accent)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }
}

/// A ruler that slides under a fixed red index: 1/3-stop ticks, labels on whole stops.
private struct Dial: View {
    @EnvironmentObject private var camera: ErrorCamera
    let control: Control
    @State private var dragStart: Double?
    private let pointsPerStop: CGFloat = 36

    var body: some View {
        HStack(spacing: 0) {
            Button { camera.reset(control) } label: {
                Text(resetTitle)
                    .font(Mono.font(11, bold: true))
                    .foregroundStyle(camera.isDefault(control) ? Theme.bg : Theme.muted)
                    .padding(.horizontal, 8).frame(height: 26)
                    .background(camera.isDefault(control) ? Theme.text : Color.clear)
                    .overlay(Rectangle().stroke(camera.isDefault(control) ? Color.clear : Theme.border))
            }
            .buttonStyle(.plain)
            .frame(width: 64)

            Button { camera.step(control, -1) } label: {
                Text("<").font(Mono.font(16, bold: true)).frame(width: 30, height: 44)
            }
            .buttonStyle(.plain).foregroundStyle(Theme.muted)

            ruler
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { g in
                            if dragStart == nil { dragStart = camera.dialValue(control) }
                            camera.setDial(control, (dragStart ?? 0) - Double(g.translation.width / pointsPerStop))
                        }
                        .onEnded { _ in dragStart = nil }
                )

            Button { camera.step(control, +1) } label: {
                Text(">").font(Mono.font(16, bold: true)).frame(width: 30, height: 44)
            }
            .buttonStyle(.plain).foregroundStyle(Theme.muted)
        }
        .padding(.trailing, 6)
        .frame(height: 58)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    private var isoUnderIndex: String? { camera.plan.map { "ISO " + ErrorCamera.isoText($0.iso) } }

    private var resetTitle: String {
        switch control {
        case .depth: "ZERO"      // was P0 (Shai, 2026-12-16)
        case .shutter: "AUTO"
        case .ev: "±0"
        }
    }

    private var ruler: some View {
        let value = camera.dialValue(control)
        let range = camera.dialRange(control)
        return Canvas { ctx, size in
            let mid = size.width / 2
            let first = Int((range.lowerBound * 3).rounded(.up))
            let last = Int((range.upperBound * 3).rounded(.down))
            for i in first...max(first, last) {
                let u = Double(i) / 3
                let x = mid + CGFloat(u - value) * pointsPerStop
                guard x > -40, x < size.width + 40 else { continue }
                let whole = i % 3 == 0
                var p = Path()
                p.move(to: CGPoint(x: x, y: 8))
                p.addLine(to: CGPoint(x: x, y: whole ? 22 : 15))
                ctx.stroke(p, with: .color(whole ? Theme.muted : Theme.border), lineWidth: 1)
                if whole {
                    ctx.draw(Text(camera.dialLabel(control, u)).font(Mono.font(9)).foregroundStyle(Theme.secondary),
                             at: CGPoint(x: x, y: 34))
                }
            }
            var index = Path()
            index.move(to: CGPoint(x: mid, y: 2))
            index.addLine(to: CGPoint(x: mid, y: 26))
            ctx.stroke(index, with: .color(Theme.accent), lineWidth: 2)
            // SHUTTER · ISO: the ISO that goes with the shutter under the index, live while dragging.
            if control == .shutter, let iso = isoUnderIndex {
                let r = CGRect(x: mid - 34, y: 28, width: 68, height: 14)
                ctx.fill(Path(r), with: .color(Theme.bg))
                ctx.draw(Text(iso).font(Mono.font(10, bold: true)).foregroundStyle(Theme.accent),
                         at: CGPoint(x: mid, y: 35))
            }
        }
        .frame(height: 44)
        .mask(LinearGradient(colors: [.clear, .black, .black, .clear], startPoint: .leading, endPoint: .trailing))
    }
}

// MARK: - Bottom bar

private struct BottomBar: View {
    @EnvironmentObject private var camera: ErrorCamera
    @EnvironmentObject private var gallery: GalleryModel
    @Binding var showLatest: Bool
    @Binding var showGallery: Bool
    @Binding var showMulti: Bool

    var body: some View {
        // Same layout as ShaiCam: library · FLASH | shutter | MULTI · COL/B&W. Equal side columns keep
        // the shutter centred; equal spacers make the gap between two buttons the same as the gap
        // to the shutter.
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                Button {
                    gallery.reload()
                    if gallery.assets.isEmpty { showGallery = true } else { showLatest = true }
                } label: {
                    ZStack {
                        if let thumb = camera.lastThumbnail {
                            Image(uiImage: thumb).resizable().scaledToFill()
                        } else if let first = gallery.assets.first {
                            AssetThumbnail(asset: first, showBadges: false)
                        } else {
                            Theme.surface
                        }
                        if camera.processingCount > 0 {
                            Color.black.opacity(0.5)
                            Text("\(camera.processingCount)").font(Mono.font(13, bold: true)).foregroundStyle(Theme.text)
                        }
                    }
                    .frame(width: 50, height: 50)
                    .clipped()
                    .overlay(Rectangle().stroke(Theme.border, lineWidth: 1))
                }
                .accessibilityLabel("Open gallery")
                // The photo behind the thumbnail was deleted: show the newest one left (or none).
                // (Not by asking Photos for the old id: a just-deleted photo can still be found there.)
                .onChange(of: gallery.assets.map(\.localIdentifier)) { old, new in
                    guard let first = old.first, !new.contains(first) else { return }
                    camera.clearThumbnail()
                }
                Spacer(minLength: 2)
                FlashButton()
                Spacer(minLength: 2)
            }
            .frame(maxWidth: .infinity)

            Button { camera.capture() } label: {
                ZStack {
                    Rectangle().stroke(Theme.text, lineWidth: 1.5).frame(width: 60, height: 60)
                    if camera.exposing {
                        Rectangle().stroke(Theme.accent, lineWidth: 2).frame(width: 46, height: 46)
                    } else {
                        Rectangle().fill(Theme.accent).frame(width: 48, height: 48)
                    }
                    if camera.multiCount > 1 && !camera.exposing {        // multiple exposure armed
                        Text(camera.multiIsFree ? "FREE" : "×\(camera.multiCount)").font(Mono.font(14, bold: true)).foregroundStyle(Theme.bg)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(camera.multiCount > 1 ? "Take multiple exposure" : "Take photo")

            HStack(spacing: 0) {
                Spacer(minLength: 2)
                Button { showMulti.toggle() } label: {
                    VStack(spacing: 3) {
                        CapsLabel(text: "MULTI", color: showMulti ? Theme.accent : Theme.secondary, size: 9)
                        Text(camera.multiCount > 1 ? (camera.multiIsFree ? "FREE" : "×\(camera.multiCount)") : "OFF")
                            .font(Mono.font(12, bold: true))
                            .foregroundStyle(camera.multiCount > 1 ? Theme.accent : Theme.muted)
                    }
                    .frame(width: 44, height: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Multiple exposure")
                .disabled(camera.freeCount > 0)                         // not mid-run
                .opacity(camera.freeCount > 0 ? 0.35 : 1)
                Spacer(minLength: 2)
                BoxedSegments(options: FilmMode.allCases, selection: $camera.mode) { $0.rawValue }
                    .layoutPriority(1)
                    .guideAnchor("colour")
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }
}

/// [FLASH]: ON / OFF only (never AUTO). Greyed out on the selfie camera and when the next shot is
/// LIVE ND (video frames can't take the flash); the setting itself is kept.
private struct FlashButton: View {
    @EnvironmentObject private var camera: ErrorCamera

    var body: some View {
        let blocked = camera.isFront || camera.plan?.video == true
        let on = camera.flashOn && !blocked
        Button { camera.flashOn.toggle() } label: {
            VStack(spacing: 3) {
                CapsLabel(text: "FLASH", color: Theme.secondary, size: 9)
                Text(on ? "ON" : "OFF")
                    .font(Mono.font(12, bold: true))
                    .foregroundStyle(on ? Theme.accent : Theme.muted)
            }
            .frame(width: 44, height: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Flash")
        .accessibilityValue(on ? "On" : "Off")
        .disabled(blocked)
        .opacity(blocked ? 0.35 : 1)
    }
}

// MARK: - Multiple exposure

/// Takes the place of the controls: how many exposures, how far apart, how they're combined.
private struct MultiPanel: View {
    @EnvironmentObject private var camera: ErrorCamera
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 0) {
                CapsLabel(text: "MULTI", color: Theme.accent).frame(width: 58, alignment: .leading)
                // ×2…×5 (timed), then FREE and OFF at the right, before [X] (Shai, 2026-12-17:
                // FREE chosen directly, OFF easier to find).
                let off = camera.multiCount == 1
                let free = !off && camera.multiIsFree
                BoxedSegments(options: Array(2...5),
                              selection: Binding(get: { off || free ? 0 : camera.multiCount },
                                                 set: { camera.chooseCount($0) })) { "×\($0)" }
                Spacer(minLength: 4)
                Button { camera.chooseFree() } label: {
                    Text(free ? "[FREE]" : " FREE ")
                        .font(Mono.font(12, bold: free))
                        .foregroundStyle(free ? Theme.text : Theme.secondary)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .frame(minWidth: 44, minHeight: 36).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Free multiple exposure, up to 100")
                Button {
                    camera.multiCount = 1
                    close()                                     // OFF also closes the panel
                } label: {
                    Text(off ? "[OFF]" : " OFF ")
                        .font(Mono.font(12, bold: off))
                        .foregroundStyle(off ? Theme.text : Theme.secondary)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .frame(minWidth: 40, minHeight: 36).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Multiple exposure off")
                Spacer(minLength: 4)
                Button(action: close) {
                    Text("[X]").font(Mono.font(12, bold: true)).foregroundStyle(Theme.text)
                        .frame(width: 40, height: 36).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            HStack(spacing: 0) {
                CapsLabel(text: "SEC").frame(width: 58, alignment: .leading)
                BoxedSegments(options: ErrorCamera.timedIntervals, selection: $camera.multiInterval) {
                    String(format: "%.2g", $0)
                }
            }
            .opacity(camera.multiCount > 1 && !camera.multiIsFree ? 1 : 0.35)   // FREE: your own pace
            .disabled(camera.multiCount == 1 || camera.multiIsFree)
            HStack(spacing: 0) {
                CapsLabel(text: "BLEND").frame(width: 58, alignment: .leading)
                BoxedSegments(options: MultiBlend.allCases, selection: $camera.multiBlend) { $0.rawValue }
            }
            .opacity(camera.multiCount > 1 ? 1 : 0.35)
            .disabled(camera.multiCount == 1)
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface)
        .overlay(alignment: .top) { Rectangle().fill(Theme.accent).frame(height: 2) }
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }
}

// MARK: - Lenses

private struct LensRow: View {
    @EnvironmentObject private var camera: ErrorCamera

    var body: some View {
        HStack(spacing: 0) {
            ForEach(camera.lenses) { lens in
                let on = lens.id == camera.currentLensID
                Button { camera.selectLens(lens.id) } label: {
                    let name = lens.macro ? "MAC" : "\(lens.focal)"
                    Text(on ? "[\(name)]" : " \(name) ")
                        .font(Mono.font(13, bold: on))
                        .foregroundStyle(on ? Theme.text : Theme.muted)
                        .frame(minWidth: 50, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(lens.macro ? "Macro" : "\(lens.focal) millimetre")
            }
        }
        .padding(.horizontal, 4)
        .background(Color.black.opacity(0.6))
    }
}

/// FREE multiple exposure: a running count of the exposures taken, and [DONE] to merge and save
/// (Shai, 2026-12-17: no keep / discard question). The last 10 count down: "9 LEFT" … "1 LEFT".
private struct FreeCounter: View {
    let taken: Int
    let count: Int
    let done: () -> Void

    var body: some View {
        let left = count - taken
        HStack(spacing: 0) {
            Text("FREE \(taken)")
                .font(Mono.font(14, bold: true))
                .foregroundStyle(Theme.bg)
                .lineLimit(1).fixedSize()
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Theme.accent)
            if left < 10 && left > 0 {
                Text("\(left) LEFT")
                    .font(Mono.font(14, bold: true))
                    .foregroundStyle(Theme.accent)
                    .lineLimit(1).fixedSize()
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.black.opacity(0.7))
            }
            if left > 0 {
                Button(action: done) {
                    Text("[DONE]").font(Mono.font(14, bold: true)).foregroundStyle(Theme.text)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.black.opacity(0.7))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Done, merge and save")
            }
        }
    }
}
