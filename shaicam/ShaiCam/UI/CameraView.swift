import SwiftUI
import Photos
import AVKit

struct CameraView: View {
    @EnvironmentObject private var camera: CameraController
    @EnvironmentObject private var luts: LUTStore
    @EnvironmentObject private var gallery: GalleryModel
    @EnvironmentObject private var edits: EditStore

    @State private var activeParam: Param?
    @State private var showLUTs = false
    @State private var showStrip = false
    @StateObject private var strip = LUTStripModel()
    @State private var showGallery = false
    @State private var showLatest = false
    /// The multiple-exposure panel has the lower screen.
    @State private var showMulti = false
    /// Away for 3 minutes or more (in the background): back on the viewfinder. Edits stay with their photo.
    @Environment(\.scenePhase) private var scenePhase
    @State private var leftAt: Date?
    /// ✕ on a FREE multiple exposure: keep what's taken or discard.
    @State private var askStopFree = false
    @State private var focusMark: CGPoint?
    @State private var evDragStart: Float?
    /// Horizontal drag: white balance (Shai, 2026-12-14), like the WB control — from AUTO it starts at the
    /// auto value and goes manual. One axis per drag, decided by the first 8 pt of movement.
    @State private var wbDragStart: Float?
    @State private var dragDecided = false
    @State private var markTick = 0
    /// DISPLAY button (Shai, 2026-12-15): what the viewfinder shows; replaces the old Grid switch.
    @AppStorage("displayMode") private var displayRaw = DisplayMode.grid.rawValue
    private var display: DisplayMode { DisplayMode(rawValue: displayRaw) ?? .grid }
    /// The first-launch guide (Shai, 2026-12-17): over the real screen; again after every update.
    @State private var showGuide = false
    /// How the phone is held (Shai, 2026-12-22): the level, the focus square's readouts and the drags
    /// on the viewfinder all turn with it.
    @StateObject private var motion = LevelMotion()

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                TopBar(displayRaw: $displayRaw, showLUTManager: $showLUTs, showGuide: $showGuide)
                    .overlay { if showMulti { closeCatcher } }

                ZStack {
                    PreviewView(renderer: camera.renderer, onTap: { imagePoint, viewPoint in
                        camera.focusAndExpose(atPortraitPoint: imagePoint)
                        focusMark = viewPoint
                        markTick += 1
                    }, onDoubleTap: { imagePoint, viewPoint in
                        // Focus there, all AUTO, one RAW + HEIC shot (Shai, 2026-12-14).
                        camera.quickShot(atPortraitPoint: imagePoint)
                        focusMark = viewPoint
                        markTick += 1
                    }, onPan: { began, ended, screen in
                        // In the frame the phone is held in: "up" and "right" as the holder sees them.
                        let a = motion.turn * .pi / 180
                        let t = CGSize(width: screen.width * cos(a) + screen.height * sin(a),
                                       height: -screen.width * sin(a) + screen.height * cos(a))
                        if began { dragDecided = false; evDragStart = nil; wbDragStart = nil }
                        if !dragDecided, max(abs(t.width), abs(t.height)) > 8 {
                            dragDecided = true
                            if abs(t.height) >= abs(t.width) { evDragStart = camera.evBias }
                            else { wbDragStart = camera.temperature }
                        }
                        if let start = evDragStart {
                            // Drag up = brighter: 120 pt per stop, in 0.1 steps.
                            let ev = ((start - Float(t.height) / 120) * 10).rounded() / 10
                            camera.setManual(.ev, value: Double(ev))
                            markTick += 1
                        }
                        if let start = wbDragStart {
                            // Drag right = warmer: 10 K per pt, in the WB control's 50 K steps.
                            let k = ((Double(start) + Double(t.width) * 10) / 50).rounded() * 50
                            camera.setManual(.wb, value: k)
                        }
                        if ended { evDragStart = nil; wbDragStart = nil; dragDecided = false }
                    }, blockedBottom: activeParam != nil ? 88 : (camera.isFront ? 0 : 64))
                    ViewfinderOverlay(showGrid: display.showsGrid, showText: display.showsText,
                                      lutName: lookName)
                        .allowsHitTesting(false)
                    if display.showsLevel {
                        LevelOverlay(motion: motion)
                            .allowsHitTesting(false)
                    }
                    // Always on (Shai, 2026-12-14): where focus really is — the centre, or the face focus
                    // follows (Face detection, 2026-12-15), until you tap; then the tapped spot (continuous
                    // there) until the next tap or a lens switch.
                    GeometryReader { geo in
                        let centre = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
                        let face = focusMark == nil
                            ? camera.facePoint.flatMap { camera.renderer.viewPoint(forImage: $0, in: geo.size) }
                            : nil
                        let p = focusMark ?? face ?? centre
                        FocusBracket(ev: camera.evBias, showEV: evDragStart != nil || camera.evBias != 0,
                                     kelvin: Int((camera.temperature / 50).rounded()) * 50,
                                     showWB: wbDragStart != nil || !camera.wbAuto,
                                     focusing: camera.isFocusing)
                            .rotationEffect(.degrees(motion.turn))   // readouts stay upright for the holder
                            .animation(.easeInOut(duration: 0.25), value: motion.turn)
                            .guideAnchor("focus")
                            .position(p)
                            .animation(.easeOut(duration: 0.18), value: camera.facePoint)
                    }
                    .allowsHitTesting(false)
                    if camera.shutterBlink { Color.black }
                    if showMulti { closeCatcher }               // a tap anywhere else closes MULTI
                    if camera.freeCount > 0 {
                        FreeCounter(taken: camera.freeTaken, count: camera.freeCount, stop: { askStopFree = true })
                            .frame(maxHeight: .infinity, alignment: .top)
                            .padding(.top, 10)
                    }
                }
                .frame(maxWidth: .infinity)
                .aspectRatio(3.0 / 4.0, contentMode: .fit)
                .guideAnchor("viewfinder")
                .overlay(alignment: .bottom) {
                    if let p = activeParam {
                        ParamDial(param: p, close: { activeParam = nil })
                            .frame(height: 88)
                            .background(Color.black.opacity(0.62))
                            .transition(.opacity)
                    } else if !camera.isFront && display.showsLenses {
                        LensRow()
                            .padding(.bottom, 14)
                            .transition(.opacity)
                    }
                }
                .clipped()
                .layoutPriority(1)

