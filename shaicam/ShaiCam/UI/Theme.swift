import SwiftUI

/// Matte black, hairlines, light numerals, one warm accent.
enum Theme {
    static let bg = Color(hex: 0x0B0B0B)
    static let surface = Color(hex: 0x161616)
    static let raised = Color(hex: 0x1E1E1E)
    static let text = Color(hex: 0xF2F2F2)
    static let muted = Color(hex: 0xA8A8A8)
    static let secondary = Color(hex: 0x8A8A8A)
    static let hairline = Color(hex: 0x1C1C1C)
    static let line = Color(hex: 0x2E2E2E)
    static let border = Color(hex: 0x2A2A2A)
    static let accent = Color(hex: 0xE07A2F)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }
}

/// Small spaced capitals used for every label.
/// The camera screen's buttons: just the label, dimmed while pressed. A style of our own, so iOS's
/// Button Shapes setting doesn't add its grey pills (they took room and squeezed the bars).
struct BareButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.55 : 1)
            .contentShape(Rectangle())
    }
}

struct CapsLabel: View {
    let text: String
    var color: Color = Theme.secondary
    var size: CGFloat = 9

    var body: some View {
        Text(text)
            .font(.system(size: size, weight: .medium))
            .tracking(size * 0.16)
            .foregroundStyle(color)
    }
}

/// Thin line slider; `centered` fills outward from the middle mark.
struct HairlineSlider: View {
    @Binding var value: Double   // 0...1
    var centered = false

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let x = CGFloat(value.clamped(to: 0...1)) * w
            let origin: CGFloat = centered ? w / 2 : 0
            ZStack(alignment: .leading) {
                Rectangle().fill(Theme.line).frame(height: 1)
                if centered {
                    Rectangle().fill(Color(hex: 0x4A4A4A)).frame(width: 1, height: 7).offset(x: w / 2)
                }
                Rectangle().fill(Theme.text).frame(width: abs(x - origin), height: 1).offset(x: min(x, origin))
                Circle().fill(Theme.text).frame(width: 12, height: 12).offset(x: x - 6)
            }
            .frame(width: w, height: 28)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                value = Double(g.location.x / w).clamped(to: 0...1)
            })
        }
        .frame(height: 28)
    }
}

/// Two or more boxed text options, e.g. APPLE | FLAT.
struct BoxedSegments<T: Hashable>: View {
    let options: [T]
    @Binding var selection: T
    let label: (T) -> String

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { i, option in
                Button { selection = option } label: {
                    Text(label(option))
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(1.4)
                        .foregroundStyle(selection == option ? Theme.text : Theme.secondary)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(selection == option ? Theme.raised : Color.clear)
                }
                .buttonStyle(.plain)
                if i < options.count - 1 {
                    Rectangle().fill(Theme.border).frame(width: 1, height: 32)
                }
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Theme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 3))
    }
}
