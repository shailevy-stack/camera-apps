import SwiftUI
import Photos

/// Non-destructive RAW processing: profile (LUT) + settings, saved in the app, shared as HEIC or JPEG (or the DNG).
struct ProcessView: View {
    let asset: PHAsset
    @EnvironmentObject private var luts: LUTStore
    @EnvironmentObject private var edits: EditStore
    @Environment(\.dismiss) private var dismiss

    @StateObject private var engine = ProcessEngine()
    @ObservedObject private var clipboard = EditClipboard.shared
    @StateObject private var tiles = LUTStripModel()
    @State private var recipe = EditRecipe()
    @State private var loaded = false
    @State private var panel: Panel = .profile
    @State private var showOriginal = false
    @State private var askPresetName = false
    @AppStorage(BatchEdits.nonRawLooksKey) private var nonRawLooks = false
    @State private var presetName = ""
    /// The preset this edit started from (applied here, or shot with) — offered for updating.
    @State private var basedOn: UUID?
    @State private var askUpdateOrNew = false
    @State private var exporting = false
    @State private var toast: String?
    @State private var askingShare = false
    @State private var share: ShareItems?
    /// In the Crop tab: showing the cropped result (CROP pressed) instead of the frame over the whole photo.
    @State private var cropApplied = false
    /// Pinch-zoom of the photo (not while the crop frame is up: there a pinch sets the frame).
    @State private var zoom = ZoomPan()
    @State private var pinchStart: ZoomPan?
    @State private var pinching = false
    @State private var panStart: CGSize?
    @State private var cropPinchStart: CropRect?
    @Environment(\.displayScale) private var displayScale