                ZStack {
                    if showMulti {
                        // The lower screen clears and the multiple-exposure panel comes up in its place.
                        MultiPanel(close: { showMulti = false })
                            .transition(.asymmetric(
                                insertion: .move(edge: .bottom).combined(with: .opacity)
                                    .animation(.easeOut(duration: 0.28).delay(0.12)),
                                removal: .move(edge: .bottom).combined(with: .opacity)
                                    .animation(.easeIn(duration: 0.16))))
                    } else {
                        VStack(spacing: 0) {
                            if showStrip {
                                LUTStrip(model: strip, items: lookItems, selectedID: currentLookID, onSelect: { id in
                                    edits.selectedLook = id
                                }, onStrength: { id, v in edits.setStrength(id, v) })
                                    .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
                                    .transition(.opacity)
                            } else {
                                InfoStrip(active: $activeParam)
                                    .guideAnchor("controls")
                            }

                            BottomBar(showStrip: $showStrip, showLatest: $showLatest, showGallery: $showGallery,
                                      showMulti: $showMulti, lookName: lookName)
                                .frame(minHeight: 92, maxHeight: .infinity)
                        }
                        .transition(.asymmetric(
                            insertion: .offset(y: 40).combined(with: .opacity)
                                .animation(.easeOut(duration: 0.25).delay(0.1)),
                            removal: .offset(y: 60).combined(with: .opacity)
                                .animation(.easeIn(duration: 0.16))))
                    }
                }
                .frame(minHeight: 156, maxHeight: .infinity, alignment: .top)
                .clipped()
            }
            // Our own button look everywhere here (no Button Shapes pills); menus open from the same buttons.
            .buttonStyle(BareButtonStyle())
            .menuStyle(.button)

            if let message = camera.errorMessage {
                VStack {
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.text)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(Color(hex: 0x3A1E12), in: Capsule())
                        .padding(.top, 60)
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
                GuideOverlay(steps: ApparatGuide.steps, style: ApparatGuide.style, anchors: anchors) {
                    GuideGate.done(ApparatGuide.seenKey)
                    withAnimation(.easeOut(duration: 0.2)) { showGuide = false }
                }
            }
        }
        .onChange(of: showGuide) { _, on in
            if on { activeParam = nil; showStrip = false; showMulti = false }
        }
        .confirmationDialog("Stop the multiple exposure?", isPresented: $askStopFree, titleVisibility: .visible) {
            let n = camera.freeTaken
            Button(n == 1 ? "Keep the shot taken" : "Keep the \(n) shots taken") { camera.stopFree(keep: true) }
            Button("Discard", role: .destructive) { camera.stopFree(keep: false) }
            Button("Continue shooting", role: .cancel) {}
        }
        .onChange(of: camera.freeCount) { _, n in if n == 0 { askStopFree = false } }
        .animation(.easeOut(duration: 0.15), value: activeParam)
        .animation(.easeOut(duration: 0.15), value: showStrip)
        .animation(.easeInOut(duration: 0.28), value: showMulti)
        .onChange(of: showMulti) { _, open in
            if open { activeParam = nil; showStrip = false }
        }
        .onChange(of: showStrip) { _, open in
            if open {
                activeParam = nil
                updateStripLooks()
                let model = strip
                camera.setLUTStripSink { [weak model] frame in model?.push(frame) }
            } else {
                camera.setLUTStripSink(nil)
                strip.clear()
            }
        }
        .onChange(of: activeParam) { _, p in if p != nil { showStrip = false; showMulti = false } }
        .onChange(of: camera.currentLensID) { _, _ in focusMark = nil }   // a new lens focuses on the centre
        .onChange(of: camera.isFront) { _, _ in focusMark = nil }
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
                    showLatest = false; showGallery = false; showLUTs = false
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
                    try? await Task.sleep(for: .seconds(0.8))   // let a just-taken photo arrive first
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
            if GuideGate.due(ApparatGuide.seenKey) { showGuide = true }
        }
        .onAppear {
            motion.start()
            if edits.selectedLook.isEmpty {        // first run: carry over the LUT chosen before looks existed
                edits.selectedLook = luts.selectedID.map { "l:\($0)" } ?? "none"
            }
            applyLook()
            camera.onRawSaved = { [edits] id, recipe, preview in
                MainActor.assumeIsolated {
                    guard !recipe.isNeutral || recipe.hasBase else { return }
                    edits.save(recipe, for: id)
                    if let preview { edits.savePreview(preview, for: id) }
                }
            }
            camera.onShotSaved = { [edits] id, info in
                MainActor.assumeIsolated { edits.saveShotInfo(info, for: id) }
            }
            gallery.trashExtras = { [edits] id in edits.trashFiles(for: id) }
            gallery.trashRestored = { [edits] files, id in edits.adoptTrashFiles(files, for: id) }
        }
        .onChange(of: luts.selectedID) { _, id in      // picked in the LUT manager
            edits.selectedLook = id.map { "l:\($0)" } ?? "none"
        }
        .onChange(of: edits.selectedLook) { applyLook(); if showStrip { updateStripLooks() } }
        .onChange(of: edits.presets) { applyLook(); if showStrip { updateStripLooks() } }
        .onChange(of: edits.hiddenLooks) { if showStrip { updateStripLooks() } }
        .onChange(of: edits.lutOrder) { if showStrip { updateStripLooks() } }
        .onChange(of: luts.revision) { applyLook(); if showStrip { updateStripLooks() } }
        .onChange(of: edits.lookStrength) { applyLook(); if showStrip { updateStripLooks() } }
        // Camera Control button and volume buttons fire the shutter.
        .onCameraCaptureEvent { event in
            if event.phase == .ended { camera.capture() }
        }
        .fullScreenCover(isPresented: $showLUTs) {
            LookManagerView()
                .environmentObject(luts)
                .environmentObject(edits)
        }
        .fullScreenCover(isPresented: $showLatest) {
            LatestPhotoFlow().environmentObject(gallery).environmentObject(luts).environmentObject(edits)
                .environment(\.goToCamera, backToCamera)
        }
        .fullScreenCover(isPresented: $showGallery) {
            GalleryView().environmentObject(gallery).environmentObject(luts).environmentObject(edits)
                .environment(\.goToCamera, backToCamera)
        }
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

