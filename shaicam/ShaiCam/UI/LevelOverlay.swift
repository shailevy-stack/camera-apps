import SwiftUI
import CoreMotion

/// What the viewfinder shows (DISPLAY button, Shai, 2026-12-15). Each tap steps to the next, then back to the
/// first; the choice is remembered. The focus square shows in every state.
enum DisplayMode: Int, CaseIterable {
    case grid = 1    // lenses, top-left text + histogram, grid
    case level = 2   // lenses, top-left text + histogram, level
    case clear = 3   // nothing
    case text = 4    // lenses, top-left text + histogram

    var next: DisplayMode { DisplayMode(rawValue: rawValue % 4 + 1) ?? .grid }
    var showsLenses: Bool { self != .clear }
    var showsText: Bool { self != .clear }
    var showsGrid: Bool { self == .grid }
    var showsLevel: Bool { self == .level }

    var icon: String {
        switch self {
        case .grid: "grid"
        case .level: "level"
        case .clear: "rectangle"
        case .text: "rectangle"   // with a smaller rectangle inside, drawn in the top bar
        }
    }

    var label: String {
        switch self {
        case .grid: "Display: lenses, info and grid"
        case .level: "Display: lenses, info and level"
        case .clear: "Display: clear"
        case .text: "Display: lenses and info"
        }
    }
}

/// Tilt from the motion sensor: roll (sideways) and pitch (forward / back), in degrees, plus how the phone is
/// held, so the level stays true to the real horizon in portrait and landscape.
final class LevelMotion: ObservableObject {
    @Published private(set) var roll: Double = 0
    @Published private(set) var pitch: Double = 0
    /// Rotation of the level's own frame on screen: 0 portrait, 90 / -90 landscape, 180 upside down.
    @Published private(set) var turn: Double = 0

    private let manager = CMMotionManager()
    private var g = (x: 0.0, y: -1.0, z: 0.0)
    /// The screen axis pointing down (device coords, y up): (0,-1) portrait.
    private var down = (x: 0.0, y: -1.0)

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let m = motion else { return }
            self.update(m.gravity)
        }
    }

    func stop() { manager.stopDeviceMotionUpdates() }

    private func update(_ v: CMAcceleration) {
        let a = 0.25   // smoothing
        g = (g.x + (v.x - g.x) * a, g.y + (v.y - g.y) * a, g.z + (v.z - g.z) * a)

        // How the phone is held, with some stickiness so it doesn't flip near 45°.
        let ax = abs(g.x), ay = abs(g.y)
        let landscapeNow = down.x != 0
        if landscapeNow ? ay > ax + 0.15 : ax > ay + 0.15 {
            down = ax > ay ? (g.x > 0 ? 1 : -1, 0) : (0, g.y > 0 ? 1 : -1)
        } else if !landscapeNow, ay > ax, (g.y > 0) != (down.y > 0) {
            down = (0, g.y > 0 ? 1 : -1)
        } else if landscapeNow, ax > ay, (g.x > 0) != (down.x > 0) {
            down = (g.x > 0 ? 1 : -1, 0)
        }
        let newTurn: Double = down.x < 0 ? 90 : down.x > 0 ? -90 : (down.y > 0 ? 180 : 0)

        // Roll: the angle between gravity and the held "down", in the screen plane.
        let len = max(hypot(g.x, g.y), 0.001)
        let gx = g.x / len, gy = g.y / len
        let cross = down.x * gy - down.y * gx
        let dot = down.x * gx + down.y * gy
        let newRoll = -atan2(cross, dot) * 180 / .pi
        // Pitch: positive with the camera pointing up.
        let newPitch = asin(max(-1, min(1, g.z))) * 180 / .pi

        if abs(newRoll - roll) > 0.1 { roll = newRoll }
        if abs(newPitch - pitch) > 0.1 { pitch = newPitch }
        if newTurn != turn { turn = newTurn }
    }
}

/// Two-axis level in the style of Shai's Hasselblad: thin lines, a hollow ring as the level mark, a solid dot
/// that moves away from it and turns green within 1° of level. Roll low in the frame, pitch at the right edge,
/// both true to the real horizon however the phone is held.
struct LevelOverlay: View {
    /// Shared with the focus square and the viewfinder drags (CameraView), which turn with the phone too.
    @ObservedObject var motion: LevelMotion

    var body: some View {
        GeometryReader { geo in
            let side = abs(motion.turn) == 90
            let w = side ? geo.size.height : geo.size.width
            let h = side ? geo.size.width : geo.size.height
            // Clear of the lens row (screen bottom) and the top-left text, in each way of holding the phone.
            let rollInset: CGFloat = side ? 36 : 95
            let pitchInset: CGFloat = side ? 84 : 14
            ZStack {
                LevelAxis(value: motion.roll, vertical: false)
                    .position(x: w / 2, y: h - rollInset)
                LevelAxis(value: -motion.pitch, vertical: true)
                    .position(x: w - pitchInset - 12, y: h / 2)
            }
            .frame(width: w, height: h)
            .rotationEffect(.degrees(motion.turn))
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(.easeInOut(duration: 0.25), value: motion.turn)
        }
        .accessibilityElement()
        .accessibilityLabel(String(format: "Level: tilt %.0f°, pitch %.0f°", motion.roll, motion.pitch))
    }
}

private struct LevelAxis: View {
    let value: Double        // degrees off level
    let vertical: Bool

    private let length: CGFloat = 180
    private static let green = Color(hex: 0x5BC46A)

    var body: some View {
        let offset = CGFloat(max(-78, min(78, value * 6)))
        let level = abs(value) <= 1
        ZStack {
            Rectangle()
                .fill(Theme.text)
                .frame(width: vertical ? 1.5 : length, height: vertical ? length : 1.5)
            Circle()
                .strokeBorder(Theme.text, lineWidth: 1.5)
                .background(Circle().fill(Color.black.opacity(0.25)))
                .frame(width: 24, height: 24)
            Circle()
                .fill(level ? Self.green : Theme.text)
                .frame(width: 18, height: 18)
                .offset(x: vertical ? 0 : offset, y: vertical ? offset : 0)
        }
        .shadow(color: .black.opacity(0.6), radius: 1)
        .frame(width: vertical ? 24 : length, height: vertical ? length : 24)
    }
}
