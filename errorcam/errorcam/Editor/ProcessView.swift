import Photos
import SwiftUI

enum EditTab: String, CaseIterable, Identifiable {
    case light = "LIGHT", color = "COLOR", curve = "CURVE", texture = "TEXTURE", crop = "CROP"
    var id: String { rawValue }
}

/// Loads a photo's base, keeps its recipe, renders the screen preview off the main thread.
final class ProcessModel: ObservableObject {
    let asset: PHAsset
    @Published var recipe = EditRecipe() {
        didSet { if recipe != oldValue { render(); scheduleSave() } }
    }
    @Published private(set) var image: UIImage?
    @Published private(set) var original: UIImage?
    /// The photo as the library shows it, on screen at once while the RAW develops.
    @Published private(set) var placeholder: UIImage?
    @Published private(set) var label = "…"
    @Published private(set) var failed = false
    @Published private(set) var exporting = false
    @Published var message: String?
    /// While cropping, the preview shows the whole frame.
    @Published var showWholeFrame = false { didSet { if showWholeFrame != oldValue { render() } } }
    /// Zoomed in: the visible part rendered sharp from the full-resolution photo.
    @Published private(set) var detail: ZoomDetail?
    /// Goes up with every new preview (a stale sharp patch is dropped then).
    @Published private(set) var version = 0
    private let detailQueue = DispatchQueue(label: "errorcam.detail", qos: .userInitiated)
    private var detailGen = 0

    /// What the photo carries now; leaving the editor writes the photo only if this changed.
    private var committed = EditRecipe()
    private var full: EditBase?
    private var preview: EditBase?
    private let queue = DispatchQueue(label: "errorcam.process", qos: .userInitiated)
    private var pending: EditRecipe?
    private var rendering = false
    private var saveWork: DispatchWorkItem?

    init(asset: PHAsset) {
        self.asset = asset
        if let saved = MasterStore.recipe(for: asset.localIdentifier) { recipe = saved }
        committed = MasterStore.appliedRecipe(for: asset.localIdentifier) ?? EditRecipe()
    }

    var imageAspect: CGFloat {
        guard let e = full?.image.extent, e.height > 0 else { return 3.0 / 4.0 }
        return e.width / e.height
    }

    /// Width ÷ height as shown: a quarter turn swaps them (straightening keeps the shape).
    var shownAspect: CGFloat { recipe.rotation % 2 == 1 ? 1 / imageAspect : imageAspect }