extension CameraView {
    /// Covers the rest of the screen while the MULTI panel is open: a tap closes it (and does nothing else).
    fileprivate var closeCatcher: some View {
        Color.black.opacity(0.001)
            .contentShape(Rectangle())
            .onTapGesture { showMulti = false }
    }

    fileprivate var backToCamera: () -> Void {
        { showLatest = false; showGallery = false; showLUTs = false }
    }

    /// "none" / "p:<preset>" / "l:<LUT>", falling back to none if the look no longer exists.
    fileprivate var currentLookID: String {
        let id = edits.selectedLook
        if id.hasPrefix("p:"), presetFor(id) != nil { return id }
        if id.hasPrefix("l:"), luts.entries.contains(where: { "l:\($0.id)" == id }) { return id }
        return "none"
    }

    fileprivate func presetFor(_ lookID: String) -> EditPreset? {
        guard lookID.hasPrefix("p:") else { return nil }
        return edits.presets.first { "p:\($0.id.uuidString)" == lookID }
    }

    fileprivate var lookItems: [StripItem] {
        var items = [StripItem(id: "none", title: "NONE")]
        // Switched-off looks stay out — unless it's the one in use.
        let presets = edits.presets.filter { edits.isActive("p:\($0.id.uuidString)") || currentLookID == "p:\($0.id.uuidString)" }
        items += presets.map {
            StripItem(id: "p:\($0.id.uuidString)", title: $0.name.uppercased(),
                      strength: edits.strength("p:\($0.id.uuidString)"))
        }
        let lutList = edits.ordered(luts.entries).filter { edits.isActive("l:\($0.id)") || currentLookID == "l:\($0.id)" }
        items += lutList.enumerated().map { i, e in
            StripItem(id: "l:\(e.id)", title: e.title.uppercased(), dividerBefore: i == 0,
                      strength: edits.strength("l:\(e.id)"))
        }
        return items
    }

    /// The recipe (and LUT) for a look.
    fileprivate func look(_ lookID: String) -> (recipe: EditRecipe, grade: Grade?, name: String?) {
        func grade(_ id: String?, _ strength: Double) -> Grade? {
            guard let id, let e = luts.entries.first(where: { $0.id == id }), let g = luts.grade(for: e) else { return nil }
            return Grade(lutID: g.lutID, lut: g.lut, space: g.space, intensity: Float(strength))
        }
        if let p = presetFor(lookID) {
            var r = p.recipe.scaled(by: edits.strength(lookID))
            r.lookName = p.name
            return (r, grade(r.profileID, r.profileStrength), p.name)
        }
        if lookID.hasPrefix("l:") {
            let id = String(lookID.dropFirst(2))
            guard let e = luts.entries.first(where: { $0.id == id }) else { return (EditRecipe(), nil, nil) }
            let st = edits.strength(lookID)
            var r = EditRecipe(profileID: id, profileStrength: st)
            r.lookName = e.title
            return (r, grade(id, st), e.title)
        }
        return (EditRecipe(), nil, nil)
    }

    fileprivate func applyLook() {
        let l = look(currentLookID)
        camera.setLook(l.recipe, grade: l.grade)
        // A WB bias rides on top of the camera's own WB (auto or manual); nothing is locked.
    }

    fileprivate func updateStripLooks() {
        strip.setLooks(lookItems.map { item in
            if item.id == "none" { return (item.id, nil, nil) }
            let l = look(item.id)
            return (item.id, l.recipe, l.grade)
        })
    }

    fileprivate var lookName: String? { look(currentLookID).name }
}

// MARK: - Top bar

private struct TopBar: View {
    @EnvironmentObject private var camera: CameraController
    @Binding var displayRaw: Int
    @AppStorage(BatchEdits.pictureFormatKey) private var shareFormat = EditPipeline.Format.jpeg.rawValue
    @Binding var showLUTManager: Bool
    @Binding var showGuide: Bool
    @AppStorage(BatchEdits.nonRawLooksKey) private var nonRawLooks = false
    @State private var exportItems: ShareItems?

    private var res: CaptureResolution { camera.resolution }
    private var shotKind: CaptureResolution.Kind { res.kind(for: camera.rawMode) }

    private func kindName(_ k: CaptureResolution.Kind) -> String {
        switch k { case .proRAW: "PRORAW"; case .sensorRAW: "SENSOR RAW"; case .heic: "HEIC" }
    }

    /// Source menu entry: the format and the size it works from — the main camera's whole sensor,
    /// always the same, whatever lens or crop is selected (Shai, 2026-12-14).
    private func sourceLabel(_ mode: RawMode) -> String {
        mode == .proRAW
            ? "ProRAW · \(CaptureResolution.text(res.sourceProRAW))"
            : "Sensor RAW · \(CaptureResolution.text(res.sourceSensorRAW))"
    }

    /// Destination entries: what each save choice really gives with this source, lens and crop.
    private func saveLabel(_ m: SaveMode) -> String {
        if shotKind == .heic && m != .gradedOnly { return "\(m.rawValue) · no RAW on this camera" }
        return m.rawValue
    }

