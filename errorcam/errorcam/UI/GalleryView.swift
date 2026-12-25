import SwiftUI
import Photos
import ImageIO

private struct PagerStart: Identifiable { let id: Int }
struct ShareItems: Identifiable {
    let id = UUID()
    let urls: [URL]
}

struct GalleryView: View {
    @EnvironmentObject private var gallery: GalleryModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.goToCamera) private var goToCamera
    @ObservedObject private var clipboard = EditClipboard.shared
    @State private var pager: PagerStart?
    /// Thumbnail next to the shutter opens straight into the latest photo.
    var openLatest = false
    @State private var didOpenLatest = false

    // Selecting: tap photos, then share, copy / paste an edit, or delete.
    @State private var selecting = false
    @State private var selected = Set<String>()
    @State private var busy: String?
    @State private var message: String?
    @State private var share: ShareItems?
    @State private var confirmClear = false
    /// Photos waiting for the RAW-or-JPG answer.
    @State private var shareAsk: [PHAsset] = []
    @State private var askingShare = false
    @State private var showTrash = false
    /// RAW offload (Shai, 2026-12-25): the sheet, then the folder picker.
    @State private var offloadAsk: [PHAsset]?
    @State private var offloadKeepCopy = true
    @State private var pickingFolder = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    private var selectedAssets: [PHAsset] { gallery.assets.filter { selected.contains($0.localIdentifier) } }
    private var allSelected: Bool { !gallery.assets.isEmpty && selected.count == gallery.assets.count }
    private var keptText: String {
        ByteCountFormatter.string(fromByteCount: gallery.keptBytes, countStyle: .file).uppercased()
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            HStack {
                CapsLabel(text: gallery.favoritesOnly ? "FAVORITES" : "LATEST")
                Spacer()
                Text("\(gallery.assets.count) FILES")
                    .font(Mono.font(11)).foregroundStyle(Theme.secondary)
                if !selecting {
                    Button("[SELECT]") { selecting = true }
                        .font(Mono.font(11, bold: true))
                        .foregroundStyle(gallery.assets.isEmpty ? Theme.secondary : Theme.text)
                        .disabled(gallery.assets.isEmpty)
                        .padding(.leading, 12)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            if gallery.keptBytes > 0 && !selecting {
                HStack {
                    CapsLabel(text: "RAW KEPT FOR PROCESS · \(keptText)", size: 9)
                    Spacer()
                    Button("[CLEAR]") { confirmClear = true }
                        .font(Mono.font(10, bold: true)).foregroundStyle(Theme.muted)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            ScrollView {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(Array(gallery.assets.enumerated()), id: \.element.localIdentifier) { index, asset in
                        let id = asset.localIdentifier
                        AssetThumbnail(asset: asset)
                            .aspectRatio(3.0 / 4.0, contentMode: .fit)
                            .overlay {
                                if selecting { SelectionMark(on: selected.contains(id)) }
                            }
                            .onTapGesture {
                                if selecting { toggle(id) } else { pager = PagerStart(id: index) }
                            }
                            .onLongPressGesture {
                                if !selecting {
                                    selecting = true
                                    selected = [id]
                                }
                            }
                    }
                }
                if gallery.assets.isEmpty {
                    Text(gallery.favoritesOnly ? "NO FAVORITES" : "NO FILES. TAKE ONE.")
                        .font(Mono.font(13))
                        .foregroundStyle(Theme.secondary)
                        .padding(.top, 80)
                }
            }

            if selecting { actionBar }
        }
        .background(Theme.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .overlay(alignment: .top) {
            if let m = message {
                Text(m)
                    .font(Mono.font(12, bold: true))
                    .foregroundStyle(Theme.bg)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(m.hasPrefix("ERR") ? Theme.accent : Theme.text)
                    .padding(.top, 60)
                    .task(id: m) {
                        try? await Task.sleep(for: .seconds(2.5))
                        message = nil
                    }
            }
        }
        .onAppear {
            gallery.reload()
            gallery.refreshKeptSize()
            if openLatest, !didOpenLatest, !gallery.assets.isEmpty {
                didOpenLatest = true
                pager = PagerStart(id: 0)
            }
        }
        .onChange(of: gallery.assets.map { $0.localIdentifier }) { _, ids in
            selected.formIntersection(ids)
        }
        .fullScreenCover(item: $pager) { start in
            AssetPager(index: start.id).environmentObject(gallery)
                .environment(\.goToCamera, goToCamera)
        }
        .sheet(item: $share) { items in
            ShareSheet(items: items.urls)
                .ignoresSafeArea()
        }
        .sheet(isPresented: $showTrash) {
            RecentlyDeletedView(trash: gallery.trash).environmentObject(gallery)
        }
        .sheet(isPresented: Binding(get: { offloadAsk != nil && !pickingFolder },
                                    set: { if !$0 && !pickingFolder { offloadAsk = nil } })) {
            if let assets = offloadAsk {
                OffloadSheet(withRaw: assets.filter { gallery.hasRaw($0) }.count,
                             withoutRaw: assets.filter { !gallery.hasRaw($0) }.count,
                             keepCopy: $offloadKeepCopy,
                             go: { pickingFolder = true }, cancel: { offloadAsk = nil })
                    .presentationDetents([.medium])
            }
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            let assets = offloadAsk ?? []
            offloadAsk = nil
            if case .success(let folder) = result { runOffload(assets, to: folder) }
        }
        .confirmationDialog("SHARE AS", isPresented: $askingShare, titleVisibility: .visible) {
            Button("JPG") { prepareShare(shareAsk, raw: false) }
            Button("RAW (DNG)") { prepareShare(shareAsk, raw: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ShareText.rawNote(count: shareAsk.count, withRaw: shareAsk.filter { gallery.hasRaw($0) }.count))
        }
        .confirmationDialog("Clear the RAW KORN keeps for PROCESS?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear \(keptText)", role: .destructive) { gallery.clearKept() }
        } message: {
            Text("Your photos and their edits stay in Photos. PROCESS will start again from the JPG, with fresh sliders.")
        }
    }

    // MARK: Header

    @ViewBuilder private var header: some View {
        HStack {
            if selecting {
                Button("[CANCEL]") { endSelecting() }
                    .font(Mono.font(14))
                    .foregroundStyle(Theme.muted)
                    .frame(minWidth: 44, minHeight: 44)
                    .padding(.leading, 10)
                    .disabled(busy != nil)
                Spacer()
                Text("\(selected.count) SELECTED")
                    .font(Mono.font(13, bold: true))
                    .foregroundStyle(Theme.text)
                Spacer()
                Button(allSelected ? "[NONE]" : "[ALL]") {
                    selected = allSelected ? [] : Set(gallery.assets.map { $0.localIdentifier })
                }
                .font(Mono.font(14))
                .foregroundStyle(Theme.text)
                .frame(minWidth: 44, minHeight: 44)
                .padding(.trailing, 10)
                .disabled(busy != nil)
            } else {
                Button("[DONE]") { dismiss() }
                    .font(Mono.font(14))
                    .foregroundStyle(Theme.muted)
                    .frame(minWidth: 44, minHeight: 44)
                    .padding(.leading, 10)
                Spacer()
                BoxedSegments(options: GalleryModel.Scope.allCases, selection: $gallery.scope) {
                    $0.rawValue
                }
                Spacer()
                // Recently deleted, from the top bar (Shai, 2026-12-16).
                TrashButton(trash: gallery.trash) { showTrash = true }
                Button { gallery.favoritesOnly.toggle() } label: {
                    Image(systemName: gallery.favoritesOnly ? "heart.fill" : "heart")
                        .font(.system(size: 17, weight: .light))
                        .foregroundStyle(gallery.favoritesOnly ? Theme.accent : Theme.text)
                        .frame(width: 44, height: 44)
                }
                .padding(.trailing, 8)
                .accessibilityLabel("Show favorites only")
            }
        }
        .frame(height: 56)
    }

    // MARK: Actions

    private var actionBar: some View {
        HStack(spacing: 0) {
            if let busy {
                Text(busy)
                    .font(Mono.font(12, bold: true))
                    .foregroundStyle(Theme.accent)
                    .frame(maxWidth: .infinity, minHeight: 44)
            } else {
                barButton("SHARE", enabled: !selected.isEmpty) { shareSelected() }
                barButton("OFFLOAD", enabled: selectedAssets.contains { gallery.hasRaw($0) }) {
                    offloadKeepCopy = true
                    offloadAsk = selectedAssets
                }
                barButton("COPY EDIT", enabled: selected.count == 1) { copyEdit() }
                barButton("PASTE EDIT", enabled: !selected.isEmpty && clipboard.recipe != nil) { pasteEdit() }
                barButton("DELETE", enabled: !selected.isEmpty, color: Theme.accent) { deleteSelected() }
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    private func barButton(_ title: String, enabled: Bool, color: Color = Theme.text,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("[\(title)]")
                .font(Mono.font(11, bold: true))
                .foregroundStyle(enabled ? color : Theme.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    private func endSelecting() {
        selecting = false
        selected = []
    }

    private func shareSelected() {
        let assets = selectedAssets
        if assets.contains(where: { gallery.hasRaw($0) }) {
            shareAsk = assets
            askingShare = true
        } else {
            prepareShare(assets, raw: false)
        }
    }

    private func prepareShare(_ assets: [PHAsset], raw: Bool) {
        busy = "PREPARING…"
        gallery.shareFiles(assets, raw: raw) { urls in
            busy = nil
            if urls.isEmpty { message = "ERR could not prepare the files" } else { share = ShareItems(urls: urls) }
        }
    }

    private func copyEdit() {
        guard let id = selected.first else { return }
        guard let r = MasterStore.recipe(for: id), r != EditRecipe() else {
            message = "NO EDIT ON THIS PHOTO"
            return
        }
        clipboard.copy(r)
        selected = []
        message = "EDIT COPIED · SELECT PHOTOS TO PASTE"
    }

    private func pasteEdit() {
        guard let copied = clipboard.recipe else { return }
        let assets = selectedAssets
        let n = assets.count
        busy = "PASTING 0/\(n)"
        EditWriter.paste(copied, onto: assets, progress: { i in
            busy = "PASTING \(i)/\(n)"
        }, done: { pasted, err in
            busy = nil
            if let err {
                message = pasted > 0 ? "PASTED ON \(pasted) · \(err)" : err
            } else {
                message = "PASTED ON \(pasted)"
                endSelecting()
            }
        })
    }

    /// RAW offload: DNGs (and edits) to the folder, JPG copies if asked, then the originals deleted.
    private func runOffload(_ assets: [PHAsset], to folder: URL) {
        let raws = assets.filter { gallery.hasRaw($0) }
        let keepCopy = offloadKeepCopy
        let items = raws.map { a -> Offload.Item in
            let r = MasterStore.recipe(for: a.localIdentifier)
            return Offload.Item(asset: a, picture: {
                GalleryModel.currentJPG(a).map { ($0, "jpg") }
            }, sidecar: {
                guard let r, r != EditRecipe() else { return nil }
                var side: [String: Any] = ["app": "KORN", "version": 1]
                if let d = a.creationDate { side["captured"] = ISO8601DateFormatter().string(from: d) }
                if let j = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) { side["edit"] = j }
                return try? JSONSerialization.data(withJSONObject: side, options: [.prettyPrinted, .sortedKeys])
            })
        }
        let skipped = assets.count - raws.count
        busy = "OFFLOADING 0/\(raws.count)"
        UIApplication.shared.isIdleTimerDisabled = true
        Task {                                      // Offload.run itself runs off the main thread
            let album = try? await PhotoSaver.findOrCreateAlbum()
            var out = await Offload.run(items, to: folder, keepCopy: keepCopy, appName: "KORN", album: album) { i, n in
                Task { @MainActor in busy = "OFFLOADING \(i)/\(n)" }
            }
            out.summary.noRaw += skipped
            let result = out
            UIApplication.shared.isIdleTimerDisabled = false
            busy = nil
            guard !result.originals.isEmpty else {
                message = (result.summary.firstError.map { "ERR offload: " + $0 } ?? result.summary.text).uppercased()
                return
            }
            gallery.delete(result.originals, keepCopies: false) { ok in
                message = (result.summary.text + (ok ? "" : " · originals kept in the library")).uppercased()
                endSelecting()
            }
        }
    }

    private func deleteSelected() {
        gallery.delete(selectedAssets) { ok in
            if ok { endSelecting() }
        }
    }
}

/// Selection mark over a thumbnail.
private struct SelectionMark: View {
    let on: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle().strokeBorder(on ? Theme.accent : Color.clear, lineWidth: 2)
            Text(on ? "[X]" : "[ ]")
                .font(Mono.font(11, bold: true))
                .foregroundStyle(on ? Theme.accent : Theme.text)
                .shadow(color: .black.opacity(0.7), radius: 2)
                .padding(6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

enum ShareText {
    /// Under the RAW-or-JPG question.
    static func rawNote(count: Int, withRaw: Int) -> String {
        let dng = "The DNG is the original as shot: edits don't travel with it."
        if count > 1 && withRaw < count { return "\(withRaw) of \(count) have a RAW; the rest go as JPG. " + dng }
        return dng
    }
}

/// The iOS share menu.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct AssetThumbnail: View {
    let asset: PHAsset
    var showBadges = true
    @EnvironmentObject private var gallery: GalleryModel
    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID?
    @State private var hasRaw = false

    var body: some View {
        Color(hex: 0x141414)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
            }
            .clipped()
            .overlay(alignment: .bottomLeading) {
                if showBadges && asset.isFavorite {
                    Image(systemName: "heart.fill")
                        .font(Mono.font(11))
                        .foregroundStyle(Theme.text)
                        .shadow(color: .black.opacity(0.5), radius: 2)
                        .padding(7)
                }
            }
            .overlay(alignment: .topTrailing) {
                if showBadges && hasRaw {
                    Text("RAW")
                        .font(Mono.font(8, bold: true)).tracking(1)
                        .foregroundStyle(Theme.text)
                        .shadow(color: .black.opacity(0.5), radius: 2)
                        .padding(6)
                }
            }
            .contentShape(Rectangle())
            .onAppear {
                load()
                if showBadges { hasRaw = gallery.hasRaw(asset) }
            }
            .onChange(of: gallery.revision) { load() }
            .onDisappear {
                if let requestID { gallery.cancel(requestID) }
            }
    }

    private func load() {
        requestID = gallery.requestImage(for: asset, size: CGSize(width: 330, height: 440)) { image = $0 }
    }
}

struct AssetPager: View {
    @EnvironmentObject private var gallery: GalleryModel
    @Environment(\.goToCamera) private var goToCamera
    @Environment(\.dismiss) private var dismiss
    @State var index: Int
    /// When opened from the camera: a grid button leads to the whole library.
    var onShowAll: (() -> Void)? = nil
    @State private var hasRaw = false
    @State private var exif = PhotoInfo()
    @State private var photoZoomed = false
    /// What's kept for the editor: "dng", "stack", "video", or nil.
    @State private var masterKind: String?
    private var hasMaster: Bool { masterKind != nil }
    @State private var showProcess = false
    @State private var sharing = false
    @State private var askingShare = false
    @State private var share: ShareItems?

    private var current: PHAsset? {
        gallery.assets.indices.contains(index) ? gallery.assets[index] : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                // Camera on the left (no back arrow), as in ShaiCam; the grid button on the right leads to the library.
                if goToCamera != nil {
                    CameraButton()
                } else {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left").font(.system(size: 17, weight: .light))
                            .frame(width: 44, height: 44)
                    }
                    .foregroundStyle(Theme.text)
                    .accessibilityLabel("Back to gallery")
                }
                Spacer()
                VStack(spacing: 3) {
                    Text(current?.creationDate.map { Self.dateText($0) } ?? "")
                        .font(Mono.font(12, bold: true))
                        .foregroundStyle(Theme.text)
                    CapsLabel(text: formatLabel)
                }
                Spacer()
                Button { if let onShowAll { onShowAll() } else { dismiss() } } label: {
                    Image(systemName: "square.grid.3x3").font(.system(size: 17, weight: .light))
                        .frame(width: 44, height: 44)
                }
                .foregroundStyle(Theme.text)
                .accessibilityLabel("Show all photos")
            }
            .padding(.horizontal, 8)
            .frame(height: 56)

            TabView(selection: $index) {
                ForEach(Array(gallery.assets.enumerated()), id: \.element.localIdentifier) { i, asset in
                    ZoomableAssetView(asset: asset, zoomedIn: $photoZoomed).tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            // Zoomed in, a drag moves the photo instead of swiping to the next one.
            .scrollDisabled(photoZoomed)

            HStack {
                infoCell("ISO", exif.iso)
                Spacer()
                infoCell("SHUTTER", exif.shutter)
                Spacer()
                infoCell("LENS", exif.lens)
                Spacer()
                infoCell("SIZE", exif.size)
                Spacer()
                infoCell("FILE", exif.weight)     // MB on the phone (Shai, 2026-12-16)
            }
            .padding(.horizontal, 18)
            .padding(.top, 18)

            Text(exif.note.isEmpty ? " " : exif.note)
                .font(Mono.font(9))
                .foregroundStyle(Theme.secondary)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.top, 10)

            HStack {
                Button { if let a = current { gallery.delete(a) } } label: {
                    Image(systemName: "trash").font(.system(size: 19, weight: .light))
                        .frame(width: 44, height: 44)
                }
                .foregroundStyle(Theme.muted)
                .accessibilityLabel("Delete")
                Spacer()
                Button {
                    if hasRaw { askingShare = true } else { shareCurrent(raw: false) }
                } label: {
                    Group {
                        if sharing { ProgressView().tint(Theme.text) }
                        else { Image(systemName: "square.and.arrow.up").font(.system(size: 19, weight: .light)) }
                    }
                    .frame(width: 44, height: 44)
                }
                .foregroundStyle(Theme.text)
                .disabled(sharing || current == nil)
                .accessibilityLabel("Share")
                Spacer()
                Button { if let a = current { gallery.toggleFavorite(a) } } label: {
                    let fav = current?.isFavorite == true
                    Image(systemName: fav ? "heart.fill" : "heart")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(fav ? Theme.accent : Theme.text)
                        .frame(width: 56, height: 56)
                }
                .accessibilityLabel(current?.isFavorite == true ? "Remove from favorites" : "Add to favorites")
                Spacer()
                Button { if current != nil { showProcess = true } } label: {
                    Text("[PROCESS]").font(Mono.font(11, bold: true))
                        .foregroundStyle(hasMaster ? Theme.accent : Theme.text)
                        .frame(height: 44)
                }
                .accessibilityLabel("Process this photo")
            }
            .padding(.horizontal, 30)
            .padding(.vertical, 12)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .fullScreenCover(isPresented: $showProcess) {
            if let a = current { ProcessView(asset: a) }
        }
        .confirmationDialog("SHARE AS", isPresented: $askingShare, titleVisibility: .visible) {
            Button("JPG") { shareCurrent(raw: false) }
            Button("RAW (DNG)") { shareCurrent(raw: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ShareText.rawNote(count: 1, withRaw: 1))
        }
        .sheet(item: $share) { items in
            ShareSheet(items: items.urls).ignoresSafeArea()
        }
        .onAppear(perform: refresh)
        .onChange(of: index) { refresh() }
        .onChange(of: gallery.assets.count) {
            if gallery.assets.isEmpty { dismiss() }
            else if index >= gallery.assets.count { index = gallery.assets.count - 1 }
        }
    }

    private func shareCurrent(raw: Bool) {
        guard let a = current else { return }
        sharing = true
        gallery.shareFiles([a], raw: raw) { urls in
            sharing = false
            if !urls.isEmpty { share = ShareItems(urls: urls) }
        }
    }

    private func infoCell(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            CapsLabel(text: label)
            Text(value.isEmpty ? "—" : value)
                .font(Mono.font(14, bold: true))
                .foregroundStyle(Theme.text)
        }
    }

    private func refresh() {
        guard let asset = current else { return }
        hasRaw = gallery.hasRaw(asset)
        masterKind = MasterStore.load(assetID: asset.localIdentifier)?.info.kind
        exif = PhotoInfo()
        gallery.loadInfo(for: asset) { exif = $0 }
    }

    /// The files behind this photo: the JPG, plus the RAW or stack errorcam kept.
    private var formatLabel: String {
        switch masterKind {
        case "dng": return "RAW + JPG"
        case "stack": return "RAW STACK + JPG"
        case "video": return "LIVE ND STACK + JPG"
        default: return hasRaw ? "RAW + JPG" : "JPG"
        }
    }

    private static func dateText(_ d: Date) -> String {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: d)
    }
}

struct PhotoInfo {
    var iso = ""
    var shutter = ""
    var lens = ""
    var size = ""
    var note = ""
    /// The photo's weight: picture plus DNG (and an edit's rendered copy), e.g. "24.3 MB".
    var weight = ""
}

private struct ZoomableAssetView: View {
    let asset: PHAsset
    /// True while this photo is zoomed in: the pager's swipe is off then, so a drag moves the photo.
    @Binding var zoomedIn: Bool
    @EnvironmentObject private var gallery: GalleryModel
    @State private var image: UIImage?
    @State private var zoom = ZoomPan()
    @State private var pinchStart: ZoomPan?
    @State private var panStart: CGSize?
    @State private var pinching = false

    var body: some View {
        GeometryReader { geo in
            let bounds = geo.size
            let aspect = image.map { $0.size.width / max($0.size.height, 1) } ?? 1
            let fit = ZoomPan.fitted(aspect, in: bounds)
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(zoom.scale)
                        .offset(zoom.offset)
                } else {
                    ProgressView().tint(Theme.text)
                }
            }
            .frame(width: bounds.width, height: bounds.height)
            .clipped()
            .contentShape(Rectangle())
            // Two fingers: zoom and move with the fingers (Shai, 2026-12-15), like PROCESS.
            .gesture(PinchPan(onChanged: { m, a, b in
                pinching = true
                if pinchStart == nil { pinchStart = zoom }
                guard let start = pinchStart else { return }
                zoom = ZoomPan.pinched(from: start, by: m, from: a, to: b, fitted: fit, bounds: bounds)
            }, onEnded: {
                pinching = false
                pinchStart = nil
                zoomedIn = zoom.isZoomed
            }))
            // Zoomed in: one finger drags to look around, edges stay on screen.
            .simultaneousGesture(DragGesture(minimumDistance: 4)
                .onChanged { g in
                    guard !pinching else { panStart = nil; return }
                    if panStart == nil { panStart = zoom.offset }
                    guard let start = panStart else { return }
                    zoom.offset = CGSize(width: start.width + g.translation.width,
                                         height: start.height + g.translation.height)
                    zoom.clamp(fitted: fit, bounds: bounds)
                }
                .onEnded { _ in panStart = nil },
                including: zoom.isZoomed ? .all : .none)
            // Double-tap: in to 2.5× where tapped, or back to the whole photo.
            .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { t in
                withAnimation(.easeOut(duration: 0.2)) {
                    zoom = zoom.isZoomed ? ZoomPan()
                        : ZoomPan.zoomed(from: ZoomPan(), to: 2.5, anchor: t.location, fitted: fit, bounds: bounds)
                }
                zoomedIn = zoom.isZoomed
            })
            .onAppear { load(geo.size) }
            .onDisappear { zoom = ZoomPan(); if zoomedIn { zoomedIn = false } }
            .onChange(of: gallery.revision) { load(geo.size) }
        }
    }

    private func load(_ size: CGSize) {
        let px: CGFloat = 3 * 2
        gallery.requestImage(for: asset, size: CGSize(width: size.width * px, height: size.height * px),
                             contentMode: .aspectFit) { image = $0 }
    }

}


// MARK: - Recently deleted (Shai, 2026-12-16)

private struct TrashButton: View {
    @ObservedObject var trash: TrashStore
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Image(systemName: "trash")
                .font(.system(size: 16, weight: .light))
                .foregroundStyle(trash.items.isEmpty ? Theme.secondary : Theme.text)
                .frame(width: 44, height: 44)
                .overlay(alignment: .topTrailing) {
                    if !trash.items.isEmpty {
                        Text("\(trash.items.count)")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.bg)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Theme.text, in: Capsule())
                            .padding(.top, 6).padding(.trailing, 4)
                    }
                }
        }
        .accessibilityLabel("Recently deleted, \(trash.items.count)")
    }
}

