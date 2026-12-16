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

    // MARK: LOOK SIM (Shai, 2026-12-16)

    /// The grit a shot would carry, simulated on a viewfinder frame in linear light.
    /// - Shot noise: grows with the square root of the signal and of the effective ISO (`iso`, push
    ///   included) — less light per pixel.
    /// - Read noise: PUSH starves the sensor at a lower ISO and makes it up digitally, so the sensor's read
    ///   noise is multiplied by 2^push: grit in the shadows that grows fast with PUSH (Shai, 2026-12-16:
    ///   the first LOOK SIM ignored PUSH, as the effective ISO stays put when PUSH trades ISO for gain).
    /// - Steps: the 12-bit RAW's levels pushed 2^push apart: banding / posterisation at deep pushes.
    /// Luminance grain at full resolution, colour confetti at half resolution (the develop keeps colour
    /// noise). Scaled for the viewfinder; an approximation, not the sensor's own noise.
    static func simulatedGrit(_ image: CIImage, iso: Double, push: Double, sensorISO: Double, seed: Int) -> CIImage {
        guard iso > 0, let k = gritKernel else { return image }
        let shot = Float(0.0021 * (max(iso, 25) / 100).squareRoot())
        let gain = pow(2, max(push, 0))
        let read = Float(0.0006 * gain * (max(sensorISO, 25) / 100).squareRoot())
        let step = Float(gain / 4095)
        let s = Float(seed % 997) * 0.618
        return k.apply(extent: image.extent, arguments: [image, shot, read, step, s]) ?? image
    }

    private static let gritKernel = CIColorKernel(source: """
        float h21(vec2 p) {
            p = fract(p * vec2(123.34, 456.21));
            p += dot(p, p + 45.32);
            return fract(p.x * p.y);
        }
        float gauss(vec2 p) { return h21(p) + h21(p + 17.17) + h21(p + 41.71) - 1.5; }
        kernel vec4 errGrit(__sample px, float shot, float read, float step, float seed) {
            vec2 d = destCoord() + vec2(seed * 13.0, seed * 7.0);
            vec3 c = max(px.rgb, vec3(0.0));
            float L = dot(c, vec3(0.2126, 0.7152, 0.0722));
            float sigma = sqrt(shot * shot * max(L, 0.002) + read * read);
            float luma = gauss(d) * 1.2;
            vec2 q = floor(d * 0.5);
            vec3 chroma = vec3(gauss(q + 3.1), gauss(q + 9.7), gauss(q + 27.3)) * 0.9;
            vec3 v = max(c + (vec3(luma) * 0.7 + chroma) * sigma, vec3(0.0));
            if (step > 0.002) { v = floor(v / step + 0.5) * step; }
            return vec4(v, px.a);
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
        // A flash frame: iOS chose its own ISO and shutter, far from the plan. Trust its EXIF, so the
        // room keeps errorcam's brightness and the flash lands on top (harsh, honest).
        let flashTag = (exif?[kCGImagePropertyExifFlash as String] as? NSNumber)?.intValue ?? 0
        if flashTag & 1 == 1 { return p }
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
    /// Multiple exposure: `exposures` complete exposures (each one frame, a CONFETTI stack or a LIVE ND
    /// run, as the plan says), each merged on its own first, then combined with `blend`.
    var exposures = 1
    var blend: MultiBlend = .average
    /// Seconds between the end of one exposure and the start of the next.
    var gap: Double = 0.5
    /// Flash on the first frame of each exposure (single, CONFETTI's first frame, each exposure of a MULTI).
    var flash = false
    private(set) var exposuresDone = 0
    /// The combined exposures so far, and a finished exposure's buffer kept for the next one.
    private var outer: CVPixelBuffer?
    private var reuse: CVPixelBuffer?
    let log = Debug.Log()

    /// Multiple exposure. mode 0: a·wa + b·wb; 1: per-channel max; 2: per-channel min.
    static let multiMerge = CIColorKernel(source: """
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
    /// LIVE ND: the viewfinder stream is locked to portrait, so its frames don't carry the phone's turn.
    /// Clockwise degrees (0 / 90 / 180 / 270) to turn each frame by, set at the press from the shot's rotation.
    var videoTurn: Double = 0

    /// The FREE multiple exposure this exposure belongs to (nil: a photo of its own).
    var free: FreeMultiStack?

    /// FREE multiple exposure: this finished exposure in linear light, before the look.
    func linearExposure() -> CIImage? {
        guard let a = acc else { return nil }
        return matchedLiveND(CIImage(cvPixelBuffer: a, options: [.colorSpace: ErrorDeveloper.linear]))
    }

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
        if videoTurn != 0 {
            // Clockwise on screen = negative angle in Core Image's y-up space.
            image = image.transformed(by: CGAffineTransform(rotationAngle: -videoTurn * .pi / 180))
        }
        var e = image.extent
        image = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        e = CGRect(x: 0, y: 0, width: e.width.rounded(), height: e.height.rounded())
        image = image.cropped(to: e)
        let w = Int(e.width), h = Int(e.height)
        if acc == nil {
            log.add(String(format: "video frames %dx%d  push %+.2f  turn %.0f", w, h, plan.push, videoTurn))
            guard let a = freshBuffer(w, h) else { return false }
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
        log.add(String(format: "plan  k %.6g  push %.2f  ev %+.2f  sensor ISO %.0f  t %.6fs  frames %d  interval %.4fs  gain %+.2f  floor %.2f  extra %.2f  mode %@",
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
            guard let a = freshBuffer(w, h) else { return false }
            render(image, into: a)
            acc = a
            added = 1
            return true
        }
        guard let a = acc, CVPixelBufferGetWidth(a) == w, CVPixelBufferGetHeight(a) == h,
              let kernel = Self.scatter else { return false }      // turned mid-stack: skip that frame
        if spare == nil { spare = Self.makeBuffer(w, h) }
        guard let out = spare else { return false }
        added += 1
        let accImage = CIImage(cvPixelBuffer: a, options: [.colorSpace: ErrorDeveloper.linear])
        guard let mixed = kernel.apply(extent: accImage.extent, arguments: [accImage, image, Float(added), seed]) else { return false }
        render(mixed, into: out)
        spare = a
        acc = out
        return true
    }

    /// LIVE ND: the iPhone's video processing lifts dark tones, so a sensor-math push overshoots.
    /// Match the average to what the correctly exposed viewfinder showed instead.
    private func matchedLiveND(_ input: CIImage) -> CIImage {
        guard plan.video, refMean > 0.0005 else { return input }
        let m = ErrorDeveloper.meanLuma(input)
        guard m > 0.0005 else { return input }
        let trim = log2(refMean / m).clamped(to: -4...4)
        let f = CIFilter.exposureAdjust()
        f.inputImage = input
        f.ev = Float(trim)
        log.add(String(format: "live nd match  viewfinder mean %.4f  stack mean %.4f  trim %+.2f", refMean, m, trim))
        return f.outputImage ?? input
    }

    /// Multiple exposure, on the queue that fed this exposure's frames: the exposure just taken is
    /// complete; blend it into the ones before and start the next one empty.
    func closeExposure() {
        guard let a = acc, added > 0 else { return }
        let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
        let image = matchedLiveND(CIImage(cvPixelBuffer: a, options: [.colorSpace: ErrorDeveloper.linear]))
        acc = nil
        added = 0
        reuse = a
        var merged = image
        if let o = outer {
            guard CVPixelBufferGetWidth(o) == w, CVPixelBufferGetHeight(o) == h, let merge = Self.multiMerge else {
                log.add("exposure \(exposuresDone + 1) skipped (phone turned)")
                return
            }
            let n = Float(exposuresDone + 1)
            let prev = CIImage(cvPixelBuffer: o, options: [.colorSpace: ErrorDeveloper.linear])
            // AVERAGE keeps a running mean (exposure n counts 1/n), ADD sums, LIGHT / DARK keep the max / min.
            let args: [Any]
            switch blend {
            case .average: args = [prev, image, Float(0), (n - 1) / n, 1 / n]
            case .add: args = [prev, image, Float(0), Float(1), Float(1)]
            case .lighten: args = [prev, image, Float(1), Float(1), Float(1)]
            case .darken: args = [prev, image, Float(2), Float(1), Float(1)]
            }
            guard let m = merge.apply(extent: prev.extent, arguments: args) else { return }
            merged = m
        }
        if spare == nil || CVPixelBufferGetWidth(spare!) != w || CVPixelBufferGetHeight(spare!) != h {
            spare = Self.makeBuffer(w, h)
        }
        guard let out = spare else { return }
        render(merged, into: out)
        spare = outer
        outer = out
        exposuresDone += 1
        log.add(String(format: "exposure %d/%d blended (%@)", exposuresDone, exposures, blend.rawValue))
    }

    /// A buffer for the first frame of an exposure: the last finished exposure's, if it fits.
    private func freshBuffer(_ w: Int, _ h: Int) -> CVPixelBuffer? {
        if let r = reuse, CVPixelBufferGetWidth(r) == w, CVPixelBufferGetHeight(r) == h {
            reuse = nil
            return r
        }
        return Self.makeBuffer(w, h)
    }

    /// Develop queue only: the finished HEIC.
    func finish() -> Result {
        var image: CIImage
        if exposures > 1 {
            closeExposure()
            guard let o = outer else { return Result(heic: nil, firstDNG: nil, thumbnail: nil, review: nil) }
            image = CIImage(cvPixelBuffer: o, options: [.colorSpace: ErrorDeveloper.linear])
        } else {
            guard let a = acc else { return Result(heic: nil, firstDNG: nil, thumbnail: nil, review: nil) }
            image = matchedLiveND(CIImage(cvPixelBuffer: a, options: [.colorSpace: ErrorDeveloper.linear]))
        }
        // Before the look: this is what the editor starts from (the master).
        var master: Data?
        if keepMaster && isStack {
            master = try? ErrorDeveloper.context.openEXRRepresentation(of: image, options: [:])
            log.add(String(format: "master EXR %.1f MB", Double(master?.count ?? 0) / 1_000_000))
        }
        log.add("final \(exposures > 1 ? exposuresDone : added) \(exposures > 1 ? "exposures" : "frames")")
        return finalize(image, master: master, note: note)
    }

    /// The look, the JPG and its metadata (this exposure's EXIF), for a finished linear picture.
    func finalize(_ linear: CIImage, master: Data?, note: String) -> Result {
        var image = ErrorDeveloper.look(linear, mode: mode, toned: plan.video)
        log.add("look \(mode.rawValue)  final mean \(String(format: "%.5f", ErrorDeveloper.meanLuma(image)))")
        let thumb = ErrorDeveloper.makeThumbnail(image)
        let review = ErrorDeveloper.makeThumbnail(image, size: 1400)
        log.save(image: image)

        // Keep the first frame's EXIF (lens, the real ISO and shutter), pixels are already upright,
        // and write down honestly what errorcam did to them.
        var props = firstMetadata
        props[kCGImagePropertyOrientation as String] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            tiff[kCGImagePropertyTIFFSoftware as String] = "KORN \(Self.version)"
            tiff[kCGImagePropertyTIFFImageDescription as String] = note
            props[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        do {
            var exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
            exif[kCGImagePropertyExifUserComment as String] = note
            // LIVE ND is made of video frames, which carry no EXIF: write down what errorcam set on the
            // camera — the frames' ISO, the whole span as the shutter, the lens — so the readout isn't blank.
            if plan.video && exif[kCGImagePropertyExifISOSpeedRatings as String] == nil {
                exif[kCGImagePropertyExifISOSpeedRatings as String] = [Int(plan.iso.rounded())]
                exif[kCGImagePropertyExifExposureTime as String] = plan.span
                if let focal { exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] = focal }
            }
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
        return Result(heic: jpeg, firstDNG: keepMaster && !isStack ? firstDNG : nil,
                      master: master, thumbnail: thumb, review: review)
    }

    /// RAW on: single frames save their DNG (to Photos and as the editor's master), stacks a linear EXR master.
    var keepMaster = false
    /// Multiple exposures keep no master (Shai, 2026-12-08: multi is baked into the final JPG).
    /// The code path works; flip this to bring the merged linear master back.
    static let multiKeepsMaster = false
    /// Long-shutter stacks (CONFETTI / LIVE ND) keep no master either (Shai, 2026-12-08: too heavy for a
    /// phone camera; RAW should only mean a real DNG). Flip to bring the EXR master back.
    static let stacksKeepMaster = false
    /// More than one frame went into the picture (a stack or a multiple exposure).
    var isStack: Bool { plan.frames > 1 || exposures > 1 }
    static let jpegQuality: Double = 0.85

    var note: String {
        if exposures > 1 {
            return String(format: "KORN multiple exposure %d/%d %@ each %@ %d frames span %.3fs push %.1f ev %+.1f gain %+.2f eff ISO %.0f look %@",
                          exposuresDone, exposures, blend.rawValue,
                          plan.video ? "live-nd" : (plan.frames > 1 ? "confetti" : "single"), plan.frames, plan.span,
                          depth, ev, plan.push, plan.effectiveISO, mode.stock)
        }
        return String(format: "KORN push %.1f ev %+.1f gain %+.2f eff ISO %.0f frames %d/%d span %.3fs %@ look %@",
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

    static func makeBuffer(_ w: Int, _ h: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &pb)
        return pb
    }
}

// MARK: - FREE multiple exposure

/// A multiple exposure taken at the user's own pace: each press is a whole errorcam exposure with its
/// own settings (one frame, CONFETTI or LIVE ND — nothing held between presses). Each finished exposure
/// is blended in linear light into a running picture; the first exposure's look and EXIF go on at the end.
final class FreeMultiStack {
    let count: Int
    let blend: MultiBlend
    /// Called once, on any queue, when the run is over and every exposure is in: keep or discard.
    var onSettled: ((FreeMultiStack, Bool) -> Void)?

    private let lock = NSLock()
    private var pressedCount = 0
    private var settledCount = 0
    private var keep: Bool?
    private var done = false

    // developQueue only
    private var outer: CVPixelBuffer?
    private var spare: CVPixelBuffer?
    private(set) var merged = 0
    private var first: FrameStack?

    init(count: Int, blend: MultiBlend) {
        self.count = count
        self.blend = blend
    }

    /// main: a press started the next exposure. Returns how many have been pressed.
    func press() -> Int { lock.withLock { pressedCount += 1; return pressedCount } }

    /// main: the run is over (last press, ✕ or leaving the app).
    func end(keep: Bool) {
        lock.withLock { if self.keep == nil { self.keep = keep } }
        check()
    }

    /// An exposure of this run failed: it won't arrive.
    func lost() {
        lock.withLock { settledCount += 1 }
        check()
    }

    /// developQueue: an exposure is finished; blend it in.
    func add(_ stack: FrameStack) {
        defer { lock.withLock { settledCount += 1 }; check() }
        guard lock.withLock({ keep != false }), var image = stack.linearExposure() else { return }
        if let o = outer {
            // Another lens, or the phone turned: fill the first exposure's size, centred.
            let w = CGFloat(CVPixelBufferGetWidth(o)), h = CGFloat(CVPixelBufferGetHeight(o))
            let e = image.extent
            let k = max(w / e.width, h / e.height)
            if abs(k - 1) > 0.001 { image = image.transformed(by: CGAffineTransform(scaleX: k, y: k)) }
            let f = image.extent
            let x = (f.minX + (f.width - w) / 2).rounded(), y = (f.minY + (f.height - h) / 2).rounded()
            image = image.cropped(to: CGRect(x: x, y: y, width: w, height: h))
                .transformed(by: CGAffineTransform(translationX: -x, y: -y))
        } else {
            let e = image.extent
            image = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            first = stack
        }
        let w = Int(image.extent.width.rounded()), h = Int(image.extent.height.rounded())
        var out = image
        if let o = outer, let k = FrameStack.multiMerge {
            let n = Float(merged + 1)
            let prev = CIImage(cvPixelBuffer: o, options: [.colorSpace: ErrorDeveloper.linear])
            // Same blends as the timed multiple exposure: running mean, sum, max, min.
            let args: [Any]
            switch blend {
            case .average: args = [prev, image, Float(0), (n - 1) / n, 1 / n]
            case .add: args = [prev, image, Float(0), Float(1), Float(1)]
            case .lighten: args = [prev, image, Float(1), Float(1), Float(1)]
            case .darken: args = [prev, image, Float(2), Float(1), Float(1)]
            }
            guard let m = k.apply(extent: prev.extent, arguments: args) else { return }
            out = m
        }
        if spare == nil || CVPixelBufferGetWidth(spare!) != w || CVPixelBufferGetHeight(spare!) != h {
            spare = FrameStack.makeBuffer(w, h)
        }
        guard let buffer = spare else { return }
        ErrorDeveloper.context.render(out, to: buffer, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                      colorSpace: ErrorDeveloper.linear)
        spare = outer
        outer = buffer
        merged += 1
        first?.log.add("free exposure \(merged) blended (\(blend.rawValue))")
    }

    /// developQueue: the finished JPG (nil when nothing arrived).
    func finish() -> (result: FrameStack.Result, stack: FrameStack)? {
        guard let o = outer, let first else { return nil }
        let image = CIImage(cvPixelBuffer: o, options: [.colorSpace: ErrorDeveloper.linear])
        var note = String(format: "KORN multiple exposure FREE %d/%d %@ look %@", merged, count, blend.rawValue, first.mode.stock)
        if merged == 1 { note = first.note }                     // one exposure kept: a plain photo
        outer = nil
        spare = nil
        return (first.finalize(image, master: nil, note: note), first)
    }

    /// developQueue: drop everything.
    func discard() {
        outer = nil
        spare = nil
        first = nil
    }

    private func check() {
        let decision: Bool? = lock.withLock {
            guard !done, let keep, settledCount >= pressedCount else { return nil }
            done = true
            return keep
        }
        if let decision { onSettled?(self, decision) }
    }
}