    private var heicSourceMP: Double {
        res.heicSource(for: camera.rawMode, appleLook: camera.baseLook == .apple)
    }
    /// The HEIC size is the preferred maximum (Shai, 2026-12-14): always choosable, remembered, and given
    /// whenever the source (lens, crop, RAW format) allows; otherwise the largest size it really gives —
    /// never upscaled. nil = smaller than every fixed size: the frame's own size.
    private var effectiveHeic: HeicSize? {
        if camera.heicSize.megapixels <= heicSourceMP * 1.05 { return camera.heicSize }
        return HeicSize.allCases.last { $0.megapixels <= heicSourceMP * 1.05 }
    }
    private func fits(_ s: HeicSize) -> Bool { s.megapixels <= heicSourceMP * 1.05 }

    var body: some View {
        // Full layout where it fits; on narrow screens (Display Zoom "Larger Text", mini: 320 pt) a
        // tighter one whose labels may shrink, so the bar can never get wider than the screen. A bar
        // wider than the screen widened the whole camera screen and cut it off on both sides.
        ViewThatFits(in: .horizontal) {
            bar(compact: false)
            bar(compact: true)
        }
        .frame(height: 44)
        .sheet(item: $exportItems) { items in
            ShareSheet(items: items.urls).ignoresSafeArea()
        }
    }

    /// One top-bar label: one line, always (it broke letter by letter once). Full layout: its own size;
    /// compact: shrinks a little before it would truncate, never pushes the bar wider.
    @ViewBuilder
    private func barLabel(_ text: Text, compact: Bool) -> some View {
        if compact {
            text.lineLimit(1).minimumScaleFactor(0.7).layoutPriority(1).frame(height: 44)
        } else {
            text.lineLimit(1).fixedSize().frame(height: 44)
        }
    }

    @ViewBuilder
    private func bar(compact: Bool) -> some View {
        let gap: CGFloat = compact ? 8 : 12
        let iconWidth: CGFloat = compact ? 38 : 44
        HStack(spacing: 0) {
            Menu {
                Picker("Source", selection: $camera.rawMode) {
                    if camera.proRAWSupported {
                        Text(sourceLabel(.proRAW)).tag(RawMode.proRAW)
                    }
                    Text(sourceLabel(.bayer)).tag(RawMode.bayer)
                }
            } label: {
                // The source only: ProRAW or Sensor RAW (HEIC when this camera has no RAW); sizes are in
                // the menu and flash up on a lens change. A multiple exposure is baked into the HEIC.
                barLabel(Text(camera.multiCount > 1 ? "MULTI" : kindName(shotKind))
                    .font(.system(size: 11, weight: .semibold)).tracking(1.5)
                    .foregroundColor(camera.multiCount > 1 || shotKind == .heic ? Theme.accent : Theme.text),
                    compact: compact)
            } primaryAction: {
                // A tap toggles ProRAW / Sensor RAW (Shai, 2026-12-14); a long press opens the menu.
                guard camera.proRAWSupported else { return }
                camera.rawMode = camera.rawMode == .proRAW ? .bayer : .proRAW
            }
            .guideAnchor("source")

            Rectangle().fill(Theme.border).frame(width: 1, height: 12)
                .padding(.horizontal, gap)

            Menu {
                Picker("Save", selection: $camera.saveMode) {
                    ForEach(SaveMode.allCases) { Text(saveLabel($0)).tag($0) }
                }
                // Every size stays choosable as the preferred maximum. ✓ = your choice; ● = what this lens
                // really gives when that's less (iOS menus can't grey out a row that must stay tappable).
                Section("HEIC size") {
                    ForEach(HeicSize.allCases) { s in
                        Button { camera.heicSize = s } label: {
                            let here = CaptureResolution.text(min(heicSourceMP, s.megapixels))
                            let text = fits(s) ? "HEIC \(s.rawValue)" : "HEIC \(s.rawValue) · \(here) on this lens"
                            if s == camera.heicSize {
                                Label(text, systemImage: "checkmark")
                            } else if s == effectiveHeic {
                                Label(text, systemImage: "smallcircle.filled.circle")
                            } else {
                                Text(text)
                            }
                        }
                    }
                    if effectiveHeic == nil {
                        // Smaller than every fixed size (e.g. a crop of a 12 MP sensor): the frame's own size.
                        Label("HEIC \(CaptureResolution.text(heicSourceMP)) · full frame", systemImage: "smallcircle.filled.circle")
                    }
                }
            } label: {
                // What really gets saved: no RAW on this camera (or MULTI) means HEIC only.
                barLabel(Text(camera.multiCount > 1 || shotKind == .heic ? "HEIC ONLY" : camera.saveMode.rawValue.uppercased())
                    .font(.system(size: 11)).tracking(0.9)
                    .foregroundColor(camera.multiCount > 1 || shotKind == .heic ? Theme.accent : Theme.secondary),
                    compact: compact)
            }

            Spacer(minLength: compact ? 4 : 16)

            // DISPLAY (Shai, 2026-12-15): steps through grid · level · clear · info only.
            let display = DisplayMode(rawValue: displayRaw) ?? .grid
            Button { displayRaw = display.next.rawValue } label: {
                Image(systemName: display.icon)
                    .font(.system(size: 16, weight: .light))
                    .overlay {
                        // Lenses + info (Shai, 2026-12-15): the clear rectangle with a smaller one inside.
                        if display == .text {
                            RoundedRectangle(cornerRadius: 1)
                                .stroke(lineWidth: 1)
                                .frame(width: 9, height: 5.5)
                        }
                    }
                    .foregroundStyle(Color(hex: 0xBDBDBD))
                    .frame(width: iconWidth, height: 44)
            }
            .accessibilityLabel(display.label)
            .padding(.trailing, compact ? 0 : 12)

            Button { camera.toggleFront() } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 16, weight: .light))
                    .foregroundStyle(camera.isFront ? Theme.accent : Color(hex: 0xBDBDBD))
                    .frame(width: iconWidth, height: 44)
            }
            .accessibilityLabel(camera.isFront ? "Switch to back camera" : "Switch to selfie camera")
            .padding(.trailing, compact ? 0 : 12)

            Menu {
                Button { showGuide = true } label: {
                    Label("How it works", systemImage: "questionmark.circle")
                }
                Button { showLUTManager = true } label: {
                    Label("Look Manager…", systemImage: "square.stack.3d.up")
                }
                // A face anywhere in the frame drives focus and exposure; a tap still sets the spot.
                Toggle("Face detection", isOn: $camera.faceDetection)
                // Off: PROCESS on a HEIC/JPEG has the edit tools only (Shai, 2026-12-17).
                Toggle("Allow look profiles when processing non-RAW photos", isOn: $nonRawLooks)
                // Every Share (library, photo, PROCESS) sends pictures in this format.
                Picker("Share pictures as", selection: $shareFormat) {
                    Text("JPEG — opens everywhere").tag(EditPipeline.Format.jpeg.rawValue)
                    Text("HEIC — half the size, Apple").tag(EditPipeline.Format.heic.rawValue)
                }
                .pickerStyle(.menu)
                // The matches learn by themselves; resetting and exporting is for development (Shai,
                // 2026-12-17: tucked away).
                Menu {
                    Section("Preview match · learned from \(camera.matchShots) shots") {
                        Button("Reset preview match", role: .destructive) { camera.resetMatch() }
                    }
                    Section("RAW match for cameras without RAW · \(camera.bridgeShots) shots") {
                        Button("Export RAW match") {
                            camera.exportBridge { urls in if !urls.isEmpty { exportItems = ShareItems(urls: urls) } }
                        }
                        .disabled(camera.bridgeShots == 0)
                        Button("Reset RAW match", role: .destructive) { camera.resetBridge() }
                    }
                    // ProRAW → sensor RAW translation (2026-12-18): calibrated with pairs of shots.
                    Section("ProRAW → sensor RAW · \(camera.translationPairs) pairs") {
                        Toggle("Calibrate: shoot pairs", isOn: $camera.pairCalibration)
                        Toggle("Apply to ProRAW", isOn: $camera.proRAWTranslationOn)
                        Button("Export ProRAW match") {
                            camera.exportTranslation { urls in if !urls.isEmpty { exportItems = ShareItems(urls: urls) } }
                        }
                        Button("Reset ProRAW match", role: .destructive) { camera.resetTranslation() }
                    }
                } label: {
                    Label("Developer", systemImage: "wrench.and.screwdriver")
                }
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 16, weight: .light))
                    .foregroundStyle(Color(hex: 0xBDBDBD))
                    .frame(width: iconWidth, height: 44)
            }
            .accessibilityLabel("Settings")
        }
        .padding(.leading, compact ? 12 : 18)
        .padding(.trailing, compact ? 2 : 8)
    }
}