    enum Panel: String, CaseIterable, Identifiable {
        case profile = "PROFILE", light = "LIGHT", color = "COLOR", curve = "CURVE", split = "SPLIT TONE",
             texture = "TEXTURE", effects = "MIST", crop = "CROP", vignette = "VIGNETTE", presets = "PRESETS"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            imageArea
                .overlay(alignment: .top) {
                    // One-time tip (once per build): how an edit becomes a look to shoot with. RAW only:
                    // presets are saved from DNGs.
                    if engine.ready && engine.isRaw {
                        GuideTip(key: ApparatGuide.processTipKey, text: ApparatGuide.processTip,
                                 style: ApparatGuide.style)
                            .padding(.top, 8)
                    }
                }
            tabs
            panelContent
                .frame(height: 216)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear(perform: load)
        // A HEIC/JPEG opens on the first tab it has.
        .onChange(of: engine.ready) { _, ready in
            if ready, !visiblePanels.contains(panel) { panel = visiblePanels.first ?? .light }
        }
        .onChange(of: panel) { _, p in
            setTiles(p == .profile)
            cropApplied = false
            engine.setCropEditing(p == .crop)
            zoom = ZoomPan()
        }
        .onChange(of: recipe) { _, new in
            guard loaded else { return }
            render()
            if new.profileStrength != tilesStrength { updateTileGrades() }
        }
        .task(id: recipe) {
            guard loaded else { return }
            try? await Task.sleep(for: .milliseconds(400))
            edits.save(recipe, for: asset.localIdentifier)
        }
        .onDisappear {
            guard loaded else { return }
            let id = asset.localIdentifier, r = recipe, store = edits
            store.save(r, for: id)
            engine.snapshotJPEG { data in
                MainActor.assumeIsolated { if let data, !r.isNeutral || r.hasBase { store.savePreview(data, for: id) } }
            }
        }
        .confirmationDialog("Share as", isPresented: $askingShare, titleVisibility: .visible) {
            Button("Picture (\(BatchEdits.pictureFormat.rawValue))") { shareEdit(.picture(BatchEdits.pictureFormat)) }
            Button("RAW (DNG)") { shareEdit(.raw) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ShareText.rawNote(count: 1, withRaw: 1))
        }
        .sheet(item: $share) { items in
            ShareSheet(items: items.urls).ignoresSafeArea()
        }
        .confirmationDialog(basedOnPreset.map { "Save “\($0.name)”?" } ?? "Save preset",
                            isPresented: $askUpdateOrNew, titleVisibility: .visible) {
            if let p = basedOnPreset {
                Button("Update “\(p.name)”") {
                    edits.updatePreset(p.id, from: recipe, asShotTemp: shotTemp, asShotTint: shotTint)
                    toast = "Updated \(p.name)"
                }
            }
            Button("Save as new preset…") { presetName = ""; askPresetName = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            let carried = PresetGroup.modified(in: recipe).map(\.label)
            Text(carried.isEmpty ? "Nothing has been changed yet." : "Carries: " + carried.joined(separator: ", "))
        }
        .alert("Save preset", isPresented: $askPresetName) {
            TextField("Name", text: $presetName)
            Button("Save") {
                basedOn = edits.addPreset(name: presetName, from: recipe, asShotTemp: shotTemp, asShotTint: shotTint)
                if let p = basedOnPreset { recipe.lookName = p.name }   // the photo view shows it (Shai, 2026-12-15)
                presetName = ""
                toast = "Preset saved"
            }
            Button("Cancel", role: .cancel) { presetName = "" }
        } message: {
            let carried = PresetGroup.modified(in: recipe).map(\.label)
            Text(carried.isEmpty ? "Nothing has been changed yet." : "Carries: " + carried.joined(separator: ", "))
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left").font(.system(size: 17, weight: .light))
                    .frame(width: 44, height: 44)
            }
            .foregroundStyle(Theme.text)
            .accessibilityLabel("Done")
            CameraButton()
            Spacer()
            // What's being processed: the RAW (ProRAW / sensor RAW) or the HEIC/JPEG.
            HStack(spacing: 6) {
                CapsLabel(text: "PROCESS", color: Theme.text, size: 11)
                if !engine.sourceKind.isEmpty {
                    CapsLabel(text: engine.sourceKind, color: engine.isRaw ? Theme.text : Theme.accent, size: 9)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Theme.border))
                }
            }
            Spacer()
            // Share, exactly like the library's and the photo view's: this edit, rendered full size.
            Button {
                if engine.isRaw { askingShare = true } else { shareEdit(.picture(BatchEdits.pictureFormat)) }
            } label: {
                Group {
                    if exporting {
                        ProgressView().tint(Theme.text)
                    } else {
                        Image(systemName: "square.and.arrow.up").font(.system(size: 18, weight: .light))
                    }
                }
                .foregroundStyle(Theme.accent)
                .frame(width: 44, height: 44)
            }
            .disabled(exporting || !loaded)
            .accessibilityLabel("Share")
        }
        .padding(.horizontal, 8)
        .frame(height: 52)
    }

    // MARK: - Image

    /// The crop frame is up (a pinch sets the frame then, not the view).
    private var framing: Bool { panel == .crop && !cropApplied }

    /// Width ÷ height of the picture on screen: the whole turned photo while framing, else the crop.
    private var displayAspect: CGFloat {
        let s = shownSize
        guard s.width > 0, s.height > 0 else { return 0 }
        let c = framing ? CropRect.full : (recipe.crop ?? .full)
        return (s.width * CGFloat(c.w)) / (s.height * CGFloat(c.h))
    }

    private var imageArea: some View {
        GeometryReader { geo in
            let bounds = geo.size
            let fit = ZoomPan.fitted(displayAspect, in: bounds)
            imageLayers(bounds: bounds, fit: fit)
                .frame(width: bounds.width, height: bounds.height)
                .clipped()
                .contentShape(Rectangle())
                // Zoomed in: one finger drags to look around.
                .gesture(DragGesture(minimumDistance: 4)
                    .onChanged { g in
                        guard !pinching else { panStart = nil; return }   // two fingers: the pinch moves it
                        if panStart == nil { panStart = zoom.offset }
                        guard let start = panStart else { return }
                        zoom.offset = CGSize(width: start.width + g.translation.width,
                                             height: start.height + g.translation.height)
                        zoom.clamp(fitted: fit, bounds: bounds)
                    }
                    .onEnded { _ in panStart = nil },
                         including: zoom.isZoomed ? .all : .subviews)
                // Two fingers: zoom the view and move it with the fingers, like Photos (while framing:
                // the frame zooms in on the photo instead).
                .gesture(PinchPan(onChanged: { m, a, b in
                    pinching = true
                    if framing {
                        pinchFrame(m)
                    } else {
                        if pinchStart == nil { pinchStart = zoom }
                        guard let start = pinchStart else { return }
                        zoom = ZoomPan.pinched(from: start, by: m, from: a, to: b, fitted: fit, bounds: bounds)
                    }
                }, onEnded: {
                    pinching = false
                    pinchStart = nil
                    cropPinchStart = nil
                }))
                // Double-tap: in to 3× where tapped, or back to the whole photo.
                .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { t in
                    guard !framing, engine.ready else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        zoom = zoom.isZoomed ? ZoomPan()
                            : ZoomPan.zoomed(from: ZoomPan(), to: 3, anchor: t.location, fitted: fit, bounds: bounds)
                    }
                })
                // When the view settles, render what's on screen sharp from the full-size file.
                .task(id: DetailKey(zoom: zoom, version: engine.version, original: showOriginal, framing: framing)) {
                    guard zoom.isZoomed, !showOriginal, !framing, loaded else { return }
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled else { return }
                    let n = zoom.visible(fitted: fit, bounds: bounds)
                    engine.requestDetail(recipe, grade: grade(recipe), rect: n,
                                         maxPixels: n.width * fit.width * zoom.scale * displayScale)
                }
        }
    }

    private struct DetailKey: Equatable {
        let zoom: ZoomPan
        let version: Int
        let original: Bool
        let framing: Bool
    }

    /// While framing, a pinch zooms the frame in on the photo (spread = tighter crop), about its centre,
    /// keeping its shape.
    private func pinchFrame(_ magnification: CGFloat) {
        if cropPinchStart == nil {
            editCrop()
            cropPinchStart = recipe.crop ?? .full
        }
        let m = Double(magnification)
        guard let c = cropPinchStart, c.w > 0, c.h > 0, m > 0 else { return }
        let lo: Double = max(0.05 / c.w, 0.05 / c.h)
        let hi: Double = min(1 / c.w, 1 / c.h)
        let f: Double = min(max(1 / m, lo), hi)
        let w = c.w * f, h = c.h * f
        let cx = c.x + c.w / 2, cy = c.y + c.h / 2
        let r = CropRect(x: min(max(cx - w / 2, 0), 1 - w), y: min(max(cy - h / 2, 0), 1 - h), w: w, h: h)
        recipe.crop = r.isFull ? nil : r
    }

    private func imageLayers(bounds: CGSize, fit: CGSize) -> some View {
        ZStack {
            Color.black
            ZStack {
                EditorCanvas(renderer: engine.renderer)
                    .frame(width: fit.width, height: fit.height)
                // Zoomed in: the visible part, sharp from the full-resolution file.
                if zoom.isZoomed, !showOriginal, let d = engine.detail {
                    Image(decorative: d.image, scale: 1).resizable()
                        .frame(width: d.rect.width * fit.width, height: d.rect.height * fit.height)
                        .position(x: d.rect.midX * fit.width, y: d.rect.midY * fit.height)
                }
            }
            .frame(width: fit.width, height: fit.height)
            .scaleEffect(zoom.scale)
            .offset(zoom.offset)
            .opacity(engine.ready ? 1 : 0)
            if framing && engine.ready {
                CropOverlay(crop: Binding(get: { recipe.crop ?? .full },
                                          set: { recipe.crop = $0.isFull ? nil : $0 }),
                            ratio: cropRatio, imageSize: shownSize)
            }
            if let error = engine.loadError {
                Text(error).font(.system(size: 13)).foregroundStyle(Theme.secondary)
            } else if !engine.ready {
                ProgressView().tint(Theme.text)
            }
            VStack {
                HStack(spacing: 6) {
                    if showOriginal {
                        CapsLabel(text: "AS SHOT", color: Theme.text)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Color.black.opacity(0.55), in: Capsule())
                    }
                    Spacer()
                    if loaded && panel != .crop && !showOriginal {
                        pill("COPY") {
                            clipboard.copy(recipe)
                            toast = "Edit copied"
                        }
                        if let copied = clipboard.recipe {
                            pill("PASTE") {
                                recipe = EditClipboard.merge(copied, onto: recipe, isRaw: engine.isRaw)
                                toast = "Edit pasted"
                            }
                        }
                    }
                }
                if zoom.isZoomed && !showOriginal {
                    HStack {
                        Text(String(format: "%.1f×", zoom.scale))
                            .font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(Theme.text)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Color.black.opacity(0.55), in: Capsule())
                        Spacer()
                    }
                }
                Spacer()
                if let toast {
                    Text(toast).font(.system(size: 12)).foregroundStyle(Theme.text)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Theme.raised, in: Capsule())
                        .task(id: toast) {
                            try? await Task.sleep(for: .seconds(2.5))
                            self.toast = nil
                        }
                }
            }
            .padding(10)
            // On the photo itself, not the whole area: a photo scaled down to fit keeps COPY / PASTE
            // inside its edges (Shai, 2026-12-17).
            .frame(width: fit.width > 1 ? min(fit.width, bounds.width) : bounds.width,
                   height: fit.height > 1 ? min(fit.height, bounds.height) : bounds.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        // Press and hold: compare with the photo as shot (not while zoomed: a finger then pans).
        .onLongPressGesture(minimumDuration: 0.12, maximumDistance: 40, perform: {}, onPressingChanged: { on in
            guard panel != .crop, !(on && zoom.isZoomed) else { return }
            if showOriginal != on {
                showOriginal = on
                engine.setShowOriginal(on)
            }
        })
    }

    private func pill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            CapsLabel(text: title, color: Theme.text, size: 9)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.black.opacity(0.55), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Panels

    /// Presets are for DNGs only (Shai, 2026-12-17). Looks on a HEIC/JPEG only with Settings › Look profiles
    /// for non-RAW photos on — or when the photo already has one (so it can still be taken off).
    private var visiblePanels: [Panel] {
        Panel.allCases.filter { p in
            if engine.isRaw { return true }
            switch p {
            case .presets: return false
            case .profile: return nonRawLooks || recipe.profileID != nil
            default: return true
            }
        }
    }

    private var tabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 0) {
            ForEach(visiblePanels) { p in
                Button { panel = p } label: {
                    CapsLabel(text: p.rawValue, color: panel == p ? Theme.text : Theme.secondary, size: 10)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 40)
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(panel == p ? Theme.accent : Color.clear).frame(height: 1)
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 4)
        }
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    @ViewBuilder private var panelContent: some View {
        switch panel {
        case .profile:
            VStack(spacing: 6) {
                LUTStrip(model: tiles,
                         items: [StripItem(id: LUTStripModel.noneID, title: "NONE")]
                            + luts.entries.map { StripItem(id: $0.id, title: $0.title.uppercased()) },
                         selectedID: recipe.profileID ?? LUTStripModel.noneID,
                         onSelect: { id in
                             recipe.profileID = id == LUTStripModel.noneID ? nil : id
                             // A LUT picked on its own (no preset) is the photo's look now.
                             if basedOn == nil { recipe.lookName = recipe.profileID.flatMap { pid in luts.entries.first { $0.id == pid }?.title } }
                         },
                         height: 100)
                .padding(.top, 12)
                SliderRow(title: "STRENGTH", value: $recipe.profileStrength, range: 0...1, neutral: 1,
                          centered: false) { "\(Int(($0 * 100).rounded()))%" }
                    .disabled(recipe.profileID == nil)
                    .opacity(recipe.profileID == nil ? 0.35 : 1)
                Spacer(minLength: 0)
            }
        case .light:
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    SliderRow(title: "EXPOSURE", value: $recipe.exposure, range: -4...4, neutral: 0, height: 29) {
                        String(format: "%+.2f", $0)
                    }
                    // Apple's local tone mapping, stored in ProRAW files: off by default (2026-12-20); raising it
                    // keeps the mid grey and compresses (highlights down, shadows up).
                    SliderRow(title: "SMART HDR", value: $recipe.smartHDR, range: 0...1, neutral: 0,
                              centered: false, height: 29) { engine.hasSmartHDR ? "\(Int(($0 * 100).rounded()))" : "—" }
                        .disabled(!engine.hasSmartHDR)
                        .opacity(engine.hasSmartHDR ? 1 : 0.35)
                    bipolar("CONTRAST", $recipe.contrast, height: 29)
                    bipolar("HIGHLIGHTS", $recipe.highlights, height: 29)
                    bipolar("SHADOWS", $recipe.shadows, height: 29)
                    bipolar("WHITES", $recipe.whites, height: 29)
                    bipolar("BLACKS", $recipe.blacks, height: 29)
                }
                .padding(.vertical, 4)
                Spacer(minLength: 0)
            }
        case .color:
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    SliderRow(title: "TEMP", value: temperature, range: 2000...10000,
                              neutral: Double(engine.asShot?.temperature ?? 5500), centered: false) {
                        "\(Int(($0 / 50).rounded() * 50))K"
                    }
                    SliderRow(title: "TINT", value: tint, range: -150...150,
                              neutral: Double(engine.asShot?.tint ?? 0), centered: false) {
                        String(format: "%+.0f", $0)
                    }
                    bipolar("VIBRANCE", $recipe.vibrance)
                    bipolar("SATURATION", $recipe.saturation)
                }
                .padding(.vertical, 6)
                Spacer(minLength: 0)
            }
        case .curve:
            curvePanel
        case .split:
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    SliderRow(title: "SHADOW HUE", value: $recipe.shadowHue, range: 0...360, neutral: 220,
                              centered: false, hueTrack: true) { "\(Int($0))°" }
                    SliderRow(title: "SHADOWS", value: $recipe.shadowAmount, range: 0...1, neutral: 0,
                              centered: false) { "\(Int(($0 * 100).rounded()))" }
                    SliderRow(title: "HIGHLT HUE", value: $recipe.highlightHue, range: 0...360, neutral: 45,
                              centered: false, hueTrack: true) { "\(Int($0))°" }
                    SliderRow(title: "HIGHLIGHTS", value: $recipe.highlightAmount, range: 0...1, neutral: 0,
                              centered: false) { "\(Int(($0 * 100).rounded()))" }
                    SliderRow(title: "SPLIT POINT", value: $recipe.splitPoint, range: 0...1, neutral: 0.5) {
                        "\(Int(($0 * 100).rounded()))"
                    }
                }
                .padding(.vertical, 6)
                Spacer(minLength: 0)
            }
        case .effects:
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    HStack {
                        CapsLabel(text: "MIST FILTER")
                        Spacer()
                        BoxedSegments(options: [false, true], selection: $recipe.mistWhite) { $0 ? "WHITE" : "BLACK" }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 6)
                    SliderRow(title: "STRENGTH", value: $recipe.mistAmount, range: 0...1, neutral: 0,
                              centered: false) { "\(Int(($0 * 100).rounded()))" }
                    SliderRow(title: "GLOW SIZE", value: $recipe.mistSize, range: 0...1, neutral: 0.5) {
                        "\(Int(($0 * 100).rounded()))"
                    }
                }
                .padding(.vertical, 6)
                Spacer(minLength: 0)
            }
        case .texture:
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    // Zero (at 20% of the bar) = no sharpening; the short left part goes softer than neutral.
                    SliderRow(title: "SHARPEN", value: $recipe.sharpness, range: -0.25...1, neutral: 0) {
                        $0 < 0 ? "−\(Int((-$0 / 0.25 * 100).rounded()))" : "\(Int(($0 * 100).rounded()))"
                    }
                    SliderRow(title: "RADIUS", value: $recipe.sharpRadius, range: 0...1, neutral: 0.5) {
                        String(format: "%.1f", 0.6 + $0 * 2.4)
                    }
                    // Noise: automatic for the photo's ISO until moved; double-tap returns to auto.
                    SliderRow(title: "NOISE", value: nrBinding(\.noiseReduction, auto: engine.autoNoise.luma),
                              range: 0...1, neutral: engine.autoNoise.luma, centered: false) {
                        recipe.noiseReduction == nil ? "AUTO" : "\(Int(($0 * 100).rounded()))"
                    }
                    SliderRow(title: "COLOR NOISE", value: nrBinding(\.colorNoiseReduction, auto: engine.autoNoise.color),
                              range: 0...1, neutral: engine.autoNoise.color, centered: false) {
                        recipe.colorNoiseReduction == nil ? "AUTO" : "\(Int(($0 * 100).rounded()))"
                    }
                }
                .padding(.vertical, 6)
                Spacer(minLength: 0)
            }
        case .crop:
            cropPanel
        case .vignette:
            // Post-crop vignette (Shai, 2026-12-15): centred on the framed photo, after the crop.
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    SliderRow(title: "STRENGTH", value: $recipe.vignette, range: -1...1, neutral: 0) {
                        String(format: "%+.1f EV", $0 * 2)
                    }
                    SliderRow(title: "MIDPOINT", value: $recipe.vignetteMidpoint, range: 0...1, neutral: 0.5) {
                        "\(Int(($0 * 100).rounded()))"
                    }
                    bipolar("ROUNDNESS", $recipe.vignetteRoundness)
                    SliderRow(title: "FEATHER", value: $recipe.vignetteFeather, range: 0...1, neutral: 0.5) {
                        "\(Int(($0 * 100).rounded()))"
                    }
                }
                .padding(.vertical, 6)
                Spacer(minLength: 0)
            }
        case .presets:
            presetsPanel
        }
    }

    private func nrBinding(_ key: WritableKeyPath<EditRecipe, Double?>, auto: Double) -> Binding<Double> {
        Binding(get: { recipe[keyPath: key] ?? auto },
                set: { v in recipe[keyPath: key] = abs(v - auto) < 0.004 ? nil : v })
    }

    private static let cropRatios = ["FREE", "ORIGINAL", "1:1", "4:5", "3:2", "16:9"]

    /// The photo's size as shown: turned a quarter turn, width and height swap.
    private var shownSize: CGSize {
        let s = engine.imageSize
        return recipe.rotation % 2 == 1 ? CGSize(width: s.height, height: s.width) : s
    }

    /// Pixel ratio (w/h) of the locked aspect, or nil for free.
    private var cropRatio: Double? {
        guard let a = recipe.cropAspect else { return nil }
        if a == "ORIGINAL" { return shownSize.height > 0 ? Double(shownSize.width / shownSize.height) : nil }
        let parts = a.split(separator: ":").compactMap { Double($0) }
        return parts.count == 2 && parts[1] > 0 ? parts[0] / parts[1] : nil
    }

    /// "4:5" also counts as selected when the frame is rotated to "5:4".
    private func aspectSelected(_ a: String) -> Bool {
        let current = recipe.cropAspect ?? "FREE"
        if current == a { return true }
        guard a.contains(":") else { return false }
        let rotated = current.split(separator: ":").reversed().joined(separator: ":")
        return rotated == a
    }

    /// Back to the frame over the whole photo (after CROP showed the result).
    private func editCrop() {
        guard cropApplied else { return }
        cropApplied = false
        engine.setCropEditing(true)
    }

    private func setAspect(_ a: String?) {
        recipe.cropAspect = a
        guard let ratio = cropRatio else { return }
        recipe.crop = CropOverlay.centred(ratio: ratio, imageSize: shownSize)
        if recipe.crop?.isFull == true { recipe.crop = nil }
    }

    private var cropPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Self.cropRatios, id: \.self) { a in
                        let selected = aspectSelected(a)
                        Button { editCrop(); setAspect(a == "FREE" ? nil : a) } label: {
                            Text(a).font(.system(size: 10, weight: .semibold)).tracking(1)
                                .foregroundStyle(selected ? Theme.bg : Theme.text)
                                .padding(.horizontal, 10).frame(height: 30)
                                .background(selected ? Theme.text : Color.clear, in: RoundedRectangle(cornerRadius: 3))
                                .overlay(RoundedRectangle(cornerRadius: 3).stroke(Theme.border))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
            }
            HStack(spacing: 12) {
                Button { editCrop(); recipe.rotateClockwise() } label: {
                    Label("ROTATE", systemImage: "rotate.right").font(.system(size: 10, weight: .medium))
                }
                Button { editCrop(); recipe.mirror() } label: {
                    Label("MIRROR", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                        .font(.system(size: 10, weight: .medium))
                }
                Button {
                    // portrait ⇄ landscape for the locked ratio
                    guard let a = recipe.cropAspect, a.contains(":") else { return }
                    editCrop()
                    setAspect(a.split(separator: ":").reversed().joined(separator: ":"))
                } label: {
                    Label("FRAME", systemImage: "rectangle.portrait.rotate").font(.system(size: 10, weight: .medium))
                }
                .disabled(!(recipe.cropAspect?.contains(":") ?? false) || recipe.cropAspect == "1:1")
                Spacer()
                // Show the cropped picture (and back to the frame).
                Button {
                    cropApplied.toggle()
                    engine.setCropEditing(!cropApplied)
                } label: {
                    Text(cropApplied ? "EDIT" : "CROP").font(.system(size: 11, weight: .semibold)).tracking(1)
                        .foregroundStyle(Theme.accent)
                }
                Button {
                    editCrop()
                    recipe.crop = nil; recipe.cropAspect = nil; recipe.rotation = 0; recipe.mirrored = false
                    recipe.straighten = 0
                } label: {
                    Text("RESET").font(.system(size: 11, weight: .medium)).tracking(1)
                }
            }
            .labelStyle(.titleAndIcon)
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 18)
            // Small tilts; the picture crops in by itself so no corners go empty. Double-tap: level.
            SliderRow(title: "STRAIGHTEN",
                      value: Binding(get: { recipe.straighten },
                                     set: { v in editCrop(); recipe.straighten = abs(v) < 0.05 ? 0 : v }),
                      range: -45...45, neutral: 0) { String(format: "%+.1f°", $0) }
            Text("This photo's export only — presets never carry it. Drag inside the frame to move it, a corner to resize.")
                .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                .padding(.horizontal, 18)
            Spacer(minLength: 0)
        }
        .padding(.top, 12)
    }

    private var curveBinding: Binding<[CurvePoint]> {
        switch curveChannel {
        case 1: return $recipe.curveR
        case 2: return $recipe.curveG
        case 3: return $recipe.curveB
        default: return $recipe.curveRGB
        }
    }

    private var curvePanel: some View {
        let colors: [Color] = [Theme.text, Color(hex: 0xE5534B), Color(hex: 0x57AB5A), Color(hex: 0x539BF5)]
        return HStack(alignment: .top, spacing: 14) {
                VStack(spacing: 6) {
                    ForEach(0..<4, id: \.self) { i in
                        Button { curveChannel = i } label: {
                            Text(["RGB", "R", "G", "B"][i])
                                .font(.system(size: 10, weight: .semibold)).tracking(1)
                                .foregroundStyle(curveChannel == i ? Theme.bg : colors[i])
                                .frame(width: 44, height: 30)
                                .background(curveChannel == i ? colors[i] : Color.clear, in: RoundedRectangle(cornerRadius: 3))
                                .overlay(RoundedRectangle(cornerRadius: 3).stroke(Theme.border))
                        }
                        .buttonStyle(.plain)
                    }
                    Button { curveBinding.wrappedValue = CurvePoint.identity } label: {
                        CapsLabel(text: "RESET", size: 8).frame(width: 44, height: 26)
                    }
                    .buttonStyle(.plain)
                }
                // The curve takes the rest of the width.
                CurveEditor(points: curveBinding, color: colors[curveChannel])
                    .frame(maxWidth: .infinity)
                    .frame(height: 190)
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
    }

    private func bipolar(_ title: String, _ value: Binding<Double>, height: CGFloat = 34) -> some View {
        SliderRow(title: title, value: value, range: -1...1, neutral: 0, height: height) { "\(Int(($0 * 100).rounded()))" }
    }

    private var shotTemp: Double { Double(engine.asShot?.temperature ?? 5500) }
    private var shotTint: Double { Double(engine.asShot?.tint ?? 0) }

    /// The sliders show the effective WB (own setting + any preset bias).
    private var temperature: Binding<Double> {
        Binding(get: { recipe.effectiveWB(asShotTemp: shotTemp, asShotTint: shotTint).temp },
                set: { v in
                    if abs(v - shotTemp) < 1 { recipe.temperature = nil; recipe.tempShift = 0; return }
                    recipe.temperature = 1_000_000 / max(1_000_000 / v - recipe.tempShift, 40)
                })
    }

    private var tint: Binding<Double> {
        Binding(get: { recipe.effectiveWB(asShotTemp: shotTemp, asShotTint: shotTint).tint },
                set: { v in
                    if abs(v - shotTint) < 0.05 { recipe.tint = nil; recipe.tintShift = 0; return }
                    recipe.tint = v - recipe.tintShift
                })
    }

    private var presetsPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // Presets are RAW recipes (white balance, highlight headroom): saved from RAW photos only.
                presetRow(title: "SAVE PRESET…", subtitle: engine.isRaw ? nil : "From RAW photos only", accent: engine.isRaw) {
                    if basedOnPreset != nil { askUpdateOrNew = true } else { presetName = ""; askPresetName = true }
                }
                .disabled(!engine.isRaw)
                .opacity(engine.isRaw ? 1 : 0.45)
                ForEach(edits.presets) { p in
                    presetRow(title: p.name.uppercased(),
                              subtitle: profileTitle(p.recipe.profileID)
                                + " · " + p.groups.filter { $0 != .profile }.map(\.label).joined(separator: ", ")) {
                        recipe = recipe.applying(p)
                        recipe.lookName = p.name      // the photo view shows the look now on it (Shai, 2026-12-15)
                        basedOn = p.id
                    }
                    .contextMenu {
                        Button("Delete preset", role: .destructive) { edits.deletePreset(p.id) }
                    }
                }
                presetRow(title: "RESET ALL", subtitle: "Back to the photo as shot") {
                    recipe = recipe.asShotOnly
                }
            }
            .padding(.vertical, 6)
        }
    }

    private func presetRow(title: String, subtitle: String? = nil, accent: Bool = false,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 12, weight: .medium)).tracking(0.8)
                        .foregroundStyle(accent ? Theme.accent : Theme.text)
                    if let subtitle { CapsLabel(text: subtitle.uppercased()) }
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
        }
        .buttonStyle(.plain)
    }

    private func profileTitle(_ id: String?) -> String {
        guard let id else { return "No profile" }
        return luts.entries.first { $0.id == id }?.title ?? "Missing profile"
    }

    // MARK: - Work

    private func setTiles(_ on: Bool) {
        if on {
            let model = tiles
            engine.tileSink = { [weak model] frame in model?.push(frame) }
        } else {
            engine.tileSink = nil
        }
    }

    private func load() {
        setTiles(panel == .profile)
        engine.load(asset: asset) {
            recipe = edits.recipe(for: asset.localIdentifier) ?? EditRecipe()
            if let name = recipe.lookName { basedOn = edits.presets.first { $0.name == name }?.id }
            loaded = true
            updateTileGrades()
            render()
        }
    }

    private var basedOnPreset: EditPreset? {
        basedOn.flatMap { id in edits.presets.first { $0.id == id } }
    }

    private func grade(_ r: EditRecipe) -> Grade? {
        guard let id = r.profileID, let entry = luts.entries.first(where: { $0.id == id }),
              let g = luts.grade(for: entry) else { return nil }
        return Grade(lutID: g.lutID, lut: g.lut, space: g.space, intensity: Float(r.profileStrength))
    }

    @State private var tilesStrength: Double = -1
    @State private var curveChannel = 0

    private func updateTileGrades() {
        tilesStrength = recipe.profileStrength
        var list: [(id: String, grade: Grade?)] = [(LUTStripModel.noneID, nil)]
        for e in luts.entries {
            if let g = luts.grade(for: e) {
                list.append((e.id, Grade(lutID: g.lutID, lut: g.lut, space: g.space,
                                         intensity: Float(recipe.profileStrength))))
            }
        }
        tiles.setGrades(list)
    }

    private func render() {
        engine.render(recipe, grade: grade(recipe))
    }

    /// The same Share as in the library and the photo view, with this edit as it stands now.
    private func shareEdit(_ format: BatchEdits.ShareFormat) {
        exporting = true
        edits.save(recipe, for: asset.localIdentifier)
        let job = BatchEdits.Job(asset: asset, recipe: recipe, grade: grade(recipe))
        BatchEdits.shareFiles([job], as: format) { urls in
            exporting = false
            if urls.isEmpty { toast = "Couldn't prepare the photo" } else { share = ShareItems(urls: urls) }
        }
    }
}

