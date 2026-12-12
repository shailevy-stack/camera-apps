import SwiftUI

/// Lab bench: black, grey text, hairlines, Courier everywhere, one signal red.
enum Theme {
    static let bg = Color.black
    static let surface = Color(hex: 0x0D0D0D)
    static let raised = Color(hex: 0x1A1A1A)
    static let text = Color(hex: 0xE6E6E1)
    static let muted = Color(hex: 0x9C9C96)
    static let secondary = Color(hex: 0x6B6B66)
    static let hairline = Color(hex: 0x1F1F1F)
    static let line = Color(hex: 0x2C2C2C)
    static let border = Color(hex: 0x353535)
    /// Signal: the control in use, warnings, the shutter.
    static let accent = Color(hex: 0xFF3B1F)
}

/// Courier, as it comes.
enum Mono {
    static func font(_ size: CGFloat, bold: Bool = false) -> Font {
        .custom(bold ? "Courier-Bold" : "Courier", size: size)
    }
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

/// Small capitals label.
struct CapsLabel: View {
    let text: String
    var color: Color = Theme.secondary
    var size: CGFloat = 10

    var body: some View {
        Text(text)
            .font(Mono.font(size, bold: true))
            .tracking(size * 0.08)
            .foregroundStyle(color)
    }
}

/// Text options in brackets: [COL] B&W
struct BoxedSegments<T: Hashable>: View {
    let options: [T]
    @Binding var selection: T
    let label: (T) -> String

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let on = selection == option
                Button { selection = option } label: {
                    Text(on ? "[\(label(option))]" : " \(label(option)) ")
                        .font(Mono.font(12, bold: on))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)                // narrow screens
                        .foregroundStyle(on ? Theme.text : Theme.secondary)
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}
