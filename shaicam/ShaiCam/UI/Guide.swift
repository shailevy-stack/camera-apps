import SwiftUI

// The first-launch guide (Shai, 2026-12-17): an intro card, then short captions laid over the real
// camera screen, each pointing at the controls it explains. SKIP on every step. Shown on first launch
// and again after every update (for testing; anyone can skip). The same file is in both apps; each
// app passes its own look (GuideStyle) and its own steps.

// MARK: - Anchors: what a caption points at

struct GuideAnchorKey: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

extension View {
    /// Marks this view as something the guide can point at.
    func guideAnchor(_ id: String) -> some View {
        transformAnchorPreference(key: GuideAnchorKey.self, value: .bounds) { all, anchor in
            all[id] = anchor
        }
    }
}

// MARK: - When it shows

enum GuideGate {
    /// This build's number: the guide (and each tip) comes back once per build.
    static var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    }
    static func due(_ key: String) -> Bool {
        UserDefaults.standard.string(forKey: key) != build
    }
    static func done(_ key: String) {
        UserDefaults.standard.set(build, forKey: key)
    }
}

// MARK: - Steps and look

struct GuideStep {
    enum Place { case auto, above, below, inside, middle }

    var section = ""
    var text = ""
    /// What the caption points at (anchor ids). Empty = a full-screen card.
    var targets: [String] = []
    /// Used when none of `targets` is on screen right now.
    var fallback: [String] = []
    var place: Place = .auto
    // Card only:
    var title: String?
    var subtitle: String?
    var headline: String?
    var note: String?
    var loop: [String] = []
    /// The intro card has its own two buttons.
    var isIntro = false

    var isCard: Bool { targets.isEmpty && fallback.isEmpty }
}

struct GuideStyle {
    var font: (CGFloat, Bool) -> Font
    var text: Color
    var secondary: Color
    var accent: Color
    var panel: Color
    var line: Color
    /// "Skip" / "[SKIP]" and so on.
    var skip: String
    var next: String
    var start: String
    var showMe: String
    var corner: CGFloat
    /// Card type scale (Shai, 2026-12-17: one rhythm, clear steps between levels).
    var title: Font
    var subtitleFont: Font
    var headlineFont: Font
    var body: Font
    var bodyLeading: CGFloat
    var note: Font
    var noteLeading: CGFloat
    /// Primary button as a capsule (Apparat) or a square block (KORN).
    var capsule: Bool
}

// MARK: - The overlay

struct GuideOverlay: View {
    let steps: [GuideStep]
    let style: GuideStyle
    let anchors: [String: Anchor<CGRect>]
    /// Tells the screen which step is showing (KORN shows a control that's hidden on AUTO).
    var onStep: (Int) -> Void = { _ in }
    let finish: () -> Void
    @State private var index = 0

    private var step: GuideStep { steps[min(index, steps.count - 1)] }
    private var isLast: Bool { index >= steps.count - 1 }
    /// Dots count the steps after the intro.
    private var dotSteps: [Int] { steps.indices.filter { !steps[$0].isIntro } }