/// The last 10 photos deleted in KORN: restore them to the library, or delete KORN's copy forever.
/// Select mode like the library (Shai, 2026-12-16): Select or a long press, All / None, then restore or
/// delete forever.
struct RecentlyDeletedView: View {
    @ObservedObject var trash: TrashStore
    @EnvironmentObject private var gallery: GalleryModel
    @Environment(\.dismiss) private var dismiss
    @State private var picked: TrashStore.Item?
    @State private var selecting = false
    @State private var selected = Set<String>()
    @State private var askForever = false
    @State private var busy = false
    @State private var message: String?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)
    private var chosen: [TrashStore.Item] { trash.items.filter { selected.contains($0.id) } }
    private var allSelected: Bool { !trash.items.isEmpty && selected.count == trash.items.count }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if selecting {
                    Button("[CANCEL]") { selecting = false; selected = [] }
                        .font(Mono.font(12, bold: true)).foregroundStyle(Theme.text).frame(minWidth: 44, minHeight: 44)
                    Spacer()
                    CapsLabel(text: "\(selected.count) SELECTED", color: Theme.text)
                    Spacer()
                    Button(allSelected ? "[NONE]" : "[ALL]") {
                        selected = allSelected ? [] : Set(trash.items.map(\.id))
                    }
                    .font(Mono.font(12, bold: true)).foregroundStyle(Theme.text).frame(minWidth: 44, minHeight: 44)
                } else {
                    CapsLabel(text: "RECENTLY DELETED", color: Theme.text)
                    Spacer()
                    Button("[SELECT]") { selecting = true }
                        .font(Mono.font(12, bold: true)).foregroundStyle(trash.items.isEmpty ? Theme.secondary : Theme.text)
                        .frame(minWidth: 44, minHeight: 44)
                        .disabled(trash.items.isEmpty)
                    Button("[DONE]") { dismiss() }
                        .font(Mono.font(12, bold: true)).foregroundStyle(Theme.text).frame(minWidth: 44, minHeight: 44)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
            Text("SEPARATE FROM THE IPHONE'S RECENTLY DELETED. THE LAST \(TrashStore.limit) PHOTOS YOU DELETED IN KORN.")
                .font(Mono.font(10)).foregroundStyle(Theme.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.bottom, 10)
            ScrollView {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(trash.items) { item in
                        ZStack {
                            Theme.surface
                            if let img = trash.thumbnail(item) {
                                Image(uiImage: img).resizable().scaledToFill()
                            }
                        }
                        .aspectRatio(3.0 / 4.0, contentMode: .fit)
                        .clipped()
                        .overlay { if selecting { SelectionMark(on: selected.contains(item.id)) } }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if selecting {
                                if selected.contains(item.id) { selected.remove(item.id) } else { selected.insert(item.id) }
                            } else {
                                picked = item
                            }
                        }
                        .onLongPressGesture {
                            if !selecting { selecting = true; selected = [item.id] }
                        }
                    }
                }
                if trash.items.isEmpty {
                    Text("EMPTY").font(Mono.font(10)).foregroundStyle(Theme.secondary).padding(.top, 80)
                }
            }
            if selecting {
                HStack(spacing: 0) {
                    Button("[RESTORE]") { restore(chosen) }
                        .font(Mono.font(11, bold: true)).foregroundStyle(selected.isEmpty ? Theme.secondary : Theme.text)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .disabled(selected.isEmpty)
                    Button("[DELETE FOREVER]") { askForever = true }
                        .font(Mono.font(11, bold: true)).foregroundStyle(selected.isEmpty ? Theme.secondary : Theme.accent)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .disabled(selected.isEmpty)
                }
                .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .disabled(busy)
        .overlay { if busy { ProgressView().tint(Theme.text) } }
        .overlay(alignment: .bottom) {
            if let m = message {
                Text(m).font(Mono.font(10)).foregroundStyle(Theme.text)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Theme.raised)
                    .padding(.bottom, 70)
                    .task(id: m) { try? await Task.sleep(for: .seconds(2.5)); message = nil }
            }
        }
        .onChange(of: trash.items.map(\.id)) { _, ids in
            selected.formIntersection(ids)
            if ids.isEmpty { selecting = false }
        }
        .confirmationDialog("RECENTLY DELETED", isPresented: Binding(get: { picked != nil }, set: { if !$0 { picked = nil } }),
                            titleVisibility: .hidden, presenting: picked) { item in
            Button("RESTORE") { restore([item]) }
            Button("DELETE FOREVER", role: .destructive) { trash.deleteForever(item) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(selected.count == 1 ? "DELETE FOREVER?" : "DELETE FOREVER: \(selected.count)?",
                            isPresented: $askForever, titleVisibility: .visible) {
            Button("DELETE FOREVER", role: .destructive) {
                chosen.forEach { trash.deleteForever($0) }
                selected = []
                selecting = false
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func restore(_ items: [TrashStore.Item]) {
        guard !items.isEmpty else { return }
        busy = true
        Task {
            var done = 0
            for item in items { if await gallery.restore(item) { done += 1 } }
            busy = false
            selected = []
            selecting = false
            message = done == items.count
                ? (done == 1 ? "RESTORED" : String(format: "RESTORED %d", done))
                : "ERR could not restore"
        }
    }
}

/// RAW offload options (Shai, 2026-12-25). KORN's copy is always its JPG.
private struct OffloadSheet: View {
    let withRaw: Int
    let withoutRaw: Int
    @Binding var keepCopy: Bool
    let go: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("OFFLOAD RAW").font(Mono.font(18, bold: true)).foregroundStyle(Theme.text)
            Text("\(withRaw) WITH RAW" + (withoutRaw > 0 ? " · \(withoutRaw) WITHOUT RAW STAY AS THEY ARE" : ""))
                .font(Mono.font(12)).foregroundStyle(Theme.muted)
            Button { keepCopy.toggle() } label: {
                Text((keepCopy ? "[X]" : "[ ]") + " LEAVE A JPG COPY IN THE LIBRARY")
                    .font(Mono.font(13, bold: true)).foregroundStyle(keepCopy ? Theme.accent : Theme.text)
            }
            .buttonStyle(.plain)
            Text((keepCopy ? "THE JPG HAS YOUR EDIT. " : "")
                 + "EACH DNG GOES TO THE FOLDER YOU CHOOSE, IN A FOLDER PER CAPTURE DAY, WITH ITS EDIT NEXT TO IT; DNGS ALREADY THERE ARE SKIPPED. THEN THE ORIGINALS ARE DELETED FROM THE LIBRARY (THEY STAY IN PHOTOS' RECENTLY DELETED FOR 30 DAYS).")
                .font(Mono.font(11)).foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            HStack {
                Button { cancel() } label: { Text("[CANCEL]").font(Mono.font(13, bold: true)).foregroundStyle(Theme.muted) }
                    .buttonStyle(.plain)
                Spacer()
                Button { go() } label: { Text("[SAVE DNGS TO…]").font(Mono.font(13, bold: true)).foregroundStyle(Theme.accent) }
                    .buttonStyle(.plain)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.bg)
    }
}
