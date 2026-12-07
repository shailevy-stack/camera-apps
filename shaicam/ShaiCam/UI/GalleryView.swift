import SwiftUI
import Photos
import ImageIO

private struct PagerStart: Identifiable { let id: Int }

struct GalleryView: View {
    @EnvironmentObject private var gallery: GalleryModel
    @EnvironmentObject private var luts: LUTStore
    @EnvironmentObject private var edits: EditStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.goToCamera) private var goToCamera
    @State private var pager: PagerStart?
    /// Thumbnail next to the shutter opens straight into the latest photo.
    var openLatest = false
    @State private var didOpenLatest = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    var body: some View {
        VStack(spacing: 0) {
            HStack {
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
                Button { gallery.favoritesOnly.toggle() } label: {
                    Image(systemName: gallery.favoritesOnly ? "heart.fill" : "heart")
                        .font(.system(size: 17, weight: .light))
                        .foregroundStyle(gallery.favoritesOnly ? Theme.accent : Theme.text)
                        .frame(width: 44, height: 44)
                }
                .padding(.trailing, 8)
                .accessibilityLabel("Show favorites only")
            }
            .frame(height: 56)

            HStack {
                CapsLabel(text: gallery.favoritesOnly ? "FAVORITES" : "LATEST")
                Spacer()
                Text("\(gallery.assets.count) photos")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            ScrollView {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(Array(gallery.assets.enumerated()), id: \.element.localIdentifier) { index, asset in
                        AssetThumbnail(asset: asset)
                            .aspectRatio(3.0 / 4.0, contentMode: .fit)
                            .onTapGesture { pager = PagerStart(id: index) }
                    }
                }
                if gallery.assets.isEmpty {
                    Text(gallery.favoritesOnly ? "No favorites yet." : "No photos yet.")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.secondary)
                        .padding(.top, 80)
                }
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            gallery.reload()
            if openLatest, !didOpenLatest, !gallery.assets.isEmpty {
                didOpenLatest = true
                pager = PagerStart(id: 0)
            }
        }
        .fullScreenCover(item: $pager) { start in
            AssetPager(index: start.id).environmentObject(gallery).environmentObject(luts).environmentObject(edits)
                .environment(\.goToCamera, goToCamera)
        }
    }
}

struct AssetThumbnail: View {
    let asset: PHAsset
    var showBadges = true
    @EnvironmentObject private var gallery: GalleryModel
    @EnvironmentObject private var edits: EditStore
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
            .onDisappear {
                if let requestID { gallery.cancel(requestID) }
            }
    }

    /// An edited RAW shows its edit (Photos only has the original); anything else comes from Photos.
    private func load() {
        if let edited = edits.previewImage(for: asset.localIdentifier) {
            image = edited
        } else {
            requestID = gallery.requestImage(for: asset, size: CGSize(width: 330, height: 440)) { image = $0 }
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
    @State private var exif = PhotoInfo()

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
                    CapsLabel(text: hasRaw ? "RAW · HEIC" : "HEIC")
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
                    ZoomableAssetView(asset: asset).tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            HStack {
                infoCell("ISO", exif.iso)
                Spacer()
                infoCell("SHUTTER", exif.shutter)
                Spacer()
                infoCell("LENS", exif.lens)
                Spacer()
                infoCell("SIZE", exif.size)
            }
            .padding(.horizontal, 18)
            .padding(.top, 18)

            HStack {
                Button { if let a = current { gallery.delete(a) } } label: {
                    Image(systemName: "trash").font(.system(size: 19, weight: .light))
                        .frame(width: 44, height: 44)
                }
                .foregroundStyle(Color(hex: 0xBDBDBD))
                .accessibilityLabel("Delete")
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
            .padding(.horizontal, 40)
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
        .onChange(of: gallery.assets.count) {
            if gallery.assets.isEmpty { dismiss() }
            else if index >= gallery.assets.count { index = gallery.assets.count - 1 }
        }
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
}

private struct ZoomableAssetView: View {
    let asset: PHAsset
    @EnvironmentObject private var gallery: GalleryModel
    @EnvironmentObject private var edits: EditStore
    @State private var image: UIImage?
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .offset(offset)
                } else {
                    ProgressView().tint(Theme.text)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                MagnifyGesture()
                    .onChanged { value in scale = max(1, lastScale * value.magnification) }
                    .onEnded { _ in
                        lastScale = scale
                        if scale <= 1.01 { reset() }
                    }
            )
            .gesture(
                DragGesture()
                    .onChanged { value in
                        offset = CGSize(width: lastOffset.width + value.translation.width,
                                        height: lastOffset.height + value.translation.height)
                    }
                    .onEnded { _ in lastOffset = offset },
                including: scale > 1 ? .all : .none
            )
            .onTapGesture(count: 2) {
                withAnimation(.easeOut(duration: 0.2)) {
                    if scale > 1 { reset() } else { scale = 2.5; lastScale = 2.5 }
                }
            }
            .onAppear { load(geo.size) }
            .onChange(of: edits.revision) { load(geo.size) }
        }
    }

    private func load(_ size: CGSize) {
        if let edited = edits.previewImage(for: asset.localIdentifier) {
            image = edited
            return
        }
        let px: CGFloat = 3 * 2
        gallery.requestImage(for: asset, size: CGSize(width: size.width * px, height: size.height * px),
                             contentMode: .aspectFit) { image = $0 }
    }

    private func reset() {
        scale = 1; lastScale = 1
        offset = .zero; lastOffset = .zero
    }
}

struct ProcessTarget: Identifiable {
    let asset: PHAsset
    var id: String { asset.localIdentifier }
}