    func load() {
        let o = PHImageRequestOptions()
        o.isNetworkAccessAllowed = true
        o.version = .current
        o.deliveryMode = .opportunistic
        PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 1600, height: 1600),
                                              contentMode: .aspectFit, options: o) { [weak self] img, _ in
            guard let img else { return }
            DispatchQueue.main.async {
                guard let self, self.image == nil else { return }
                self.placeholder = img
            }
        }
        EditPipeline.loadBase(asset: asset) { [weak self] base in
            guard let self else { return }
            guard let base else { DispatchQueue.main.async { self.failed = true }; return }
            let small = EditPipeline.preview(base)
            let orig = Self.cg(EditPipeline.process(small, EditRecipe(), crop: false))
            DispatchQueue.main.async {
                self.full = base
                self.preview = small
                self.label = base.label
                self.original = orig
                self.render()
            }
        }
    }

    func reset() { recipe = EditRecipe() }

    /// Latest-wins rendering: while one frame renders, only the newest recipe waits.
    private func render() {
        guard let preview else { return }
        version += 1
        detailGen += 1
        detail = nil
        pending = recipe
        guard !rendering else { return }
        rendering = true
        let whole = showWholeFrame
        queue.async { [weak self] in
            guard let self else { return }
            while true {
                let r: EditRecipe? = DispatchQueue.main.sync {
                    let p = self.pending
                    self.pending = nil
                    if p == nil { self.rendering = false }
                    return p
                }
                guard let r else { return }
                let img = Self.cg(EditPipeline.process(preview, r, crop: !whole))
                DispatchQueue.main.async { self.image = img }
            }
        }
    }

    /// Render `n` (normalised, top-left origin, on the picture as shown) from the full-resolution
    /// photo, about `maxPixels` wide. The newest request wins.
    func requestDetail(_ n: CGRect, maxPixels: CGFloat) {
        guard let full, n.width > 0, n.height > 0 else { return }
        detailGen += 1
        let gen = detailGen
        let r = recipe, whole = showWholeFrame
        detailQueue.async { [weak self] in
            let out = EditPipeline.process(full, r, crop: !whole)
            guard let region = detailRegion(n, in: out.extent) else { return }
            var img = out.cropped(to: region.pixels)
            let k = min(1, maxPixels / region.pixels.width)
            if k < 1 { img = img.transformed(by: CGAffineTransform(scaleX: k, y: k)) }
            guard let cg = EditPipeline.context.createCGImage(img, from: img.extent.integral, format: .RGBA8,
                                                              colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return }
            DispatchQueue.main.async {
                guard let self, self.detailGen == gen else { return }
                self.detail = ZoomDetail(image: cg, rect: region.normalized)
            }
        }
    }

    func clearDetail() {
        detailGen += 1
        detail = nil
    }

    private static func cg(_ img: CIImage) -> UIImage? {
        guard let cg = EditPipeline.context.createCGImage(img, from: img.extent,
                                                          format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        return UIImage(cgImage: cg)
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let r = recipe, id = asset.localIdentifier
        let w = DispatchWorkItem { MasterStore.save(r, for: id) }
        saveWork = w
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    /// Leaving the editor: the edit goes into the photo itself (a Photos edit — the original stays
    /// underneath and can be reverted). Back to no edits = revert to the original.
    func commit(failed: (() -> Void)? = nil, _ done: @escaping () -> Void) {
        let r = recipe
        MasterStore.save(r, for: asset.localIdentifier)
        guard r != committed, let full, !exporting else { done(); return }
        exporting = true
        let asset = self.asset
        queue.async { [weak self] in
            let err = EditWriter.write(r, base: full, to: asset)
            DispatchQueue.main.async {
                self?.exporting = false
                if let err { self?.message = err; failed?() } else {
                    self?.committed = r
                    MasterStore.saveApplied(r, for: asset.localIdentifier)
                    done()
                }
            }
        }
    }

    /// The copied edit over this photo's own framing.
    func paste() {
        guard let copied = EditClipboard.shared.recipe else { return }
        recipe = EditClipboard.merge(copied, onto: recipe)
        message = "EDIT PASTED"
    }

}

struct ProcessView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: ProcessModel
    @ObservedObject private var clipboard = EditClipboard.shared
    @EnvironmentObject private var gallery: GalleryModel
    private let asset: PHAsset
    @State private var askingShare = false
    @State private var sharing = false
    @State private var share: ShareItems?
    @State private var tab: EditTab = .light
    @State private var showOriginal = false
    @State private var curveChannel = 0
    /// In the CROP tab: showing the cropped result ([CROP] pressed) instead of the frame over the whole photo.
    @State private var cropApplied = false
    /// Pinch-zoom of the photo (not while the crop frame is up: there a pinch sets the frame).
    @State private var zoom = ZoomPan()
    @State private var pinchStart: ZoomPan?
    @State private var pinching = false
    @State private var panStart: CGSize?
    @State private var cropPinchStart: CropRect?
    @Environment(\.displayScale) private var displayScale

    init(asset: PHAsset) {
        self.asset = asset
        _model = StateObject(wrappedValue: ProcessModel(asset: asset))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            imageArea
            tabs
            // Sliders clear of the iOS home bar (Shai, 2026-12-15): tighter rows, room below the last one,
            // and a swipe up from the bottom edge needs a second swipe while PROCESS is open.
            ScrollView { panel.padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 30) }
                .frame(height: 250)
            // Room between the controls and the home bar (Shai, 2026-12-15: true of all PROCESS controls).
            Color.clear.frame(height: 18)
        }
        .defersSystemGestures(on: .bottom)
        .background(Theme.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear { model.load() }
        .onDisappear {
            // However PROCESS closes ([DONE], or the app returning to the viewfinder after 3 minutes
            // away), the edit goes into the photo — edits have no "save", they stick to the photo.
            model.commit {}
        }
        .confirmationDialog("SHARE AS", isPresented: $askingShare, titleVisibility: .visible) {
            Button("JPG") { shareEdit(raw: false) }
            Button("RAW (DNG)") { shareEdit(raw: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ShareText.rawNote(count: 1, withRaw: 1))
        }
        .sheet(item: $share) { items in
            ShareSheet(items: items.urls).ignoresSafeArea()
        }
        .onChange(of: tab) { _, t in
            cropApplied = false
            model.showWholeFrame = t == .crop
            zoom = ZoomPan()
        }
        .overlay(alignment: .top) {
            if let m = model.message {
                Text(m)
                    .font(Mono.font(12, bold: true))
                    .foregroundStyle(Theme.bg)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(m.hasPrefix("ERR") ? Theme.accent : Theme.text)
                    .padding(.top, 50)
                    .task(id: m) {
                        try? await Task.sleep(for: .seconds(2.5))
                        model.message = nil
                    }
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack {
            Button(model.exporting ? "[SAVING…]" : "[DONE]") { model.commit { dismiss() } }
                .font(Mono.font(12, bold: true)).foregroundStyle(Theme.text)
                .disabled(model.exporting)
            Spacer()
            VStack(spacing: 2) {
                Text("PROCESS").font(Mono.font(13, bold: true)).foregroundStyle(Theme.text)
                CapsLabel(text: "FROM \(model.label)", color: model.label == "JPG" ? Theme.secondary : Theme.accent, size: 9)
            }
            Spacer()
            // The same SHARE as in the library and the photo view: the edit goes into the photo first.
            Button(sharing ? "[ … ]" : "[SHARE]") {
                if gallery.hasRaw(asset) { askingShare = true } else { shareEdit(raw: false) }
            }
            .font(Mono.font(12, bold: true)).foregroundStyle(Theme.text)
            .disabled(sharing || model.exporting || model.image == nil)
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
    }

    private func shareEdit(raw: Bool) {
        sharing = true
        model.commit(failed: { sharing = false }) {
            gallery.shareFiles([asset], raw: raw) { urls in
                sharing = false
                if urls.isEmpty { model.message = "ERR could not prepare the file" } else { share = ShareItems(urls: urls) }
            }
        }
    }

    // MARK: Image

    /// The crop frame is up (a pinch sets the frame then, not the view).
    private var framing: Bool { tab == .crop && !cropApplied }

    private var imageArea: some View {
        GeometryReader { geo in
            let bounds = geo.size
            let shown = showOriginal ? model.original : (model.image ?? model.placeholder)
            let aspect = shown.map { $0.size.width / max($0.size.height, 1) } ?? model.shownAspect
            let fit = ZoomPan.fitted(aspect, in: bounds)
            ZStack {
                Theme.surface
                if model.failed {
                    Text("ERR could not load this photo").font(Mono.font(12)).foregroundStyle(Theme.accent)
                } else if let img = shown {
                    ZStack {
                        Image(uiImage: img).resizable()
                            .frame(width: fit.width, height: fit.height)
                        // Zoomed in: the visible part, sharp from the full-resolution photo.
                        if zoom.isZoomed, !showOriginal, let d = model.detail {
                            Image(decorative: d.image, scale: 1).resizable()
                                .frame(width: d.rect.width * fit.width, height: d.rect.height * fit.height)
                                .position(x: d.rect.midX * fit.width, y: d.rect.midY * fit.height)
                        }
                    }
                    .frame(width: fit.width, height: fit.height)
                    .scaleEffect(zoom.scale)
                    .offset(zoom.offset)
                } else {
                    Text("DEVELOPING…").font(Mono.font(12, bold: true)).foregroundStyle(Theme.muted)
                }
                if model.image == nil, model.placeholder != nil, !model.failed {
                    VStack { Spacer(); HStack { CapsLabel(text: "DEVELOPING…", color: Theme.text); Spacer() } }.padding(10)
                }
                if framing, model.image != nil {
                    CropOverlay(crop: Binding(get: { model.recipe.crop ?? .full },
                                              set: { model.recipe.crop = $0.isFull ? nil : $0 }),
                                aspect: aspectValue, imageAspect: model.shownAspect, bounds: geo.size)
                }
                if showOriginal {
                    VStack { HStack { CapsLabel(text: "ORIGINAL", color: Theme.text); Spacer() }; Spacer() }.padding(10)
                } else if tab != .crop {
                    VStack {
                        HStack(spacing: 6) {
                            if zoom.isZoomed {
                                Text(String(format: "%.1f×", zoom.scale))
                                    .font(Mono.font(10, bold: true)).foregroundStyle(Theme.text)
                                    .padding(.horizontal, 6).padding(.vertical, 3)
                                    .background(Color.black.opacity(0.55))
                            }
                            Spacer()
                            overlayButton("[COPY]") {
                                clipboard.copy(model.recipe)
                                model.message = "EDIT COPIED"
                            }
                            if clipboard.recipe != nil {
                                overlayButton("[PASTE]") { model.paste() }
                            }
                            overlayButton("[REVERT]") { model.reset() }
                        }
                        Spacer()
                    }
                    .padding(8)
                }
            }
            .frame(width: bounds.width, height: bounds.height)
            .clipped()
            .contentShape(Rectangle())
            // One finger: hold to see the photo without edits; zoomed in, drag to look around.
            // (While framing, the crop frame takes the touches.)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if pinching { panStart = nil; return }   // two fingers: the pinch moves it
                    if zoom.isZoomed {
                        showOriginal = false
                        if panStart == nil { panStart = zoom.offset }
                        guard let start = panStart else { return }
                        zoom.offset = CGSize(width: start.width + g.translation.width,
                                             height: start.height + g.translation.height)
                        zoom.clamp(fitted: fit, bounds: bounds)
                    } else if pinchStart == nil && cropPinchStart == nil {
                        showOriginal = true
                    }
                }
                .onEnded { _ in
                    showOriginal = false
                    panStart = nil
                },
                     including: framing ? .subviews : .all)
            // Two fingers: zoom the view and move it with the fingers, like Photos (while framing: the
            // frame zooms in on the photo instead).
            .gesture(PinchPan(onChanged: { m, a, b in
                pinching = true
                showOriginal = false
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
                guard !framing else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    zoom = zoom.isZoomed ? ZoomPan()
                        : ZoomPan.zoomed(from: ZoomPan(), to: 3, anchor: t.location, fitted: fit, bounds: bounds)
                }
            })
            // When the view settles, render what's on screen sharp.
            .task(id: DetailKey(zoom: zoom, version: model.version, original: showOriginal, framing: framing)) {
                guard zoom.isZoomed, !showOriginal, !framing else { return }
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                let n = zoom.visible(fitted: fit, bounds: bounds)
                model.requestDetail(n, maxPixels: n.width * fit.width * zoom.scale * displayScale)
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
            cropPinchStart = model.recipe.crop ?? .full
        }
        let m = Double(magnification)
        guard let c = cropPinchStart, c.w > 0, c.h > 0, m > 0 else { return }
        let lo: Double = max(0.05 / c.w, 0.05 / c.h)
        let hi: Double = min(1 / c.w, 1 / c.h)
        let f: Double = min(max(1 / m, lo), hi)
        let w = c.w * f, h = c.h * f
        let cx = c.x + c.w / 2, cy = c.y + c.h / 2
        let r = CropRect(x: min(max(cx - w / 2, 0), 1 - w), y: min(max(cy - h / 2, 0), 1 - h), w: w, h: h)
        model.recipe.crop = r.isFull ? nil : r
    }

    private func overlayButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(Mono.font(10, bold: true)).foregroundStyle(Theme.text)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(Color.black.opacity(0.55))
    }

    // MARK: Tabs

    private var tabs: some View {
        HStack(spacing: 0) {
            ForEach(EditTab.allCases) { t in
                Button { tab = t } label: {
                    Text(t.rawValue)
                        .font(Mono.font(11, bold: tab == t))
                        .foregroundStyle(tab == t ? Theme.text : Theme.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .overlay(alignment: .top) { Rectangle().fill(tab == t ? Theme.accent : .clear).frame(height: 2) }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    @ViewBuilder private var panel: some View {
        switch tab {
        case .light:
            VStack(spacing: 10) {
                SliderRow(title: "EXPOSURE", value: $model.recipe.exposure, range: -4...4, format: "%+.2f")
                SliderRow(title: "CONTRAST", value: $model.recipe.contrast)
                SliderRow(title: "HIGHLIGHTS", value: $model.recipe.highlights)
                SliderRow(title: "SHADOWS", value: $model.recipe.shadows)
                SliderRow(title: "WHITES", value: $model.recipe.whites)
                SliderRow(title: "BLACKS", value: $model.recipe.blacks)
            }
        case .color:
            VStack(spacing: 10) {
                SliderRow(title: "TEMP", value: $model.recipe.temperature)
                SliderRow(title: "TINT", value: $model.recipe.tint)
                SliderRow(title: "VIBRANCE", value: $model.recipe.vibrance)
                SliderRow(title: "SATURATION", value: $model.recipe.saturation)
                // 0 = off, 100 = a full negative; in between the highlights flip first (solarize).
                SliderRow(title: "SOLARIZATION", value: $model.recipe.invert, range: 0...1)
                HStack {
                    CapsLabel(text: "LOOK")
                    Spacer()
                    BoxedSegments(options: ["", "COL", "B&W", "NONE"],
                                  selection: Binding(get: { model.recipe.look ?? "" },
                                                     set: { model.recipe.look = $0.isEmpty ? nil : $0 })) {
                        $0.isEmpty ? "AS SHOT" : $0
                    }
                }
                SliderRow(title: "LOOK STRENGTH", value: $model.recipe.lookStrength, range: 0...1, neutral: 1)
            }
        case .curve:
            VStack(spacing: 10) {
                HStack {
                    BoxedSegments(options: [0, 1, 2, 3], selection: $curveChannel) { ["RGB", "R", "G", "B"][$0] }
                    Spacer()
                    Button("[RESET]") { setCurve(CurvePoint.identity) }
                        .font(Mono.font(11, bold: true)).foregroundStyle(Theme.muted)
                }
                CurveEditor(points: Binding(get: { curve }, set: { setCurve($0) }),
                            color: [Theme.text, Color(hex: 0xFF4A3A), Color(hex: 0x3AD06A), Color(hex: 0x4A8CFF)][curveChannel])
                    .frame(height: 190)
                CapsLabel(text: "TAP TO ADD · DRAG · DOUBLE-TAP A POINT TO REMOVE", size: 8)
            }
        case .texture:
            VStack(spacing: 10) {
                SliderRow(title: "HALATION", value: $model.recipe.halation, range: 0...1)
                SliderRow(title: "HALATION SIZE", value: $model.recipe.halationSize, range: 0...1, neutral: 0.5)
                SliderRow(title: "GRAIN MELT", value: $model.recipe.melt, range: 0...1)
                SliderRow(title: "MELT SIZE", value: $model.recipe.meltSize, range: 0...1, neutral: 0.5)
            }
        case .crop:
            VStack(alignment: .leading, spacing: 12) {
                CapsLabel(text: "RATIO")
                ScrollView(.horizontal, showsIndicators: false) {
                    BoxedSegments(options: Self.ratios,
                                  selection: Binding(get: { shownRatio }, set: { editCrop(); setAspect($0) })) { $0 }
                }
                SliderRow(title: "STRAIGHTEN",
                          value: Binding(get: { model.recipe.straighten },
                                         set: { v in editCrop(); model.recipe.straighten = abs(v) < 0.05 ? 0 : v }),
                          range: -45...45, format: "%+.1f°")
                HStack(spacing: 14) {
                    Button("[ROTATE]") { editCrop(); model.recipe.rotateClockwise() }
                    Button("[MIRROR]") { editCrop(); model.recipe.mirror() }
                    Spacer()
                    // Show the cropped picture, and back to the frame.
                    Button(cropApplied ? "[EDIT]" : "[CROP]") {
                        cropApplied.toggle()
                        model.showWholeFrame = !cropApplied
                    }
                    .foregroundStyle(Theme.accent)
                    Button("[RESET]") {
                        editCrop()
                        model.recipe.crop = nil; model.recipe.cropAspect = nil
                        model.recipe.rotation = 0; model.recipe.mirrored = false; model.recipe.straighten = 0
                    }
                    .foregroundStyle(Theme.muted)
                }
                .font(Mono.font(11, bold: true))
                .foregroundStyle(Theme.text)
                .buttonStyle(.plain)
            }
        }
    }

    private var resetAll: some View {
        HStack {
            Spacer()
            Button("[RESET ALL EDITS]") { model.reset() }
                .font(Mono.font(10, bold: true)).foregroundStyle(Theme.secondary)
        }
    }

    // MARK: Curve / crop helpers

    private var curve: [CurvePoint] {
        switch curveChannel {
        case 1: model.recipe.curveR
        case 2: model.recipe.curveG
        case 3: model.recipe.curveB
        default: model.recipe.curveRGB
        }
    }

    private func setCurve(_ p: [CurvePoint]) {
        switch curveChannel {
        case 1: model.recipe.curveR = p
        case 2: model.recipe.curveG = p
        case 3: model.recipe.curveB = p
        default: model.recipe.curveRGB = p
        }
    }

    private static let ratios = ["FREE", "ORIG", "1:1", "4:5", "3:4", "2:3", "16:9", "9:16"]

    /// The ratio button that lights up: a turned "4:5" is "5:4", which isn't a button, so its partner lights.
    private var shownRatio: String {
        let a = model.recipe.cropAspect ?? "FREE"
        if Self.ratios.contains(a) { return a }
        let flipped = a.split(separator: ":").reversed().joined(separator: ":")
        return Self.ratios.contains(flipped) ? flipped : a
    }

    /// Back to the frame over the whole photo (after [CROP] showed the result).
    private func editCrop() {
        guard cropApplied else { return }
        cropApplied = false
        model.showWholeFrame = true
    }

    /// Width ÷ height of the locked ratio, in pixels; nil = free.
    private var aspectValue: CGFloat? {
        switch model.recipe.cropAspect {
        case nil, "FREE": return nil
        case "ORIG": return model.shownAspect
        case let s?:
            let p = s.split(separator: ":").compactMap { Double($0) }
            return p.count == 2 && p[1] > 0 ? CGFloat(p[0] / p[1]) : nil
        }
    }

    private func setAspect(_ a: String) {
        model.recipe.cropAspect = a == "FREE" ? nil : a
        guard let ratio = aspectValue else { return }
        // Largest centred rect of that ratio inside the current crop.
        let c = model.recipe.crop ?? .full
        let ia = model.shownAspect
        var w = c.w, h = c.w * Double(ia / ratio)
        if h > c.h { h = c.h; w = c.h * Double(ratio / ia) }
        model.recipe.crop = CropRect(x: c.x + (c.w - w) / 2, y: c.y + (c.h - h) / 2, w: w, h: h)
    }
}

// MARK: - Controls

/// Label and value above a hairline track. Drag anywhere on the track (it moves relative to where you
/// start, so a touch doesn't jump the value); double-tap the row to go back to the default.
struct SliderRow: View {
    let title: String
    @Binding var value: Double
    var range: ClosedRange<Double> = -1...1
    var neutral: Double = 0
    var format = "%+.0f"
    @State private var dragStart: Double?

    private var changed: Bool { abs(value - neutral) > 0.0001 }
    private func t(_ v: Double) -> CGFloat {
        CGFloat(((v - range.lowerBound) / (range.upperBound - range.lowerBound)).clamped(to: 0...1))
    }

    var body: some View {
        VStack(spacing: 2) {
            HStack {
                CapsLabel(text: title, color: changed ? Theme.text : Theme.secondary)
                Spacer()
                Text(display).font(Mono.font(12, bold: true)).foregroundStyle(changed ? Theme.accent : Theme.muted)
            }
            GeometryReader { geo in
                let w = max(geo.size.width, 1)
                let x = t(value) * w
                let n = t(neutral) * w
                ZStack(alignment: .leading) {
                    Rectangle().fill(Theme.line).frame(height: 1)
                    Rectangle().fill(Theme.border).frame(width: 1, height: 7).offset(x: n)
                    Rectangle().fill(changed ? Theme.accent : Theme.muted)
                        .frame(width: abs(x - n), height: 2).offset(x: min(x, n))
                    Rectangle().fill(changed ? Theme.accent : Theme.muted)
                        .frame(width: 10, height: 14).offset(x: x - 5)
                }
                .frame(width: w, height: geo.size.height)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1)
                    .onChanged { g in
                        if dragStart == nil { dragStart = Double(t(value)) }
                        let nt = ((dragStart ?? 0) + Double(g.translation.width / w)).clamped(to: 0...1)
                        value = range.lowerBound + nt * (range.upperBound - range.lowerBound)
                    }
                    .onEnded { _ in dragStart = nil })
            }
            .frame(height: 26)
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded { value = neutral })
    }

    private var display: String {
        guard format == "%+.0f" else { return String(format: format, value) }
        return String(format: range.lowerBound >= 0 ? "%.0f" : "%+.0f", value * 100)
    }
}

/// Monotone curve with draggable points, drawn on a 4×4 grid.
struct CurveEditor: View {
    @Binding var points: [CurvePoint]
    var color: Color
    @State private var dragging: Int?

    var body: some View {
        GeometryReader { geo in
            let s = geo.size
            Canvas { ctx, size in
                var grid = Path()
                for i in 1..<4 {
                    let f = CGFloat(i) / 4
                    grid.move(to: CGPoint(x: size.width * f, y: 0)); grid.addLine(to: CGPoint(x: size.width * f, y: size.height))
                    grid.move(to: CGPoint(x: 0, y: size.height * f)); grid.addLine(to: CGPoint(x: size.width, y: size.height * f))
                }
                ctx.stroke(grid, with: .color(Theme.line), lineWidth: 1)
                var diag = Path()
                diag.move(to: CGPoint(x: 0, y: size.height)); diag.addLine(to: CGPoint(x: size.width, y: 0))
                ctx.stroke(diag, with: .color(Theme.hairline), lineWidth: 1)
                let n = 128
                let ys = EditPipeline.sampleCurve(points, n: n)
                var curve = Path()
                for i in 0..<n {
                    let p = CGPoint(x: size.width * CGFloat(i) / CGFloat(n - 1), y: size.height * (1 - CGFloat(ys[i])))
                    i == 0 ? curve.move(to: p) : curve.addLine(to: p)
                }
                ctx.stroke(curve, with: .color(color), lineWidth: 1.5)
                for p in points {
                    let c = CGPoint(x: size.width * p.x, y: size.height * (1 - p.y))
                    ctx.stroke(Path(CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)), with: .color(color), lineWidth: 1.5)
                }
            }
            .background(Theme.surface)
            .overlay(Rectangle().stroke(Theme.border, lineWidth: 1))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    let p = CurvePoint(x: (g.location.x / s.width).clamped(to: 0...1), y: (1 - g.location.y / s.height).clamped(to: 0...1))
                    if dragging == nil {
                        if let i = nearest(g.startLocation, s) { dragging = i }
                        else {
                            points.append(p)
                            points.sort { $0.x < $1.x }
                            dragging = points.firstIndex(of: p)
                        }
                    }
                    guard let i = dragging, points.indices.contains(i) else { return }
                    var q = p
                    // Ends stay at the ends; inner points stay between their neighbours.
                    if i == 0 { q.x = 0 } else if i == points.count - 1 { q.x = 1 }
                    else { q.x = q.x.clamped(to: (points[i - 1].x + 0.01)...(points[i + 1].x - 0.01)) }
                    points[i] = q
                }
                .onEnded { _ in dragging = nil })
            .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { t in
                if let i = nearest(t.location, s), i != 0, i != points.count - 1 { points.remove(at: i) }
            })
        }
    }

    private func nearest(_ loc: CGPoint, _ s: CGSize) -> Int? {
        var best: (Int, CGFloat)?
        for (i, p) in points.enumerated() {
            let dx: CGFloat = s.width * CGFloat(p.x) - loc.x
            let dy: CGFloat = s.height * CGFloat(1 - p.y) - loc.y
            let d: CGFloat = (dx * dx + dy * dy).squareRoot()
            if d < 24, d < (best?.1 ?? .infinity) { best = (i, d) }
        }
        return best?.0
    }
}