// MARK: - Viewfinder overlays

private struct ViewfinderOverlay: View {
    @EnvironmentObject private var camera: CameraController
    let showGrid: Bool
    var showText = true
    let lutName: String?

    /// "RAW + HEIC · 24 MM · 48 MP": what gets saved, the lens, and the HEIC's real size (the RAW's when
    /// only RAW is saved). A camera without RAW, or MULTI, saves HEIC only.
    private var outputLine: String {
        let res = camera.resolution
        let kind = res.kind(for: camera.rawMode)
        let heicOnly = kind == .heic || camera.multiCount > 1 || camera.saveMode == .gradedOnly
        let format = heicOnly ? "HEIC" : (camera.saveMode == .rawOnly ? "RAW" : "RAW + HEIC")
        let lens = camera.isFront ? "FRONT"
            : camera.lenses.first(where: { $0.id == camera.currentLensID }).map { $0.macro ? "MACRO" : "\($0.focal) MM" } ?? ""
        let mp = format == "RAW" ? res.framed(kind)
            : res.heicOut(preferred: camera.heicSize, mode: camera.rawMode, appleLook: camera.baseLook == .apple)
        return [format, lens, CaptureResolution.text(mp)].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// MULTI and FLASH, when on — orange, their own line.
    private var modeLine: String {
        var parts: [String] = []
        if camera.multiCount > 1 { parts.append("MULTI ×\(camera.multiCount)") }
        if camera.flashOn && !camera.isFront { parts.append("FLASH") }
        if camera.pairCalibration { parts.append("CALIBRATING PRORAW · PAIRS") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if showGrid {
                    Path { p in
                        for i in 1...2 {
                            let x = geo.size.width * CGFloat(i) / 3
                            let y = geo.size.height * CGFloat(i) / 3
                            p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: geo.size.height))
                            p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: geo.size.width, y: y))
                        }
                    }
                    .stroke(Color.white.opacity(0.16), lineWidth: 0.5)
                }

                if showText {
                VStack {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 10) {
                            VStack(alignment: .leading, spacing: 5) {
                                CapsLabel(text: lutName.map { "LIVE · \($0.uppercased())" } ?? "LIVE",
                                          color: Theme.text.opacity(0.85), size: 10)
                                // What comes out (Shai, 2026-12-14): format · lens · the print's size.
                                CapsLabel(text: outputLine, color: Theme.text.opacity(0.85), size: 10)
                                if !modeLine.isEmpty {
                                    CapsLabel(text: modeLine, color: Theme.accent, size: 10)
                                }
                            }
                            .shadow(color: .black.opacity(0.4), radius: 2)
                            // Always on (Shai, 2026-12-14). Manual: how far the set exposure is from the meter.
                            // Auto: the camera follows its meter, so the needle shows the EV you dialled in.
                            ExposureMeter(offset: camera.isoAuto && camera.shutterAuto
                                          ? camera.evBias + camera.meterOffset : camera.meterOffset)
                        }
                        Spacer()
                        Histogram(bins: camera.histogram)
                            .frame(width: 84, height: 34)
                    }
                    Spacer()
                }
                .padding(14)
                }
            }
        }
    }
}

