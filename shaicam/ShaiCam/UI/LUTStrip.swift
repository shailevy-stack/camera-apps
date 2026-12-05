import SwiftUI
import CoreImage

/// Renders the live frame through every LUT in the library, a few times a second,
/// so the strip under the viewfinder shows each look on the current scene.
final class LUTStripModel: ObservableObject {
    static let noneID = "__none__"

    @Published private(set) var tiles: [String: CGImage] = [:]

    private let queue = DispatchQueue(label: "ws.shai.cam.lutstrip", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var appliers: [String: LUTApplier] = [:]   // queue
    private var recipes: [String: EditRecipe] = [:]      // queue: full looks (presets)
    private var order: [String] = []                     // queue
    private var busy = false                             // queue

    /// Main thread: the LUTs to show, in order.
    func setGrades(_ grades: [(id: String, grade: Grade?)]) {
        queue.async { [self] in
            order = grades.map(\.id)
            var next: [String: LUTApplier] = [:]
            for (id, grade) in grades {
                guard let grade else { continue }
                if let a = appliers[id], a.lutID == grade.lutID, a.space == grade.space {
                    a.intensity = grade.intensity
                    next[id] = a
                } else {
                    next[id] = LUTApplier(grade: grade)
                }
            }
            appliers = next
            recipes = [:]
        }
    }

    /// Main thread: full looks (profile + settings) to show, in order.
    func setLooks(_ looks: [(id: String, recipe: EditRecipe?, grade: Grade?)]) {
        setGrades(looks.map { ($0.id, $0.grade) })
        queue.async { [self] in
            var r: [String: EditRecipe] = [:]
            for l in looks { if let recipe = l.recipe { r[l.id] = recipe } }
            recipes = r
        }
    }

    /// Any thread: a new small live frame. Dropped if the previous one is still rendering.
    func push(_ frame: CIImage) {
        queue.async { [self] in
            guard !busy else { return }
            busy = true
            defer { busy = false }
            var out: [String: CGImage] = [:]
            for id in order {
                let img: CIImage
                if let recipe = recipes[id] {
                    img = EditPipeline.process(EditPipeline.previewWBShift(frame, recipe), recipe, applier: appliers[id], peak: 1).cropped(to: frame.extent)
                } else {
                    img = appliers[id].map { $0.apply(frame) } ?? frame
                }
                if let cg = context.createCGImage(img, from: frame.extent) { out[id] = cg }
            }
            DispatchQueue.main.async { self.tiles = out }
        }
    }

    func clear() { tiles = [:] }
}

struct StripItem: Identifiable {
    let id: String
    let title: String
    var dividerBefore = false
    var badge: String? = nil
    /// Shown under the title when below 100%.
    var strength: Double? = nil
}

/// Horizontal strip of live tiles (looks or LUTs). Tap to select; optional long-press menu.
struct LUTStrip<Menu: View>: View {
    @ObservedObject var model: LUTStripModel
    let items: [StripItem]
    var selectedID: String?
    var onSelect: (String) -> Void
    var height: CGFloat = 96
    @ViewBuilder var menu: (StripItem) -> Menu
    /// Long-press a tile, then slide up/down: sets that look's strength.
    var onStrength: ((String, Double) -> Void)? = nil
    @State private var adjusting: String?
    @State private var startStrength: Double = 1

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(items) { item in
                        if item.dividerBefore {
                            Rectangle().fill(Theme.border).frame(width: 1, height: 56)
                        }
                        if onStrength != nil, item.strength != nil {
                            // Up/down on a tile = strength; sideways stays the strip's scroll.
                            tile(item, selected: selectedID == item.id)
                                .gesture(strengthPan(item))
                        } else {
                            tile(item, selected: selectedID == item.id)
                                .contextMenu { menu(item) }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            .onAppear { if let s = selectedID { proxy.scrollTo(s, anchor: .center) } }
        }
        .frame(height: height)
    }

    private func tile(_ item: StripItem, selected: Bool) -> some View {
        Button { onSelect(item.id) } label: {
            VStack(spacing: 5) {
                ZStack(alignment: .topTrailing) {
                    Theme.surface
                    if let cg = model.tiles[item.id] {
                        Image(decorative: cg, scale: 1).resizable().scaledToFill()
                    }
                    if adjusting == item.id, let st = item.strength {
                    Color.black.opacity(0.45)
                    Text("\(Int((st * 100).rounded()))")
                        .font(.system(size: 17, weight: .light).monospacedDigit())
                        .foregroundStyle(Theme.text)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let badge = item.badge {
                        Text(badge).font(.system(size: 6, weight: .bold)).tracking(0.5)
                            .foregroundStyle(Theme.bg)
                            .padding(.horizontal, 3).padding(.vertical, 1)
                            .background(Theme.text.opacity(0.85), in: RoundedRectangle(cornerRadius: 2))
                            .padding(3)
                    }
                }
                .frame(width: 51, height: 68)
                .clipShape(RoundedRectangle(cornerRadius: 3))
                .overlay(RoundedRectangle(cornerRadius: 3)
                    .stroke(selected ? Theme.accent : Color.clear, lineWidth: 1.5))
                Text(item.title)
                    .font(.system(size: 8, weight: selected ? .semibold : .regular)).tracking(0.6)
                    .foregroundStyle(selected ? Theme.text : Theme.secondary)
                    .lineLimit(1)
                    .frame(width: 60)
                    .overlay(alignment: .bottom) {
                        if let st = item.strength, st < 0.995 {
                            Text("\(Int((st * 100).rounded()))%")
                                .font(.system(size: 7).monospacedDigit())
                                .foregroundStyle(Theme.accent)
                                .offset(y: 10)
                        }
                    }
            }
        }
        .buttonStyle(.plain)
        .id(item.id)
        .accessibilityLabel(item.title)
    }
}

extension LUTStrip {
    /// Slide up/down on a tile: up = stronger, down = weaker (≈ 160 pt for the full range).
    fileprivate func strengthPan(_ item: StripItem) -> VerticalPan {
        VerticalPan(onBegin: {
            adjusting = item.id
            startStrength = item.strength ?? 1
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onSelect(item.id)
        }, onChange: { dy in
            onStrength?(item.id, min(max(startStrength - Double(dy) / 160, 0), 1))
        }, onEnd: {
            adjusting = nil
        })
    }
}

/// A pan that only starts when the finger moves mostly up/down — a sideways move never begins it,
/// so the strip's own horizontal scroll keeps working.
struct VerticalPan: UIGestureRecognizerRepresentable {
    var onBegin: () -> Void
    var onChange: (CGFloat) -> Void
    var onEnd: () -> Void

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let g = UIPanGestureRecognizer()
        g.delegate = context.coordinator
        return g
    }

    func handleUIGestureRecognizerAction(_ g: UIPanGestureRecognizer, context: Context) {
        switch g.state {
        case .began: onBegin()
        case .changed: onChange(g.translation(in: g.view).y)
        case .ended, .cancelled, .failed: onEnd()
        default: break
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: pan.view)
            return abs(v.y) > abs(v.x) * 1.2
        }
    }
}

extension LUTStrip where Menu == EmptyView {
    init(model: LUTStripModel, items: [StripItem], selectedID: String?, onSelect: @escaping (String) -> Void,
         height: CGFloat = 96, onStrength: ((String, Double) -> Void)? = nil) {
        self.init(model: model, items: items, selectedID: selectedID, onSelect: onSelect, height: height,
                  menu: { _ in EmptyView() }, onStrength: onStrength)
    }
}