/// Crop frame over the whole image: drag the corners to resize, inside to move.
struct CropOverlay: View {
    @Binding var crop: CropRect
    var aspect: CGFloat?
    var imageAspect: CGFloat
    var bounds: CGSize
    @State private var start: CropRect?
    @State private var corner: Int?

    /// Where the image sits inside the view (scaled to fit).
    private var frame: CGRect {
        let s = min(bounds.width / imageAspect, bounds.height)
        let w = s * imageAspect, h = s
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    var body: some View {
        let f = frame
        let r = CGRect(x: f.minX + crop.x * f.width, y: f.minY + crop.y * f.height,
                       width: crop.w * f.width, height: crop.h * f.height)
        ZStack {
            Path { p in
                p.addRect(f)
                p.addRect(r)
            }
            .fill(Color.black.opacity(0.6), style: FillStyle(eoFill: true))
            Rectangle().stroke(Theme.text, lineWidth: 1).frame(width: r.width, height: r.height).position(x: r.midX, y: r.midY)
            Path { p in
                for i in 1..<3 {
                    let fx = r.minX + r.width * CGFloat(i) / 3, fy = r.minY + r.height * CGFloat(i) / 3
                    p.move(to: CGPoint(x: fx, y: r.minY)); p.addLine(to: CGPoint(x: fx, y: r.maxY))
                    p.move(to: CGPoint(x: r.minX, y: fy)); p.addLine(to: CGPoint(x: r.maxX, y: fy))
                }
            }
            .stroke(Theme.text.opacity(0.3), lineWidth: 0.5)
            ForEach(0..<4, id: \.self) { i in
                Rectangle().fill(Theme.accent).frame(width: 14, height: 14)
                    .position(x: i % 2 == 0 ? r.minX : r.maxX, y: i < 2 ? r.minY : r.maxY)
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 1)
            .onChanged { g in
                if start == nil {
                    start = crop
                    let corners = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                                   CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)]
                    corner = corners.indices.first { hypot(corners[$0].x - g.startLocation.x, corners[$0].y - g.startLocation.y) < 34 }
                }
                guard let s0 = start else { return }
                let dx = Double(g.translation.width / f.width), dy = Double(g.translation.height / f.height)
                var c = s0
                if let k = corner {
                    var x0 = s0.x, y0 = s0.y, x1 = s0.x + s0.w, y1 = s0.y + s0.h
                    if k % 2 == 0 { x0 += dx } else { x1 += dx }
                    if k < 2 { y0 += dy } else { y1 += dy }
                    x0 = x0.clamped(to: 0...1); x1 = x1.clamped(to: 0...1); y0 = y0.clamped(to: 0...1); y1 = y1.clamped(to: 0...1)
                    var w = max(x1 - x0, 0.05), h = max(y1 - y0, 0.05)
                    if let a = aspect {
                        let hFromW = w * Double(imageAspect / a)
                        if hFromW <= h { h = hFromW } else { w = h * Double(a / imageAspect) }
                    }
                    // Keep the opposite corner fixed.
                    let ax = k % 2 == 0 ? s0.x + s0.w : s0.x, ay = k < 2 ? s0.y + s0.h : s0.y
                    c = CropRect(x: k % 2 == 0 ? ax - w : ax, y: k < 2 ? ay - h : ay, w: w, h: h)
                    if c.x < 0 || c.y < 0 || c.x + c.w > 1.0001 || c.y + c.h > 1.0001 { return }
                } else {
                    c.x = (s0.x + dx).clamped(to: 0...(1 - s0.w))
                    c.y = (s0.y + dy).clamped(to: 0...(1 - s0.h))
                }
                crop = c
            }
            .onEnded { _ in start = nil; corner = nil })
    }
}