/// Label · slider · value on one line. Drag anywhere on the line (moves relative to where you start);
/// double-tap the line or the dot to reset.
struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let neutral: Double
    var centered = true
    var hueTrack = false
    var height: CGFloat = 34
    let format: (Double) -> String
    @State private var dragStart: Double?

    init(title: String, value: Binding<Double>, range: ClosedRange<Double>, neutral: Double,
         centered: Bool = true, hueTrack: Bool = false, height: CGFloat = 34, format: @escaping (Double) -> String) {
        self.height = height
        self.title = title
        self._value = value
        self.range = range
        self.neutral = neutral
        self.centered = centered
        self.hueTrack = hueTrack
        self.format = format
    }

    private var changed: Bool { abs(value - neutral) > 0.0001 }
    private var t: Double { ((value - range.lowerBound) / (range.upperBound - range.lowerBound)).clamped(to: 0...1) }

    var body: some View {
        HStack(spacing: 12) {
            CapsLabel(text: title, color: changed ? Theme.text : Theme.secondary)
                .frame(width: 78, alignment: .leading)
            GeometryReader { geo in
                let w = max(geo.size.width, 1)
                let x = CGFloat(t) * w
                // The neutral mark sits where the neutral value is (the middle for ±, 20% for Sharpen).
                let tn = CGFloat(((neutral - range.lowerBound) / (range.upperBound - range.lowerBound)).clamped(to: 0...1))
                let origin: CGFloat = centered ? tn * w : 0
                ZStack(alignment: .leading) {
                    if hueTrack {
                        LinearGradient(colors: stride(from: 0.0, through: 1.0, by: 1.0 / 6).map {
                            Color(hue: $0, saturation: 0.75, brightness: 0.9)
                        }, startPoint: .leading, endPoint: .trailing)
                        .frame(height: 3)
                        .clipShape(Capsule())
                    }
                    Rectangle().fill(Theme.line).frame(height: 1)
                    if centered {
                        Rectangle().fill(Color(hex: 0x4A4A4A)).frame(width: 1, height: 7).offset(x: tn * w)
                    }
                    Rectangle().fill(changed ? Theme.text : Theme.muted)
                        .frame(width: abs(x - origin), height: 1).offset(x: min(x, origin))
                    Circle().fill(changed ? Theme.text : Theme.muted).frame(width: 11, height: 11).offset(x: x - 5.5)
                }
                .frame(width: w, height: height)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1)
                    .onChanged { g in
                        if dragStart == nil { dragStart = t }
                        let nt = ((dragStart ?? t) + Double(g.translation.width / w)).clamped(to: 0...1)
                        value = range.lowerBound + nt * (range.upperBound - range.lowerBound)
                    }
                    .onEnded { _ in dragStart = nil })
            }
            .frame(height: height)
            Text(format(value))
                .font(.system(size: 12, weight: .light).monospacedDigit())
                .foregroundStyle(changed ? Theme.accent : Theme.muted)
                .frame(width: 46, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded { value = neutral })
    }
}
