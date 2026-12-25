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
    @EnvironmentObject private var luts: LUTStore
    @EnvironmentObject private var edits: EditStore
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
    @State private var toast: String?
    @State private var share: ShareItems?
    /// Photos waiting for the format answer (asked when any has a RAW).
    @State private var shareAsk: [PHAsset] = []
    @State private var askingShare = false
    @State private var showTrash = false
    /// RAW offload (Shai, 2026-12-25): the sheet, then the folder picker.
    @State private var offloadAsk: [PHAsset]?
    @State private var offloadKeepCopy = true
    @State private var offloadFormat = BatchEdits.pictureFormat
    @State private var pickingFolder = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    private var selectedAssets: [PHAsset] { gallery.assets.filter { selected.contains($0.localIdentifier) } }
    private var allSelected: Bool { !gallery.assets.isEmpty && selected.count == gallery.assets.count }

    var body: some View {
        VStack(spacing: 0) {
            header

            HStack {
                CapsLabel(text: gallery.favoritesOnly ? "FAVORITES" : "LATEST")
                Spacer()
                Text("\(gallery.assets.count) photos")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                if !selecting {
                    Button("Select") { selecting = true }
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(gallery.assets.isEmpty ? Theme.secondary : Theme.text)
                        .disabled(gallery.assets.isEmpty)
                        .padding(.leading, 12)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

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
                    Text(gallery.favoritesOnly ? "No favorites yet." : "No photos yet.")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.secondary)
                        .padding(.top, 80)
                }
            }

            if selecting { actionBar }
        }
        .background(Theme.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast).font(.system(size: 12)).foregroundStyle(Theme.text)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Theme.raised, in: Capsule())
                    .padding(.bottom, selecting ? 90 : 30)
                    .task(id: toast) {
                        try? await Task.sleep(for: .seconds(2.5))
                        self.toast = nil
                    }
            }
        }
        .onAppear {
            gallery.reload()
            if openLatest, !didOpenLatest, !gallery.assets.isEmpty {
                didOpenLatest = true
                pager = PagerStart(id: 0)
            }
        }
        .onChange(of: gallery.assets.map { $0.localIdentifier }) { _, ids in
            selected.formIntersection(ids)
        }
        .fullScreenCover(item: $pager) { start in
            AssetPager(index: start.id).environmentObject(gallery).environmentObject(luts).environmentObject(edits)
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
                             keepCopy: $offloadKeepCopy, format: $offloadFormat,
                             go: { pickingFolder = true }, cancel: { offloadAsk = nil })
                    .presentationDetents([.medium])
            }
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            let assets = offloadAsk ?? []
            offloadAsk = nil
            if case .success(let folder) = result { runOffload(assets, to: folder) }
        }
        .confirmationDialog("Share as", isPresented: $askingShare, titleVisibility: .visible) {
            Button("Picture (\(BatchEdits.pictureFormat.rawValue))") { prepareShare(shareAsk, as: .picture(BatchEdits.pictureFormat)) }
            Button("RAW (DNG)") { prepareShare(shareAsk, as: .raw) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ShareText.rawNote(count: shareAsk.count, withRaw: shareAsk.filter { gallery.hasRaw($0) }.count))
        }
    }

    // MARK: Header

    @ViewBuilder private var header: some View {
        HStack {
            if selecting {
                Button("Cancel") { endSelecting() }
                    .font(.system(size: 14))
                    .foregroundStyle(Color(hex: 0xBDBDBD))
                    .frame(minWidth: 44, minHeight: 44)
                    .padding(.leading, 10)
                    .disabled(busy != nil)
                Spacer()
                CapsLabel(text: "\(selected.count) SELECTED", color: Theme.text, size: 11)
                Spacer()
                Button(allSelected ? "None" : "All") {
                    selected = allSelected ? [] : Set(gallery.assets.map { $0.localIdentifier })
                }
                .font(.system(size: 14))
                .foregroundStyle(Theme.text)
                .frame(minWidth: 44, minHeight: 44)
                .padding(.trailing, 10)
                .disabled(busy != nil)
            } else {
                if goToCamera != nil {
                    CameraButton().padding(.leading, 8)
                } else {
                    Button("Done") { dismiss() }
                        .font(.system(size: 14))
                        .foregroundStyle(Color(hex: 0xBDBDBD))
                        .frame(minWidth: 44, minHeight: 44)
                        .padding(.leading, 10)
                }
                Spacer()
                BoxedSegments(options: GalleryModel.Scope.allCases, selection: $gallery.scope) {
                    $0.rawValue.uppercased()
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
                HStack(spacing: 10) {
                    ProgressView().tint(Theme.text)
                    CapsLabel(text: busy, color: Theme.text, size: 10)
                }
                .frame(maxWidth: .infinity, minHeight: 52)
            } else {
                barButton("SHARE", "square.and.arrow.up", enabled: !selected.isEmpty) { shareSelected() }
                barButton("OFFLOAD", "externaldrive", enabled: selectedAssets.contains { gallery.hasRaw($0) }) {
                    offloadKeepCopy = true
                    offloadFormat = BatchEdits.pictureFormat
                    offloadAsk = selectedAssets
                }
                barButton("COPY EDIT", "doc.on.doc", enabled: selected.count == 1) { copyEdit() }
                barButton("PASTE EDIT", "doc.on.clipboard",
                          enabled: !selected.isEmpty && clipboard.recipe != nil) { pasteEdit() }
                barButton("DELETE", "trash", enabled: !selected.isEmpty) { deleteSelected() }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    private func barButton(_ title: String, _ icon: String, enabled: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 19, weight: .light))
                CapsLabel(text: title, color: enabled ? Theme.text : Theme.secondary, size: 7)
                    .lineLimit(1)
            }
            .foregroundStyle(enabled ? Theme.text : Theme.secondary)
            .frame(maxWidth: .infinity, minHeight: 52)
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

    /// The LUT grade a recipe's profile needs.
    private func grade(_ r: EditRecipe?) -> Grade? {
        guard let r, let id = r.profileID, let entry = luts.entries.first(where: { $0.id == id }),
              let g = luts.grade(for: entry) else { return nil }
        return Grade(lutID: g.lutID, lut: g.lut, space: g.space, intensity: Float(r.profileStrength))
    }

    private func shareSelected() {
        let assets = selectedAssets
        if assets.contains(where: { gallery.hasRaw($0) }) {
            shareAsk = assets
            askingShare = true
        } else {
            prepareShare(assets, as: .picture(BatchEdits.pictureFormat))
        }
    }

    private func prepareShare(_ assets: [PHAsset], as format: BatchEdits.ShareFormat) {
        let jobs = assets.map { a -> BatchEdits.Job in
            let r = edits.recipe(for: a.localIdentifier)
            return BatchEdits.Job(asset: a, recipe: r, grade: grade(r))
        }
        busy = "PREPARING"
        BatchEdits.shareFiles(jobs, as: format) { urls in
            busy = nil
            if urls.isEmpty { toast = "Couldn't prepare the photos" } else { share = ShareItems(urls: urls) }
        }
    }

    private func copyEdit() {
        guard let id = selected.first else { return }
        guard let r = edits.recipe(for: id), !r.isNeutral else {
            toast = "This photo has no edit"
            return
        }
        clipboard.copy(r)
        selected = []
        toast = "Edit copied · select photos to paste"
    }

    private func pasteEdit() {
        guard let copied = clipboard.recipe else { return }
        let g = grade(copied)
        var jobs: [BatchEdits.Job] = []
        for a in selectedAssets {
            let id = a.localIdentifier
            let r = EditClipboard.merge(copied, onto: edits.recipe(for: id) ?? EditRecipe(), isRaw: gallery.hasRaw(a))
            edits.save(r, for: id)
            jobs.append(BatchEdits.Job(asset: a, recipe: r, grade: g))
        }
        let n = jobs.count
        busy = "PASTING 0/\(n)"
        let store = edits
        BatchEdits.renderPreviews(jobs, progress: { i in
            busy = "PASTING \(i)/\(n)"
        }, preview: { id, data in
            store.savePreview(data, for: id)
        }, done: {
            busy = nil
            toast = "Pasted on \(n)"
            endSelecting()
        })
    }

    /// RAW offload: DNGs (and edits) to the folder, library copies if asked, then the originals deleted.
    private func runOffload(_ assets: [PHAsset], to folder: URL) {
        let raws = assets.filter { gallery.hasRaw($0) }
        let keepCopy = offloadKeepCopy, format = offloadFormat
        let store = edits
        let items = raws.map { a -> Offload.Item in
            let r = edits.recipe(for: a.localIdentifier)
            let job = BatchEdits.Job(asset: a, recipe: r, grade: grade(r))
            let shot = edits.shotInfo(for: a.localIdentifier)
            return Offload.Item(asset: a, picture: {
                BatchEdits.pictureData(job, format: format).map { ($0, format == .heic ? "heic" : "jpg") }
            }, sidecar: {
                guard r != nil || shot != nil else { return nil }
                var side: [String: Any] = ["app": "Apparat", "version": 1]
                if let d = a.creationDate { side["captured"] = ISO8601DateFormatter().string(from: d) }
                if let r, let j = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) { side["edit"] = j }
                if let shot, let j = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(shot)) { side["shot"] = j }
                return try? JSONSerialization.data(withJSONObject: side, options: [.prettyPrinted, .sortedKeys])
            })
        }
        let skipped = assets.count - raws.count
        busy = "OFFLOADING 0/\(raws.count)"
        UIApplication.shared.isIdleTimerDisabled = true
        Task {                                      // Offload.run itself runs off the main thread
            let album = try? await PhotoSaver.findOrCreateAlbum()
            var out = await Offload.run(items, to: folder, keepCopy: keepCopy, appName: "Apparat", album: album) { i, n in
                Task { @MainActor in busy = "OFFLOADING \(i)/\(n)" }
            }
            out.summary.noRaw += skipped
            let result = out
            do {
                UIApplication.shared.isIdleTimerDisabled = false
                busy = nil
                for (old, new) in result.copies {
                    if let info = store.shotInfo(for: old) { store.saveShotInfo(info, for: new) }
                }
                guard !result.originals.isEmpty else {
                    toast = result.summary.firstError.map { "Offload failed: " + $0 } ?? result.summary.text
                    return
                }
                let ids = result.originals.map(\.localIdentifier)
                gallery.delete(result.originals, keepCopies: false) { ok in
                    if ok { ids.forEach { store.remove($0) } }
                    toast = result.summary.text + (ok ? "" : " · originals kept in the library")
                    endSelecting()
                }
            }
        }
    }

    private func deleteSelected() {
        let ids = selectedAssets.map { $0.localIdentifier }
        gallery.delete(selectedAssets) { ok in
            guard ok else { return }
            ids.forEach { edits.remove($0) }
            endSelecting()
        }
    }
}