private struct Histogram: View {
    let bins: [Float]
    var body: some View {
        HStack(alignment: .bottom, spacing: 1) {
            ForEach(Array(bins.enumerated()), id: \.offset) { _, v in
                Rectangle()
                    .fill(Theme.text.opacity(0.7))
                    .frame(height: max(1, CGFloat(v) * 26))
            }
        }
        .padding(4)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .background(Color.black.opacity(0.38), in: RoundedRectangle(cornerRadius: 3))
        .opacity(bins.isEmpty ? 0 : 1)
    }
}

private struct ExposureMeter: View {
    let offset: Float
    var body: some View {
        let idx = Int((offset * 3).rounded()).clamped(to: -6...6) + 6
        HStack(alignment: .bottom, spacing: 5) {
            ForEach(0..<13, id: \.self) { i in
                Rectangle()
                    .fill(i == idx ? Theme.accent : Theme.text.opacity(0.75))
                    .frame(width: 1, height: i == idx ? 12 : (i == 6 ? 9 : 5))
            }
        }
        .accessibilityLabel(String(format: "Exposure %+.1f stops", offset))
    }
}

private struct FocusBracket: View {
    var ev: Float = 0
    var showEV = false
    var kelvin = 5500
    /// WB under the square (Shai, 2026-12-15), like EV beside it: while dragging, and whenever WB is manual.
    var showWB = false
    var focusing = false

    var body: some View {
        ZStack {
            if showEV {
                HStack(spacing: 6) {
                    Image(systemName: "sun.max").font(.system(size: 11, weight: .light))
                    Text(String(format: "%+.1f", ev))
                        .font(.system(size: 12, weight: .light).monospacedDigit())
                }
                .foregroundStyle(Theme.accent)
                .shadow(color: .black.opacity(0.5), radius: 2)
                .offset(x: 62)
            }
            if showWB {
                HStack(spacing: 5) {
                    Image(systemName: "thermometer.medium").font(.system(size: 11, weight: .light))
                    Text("\(kelvin)K")
                        .font(.system(size: 12, weight: .light).monospacedDigit())
                }
                .foregroundStyle(Theme.accent)
                .shadow(color: .black.opacity(0.5), radius: 2)
                .fixedSize()
                .offset(y: 50)
            }
            ForEach(0..<4, id: \.self) { i in
                Path { p in
                    p.move(to: CGPoint(x: 0, y: 12)); p.addLine(to: .zero); p.addLine(to: CGPoint(x: 12, y: 0))
                }
                .stroke(focusing ? Theme.text : Theme.accent, lineWidth: 1)
                .frame(width: 12, height: 12)
                .rotationEffect(.degrees(Double(i) * 90))
                .offset(x: i == 1 || i == 2 ? 26 : -26, y: i >= 2 ? 26 : -26)
            }
        }
        .frame(width: 64, height: 64)
    }
}

// MARK: - Info strip (ISO · SHUTTER · WB · FOCUS · EV)

private struct InfoStrip: View {
    @EnvironmentObject private var camera: CameraController
    @Binding var active: Param?

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Param.allCases) { p in
                let manual = !camera.isAuto(p)
                Button {
                    active = active == p ? nil : p
                } label: {
                    VStack(spacing: 5) {
                        HStack(spacing: 4) {
                            CapsLabel(text: p.title)
                                .lineLimit(1).minimumScaleFactor(0.7)
                            if camera.locked.contains(p) {
                                Image(systemName: "lock.fill").font(.system(size: 7, weight: .semibold))
                                    .foregroundStyle(Theme.accent)
                            } else {
                                Circle().fill(manual ? Theme.accent : Color.clear).frame(width: 4, height: 4)
                            }
                        }
                        Text(camera.valueLabel(p))
                            .font(.system(size: 17, weight: .light).monospacedDigit())
                            .foregroundStyle(manual ? Theme.text : Theme.muted)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(active == p ? Theme.surface : Color.clear)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(active == p ? Theme.accent : Color.clear).frame(height: 1)
                    }
                }
                .buttonStyle(BareButtonStyle())
            }
        }
        .frame(height: 64)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }
}

// MARK: - Dial for the active setting

private struct ParamDial: View {
    @EnvironmentObject private var camera: CameraController
    let param: Param
    /// AUTO (or 0 for EV) also closes the dial.
    var close: () -> Void = {}
    @State private var dragStart: Double?

    var body: some View {
        HStack(spacing: 8) {
            Button { camera.setAuto(param); close() } label: {
                Text(param == .ev ? "0" : "AUTO")
                    .font(.system(size: 10, weight: .semibold)).tracking(1.4)
                    .foregroundStyle(camera.isAuto(param) ? Theme.bg : Color(hex: 0xBDBDBD))
                    .padding(.horizontal, 12).frame(height: 30)
                    .background(camera.isAuto(param) ? Theme.accent : Color.clear, in: Capsule())
                    .overlay(Capsule().stroke(camera.isAuto(param) ? Color.clear : Color(hex: 0x333333)))
            }
            .buttonStyle(BareButtonStyle())

            // Lock (Shai, 2026-12-22): freeze ISO / shutter / WB where auto is right now; again → AUTO.
            if param == .iso || param == .shutter || param == .wb {
                let isLocked = camera.locked.contains(param)
                Button { camera.toggleLock(param) } label: {
                    Image(systemName: isLocked ? "lock.fill" : "lock.open")
                        .font(.system(size: 13, weight: .light))
                        .foregroundStyle(isLocked ? Theme.bg : Color(hex: 0xBDBDBD))
                        .frame(width: 34, height: 30)
                        .background(isLocked ? Theme.accent : Color.clear, in: Capsule())
                        .overlay(Capsule().stroke(isLocked ? Color.clear : Color(hex: 0x333333)))
                }
                .buttonStyle(BareButtonStyle())
                .accessibilityLabel(isLocked ? "Unlock, back to auto" : "Lock at the current value")
            }

            Button { camera.step(param, -1) } label: {
                Image(systemName: "chevron.left").font(.system(size: 13, weight: .light))
                    .frame(width: 36, height: 44)
            }
            .foregroundStyle(Theme.secondary)

            VStack(spacing: 10) {
                Text(camera.valueLabel(param))
                    .font(.system(size: 22, weight: .light).monospacedDigit())
                    .foregroundStyle(Theme.text)
                    .lineLimit(1).minimumScaleFactor(0.7)
                DialTicks()
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { g in
                        if dragStart == nil { dragStart = camera.normalized(param) }
                        let t = (dragStart ?? 0) - Double(g.translation.width) / 360
                        camera.setNormalized(param, t.clamped(to: 0...1))
                    }
                    .onEnded { _ in dragStart = nil }
            )

            Button { camera.step(param, +1) } label: {
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .light))
                    .frame(width: 36, height: 44)
            }
            .foregroundStyle(Theme.secondary)
        }
        .padding(.horizontal, 12)
    }
}