    var body: some View {
        GeometryReader { geo in
            let holes = holeRects(in: geo)
            ZStack(alignment: .topLeading) {
                dimming(holes: holes, size: geo.size)
                ForEach(Array(holes.enumerated()), id: \.offset) { _, r in
                    RoundedRectangle(cornerRadius: style.corner + 4)
                        .stroke(style.accent, lineWidth: 1.5)
                        .frame(width: r.width, height: r.height)
                        .offset(x: r.minX, y: r.minY)
                }
                if step.isCard {
                    card
                        .frame(width: geo.size.width, height: geo.size.height)
                } else {
                    placedCaption(holes: holes, size: geo.size)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { advance() }
        }
        .transition(.opacity)
        .animation(.easeOut(duration: 0.2), value: index)
        .onAppear { onStep(index) }
        .onChange(of: index) { _, i in onStep(i) }
    }

    // MARK: Pieces

    private func holeRects(in geo: GeometryProxy) -> [CGRect] {
        var found = step.targets.compactMap { anchors[$0] }
        if found.isEmpty { found = step.fallback.compactMap { anchors[$0] } }
        return found.map { geo[$0].insetBy(dx: -5, dy: -5) }
    }

    private func dimming(holes: [CGRect], size: CGSize) -> some View {
        // Reaches past the safe area on every side (nothing clips it).
        let outer = CGRect(x: -400, y: -400, width: size.width + 800, height: size.height + 800)
        let radius = style.corner + 4
        let shade = step.isCard ? 0.94 : 0.74
        return Path { p in
            p.addRect(outer)
            for r in holes {
                p.addRoundedRect(in: r, cornerSize: CGSize(width: radius, height: radius))
            }
        }
        .fill(Color.black.opacity(shade), style: FillStyle(eoFill: true))
    }

    /// Capsule (Apparat) or square block (KORN).
    private func backing(_ color: Color) -> some View {
        Group {
            if style.capsule { Capsule().fill(color) } else { Rectangle().fill(color) }
        }
    }

    private var outline: some View {
        Group {
            if style.capsule { Capsule().stroke(style.line, lineWidth: 1) } else { Rectangle().stroke(style.line, lineWidth: 1) }
        }
    }

    private func placedCaption(holes: [CGRect], size: CGSize) -> some View {
        let union = holes.dropFirst().reduce(holes.first ?? .zero) { $0.union($1) }
        let gap: CGFloat = 14
        let width = min(size.width - 32, 420)
        var place = step.place
        if holes.isEmpty { place = .middle }
        if place == .auto { place = union.midY < size.height * 0.5 ? .below : .above }

        return VStack(spacing: 0) {
            switch place {
            case .below:
                Color.clear.frame(height: max(union.maxY + gap, 0))
                caption.frame(width: width)
                Spacer(minLength: 0)
            case .above:
                Spacer(minLength: 0)
                caption.frame(width: width)
                Color.clear.frame(height: max(size.height - union.minY + gap, 0))
            case .inside:
                Color.clear.frame(height: max(union.midY - 70, 0))
                caption.frame(width: min(width, union.width - 24))
                Spacer(minLength: 0)
            case .middle, .auto:
                Spacer(minLength: 0)
                caption.frame(width: width)
                Spacer(minLength: 0)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !step.section.isEmpty {
                Text(step.section)
                    .font(style.font(10, true))
                    .tracking(1.2)
                    .foregroundStyle(style.accent)
            }
            Text(LocalizedStringKey(step.text))
                .font(style.font(15, false))
                .foregroundStyle(style.text)
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
            footer
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(style.panel, in: RoundedRectangle(cornerRadius: style.corner))
        .overlay(RoundedRectangle(cornerRadius: style.corner).stroke(style.line, lineWidth: 1))
    }

    /// Skip · dots · Next. Skip lives in the caption (Shai, 2026-12-17): in a corner of the screen it
    /// landed on the very controls being pointed at.
    private var footer: some View {
        HStack(spacing: 6) {
            if !isLast {
                Button(action: close) {
                    Text(style.skip)
                        .font(style.font(13, false))
                        .foregroundStyle(style.secondary)
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Skip the guide")
                Spacer(minLength: 8)
            }
            ForEach(dotSteps, id: \.self) { i in
                Circle()
                    .fill(i == index ? style.accent : style.line)
                    .frame(width: 5, height: 5)
            }
            Spacer(minLength: 8)
            Button(action: advance) {
                Text(isLast ? style.start : style.next)
                    .font(style.font(13, true))
                    .foregroundStyle(style.accent)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 4)
    }

    /// Intro and loop cards: one text block with its buttons, low on the screen, on an 8 pt rhythm.
    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 0)
            if let title = step.title {
                Text(title)
                    .font(style.title)
                    .foregroundStyle(style.text)
            }
            if let subtitle = step.subtitle {
                Text(subtitle)
                    .font(style.subtitleFont)
                    .tracking(1.6)
                    .foregroundStyle(style.secondary)
                    .padding(.top, 6)
            }
            if !step.section.isEmpty {
                Text(step.section)
                    .font(style.font(11, true))
                    .tracking(1.2)
                    .foregroundStyle(style.accent)
            }
            if let headline = step.headline {
                Text(headline)
                    .font(style.headlineFont)
                    .foregroundStyle(style.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
            }
            if !step.loop.isEmpty {
                loopRow.padding(.top, 16)
            }
            Text(LocalizedStringKey(step.text))
                .font(style.body)
                .foregroundStyle(style.text.opacity(0.86))
                .lineSpacing(style.bodyLeading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 18)
            if let note = step.note {
                Rectangle().fill(style.line).frame(width: 32, height: 1)
                    .padding(.top, 24)
                Text(note)
                    .font(style.note)
                    .foregroundStyle(style.secondary)
                    .lineSpacing(style.noteLeading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }
            Group {
                if step.isIntro { introButtons } else { footer }
            }
            .padding(.top, 36)
        }
        .frame(maxWidth: 380, alignment: .leading)
        .padding(.horizontal, 28)
        .padding(.bottom, 44)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }

    /// SHOOT → DEVELOP → SAVE → SHOOT WITH IT
    private var loopRow: some View {
        HStack(spacing: 6) {
            ForEach(Array(step.loop.enumerated()), id: \.offset) { i, word in
                if i > 0 {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 9, weight: .regular))
                        .foregroundStyle(style.secondary)
                }
                Text(word)
                    .font(style.font(10, true))
                    .tracking(0.8)
                    .foregroundStyle(i == step.loop.count - 1 ? style.accent : style.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
        }
        .padding(.vertical, 4)
    }

    private var introButtons: some View {
        HStack(spacing: 12) {
            Button(action: advance) {
                Text(style.showMe)
                    .font(style.font(16, true))
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 24)
                    .frame(minHeight: 48)
                    .background(backing(style.accent))
            }
            .buttonStyle(.plain)
            Button(action: close) {
                Text(style.skip)
                    .font(style.font(16, false))
                    .foregroundStyle(style.text)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
        }
    }

    // MARK: Actions

    private func advance() {
        if isLast { close() } else { index += 1 }
    }

    private func close() {
        finish()
    }
}

// MARK: - One-time tips (other screens)

/// A small note at the top of a screen, shown once per build; ✕ or a tap closes it.
struct GuideTip: View {
    let key: String
    let text: String
    let style: GuideStyle
    @State private var shown = false

    var body: some View {
        Group {
            if shown {
                HStack(alignment: .top, spacing: 10) {
                    Text(LocalizedStringKey(text))
                        .font(style.font(12, false))
                        .foregroundStyle(style.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(style.secondary)
                }
                .padding(12)
                .background(style.panel, in: RoundedRectangle(cornerRadius: style.corner))
                .overlay(RoundedRectangle(cornerRadius: style.corner).stroke(style.accent, lineWidth: 1))
                .padding(.horizontal, 12)
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { shown = false } }
                .transition(.opacity)
            }
        }
        .onAppear {
            if GuideGate.due(key) {
                shown = true
                GuideGate.done(key)
            }
        }
    }
}