/// Selection mark over a thumbnail.
private struct SelectionMark: View {
    let on: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle().strokeBorder(on ? Theme.accent : Color.clear, lineWidth: 2)
            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 18, weight: .light))
                .foregroundStyle(on ? Theme.accent : Theme.text)
                .shadow(color: .black.opacity(0.6), radius: 2)
                .padding(6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

enum ShareText {
    /// Under the format question.
    static func rawNote(count: Int, withRaw: Int) -> String {
        let dng = "A DNG is the original as shot: edits don't travel with it."
        if count > 1 && withRaw < count {
            return "\(withRaw) of \(count) have a RAW; with RAW (DNG) the rest go as \(BatchEdits.pictureFormat.rawValue). " + dng
        }
        return dng
    }

    /// The LUT grade a recipe's profile needs.
    @MainActor static func grade(_ r: EditRecipe?, _ luts: LUTStore) -> Grade? {
        guard let r, let id = r.profileID, let entry = luts.entries.first(where: { $0.id == id }),
              let g = luts.grade(for: entry) else { return nil }
        return Grade(lutID: g.lutID, lut: g.lut, space: g.space, intensity: Float(r.profileStrength))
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
    @EnvironmentObject private var edits: EditStore
    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID?
    @State private var loadID = 0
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
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.text)
                        .shadow(color: .black.opacity(0.5), radius: 2)
                        .padding(7)
                }
            }
            .overlay(alignment: .topTrailing) {
                if showBadges && hasRaw {
                    Text("RAW")
                        .font(.system(size: 8, weight: .semibold)).tracking(1)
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
            .onChange(of: edits.revision) { load() }
            // Another photo in the same place (the viewfinder thumbnail after a delete): load it.
            .onChange(of: asset.localIdentifier) { load() }
            .onDisappear {
                if let requestID { gallery.cancel(requestID) }
            }
    }

    /// An edited RAW shows its edit (Photos only has the original); anything else comes from Photos.
    private func load() {
        // A newer load wins: a slow Photos request (the original) must not land over the edited preview.
        loadID += 1
        let mine = loadID
        if let requestID { gallery.cancel(requestID); self.requestID = nil }
        if let edited = edits.previewImage(for: asset.localIdentifier) {
            image = edited
        } else {
            requestID = gallery.requestImage(for: asset, size: CGSize(width: 330, height: 440)) { img in
                if mine == loadID { image = img }
            }
        }
    }
}