/// The dial's scale: 33 ticks, 6 pt apart where there's room (193 pt), closer on narrow screens, so the
/// dial never gets wider than the screen (it was 363 pt wide in all: cut off at 320 pt, Display Zoom).
private struct DialTicks: View {
    var body: some View {
        Canvas { ctx, size in
            let count = 33
            let gaps = CGFloat(count - 1)
            let pitch: CGFloat = min(6, (size.width - 1) / gaps)
            let x0: CGFloat = ((size.width - pitch * gaps) / 2).rounded()
            for i in 0..<count {
                let centre = i == 16
                let major = i % 4 == 0
                let h: CGFloat = centre ? 14 : (major ? 9 : 5)
                let x: CGFloat = x0 + (CGFloat(i) * pitch).rounded()
                let colour: Color = centre ? Theme.accent : (major ? Color(hex: 0x6A6A6A) : Color(hex: 0x3A3A3A))
                ctx.fill(Path(CGRect(x: x, y: 0, width: 1, height: h)), with: .color(colour))
            }
        }
        .frame(minWidth: 0, idealWidth: 193, maxWidth: 193)
        .frame(height: 14)
    }
}

// MARK: - Lenses

private struct LensRow: View {
    @EnvironmentObject private var camera: CameraController

    /// One button per slot, in focal order (48 and 35 share one).
    private var slots: [String] {
        var seen = Set<String>(), out: [String] = []
        for l in camera.lenses where seen.insert(l.slot).inserted { out.append(l.slot) }
        return out
    }


    var body: some View {
        HStack(spacing: slots.count > 5 ? 2 : 10) {          // six buttons with MACRO: tighter, fits 320 pt
            ForEach(slots, id: \.self) { slot in
                if let lens = camera.lensShown(inSlot: slot) {
                    let selected = lens.id == camera.currentLensID && !camera.isFront
                    Button { camera.tapLensSlot(slot) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 1) {
                            if lens.macro {
                                Image(systemName: "camera.macro")
                                    .font(.system(size: 15, weight: selected ? .semibold : .regular))
                            } else {
                                Text("\(lens.focal)")
                                    .font(.system(size: 14, weight: selected ? .medium : .regular).monospacedDigit())
                                if selected {
                                    Text("MM").font(.system(size: 8, weight: .semibold)).tracking(0.8)
                                }
                            }
                        }
                        .foregroundStyle(selected ? Theme.text : Theme.secondary)
                        .frame(minWidth: 46, minHeight: 36)
                        .overlay(alignment: .top) {
                            // A slot with two lenses (48 / 35): one dot each, in focal order (35 left),
                            // the filled one is the lens this button shoots with now. (Shai, 2026-12-14)
                            let pair = camera.lenses.filter { $0.slot == slot }.sorted { $0.focal < $1.focal }
                            if pair.count > 1 {
                                HStack(spacing: 3) {
                                    ForEach(pair, id: \.id) { l in
                                        let tint = selected ? Theme.text : Theme.secondary
                                        Circle()
                                            .strokeBorder(tint, lineWidth: 1)
                                            .background(Circle().fill(l.id == lens.id ? tint : .clear))
                                            .frame(width: 5, height: 5)
                                    }
                                }
                                .padding(.top, 3)
                                .accessibilityHidden(true)
                            }
                        }
                    }
                    .buttonStyle(BareButtonStyle())
                    .accessibilityLabel(lens.macro ? "Macro" : "\(lens.focal) millimetre")
                    .accessibilityHint(camera.lenses.filter { $0.slot == slot }.count > 1 ? "Tap again to switch" : "")
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)                   // headroom over the 48 / 35 dots (Shai, 2026-12-14)
        .background(Color.black.opacity(0.45), in: Capsule())
    }
}

// MARK: - Bottom bar

private struct BottomBar: View {
    @EnvironmentObject private var camera: CameraController
    @EnvironmentObject private var luts: LUTStore
    @EnvironmentObject private var gallery: GalleryModel
    @Binding var showStrip: Bool
    @Binding var showLatest: Bool
    @Binding var showGallery: Bool
    @Binding var showMulti: Bool
    let lookName: String?

