import SwiftUI

/// Point curve, Lightroom-style: drag a point to move it, tap the empty grid to add one,
/// double-tap a point to remove it (the two end points stay).
struct CurveEditor: View {
    @Binding var points: [CurvePoint]
    var color: Color = Theme.text
    @State private var dragging: Int?

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                // grid
                Path { p in
                    for i in 1..<4 {
                        let x = size.width * CGFloat(i) / 4, y = size.height * CGFloat(i) / 4
                        p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: size.height))
                        p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: size.width, y: y))
                    }
                }
                .stroke(Theme.hairline, lineWidth: 1)
                Path { p in
                    p.move(to: CGPoint(x: 0, y: size.height)); p.addLine(to: CGPoint(x: size.width, y: 0))
                }
                .stroke(Theme.line, style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                // curve
                Path { p in
                    let samples = EditPipeline.sampleCurve(points, n: 96)
                    for (i, v) in samples.enumerated() {
                        let pt = CGPoint(x: size.width * CGFloat(i) / 95, y: size.height * (1 - CGFloat(v)))
                        if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                    }
                }
                .stroke(color, lineWidth: 1.5)
                // points
                ForEach(Array(points.enumerated()), id: \.offset) { i, pt in
                    Circle()
                        .fill(dragging == i ? Theme.accent : Theme.bg)
                        .overlay(Circle().stroke(color, lineWidth: 1.5))
                        .frame(width: 12, height: 12)
                        .position(x: size.width * pt.x, y: size.height * (1 - pt.y))
                }
            }
            .contentShape(Rectangle())
            .border(Theme.border, width: 1)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        let x = (g.location.x / size.width).clamped(to: 0...1)
                        let y = (1 - g.location.y / size.height).clamped(to: 0...1)
                        if dragging == nil {
                            dragging = nearest(to: g.startLocation, in: size)
                            if dragging == nil, g.translation == .zero {
                                // tap on empty space: add a point there (on the curve)
                                let sx = (g.startLocation.x / size.width).clamped(to: 0.02...0.98)
                                let sy = EditPipeline.sampleCurve(points, n: 1024)[Int(sx * 1023)]
                                var p = points
                                p.append(CurvePoint(x: sx, y: sy))
                                p.sort { $0.x < $1.x }
                                points = p
                                dragging = p.firstIndex { $0.x == sx }
                            }
                        }
                        guard let i = dragging, points.indices.contains(i) else { return }
                        var p = points
                        let lo = i > 0 ? p[i - 1].x + 0.01 : 0
                        let hi = i < p.count - 1 ? p[i + 1].x - 0.01 : 1
                        // end points slide only along their edge
                        let nx = (i == 0 || i == p.count - 1) ? p[i].x : x.clamped(to: lo...hi)
                        p[i] = CurvePoint(x: nx, y: y)
                        points = p
                    }
                    .onEnded { _ in dragging = nil }
            )
            .simultaneousGesture(
                SpatialTapGesture(count: 2).onEnded { v in
                    if let i = nearest(to: v.location, in: size), i > 0, i < points.count - 1 {
                        points.remove(at: i)
                    }
                }
            )
        }
    }

    private func nearest(to loc: CGPoint, in size: CGSize) -> Int? {
        var best: (Int, CGFloat)?
        for (i, pt) in points.enumerated() {
            let p = CGPoint(x: size.width * pt.x, y: size.height * (1 - pt.y))
            let d = hypot(p.x - loc.x, p.y - loc.y)
            if d < 24, d < (best?.1 ?? .infinity) { best = (i, d) }
        }
        return best?.0
    }
}
