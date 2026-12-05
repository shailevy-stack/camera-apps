import SwiftUI

/// Crop frame drawn over the (aspect-fitted) photo: drag inside to move, drag a corner to resize.
/// A locked ratio is kept while resizing. Coordinates are normalised to the photo (0…1, top-left).
struct CropOverlay: View {
    @Binding var crop: CropRect
    /// Width / height of the locked ratio, in pixels of the photo; nil = free.
    var ratio: Double?
    let imageSize: CGSize

    @State var start: CropRect? = nil

    var body: some View {
        GeometryReader { geo in
            let fit = fitted(in: geo.size)
            let r = CGRect(x: fit.minX + crop.x * fit.width, y: fit.minY + crop.y * fit.height,
                           width: crop.w * fit.width, height: crop.h * fit.height)
            ZStack {
                // dim outside the frame
                Path { p in
                    p.addRect(CGRect(origin: .zero, size: geo.size))
                    p.addRect(r)
                }
                .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                // thirds
                Path { p in
                    for i in 1...2 {
                        let x = r.minX + r.width * CGFloat(i) / 3, y = r.minY + r.height * CGFloat(i) / 3
                        p.move(to: CGPoint(x: x, y: r.minY)); p.addLine(to: CGPoint(x: x, y: r.maxY))
                        p.move(to: CGPoint(x: r.minX, y: y)); p.addLine(to: CGPoint(x: r.maxX, y: y))
                    }
                }
                .stroke(Color.white.opacity(0.35), lineWidth: 0.5)
                Rectangle().stroke(Color.white, lineWidth: 1).frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                ForEach(0..<4, id: \.self) { i in
                    let pt = CGPoint(x: i % 2 == 0 ? r.minX : r.maxX, y: i < 2 ? r.minY : r.maxY)
                    Corner(index: i).stroke(Color.white, lineWidth: 3)
                        .frame(width: 18, height: 18)
                        .position(x: pt.x + (i % 2 == 0 ? 7 : -7), y: pt.y + (i < 2 ? 7 : -7))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    let s = start ?? crop
                    if start == nil { start = crop }
                    let dx = Double(g.translation.width / fit.width), dy = Double(g.translation.height / fit.height)
                    let p0 = CGPoint(x: (g.startLocation.x - fit.minX) / fit.width, y: (g.startLocation.y - fit.minY) / fit.height)
                    crop = update(s, corner: corner(near: p0, of: s, fit: fit), dx: dx, dy: dy)
                }
                .onEnded { _ in start = nil })
        }
    }

    private func fitted(in size: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return CGRect(origin: .zero, size: size) }
        let s = min(size.width / imageSize.width, size.height / imageSize.height)
        let w = imageSize.width * s, h = imageSize.height * s
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    /// Which corner (0 TL, 1 TR, 2 BL, 3 BR) the touch started on, or nil = move the frame.
    private func corner(near p: CGPoint, of c: CropRect, fit: CGRect) -> Int? {
        let pts = [(c.x, c.y), (c.x + c.w, c.y), (c.x, c.y + c.h), (c.x + c.w, c.y + c.h)]
        for (i, q) in pts.enumerated() {
            let ddx = (Double(p.x) - q.0) * fit.width, ddy = (Double(p.y) - q.1) * fit.height
            if hypot(ddx, ddy) < 36 { return i }
        }
        return nil
    }

    private func update(_ s: CropRect, corner: Int?, dx: Double, dy: Double) -> CropRect {
        let minSize = 0.08
        guard let corner else {
            return CropRect(x: (s.x + dx).clamped(to: 0...(1 - s.w)), y: (s.y + dy).clamped(to: 0...(1 - s.h)),
                            w: s.w, h: s.h)
        }
        let left = corner % 2 == 0, top = corner < 2
        var x0 = s.x, y0 = s.y, x1 = s.x + s.w, y1 = s.y + s.h
        if left { x0 = (x0 + dx).clamped(to: 0...(x1 - minSize)) } else { x1 = (x1 + dx).clamped(to: (x0 + minSize)...1) }
        if top { y0 = (y0 + dy).clamped(to: 0...(y1 - minSize)) } else { y1 = (y1 + dy).clamped(to: (y0 + minSize)...1) }
        var r = CropRect(x: x0, y: y0, w: x1 - x0, h: y1 - y0)
        if let ratio { r = CropOverlay.fit(r, ratio: ratio, imageSize: imageSize, anchorLeft: !left, anchorTop: !top) }
        return r
    }

    /// Adjust a crop to a pixel ratio (w/h), keeping the anchored corner and staying inside the photo.
    static func fit(_ c: CropRect, ratio: Double, imageSize: CGSize, anchorLeft: Bool = true, anchorTop: Bool = true) -> CropRect {
        guard imageSize.width > 0 else { return c }
        let aspect = Double(imageSize.width / imageSize.height)   // normalised units → pixels
        // normalised w/h that gives `ratio` in pixels
        let k = ratio / aspect
        var w = c.w, h = c.h
        if w / h > k { w = h * k } else { h = w / k }
        let maxW = anchorLeft ? 1 - c.x : c.x + c.w, maxH = anchorTop ? 1 - c.y : c.y + c.h
        if w > maxW { w = maxW; h = w / k }
        if h > maxH { h = maxH; w = h * k }
        let x = anchorLeft ? c.x : c.x + c.w - w
        let y = anchorTop ? c.y : c.y + c.h - h
        return CropRect(x: x, y: y, w: w, h: h)
    }

    /// The largest centred crop with a pixel ratio.
    static func centred(ratio: Double, imageSize: CGSize) -> CropRect {
        let full = CropRect(x: 0, y: 0, w: 1, h: 1)
        let r = fit(full, ratio: ratio, imageSize: imageSize)
        return CropRect(x: (1 - r.w) / 2, y: (1 - r.h) / 2, w: r.w, h: r.h)
    }
}

private struct Corner: Shape {
    let index: Int
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let left = index % 2 == 0, top = index < 2
        let cx = left ? rect.minX : rect.maxX, cy = top ? rect.minY : rect.maxY
        p.move(to: CGPoint(x: cx, y: top ? rect.maxY : rect.minY))
        p.addLine(to: CGPoint(x: cx, y: cy))
        p.addLine(to: CGPoint(x: left ? rect.maxX : rect.minX, y: cy))
        return p
    }
}