struct AssetPager: View {
    @EnvironmentObject private var gallery: GalleryModel
    @EnvironmentObject private var luts: LUTStore
    @EnvironmentObject private var edits: EditStore
    @Environment(\.goToCamera) private var goToCamera
    @State private var processing: ProcessTarget?
    @Environment(\.dismiss) private var dismiss
    @State var index: Int
    /// When opened from the camera: a grid button leads to the whole library.
    var onShowAll: (() -> Void)? = nil
    @State private var hasRaw = false
    @State private var formatLabel = ""
    @State private var exif = PhotoInfo()
    @State private var photoZoomed = false
    @State private var sharing = false
    @State private var askingShare = false
    @State private var share: ShareItems?

    private var current: PHAsset? {
        gallery.assets.indices.contains(index) ? gallery.assets[index] : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                // Camera on the left (no back arrow); the grid button on the right leads to the library.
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
                        .font(.system(size: 12, weight: .medium))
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

            // Source and look (Shai, 2026-12-15): "PRORAW · CLASSIC NEG". A RAW photo shows the look it has
            // now (PROCESS can change it); a HEIC-only one keeps the look it was shot with (baked in; an edit
            // is only a filter on top).
            HStack(spacing: 5) {
                let line = shotLine
                CapsLabel(text: line.source)
                if !line.look.isEmpty {
                    CapsLabel(text: "·")
                    CapsLabel(text: line.look, color: Theme.text)
                }
                Spacer()
            }
            .lineLimit(1)
            .padding(.horizontal, 18)
            .padding(.top, 10)

            HStack {
                Button {
                    if let a = current {
                        let id = a.localIdentifier
                        gallery.delete([a]) { ok in if ok { edits.remove(id) } }
                    }
                } label: {
                    Image(systemName: "trash").font(.system(size: 19, weight: .light))
                        .frame(width: 44, height: 44)
                }
                .foregroundStyle(Color(hex: 0xBDBDBD))
                .accessibilityLabel("Delete")
                Spacer()
                Button {
                    if hasRaw { askingShare = true } else { shareCurrent(.picture(BatchEdits.pictureFormat)) }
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
                if let a = current {
                    Button { processing = ProcessTarget(asset: a) } label: {
                        VStack(spacing: 3) {
                            Image(systemName: "slider.horizontal.below.rectangle")
                                .font(.system(size: 19, weight: .light))
                            let r = edits.recipe(for: a.localIdentifier)
                            let edited = r.map { !$0.isNeutral } ?? false
                            CapsLabel(text: (r?.lookName ?? (edited ? "EDITED" : "PROCESS")).uppercased(),
                                      color: edited ? Theme.accent : Theme.secondary, size: 7)
                                .lineLimit(1)
                        }
                        .frame(width: 56, height: 48)
                    }
                    .foregroundStyle(Theme.text)
                    .accessibilityLabel(hasRaw ? "Process RAW" : "Process photo")
                } else {
                    Color.clear.frame(width: 56, height: 48)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 12)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear(perform: refresh)
        .onChange(of: index) { refresh() }
        .fullScreenCover(item: $processing) { t in
            ProcessView(asset: t.asset).environmentObject(luts).environmentObject(edits)
                .environment(\.goToCamera, goToCamera)
        }
        .confirmationDialog("Share as", isPresented: $askingShare, titleVisibility: .visible) {
            Button("Picture (\(BatchEdits.pictureFormat.rawValue))") { shareCurrent(.picture(BatchEdits.pictureFormat)) }
            Button("RAW (DNG)") { shareCurrent(.raw) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ShareText.rawNote(count: 1, withRaw: 1))
        }
        .sheet(item: $share) { items in
            ShareSheet(items: items.urls).ignoresSafeArea()
        }
        .onChange(of: gallery.assets.count) {
            if gallery.assets.isEmpty { dismiss() }
            else if index >= gallery.assets.count { index = gallery.assets.count - 1 }
        }
    }

    private func shareCurrent(_ format: BatchEdits.ShareFormat) {
        guard let a = current else { return }
        let r = edits.recipe(for: a.localIdentifier)
        sharing = true
        BatchEdits.shareFiles([BatchEdits.Job(asset: a, recipe: r, grade: ShareText.grade(r, luts))], as: format) { urls in
            sharing = false
            if !urls.isEmpty { share = ShareItems(urls: urls) }
        }
    }

    private var shotLine: (source: String, look: String) {
        guard let a = current else { return ("", "") }
        let id = a.localIdentifier
        _ = edits.revision
        let shot = edits.shotInfo(for: id)
        let source = (shot?.source ?? (hasRaw ? "RAW" : "HEIC")).uppercased()
        let recipe = edits.recipe(for: id)
        let look = hasRaw ? (recipe.map { $0.lookName } ?? shot?.look) : (shot?.look ?? recipe?.lookName)
        return (source, (look ?? "").uppercased())
    }

    private func infoCell(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            CapsLabel(text: label)
            Text(value.isEmpty ? "—" : value)
                .font(.system(size: 14, weight: .light).monospacedDigit())
                .foregroundStyle(Theme.text)
        }
    }

    private func refresh() {
        guard let asset = current else { return }
        hasRaw = gallery.hasRaw(asset)
        formatLabel = gallery.formatLabel(asset)
        exif = PhotoInfo()
        gallery.loadInfo(for: asset) { exif = $0 }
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
    /// The photo's weight: picture plus DNG (and an edit's rendered copy), e.g. "24.3 MB".
    var weight = ""
}

private struct ZoomableAssetView: View {
    let asset: PHAsset
    /// True while this photo is zoomed in: the pager's swipe is off then, so a drag moves the photo.
    @Binding var zoomedIn: Bool
    @EnvironmentObject private var gallery: GalleryModel
    @EnvironmentObject private var edits: EditStore
    @State private var image: UIImage?
    @State private var loadID = 0
    @State private var requestID: PHImageRequestID?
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
            .onChange(of: edits.revision) { load(geo.size) }
        }
    }

