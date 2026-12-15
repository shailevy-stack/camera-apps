import SwiftUI
import MetalKit
import CoreImage

/// Draws the latest (LUT-graded) video frame into an MTKView, aspect-fit.
final class PreviewRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    let context: CIContext
    private let lock = NSLock()
    private var latest: CIImage?
    private var hasNewFrame = false
    private var _targetSize: CGSize = .zero
    private var _imageRect: CGRect = .zero
    private let p3 = CGColorSpace(name: CGColorSpace.displayP3)!

    /// The editor caches intermediates (Apple's advice for CIRAWFilter: the RAW decode is then
    /// reused while sliders move); the live camera doesn't need to.
    init(cacheIntermediates: Bool = false) {
        device = MTLCreateSystemDefaultDevice()!
        queue = device.makeCommandQueue()!
        context = CIContext(mtlDevice: device, options: [.cacheIntermediates: cacheIntermediates])
        super.init()
    }

    /// Drawable size in pixels (used to downscale frames early).
    var targetSize: CGSize { lock.withLock { _targetSize } }
    /// Where the image sits inside the drawable (pixels, bottom-left origin).
    var imageRect: CGRect { lock.withLock { _imageRect } }

    /// An image point (0...1, top-left) as a point in a view of `size` showing this drawable.
    func viewPoint(forImage p: CGPoint, in size: CGSize) -> CGPoint? {
        let (rect, t) = lock.withLock { (_imageRect, _targetSize) }
        guard rect.width > 0, t.width > 0, t.height > 0 else { return nil }
        let x = (rect.minX + p.x * rect.width) / t.width * size.width
        let y = (t.height - rect.maxY + p.y * rect.height) / t.height * size.height
        return CGPoint(x: x, y: y)
    }

    func push(_ image: CIImage) {
        lock.withLock { latest = image; hasNewFrame = true }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        lock.withLock { _targetSize = size; hasNewFrame = true }
    }

    func draw(in view: MTKView) {
        let size = view.drawableSize
        let (frame, isNew): (CIImage?, Bool) = lock.withLock {
            _targetSize = size
            let r = (latest, hasNewFrame)
            hasNewFrame = false
            return r
        }
        guard isNew, let image = frame, size.width > 0,
              let drawable = view.currentDrawable,
              let commandBuffer = queue.makeCommandBuffer() else { return }

        let ext = image.extent
        let s = min(size.width / ext.width, size.height / ext.height)
        let w = ext.width * s, h = ext.height * s
        let x = (size.width - w) / 2, y = (size.height - h) / 2
        let placed = image
            .transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
            .transformed(by: CGAffineTransform(scaleX: s, y: s))
            .transformed(by: CGAffineTransform(translationX: x, y: y))
        lock.withLock { _imageRect = CGRect(x: x, y: y, width: w, height: h) }

        let canvas = CGRect(origin: .zero, size: size)
        let output = placed.composited(over: CIImage(color: .black).cropped(to: canvas))

        let destination = CIRenderDestination(width: Int(size.width), height: Int(size.height),
                                              pixelFormat: view.colorPixelFormat, commandBuffer: commandBuffer,
                                              mtlTextureProvider: { drawable.texture })
        destination.colorSpace = p3
        _ = try? context.startTask(toRender: output, to: destination)
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

struct PreviewView: UIViewRepresentable {
    let renderer: PreviewRenderer
    /// (point in portrait image coords 0...1 top-left, point in view coords)
    let onTap: (CGPoint, CGPoint) -> Void
    /// Double tap: same points as onTap. A single tap waits for the double tap to fail (~0.25 s).
    var onDoubleTap: (CGPoint, CGPoint) -> Void = { _, _ in }
    /// Drag: (began?, ended?, translation in points; up = negative y, right = positive x)
    var onPan: (Bool, Bool, CGSize) -> Void = { _, _, _ in }
    /// Height of the band at the bottom reserved for the lens row / dial: no focus or EV there.
    var blockedBottom: CGFloat = 0

    func makeCoordinator() -> Coordinator { Coordinator(renderer: renderer, onTap: onTap, onDoubleTap: onDoubleTap, onPan: onPan) }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: renderer.device)
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.backgroundColor = .black
        view.preferredFramesPerSecond = 60
        view.autoResizeDrawable = true
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        view.delegate = renderer
        let double = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        double.numberOfTapsRequired = 2
        view.addGestureRecognizer(double)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.require(toFail: double)
        view.addGestureRecognizer(tap)
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.panned(_:)))
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onDoubleTap = onDoubleTap
        context.coordinator.onPan = onPan
        context.coordinator.blockedBottom = blockedBottom
    }

    final class Coordinator: NSObject {
        let renderer: PreviewRenderer
        var onTap: (CGPoint, CGPoint) -> Void
        var onDoubleTap: (CGPoint, CGPoint) -> Void
        var onPan: (Bool, Bool, CGSize) -> Void
        var blockedBottom: CGFloat = 0
        private var panIgnored = false

        private func inBlockedBand(_ g: UIGestureRecognizer) -> Bool {
            guard let v = g.view else { return true }
            return g.location(in: v).y > v.bounds.height - blockedBottom
        }

        init(renderer: PreviewRenderer, onTap: @escaping (CGPoint, CGPoint) -> Void,
             onDoubleTap: @escaping (CGPoint, CGPoint) -> Void,
             onPan: @escaping (Bool, Bool, CGSize) -> Void) {
            self.renderer = renderer
            self.onTap = onTap
            self.onDoubleTap = onDoubleTap
            self.onPan = onPan
        }

        @objc func panned(_ gesture: UIPanGestureRecognizer) {
            let tr = gesture.translation(in: gesture.view)
            let dy = CGSize(width: tr.x, height: tr.y)
            switch gesture.state {
            case .began:
                panIgnored = inBlockedBand(gesture)
                if !panIgnored { onPan(true, false, dy) }
            case .changed:
                if !panIgnored { onPan(false, false, dy) }
            default:
                if !panIgnored { onPan(false, true, dy) }
                panIgnored = false
            }
        }

        @objc func tapped(_ gesture: UITapGestureRecognizer) { handleTap(gesture, double: false) }
        @objc func doubleTapped(_ gesture: UITapGestureRecognizer) { handleTap(gesture, double: true) }

        private func handleTap(_ gesture: UITapGestureRecognizer, double: Bool) {
            guard let view = gesture.view as? MTKView, !inBlockedBand(gesture) else { return }
            let p = gesture.location(in: view)
            let scale = view.contentScaleFactor
            let rect = renderer.imageRect
            guard rect.width > 0 else { return }
            let px = p.x * scale
            let py = view.drawableSize.height - p.y * scale        // to bottom-left origin
            let u = (px - rect.minX) / rect.width
            let v = (rect.maxY - py) / rect.height                 // top-left origin
            guard (0...1).contains(u), (0...1).contains(v) else { return }
            if double { onDoubleTap(CGPoint(x: u, y: v), p) } else { onTap(CGPoint(x: u, y: v), p) }
        }
    }
}
