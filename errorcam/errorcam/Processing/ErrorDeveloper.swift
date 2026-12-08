import CoreImage
import CoreImage.CIFilterBuiltins
import CoreVideo
import ImageIO
import UIKit

/// The two looks, loaded once from the app bundle.
enum Looks {
    private static var cache: [FilmMode: Grade] = [:]
    private static let lock = NSLock()

    static func grade(_ mode: FilmMode) -> Grade? {
        lock.withLock {
            if let g = cache[mode] { return g }
            guard let url = Bundle.main.url(forResource: mode.lutResource, withExtension: "cube"),
                  let lut = try? CubeLUT(contentsOf: url) else { return nil }
            let g = Grade(lutID: mode.lutResource, lut: lut, space: .sRGB, intensity: 1)
            cache[mode] = g
            return g
        }
    }
}

/// Develops errorcam's frames: straight from sensor RAW, no noise reduction, no local tone mapping,
/// pushed in linear light by the plan's digital gain. Nothing is hidden.
enum ErrorDeveloper {
    static let context = CIContext(options: [.cacheIntermediates: false])
    static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    /// One RAW frame, developed and pushed by `push` stops — linear light, no tone curve yet.
    ///
    /// The RAW is developed linear (boost 0: nothing crushed into black), the push is an exact gain
    /// on that light. The tone curve and the look go on once, at the very end (`look(_:)`), so stacks
    /// and the editor work on the same linear data.
    static func develop(dng: Data, push: Double, log: Debug.Log? = nil) -> CIImage? {
        guard let raw = CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image") else { return nil }
        if raw.isLuminanceNoiseReductionSupported { raw.luminanceNoiseReductionAmount = 0 }
        if raw.isColorNoiseReductionSupported { raw.colorNoiseReductionAmount = 0 }   // colour confetti stays
        if raw.isLocalToneMapSupported { raw.localToneMapAmount = 0 }
        raw.boostAmount = 0                                                            // linear response
        guard let linear = raw.outputImage else { return nil }                        // already upright
        let e = linear.extent
        let gain = CIFilter.exposureAdjust()
        gain.inputImage = linear
        gain.ev = Float(push + calibrationEV)
        let pushed = (gain.outputImage ?? linear).cropped(to: e)
        log?.add(String(format: "develop push %+.2f  linear mean %.5f  pushed mean %.5f  extent %.0fx%.0f",
                        push, meanLuma(linear), meanLuma(pushed), e.width, e.height))
        return pushed
    }

    /// errorcam's display tone curve (for sensor data; video frames already carry the iPhone's).
    static func tone(_ image: CIImage) -> CIImage {
        guard let k = toneCurve, let out = k.apply(extent: image.extent, arguments: [image]) else { return image }
        return out
    }

    /// Tone curve (unless the source is already toned) and the look.
    static func look(_ image: CIImage, mode: FilmMode?, toned: Bool, strength: Double = 1) -> CIImage {
        var out = toned ? image : tone(image)
        if let mode, strength > 0.001, let g = Looks.grade(mode) {
            out = LUTApplier(grade: Grade(lutID: g.lutID, lut: g.lut, space: g.space, intensity: Float(strength))).apply(out)
        }
        return out
    }

    /// Trim between the viewfinder's brightness and the develop. With the camera's own meter running the
    /// viewfinder, a correctly exposed linear develop already lands where the viewfinder is: 0.
    /// (An earlier +1.25 came from frames measured with the old, drifting meter.)
    static let calibrationEV: Double = 0

    /// Display tone curve on linear light: sRGB encoding plus a gentle S, clipped at white.
    private static let toneCurve = CIColorKernel(source: """
        kernel vec4 errTone(__sample p) {
            vec3 c = clamp(p.rgb, 0.0, 1.0);
            vec3 s = mix(c * 12.92, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(0.0031308, c));
            s = mix(s, s * s * (3.0 - 2.0 * s), 0.3);
            vec3 l = mix(s / 12.92, pow((s + 0.055) / 1.055, vec3(2.4)), step(0.04045, s));
            return vec4(l, p.a);
        }
        """)

    /// Average linear luma of an image (one small GPU readback).
    static func meanLuma(_ image: CIImage) -> Double {
        let e = image.extent
        guard e.width > 0, e.height > 0, e.width.isFinite else { return 0 }
        let s = min(1, 512 / max(e.width, e.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let f = CIFilter.areaAverage()
        f.inputImage = small
        f.extent = small.extent
        guard let out = f.outputImage else { return 0 }
        var px = [Float](repeating: 0, count: 4)
        context.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBAf, colorSpace: nil)
        return Double(0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2])
    }