    /// Exiting PROCESS showed the old picture (Shai, 2026-12-17): each save during the edit started a
    /// Photos request for the original, and a slow one (a RAW) landed after the new preview. Now only the
    /// newest load may set the picture, and older requests are cancelled.
    private func load(_ size: CGSize) {
        loadID += 1
        let mine = loadID
        if let requestID { gallery.cancel(requestID); self.requestID = nil }
        if let edited = edits.previewImage(for: asset.localIdentifier) {
            image = edited
            return
        }
        let px: CGFloat = 3 * 2
        requestID = gallery.requestImage(for: asset, size: CGSize(width: size.width * px, height: size.height * px),
                                         contentMode: .aspectFit) { img in
            if mine == loadID { image = img }
        }
    }

}

struct ProcessTarget: Identifiable {
    let asset: PHAsset
    var id: String { asset.localIdentifier }
}

// MARK: - Recently Deleted (Shai, 2026-12-16)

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

/// The last 10 photos deleted in Apparat: restore them to the library, or delete Apparat's copy forever.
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
                    Button("Cancel") { selecting = false; selected = [] }
                        .font(.system(size: 14)).foregroundStyle(Theme.text).frame(minWidth: 44, minHeight: 44)
                    Spacer()
                    CapsLabel(text: "\(selected.count) SELECTED", color: Theme.text)
                    Spacer()
                    Button(allSelected ? "None" : "All") {
                        selected = allSelected ? [] : Set(trash.items.map(\.id))
                    }
                    .font(.system(size: 14)).foregroundStyle(Theme.text).frame(minWidth: 44, minHeight: 44)
                } else {
                    CapsLabel(text: "RECENTLY DELETED", color: Theme.text)
                    Spacer()
                    Button("Select") { selecting = true }
                        .font(.system(size: 14)).foregroundStyle(trash.items.isEmpty ? Theme.secondary : Theme.text)
                        .frame(minWidth: 44, minHeight: 44)
                        .disabled(trash.items.isEmpty)
                    Button("Done") { dismiss() }
                        .font(.system(size: 14)).foregroundStyle(Theme.text).frame(minWidth: 44, minHeight: 44)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 52)
            Text("Separate from the iPhone's Recently Deleted. The last \(TrashStore.limit) photos you deleted in Apparat.")
                .font(.system(size: 12)).foregroundStyle(Theme.secondary)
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
                    Text("Nothing here.").font(.system(size: 12)).foregroundStyle(Theme.secondary).padding(.top, 80)
                }
            }
            if selecting {
                HStack(spacing: 0) {
                    Button("Restore") { restore(chosen) }
                        .font(.system(size: 14, weight: .medium)).foregroundStyle(selected.isEmpty ? Theme.secondary : Theme.text)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .disabled(selected.isEmpty)
                    Button("Delete forever") { askForever = true }
                        .font(.system(size: 14, weight: .medium)).foregroundStyle(selected.isEmpty ? Theme.secondary : Theme.accent)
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
                Text(m).font(.system(size: 12)).foregroundStyle(Theme.text)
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
            Button("Restore") { restore([item]) }
            Button("Delete forever", role: .destructive) { trash.deleteForever(item) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(selected.count == 1 ? "Delete forever?" : "Delete forever: \(selected.count)?",
                            isPresented: $askForever, titleVisibility: .visible) {
            Button("Delete forever", role: .destructive) {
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
                ? (done == 1 ? "Restored" : String(format: "Restored %d", done))
                : "Couldn't restore"
        }
    }
}

/// RAW offload options (Shai, 2026-12-25).
private struct OffloadSheet: View {
    let withRaw: Int
    let withoutRaw: Int
    @Binding var keepCopy: Bool
    @Binding var format: EditPipeline.Format
    let go: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Offload RAW").font(.system(size: 22, weight: .light)).foregroundStyle(Theme.text)
            Text((withRaw == 1 ? "1 photo with RAW" : "\(withRaw) photos with RAW")
                 + (withoutRaw > 0 ? " · \(withoutRaw) without RAW stay as they are" : ""))
                .font(.system(size: 14)).foregroundStyle(Theme.secondary)
            Toggle(isOn: $keepCopy) {
                Text("Leave a copy in the library").font(.system(size: 16)).foregroundStyle(Theme.text)
            }
            .tint(Theme.accent)
            if keepCopy {
                Picker("Copy as", selection: $format) {
                    Text("JPEG").tag(EditPipeline.Format.jpeg)
                    Text("HEIC").tag(EditPipeline.Format.heic)
                }
                .pickerStyle(.segmented)
            }
            Text((keepCopy ? "The copy has your edit. " : "")
                 + "Each DNG goes to the folder you choose, in a folder per capture day, with its edit next to it; DNGs already there are skipped. Then the originals are deleted from the library (they stay in Photos' Recently Deleted for 30 days).")
                .font(.system(size: 13)).foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            HStack {
                Button("Cancel", action: cancel).foregroundStyle(Theme.secondary)
                Spacer()
                Button(action: go) {
                    Text("Save DNGs to…").font(.system(size: 16, weight: .medium))
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(Theme.accent, in: Capsule()).foregroundStyle(Theme.bg)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.bg)
    }
}