    var body: some View {
        // Layout B: library · FLASH | shutter | MULTI · LOOK. The side columns are equally wide, so the
        // shutter stays centred; in each, equal spacers make the gap between the two buttons the same
        // as the gap to the shutter (≈24 pt at 390 wide, ≈7 pt at 320: Display Zoom, mini).
        // LOOK is 48 pt like the library thumbnail, so the sides mirror (48 + 44 | 44 + 48).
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
                                .id(first.localIdentifier)
                        } else {
                            Theme.surface
                        }
                        if camera.processingCount > 0 {
                            Color.black.opacity(0.45)
                            ProgressView().tint(Theme.text).scaleEffect(0.8)
                        }
                    }
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .accessibilityLabel("Open gallery")
                // The photo behind the thumbnail was deleted: show the newest one left (or none).
                // (Not by asking Photos for the old id: a just-deleted photo can still be found there.)
                .onChange(of: gallery.assets.map(\.localIdentifier)) { old, new in
                    guard let first = old.first, !new.contains(first) else { return }
                    camera.clearThumbnail()
                }
                // The last shot itself was deleted in the app (it needn't be the library's newest photo,
                // e.g. with All Photos or Favorites showing).
                .onChange(of: gallery.deletedIDs) { _, ids in
                    if let id = camera.lastShotID, ids.contains(id) { camera.clearThumbnail() }
                }
                Spacer(minLength: 6)
                FlashButton()
                Spacer(minLength: 6)
            }
            .frame(maxWidth: .infinity)

            Button { camera.capture() } label: {
                ZStack {
                    Circle().stroke(Theme.text, lineWidth: 1.5).frame(width: 70, height: 70)
                    Circle().fill(Theme.accent).frame(width: 56, height: 56)
                    if camera.multiCount > 1 {                // multiple exposure armed
                        Text("×\(camera.multiCount)")
                            .font(.system(size: 14, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Theme.bg)
                    }
                }
                .frame(width: 72, height: 72)
            }
            .accessibilityLabel(camera.multiCount > 1 ? "Take multiple exposure" : "Take photo")

            HStack(spacing: 0) {
                Spacer(minLength: 6)
                Button { showMulti = true } label: {
                    VStack(spacing: 3) {
                        CapsLabel(text: "MULTI").lineLimit(1).frame(height: 12)
                        Text(camera.multiCount > 1 ? "×\(camera.multiCount)" : "OFF")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(camera.multiCount > 1 ? Theme.accent : Theme.secondary)
                            .lineLimit(1)
                            .frame(height: 15)
                    }
                    .frame(width: 44, height: 48)
                }
                .accessibilityLabel("Multiple exposure")
                .disabled(camera.freeCount > 0)                 // not mid-run
                .opacity(camera.freeCount > 0 ? 0.35 : 1)
                Spacer(minLength: 6)
                Button { showStrip.toggle() } label: {
                    // Same two fixed lines as MULTI, so the labels line up even when the name shrinks to fit.
                    VStack(spacing: 3) {
                        CapsLabel(text: "LOOK").lineLimit(1).frame(height: 12)
                        Text(lookName?.uppercased() ?? "NONE")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(showStrip ? Theme.accent : Theme.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                            .frame(height: 15)
                    }
                    .frame(width: 48, height: 48)      // as wide as the library: the two sides mirror
                }
                .accessibilityLabel(showStrip ? "Hide looks" : "Show looks")
                .guideAnchor("look")
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
    }
}

/// FLASH: ON / OFF only (never AUTO), same two lines as MULTI. Greyed out on the selfie camera.
private struct FlashButton: View {
    @EnvironmentObject private var camera: CameraController

    var body: some View {
        let on = camera.flashOn && !camera.isFront
        Button { camera.flashOn.toggle() } label: {
            VStack(spacing: 3) {
                CapsLabel(text: "FLASH").lineLimit(1).frame(height: 12)
                Text(on ? "ON" : "OFF")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(on ? Theme.accent : Theme.secondary)
                    .lineLimit(1)
                    .frame(height: 15)
            }
            .frame(width: 44, height: 48)
        }
        .accessibilityLabel("Flash")
        .accessibilityValue(on ? "On" : "Off")
        .disabled(camera.isFront)
        .opacity(camera.isFront ? 0.35 : 1)
    }
}

// MARK: - Multiple exposure panel

/// Takes the lower screen: exposures, interval, blend. Closes with ✕ or a tap elsewhere.
private struct MultiPanel: View {
    @EnvironmentObject private var camera: CameraController
    let close: () -> Void

    var body: some View {
        // Fits the lower screen (~156 pt): header + three rows of 30 pt chips.
        VStack(spacing: 8) {
            HStack {
                CapsLabel(text: "MULTI")
                if camera.multiCount > 1 {
                    Text("saved as HEIC only · no RAW")
                        .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .light))
                        .frame(width: 44, height: 28)
                }
                .foregroundStyle(Theme.text)
                .accessibilityLabel("Close")
            }

            HStack(spacing: 6) {
                ForEach(1...5, id: \.self) { n in
                    chip(n == 1 ? "OFF" : "×\(n)", selected: camera.multiCount == n) {
                        camera.multiCount = n
                        if n == 1 { close() }          // OFF also closes the panel
                    }
                }
            }

            HStack(spacing: 6) {
                ForEach(CameraController.multiIntervals, id: \.self) { v in
                    let free = v == CameraController.freeInterval
                    chip(free ? "FREE" : String(format: "%.2g", v), selected: camera.multiInterval == v) {
                        camera.multiInterval = v
                    }
                    if !free && v == 1.0 { CapsLabel(text: "SEC") }
                }
            }
            .opacity(camera.multiCount > 1 ? 1 : 0.35)
            .disabled(camera.multiCount == 1)

            HStack(spacing: 6) {
                ForEach(MultiBlend.allCases) { b in
                    chip(b.short, selected: camera.multiBlend == b) { camera.multiBlend = b }
                }
            }
            .opacity(camera.multiCount > 1 ? 1 : 0.35)
            .disabled(camera.multiCount == 1)

            Spacer(minLength: 0)
        }
        .padding(.leading, 18)
        .padding(.trailing, 8)
        .padding(.top, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.bg)
    }

    private func chip(_ text: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: 12, weight: selected ? .semibold : .regular).monospacedDigit())
                .foregroundStyle(selected ? Theme.bg : Theme.text)
                .lineLimit(1).minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30)
                .background(selected ? Theme.accent : Color.clear, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(selected ? Color.clear : Theme.border))
        }
        .buttonStyle(BareButtonStyle())
    }
}

/// FREE multiple exposure: which frame of N was just taken, and ✕ to stop.
private struct FreeCounter: View {
    let taken: Int
    let count: Int
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Text("FREE  \(taken) / \(count)")
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(Theme.accent)
                .lineLimit(1).fixedSize()
                .padding(.leading, 12)
            Button(action: stop) {
                Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .frame(width: 36, height: 32)
            }
            .buttonStyle(BareButtonStyle())
            .accessibilityLabel("Stop multiple exposure")
        }
        .background(Color.black.opacity(0.62), in: Capsule())
    }
}