    /// Push the plan actually needs for this frame, from the frame's own EXIF (what the sensor really did).
    static func push(k: Double, metadata: [String: Any], fallback: Double) -> Double {
        let exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let iso: Double? = {
            if let a = exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber] { return a.first?.doubleValue }
            return (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? NSNumber)?.doubleValue
        }()
        let t = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue
        guard let iso, let t, iso > 0, t > 0 else { return fallback }
        let p = log2(k / (iso * t))
        // EXIF ISO is rounded; trust it only near the plan.
        return abs(p - fallback) < 1 ? p : fallback
    }

    static func makeThumbnail(_ image: CIImage, size: CGFloat = 240) -> UIImage? {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return nil }
        let s = size / max(e.width, e.height)
        let small = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        guard let cg = context.createCGImage(small, from: small.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Builds one photo out of 1…N frames. Each new frame k takes over a random 1/k of the pixels
/// (reservoir sampling), so every pixel ends up coming from one random moment of the exposure:
/// a long shutter made of confetti, with each frame's full noise kept instead of averaged away.
final class FrameStack {
    struct Result {
        let heic: Data?
        let firstDNG: Data?
        /// Linear stack before tone curve and look (EXR), when RAW is on.
        var master: Data? = nil
        let thumbnail: UIImage?
        let review: UIImage?
    }

    let plan: ExposurePlan
    let k: Double
    let mode: FilmMode
    let depth: Double
    let ev: Double
    private(set) var added = 0
    private var acc: CVPixelBuffer?
    private var spare: CVPixelBuffer?
    private var firstDNG: Data?
    private var firstMetadata: [String: Any] = [:]
    private let seed = Float.random(in: 0...1000)
    /// Centre crop (2 = 48 / 200 mm) and selfie mirroring, applied to every frame after develop.
    var crop: CGFloat = 1
    var mirror = false
    var focal: Int?
    /// Multiple exposure: separate presses merged with this blend instead of confetti.
    var blend: MultiBlend?
    let log = Debug.Log()

    /// Multiple exposure. mode 0: a·wa + b·wb; 1: per-channel max; 2: per-channel min.
    private static let multiMerge = CIColorKernel(source: """
        kernel vec4 errMultiMerge(__sample a, __sample b, float mode, float wa, float wb) {
            vec3 c;
            if (mode < 0.5) { c = a.rgb * wa + b.rgb * wb; }
            else if (mode < 1.5) { c = max(a.rgb, b.rgb); }
            else { c = min(a.rgb, b.rgb); }
            return vec4(c, a.a);
        }
        """)

    /// LIVE ND: running average of linear frames (LUT applied once at the end).
    private static let mean = CIColorKernel(source: """
        kernel vec4 errMean(__sample acc, __sample cur, float k) { return mix(acc, cur, 1.0 / k); }
        """)
    /// LIVE ND: the viewfinder's brightness just before the shot; the average is matched to it.
    var refMean: Double = 0
    /// The push the first frame really got (masters record it).
    private(set) var usedPush: Double = 0

    /// Video queue only (LIVE ND): one video frame, already processed by the iPhone, pushed in linear light.
    @discardableResult
    func addVideo(_ frame: CIImage) -> Bool {
        var image = frame
        if abs(plan.push) > 0.01 {
            let g = CIFilter.exposureAdjust()
            g.inputImage = image
            g.ev = Float(plan.push)
            image = g.outputImage ?? image
        }
        if crop > 1.001 {
            let full = image.extent
            let w = (full.width / crop).rounded(), h = (full.height / crop).rounded()
            image = image.cropped(to: CGRect(x: (full.midX - w / 2).rounded(), y: (full.midY - h / 2).rounded(), width: w, height: h))
        }
        let e = image.extent
        image = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        let w = Int(e.width), h = Int(e.height)
        if acc == nil {
            log.add(String(format: "video frames %dx%d  push %+.2f", w, h, plan.push))
            guard let a = Self.makeBuffer(w, h) else { return false }
            render(image, into: a)
            acc = a
            added = 1
            return true
        }
        guard let a = acc, CVPixelBufferGetWidth(a) == w, CVPixelBufferGetHeight(a) == h,
              let kernel = Self.mean else { return false }
        if spare == nil { spare = Self.makeBuffer(w, h) }
        guard let out = spare else { return false }
        added += 1
        let accImage = CIImage(cvPixelBuffer: a, options: [.colorSpace: ErrorDeveloper.linear])
        guard let mixed = kernel.apply(extent: accImage.extent, arguments: [accImage, image, Float(added)]) else { return false }
        render(mixed, into: out)
        spare = a
        acc = out
        return true
    }

    private static let scatter = CIColorKernel(source: """
        float errHash(vec2 p) {
            vec3 p3 = fract(vec3(p.xyx) * 0.1031);
            p3 += dot(p3, p3.yzx + 33.33);
            return fract((p3.x + p3.y) * p3.z);
        }
        kernel vec4 errScatter(__sample acc, __sample cur, float k, float seed) {
            float r = errHash(destCoord() + vec2(seed * 7.31, seed * 19.13 + k * 3.7));
            return (r * k < 1.0) ? cur : acc;
        }
        """)

    init(plan: ExposurePlan, k: Double, mode: FilmMode, depth: Double, ev: Double) {
        self.plan = plan
        self.k = k
        self.mode = mode
        self.depth = depth
        self.ev = ev
        log.add(String(format: "plan  k %.6g  depth %.2f  ev %+.2f  sensor ISO %.0f  t %.6fs  frames %d  interval %.4fs  push %+.2f  floor %.2f  extra %.2f  mode %@",
                       k, depth, ev, plan.iso, plan.duration, plan.frames, plan.interval, plan.push, plan.floorStops, plan.extraPush, mode.rawValue))
    }

    /// Develop queue only. Returns false if the frame couldn't be used.
    @discardableResult
    func add(dng: Data, metadata: [String: Any]) -> Bool {
        let push = ErrorDeveloper.push(k: k, metadata: metadata, fallback: plan.push)
        let exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        log.add("frame \(added + 1)/\(plan.frames)  exif ISO \(exif?[kCGImagePropertyExifISOSpeedRatings as String] ?? "?")  exif t \(exif?[kCGImagePropertyExifExposureTime as String] ?? "?")  push used \(String(format: "%+.2f", push))")
        guard var image = ErrorDeveloper.develop(dng: dng, push: push, log: log) else { log.add("develop FAILED"); return false }
        if added == 0 { usedPush = push }
        if crop > 1.001 {
            let full = image.extent
            let w = (full.width / crop).rounded(), h = (full.height / crop).rounded()
            let r = CGRect(x: (full.midX - w / 2).rounded(), y: (full.midY - h / 2).rounded(), width: w, height: h)
            image = image.cropped(to: r)
        }
        if mirror {
            let m = image.extent
            image = image.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -m.maxX - m.minX, y: 0))
        }
        let e = image.extent
        image = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))

        if firstDNG == nil { firstDNG = dng; firstMetadata = metadata }
        let w = Int(e.width), h = Int(e.height)

        if acc == nil {
            guard let a = Self.makeBuffer(w, h) else { return false }
            render(image, into: a)
            acc = a
            added = 1
            return true
        }
        guard let a = acc, CVPixelBufferGetWidth(a) == w, CVPixelBufferGetHeight(a) == h,
              let kernel = Self.scatter, let merge = Self.multiMerge else { return false }      // turned mid-stack: skip that frame
        if spare == nil { spare = Self.makeBuffer(w, h) }
        guard let out = spare else { return false }
        added += 1
        let accImage = CIImage(cvPixelBuffer: a, options: [.colorSpace: ErrorDeveloper.linear])
        let mixed: CIImage?
        if let blend {
            // AVERAGE keeps a running mean (frame k counts 1/k), ADD sums, LIGHT / DARK keep the max / min.
            let k = Float(added)
            switch blend {
            case .average: mixed = merge.apply(extent: accImage.extent, arguments: [accImage, image, Float(0), (k - 1) / k, 1 / k])
            case .add: mixed = merge.apply(extent: accImage.extent, arguments: [accImage, image, Float(0), Float(1), Float(1)])
            case .lighten: mixed = merge.apply(extent: accImage.extent, arguments: [accImage, image, Float(1), Float(1), Float(1)])
            case .darken: mixed = merge.apply(extent: accImage.extent, arguments: [accImage, image, Float(2), Float(1), Float(1)])
            }
        } else {
            mixed = kernel.apply(extent: accImage.extent, arguments: [accImage, image, Float(added), seed])
        }
        guard let mixed else { return false }
        render(mixed, into: out)
        spare = a
        acc = out
        return true
    }

    /// Develop queue only: the finished HEIC.
    func finish() -> Result {
        guard let a = acc else { return Result(heic: nil, firstDNG: nil, thumbnail: nil, review: nil) }
        var image = CIImage(cvPixelBuffer: a, options: [.colorSpace: ErrorDeveloper.linear])
        // LIVE ND: the iPhone's video processing lifts dark tones, so a sensor-math push overshoots.
        // Match the average to what the correctly exposed viewfinder showed instead.
        if plan.video, refMean > 0.0005 {
            let m = ErrorDeveloper.meanLuma(image)
            if m > 0.0005 {
                let trim = log2(refMean / m).clamped(to: -4...4)
                let f = CIFilter.exposureAdjust()
                f.inputImage = image
                f.ev = Float(trim)
                image = f.outputImage ?? image
                log.add(String(format: "live nd match  viewfinder mean %.4f  stack mean %.4f  trim %+.2f", refMean, m, trim))
            }
        }
        // Before the look: this is what the editor starts from (the master).
        var master: Data?
        if keepMaster && plan.frames > 1 {
            master = try? ErrorDeveloper.context.openEXRRepresentation(of: image, options: [:])
            log.add(String(format: "master EXR %.1f MB", Double(master?.count ?? 0) / 1_000_000))
        }
        image = ErrorDeveloper.look(image, mode: mode, toned: plan.video)
        log.add("look \(mode.rawValue)  final mean \(String(format: "%.5f", ErrorDeveloper.meanLuma(image)))")
        let thumb = ErrorDeveloper.makeThumbnail(image)
        let review = ErrorDeveloper.makeThumbnail(image, size: 1400)
        log.add("final \(added) frames  mean \(String(format: "%.5f", ErrorDeveloper.meanLuma(image)))")
        log.save(image: image)

        // Keep the first frame's EXIF (lens, the real ISO and shutter), pixels are already upright,
        // and write down honestly what errorcam did to them.
        var props = firstMetadata
        props[kCGImagePropertyOrientation as String] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            tiff[kCGImagePropertyTIFFSoftware as String] = "errorcam \(Self.version)"
            tiff[kCGImagePropertyTIFFImageDescription as String] = note
            props[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        do {
            var exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
            exif[kCGImagePropertyExifUserComment as String] = note
            if crop > 1.001, let focal {
                exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] = focal
                exif[kCGImagePropertyExifDigitalZoomRatio as String] = Double(crop)
            }
            props[kCGImagePropertyExifDictionary as String] = exif
        }
        props.removeValue(forKey: kCGImagePropertyDNGDictionary as String)
        props.removeValue(forKey: kCGImagePropertyMakerAppleDictionary as String)
        image = image.settingProperties(props)

        // JPEG for compatibility. Quality 0.85: grain barely compresses, so higher costs a lot of space.
        let jpeg = ErrorDeveloper.context.jpegRepresentation(
            of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: Self.jpegQuality])
        log.add(String(format: "saved JPEG %.1f MB (quality %.2f)", Double(jpeg?.count ?? 0) / 1_000_000, Self.jpegQuality))
        return Result(heic: jpeg, firstDNG: keepMaster && plan.frames == 1 ? firstDNG : nil,
                      master: master, thumbnail: thumb, review: review)
    }

    /// RAW on: single frames save their DNG (to Photos and as the editor's master), stacks a linear EXR master.
    var keepMaster = false
    static let jpegQuality: Double = 0.85

    var note: String {
        if let blend {
            return String(format: "errorcam multiple exposure %d/%d %@ interval %.2fs depth %.1f ev %+.1f push %+.2f eff ISO %.0f look %@",
                          added, plan.frames, blend.rawValue, plan.interval, depth, ev, plan.push, plan.effectiveISO, mode.stock)
        }
        return String(format: "errorcam depth %.1f ev %+.1f push %+.2f eff ISO %.0f frames %d/%d span %.3fs %@ look %@",
               depth, ev, plan.push, plan.effectiveISO, added, plan.frames, plan.span,
               plan.video ? "live-nd" : (plan.frames > 1 ? "confetti" : "single"), mode.stock)
    }

    static var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }

    private func render(_ image: CIImage, into buffer: CVPixelBuffer) {
        ErrorDeveloper.context.render(image, to: buffer, bounds: image.extent, colorSpace: ErrorDeveloper.linear)
    }

    private static func makeBuffer(_ w: Int, _ h: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &pb)
        return pb
    }
}
