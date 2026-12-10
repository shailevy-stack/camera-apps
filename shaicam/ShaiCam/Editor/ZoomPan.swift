import CoreGraphics

/// Pinch-zoom of the editor's photo: scale about the view's centre, then offset (view points).
/// The photo is fitted (aspect-fit) into the view at scale 1.
struct ZoomPan: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero

    static let maxScale: CGFloat = 8
    var isZoomed: Bool { scale > 1.01 }

    /// The fitted photo's size for an image of `aspect` (width ÷ height) in `bounds`.
    static func fitted(_ aspect: CGFloat, in bounds: CGSize) -> CGSize {
        guard aspect > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        if bounds.width / bounds.height > aspect {
            return CGSize(width: bounds.height * aspect, height: bounds.height)
        }
        return CGSize(width: bounds.width, height: bounds.width / aspect)
    }

    /// Zoom to `newScale` keeping the photo point under `anchor` (view coordinates) where it was,
    /// starting from `start`.
    static func zoomed(from start: ZoomPan, to newScale: CGFloat, anchor: CGPoint,
                       fitted: CGSize, bounds: CGSize) -> ZoomPan {
        let s = min(max(newScale, 1), maxScale)
        let k = s / start.scale
        let ax = anchor.x - bounds.width / 2
        let ay = anchor.y - bounds.height / 2
        var z = ZoomPan(scale: s,
                        offset: CGSize(width: start.offset.width * k + ax * (1 - k),
                                       height: start.offset.height * k + ay * (1 - k)))
        z.clamp(fitted: fitted, bounds: bounds)
        return z
    }

    /// Keep the photo covering the view where it can (no panning off into the black).
    mutating func clamp(fitted: CGSize, bounds: CGSize) {
        let mx = max(0, (fitted.width * scale - bounds.width) / 2)
        let my = max(0, (fitted.height * scale - bounds.height) / 2)
        offset.width = min(max(offset.width, -mx), mx)
        offset.height = min(max(offset.height, -my), my)
        if !isZoomed { scale = 1; offset = .zero }
    }

    /// The part of the photo on screen, normalised (0…1, origin top-left).
    func visible(fitted: CGSize, bounds: CGSize) -> CGRect {
        guard fitted.width > 0, fitted.height > 0 else { return .zero }
        func photo(_ vx: CGFloat, _ vy: CGFloat) -> CGPoint {
            let px = (vx - bounds.width / 2 - offset.width) / scale + fitted.width / 2
            let py = (vy - bounds.height / 2 - offset.height) / scale + fitted.height / 2
            return CGPoint(x: px / fitted.width, y: py / fitted.height)
        }
        let a = photo(0, 0)
        let b = photo(bounds.width, bounds.height)
        let r = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
        return r.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }
}

/// A sharp render of part of the photo, laid over the zoomed preview.
struct ZoomDetail {
    let image: CGImage
    /// Where it sits on the photo, normalised (0…1, origin top-left).
    let rect: CGRect
}

/// Normalised rect (origin top-left) → pixel rect in a Core Image extent (origin bottom-left),
/// snapped outwards to whole pixels; and the normalised rect that pixel rect really covers.
func detailRegion(_ n: CGRect, in e: CGRect) -> (pixels: CGRect, normalized: CGRect)? {
    guard e.width > 0, e.height > 0 else { return nil }
    let px = CGRect(x: e.minX + n.minX * e.width, y: e.minY + (1 - n.maxY) * e.height,
                    width: n.width * e.width, height: n.height * e.height).integral.intersection(e)
    guard !px.isEmpty else { return nil }
    let norm = CGRect(x: (px.minX - e.minX) / e.width, y: 1 - (px.maxY - e.minY) / e.height,
                      width: px.width / e.width, height: px.height / e.height)
    return (px, norm)
}
