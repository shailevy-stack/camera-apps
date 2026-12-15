import SwiftUI
import UIKit

/// Two-finger pinch that also follows the fingers (Shai, 2026-12-15; same as Apparat): SwiftUI's MagnifyGesture only
/// reports the scale and where the pinch started, so the photo couldn't be moved while pinching. This uses
/// iOS's own pinch recogniser and reports the scale, where the fingers' midpoint started and where it is now,
/// in the view's own coordinates.
struct PinchPan: UIGestureRecognizerRepresentable {
    var onChanged: (_ scale: CGFloat, _ start: CGPoint, _ now: CGPoint) -> Void
    var onEnded: () -> Void

    final class Coordinator {
        var start: CGPoint = .zero
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPinchGestureRecognizer {
        let r = UIPinchGestureRecognizer()
        r.cancelsTouchesInView = false
        return r
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPinchGestureRecognizer, context: Context) {
        let p = context.converter.localLocation
        switch recognizer.state {
        case .began:
            context.coordinator.start = p
            onChanged(recognizer.scale, p, p)
        case .changed:
            // With one finger lifted mid-pinch the midpoint jumps; keep the last good one.
            guard recognizer.numberOfTouches >= 2 else { return }
            onChanged(recognizer.scale, context.coordinator.start, p)
        case .ended, .cancelled, .failed:
            onEnded()
        default:
            break
        }
    }
}

extension ZoomPan {
    /// A pinch from `start`: zoom by `m` about where the fingers began (`a`), and move with them to `b`.
    static func pinched(from start: ZoomPan, by m: CGFloat, from a: CGPoint, to b: CGPoint,
                        fitted: CGSize, bounds: CGSize) -> ZoomPan {
        let s = min(max(start.scale * m, 1), maxScale)
        let k = s / start.scale
        let ax = a.x - bounds.width / 2
        let ay = a.y - bounds.height / 2
        var z = ZoomPan(scale: s,
                        offset: CGSize(width: start.offset.width * k + ax * (1 - k) + (b.x - a.x),
                                       height: start.offset.height * k + ay * (1 - k) + (b.y - a.y)))
        z.clamp(fitted: fitted, bounds: bounds)
        return z
    }
}
