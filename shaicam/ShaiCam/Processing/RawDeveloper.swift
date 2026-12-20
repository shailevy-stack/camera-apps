import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UIKit

/// What the LUT is applied to.
enum BaseLook: String, CaseIterable, Identifiable {
    /// From the RAW, with Apple's default develop (tone curve, local tone mapping).
    case natural = "Natural"
    /// From the RAW, no contrast boost or local tone mapping: the flattest start for your own grade.
    case neutral = "Neutral"
    /// Fallback: Apple's processed photo with the LUT on top (the RAW isn't used).
    case apple = "Apple"
    var id: String { rawValue }

    var label: String {
        switch self {
        case .natural: "Natural · from RAW"
        case .neutral: "Neutral · from RAW"
        case .apple: "Apple processed"
        }
    }

    /// Reads old saved values too.
    static func from(_ stored: String?) -> BaseLook {
        switch stored {
        case "Neutral", "Flat": .neutral
        case "Apple": .apple
        default: .natural
        }
    }
}

struct DevelopOptions {
    var look: BaseLook
    var grade: Grade?
    /// Target size of the graded HEIC.
    var heicMegapixels: Double
    /// Centre crop factor (2 = 48 mm from the main camera).
    var crop: CGFloat
    /// Selfies are saved mirrored, the way the viewfinder shows them.
    var mirror: Bool
    /// Median brightness (sRGB-encoded luma) of the live frame at the shutter press.
    /// The RAW develop is exposed to land on it, so the photo keeps the metered brightness.
    var targetMidtone: Float? = nil
    /// Sensor RAW (one frame, no Apple tone mapping): locally pull bright areas down,
    /// like Lightroom's Highlights slider.
    var recoverHighlights = false
    /// The look to shoot with (profile + settings), rendered by the same engine as Process.
    /// `grade` is the LUT for its profile.
    var recipe = EditRecipe()
    /// Cameras without RAW: the learned bridge from Apple's processed photo to the sensor-RAW develop
    /// (InputProfile), applied before the look. nil = the look goes straight onto Apple's photo.
    var bridge: CubeLUT? = nil
}

enum RawDeveloper {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    struct Output {
        let heic: Data?
        let thumbnail: UIImage?
        /// Developed image before the LUT (cropped, mirrored) — used to calibrate the preview.
        var base: CIImage? = nil
        /// The develop before the ProRAW translation and the highlight shoulder (cropped): what the
        /// ProRAW → sensor RAW calibration compares.
        var untranslated: CIImage? = nil
        /// RAW-only shots: a screen-size JPEG of the photo with its look, for the in-app gallery.
        var preview: Data? = nil
        /// The exposure (stops) the develop was anchored to, and whether highlights were recovered —
        /// saved with the RAW so Process opens it the way it was shot.
        var anchorEV: Double = 0
        var recoveredHighlights = false
    }

    /// Highlights pulled down by the shutter-press develop (added to the photo's Highlights).
    static let recoveryHighlights: Double = -0.4

    /// Grade Apple's processed photo (HEIC from the camera): bridged to the RAW develop when there's a
    /// bridge, then the whole look (settings + LUT), the same engine as a RAW and as Process.
    static func developProcessed(_ data: Data, metadata: [String: Any], options: DevelopOptions) -> Output? {
        guard var image = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        let e0 = image.extent
        image = image.transformed(by: CGAffineTransform(translationX: -e0.minX, y: -e0.minY))
        image = crop(image, by: options.crop)
        // At the photo's own exposure, the way the bridge was learned.
        if let bridge = options.bridge {
            let grade = Grade(lutID: "bridge", lut: bridge, space: .sRGB, intensity: 1)
            image = LUTApplier(grade: grade).apply(image).cropped(to: image.extent)
        }
        // Same exposure anchor as the RAW develop: land on the live view's midtone.
        if let target = options.targetMidtone, target > 0.02,
           let sample = MatchSampler.sample(image), let mid = MatchSampler.midtone(sample), mid > 0.005 {
            let ev = log2(srgbToLinear(target) / srgbToLinear(mid)).clamped(to: -2...2)
            if abs(ev) > 0.05 {
                let f = CIFilter.exposureAdjust()
                f.inputImage = image
                f.ev = ev
                if let out = f.outputImage { image = out.cropped(to: image.extent) }
            }
        }
        let mp = Double(image.extent.width * image.extent.height) / 1_000_000
        if mp > options.heicMegapixels * 1.05 {
            let scale = Float(sqrt(options.heicMegapixels / mp))
            let f = CIFilter.lanczosScaleTransform()
            f.inputImage = image
            f.scale = scale
            f.aspectRatio = 1
            if let out = f.outputImage { image = out }
        }
        // The look's white balance, as Process does for a photo without RAW.
        let r = options.recipe
        if r.hasWhiteBalance {
            let white = EditSource.processedWhite
            let wb = r.effectiveWB(asShotTemp: Double(white.temperature), asShotTint: Double(white.tint))
            let f = CIFilter.temperatureAndTint()
            f.inputImage = image
            f.neutral = CIVector(x: CGFloat(wb.temp), y: CGFloat(wb.tint))
            f.targetNeutral = CIVector(x: CGFloat(white.temperature), y: CGFloat(white.tint))
            if let out = f.outputImage { image = out.cropped(to: image.extent) }
        }
        let base = image
        let iso = EditPipeline.NoiseContext.iso(from: metadata)
        let noise = EditPipeline.NoiseContext(iso: iso, rawNR: false, preDenoised: true)
        let applier = options.grade.map { LUTApplier(grade: $0) }
        let graded = EditPipeline.process(image, r, applier: applier, noise: noise)
        return finish(graded, base: base, metadata: metadata, options: options, thumbnailOnly: false)
    }

    /// Develop the RAW (DNG) ourselves.
    static func develop(dng: Data, metadata: [String: Any], options: DevelopOptions,
                        thumbnailOnly: Bool) -> Output? {
        guard let raw = CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image") else { return nil }
        let shot = EditPipeline.AsShot(temperature: raw.neutralTemperature, tint: raw.neutralTint)
        EditPipeline.configure(raw, options.recipe, asShot: shot)   // EDR headroom + the look's WB, if any

        // Develop at (about) the output size instead of full res and scaling later: far faster.
        let c = max(options.crop, 1)
        let native = raw.nativeSize
        let nativeMP = Double(native.width * native.height) / 1_000_000
        let croppedMP = nativeMP / Double(c * c)
        // Anchor the develop's exposure to what the camera metered (the live view).
        var anchorEV: Float = 0
        if let target = options.targetMidtone, target > 0.02 {
            anchorEV = anchorExposure(raw, target: target, crop: c, native: native)
        }

        // ProRAW translation: the photo's own midtone, on a small develop at the anchored exposure.
        let proMid = ProRAWTranslation.midtone(raw: raw, framed: { crop($0, by: c) })

        if thumbnailOnly {   // RAW only: just a screen-size preview with the look
            raw.scaleFactor = Float(min(1, 1600 * c / max(native.width, native.height)))
        } else if croppedMP > options.heicMegapixels * 1.05 {
            raw.scaleFactor = Float(sqrt(options.heicMegapixels / croppedMP))
        }

        guard let developed = raw.outputImage else { return nil }   // already upright
        let untranslated = crop(developed, by: c)
        // ProRAW: translated towards the sensor-RAW develop the looks are built on (ProRAWTranslation).
        let cropped = ProRAWTranslation.apply(untranslated, raw: raw, midtone: proMid)
        // Plain develop (for calibrating the viewfinder), and the photo with the look applied.
        var base = rollOffHighlights(cropped)
        if options.recoverHighlights { base = recoverHighlights(base) }
        var look = options.recipe
        if options.recoverHighlights { look.baseHighlights = recoveryHighlights }
        let noise = EditPipeline.noiseContext(raw, iso: EditPipeline.NoiseContext.iso(from: metadata))
        let image = EditPipeline.process(cropped, look, applier: options.grade.map { LUTApplier(grade: $0) }, noise: noise)
        var out = finish(image, base: base, metadata: metadata, options: options, thumbnailOnly: thumbnailOnly)
        out?.anchorEV = Double(anchorEV)
        out?.untranslated = untranslated
        out?.recoveredHighlights = options.recoverHighlights
        return out
    }

    /// Set `raw.exposure` so the develop's midtone matches the live frame's (Shai, 2026-12-19 rework).
    /// Up to four measured steps. Each step is sized by how much the previous one really moved the
    /// midtone: on ProRAW, Smart HDR's local tone map pulls a raised exposure partly back, so a plain
    /// "add the gap" kept pushing (14:08 Cube shot: two stops over). The exposure finally used is always
    /// one that was measured — the closest to the target — never an extrapolation. Logged per shot.
    @discardableResult
    private static func anchorExposure(_ raw: CIRAWFilter, target: Float, crop c: CGFloat, native: CGSize) -> Float {
        let longSide = max(native.width, native.height) / c
        // Measured on a develop of about the editor's size (1,400 px): ProRAW's Smart HDR renders a much
        // smaller develop differently.
        raw.scaleFactor = Float(min(1, measureSide / max(longSide, 1)))
        defer { raw.scaleFactor = 1 }
        let kind = raw.isLocalToneMapSupported ? "ProRAW" : "RAW"
        let goal = log2(max(srgbToLinear(target), 1e-5))
        var tried: [(ev: Float, err: Float)] = []          // err: stops still missing (+ = too dark)
        var line = String(format: "anchor %@ target %.3f:", kind, target)
        var ev: Float = 0
        for _ in 0..<4 {
            raw.exposure = ev
            guard let img0 = raw.outputImage else { break }
            let img = ProRAWBase.applyIfFlat(img0, raw: raw)        // ProRAW: with sensor RAW's curve, as shot
            guard let sample = MatchSampler.sample(crop(img, by: c)),
                  let mid = MatchSampler.midtone(sample), mid > 0.005 else { break }
            let err = goal - log2(srgbToLinear(mid))
            tried.append((ev, err))
            line += String(format: " ev %+.2f mid %.3f", ev, mid)
            if abs(err) < 0.05 { break }
            // How much the midtone moved per stop of exposure, from the last two steps (1 at first).
            var slope: Float = 1
            if tried.count >= 2 {
                let p = tried[tried.count - 2], q = tried[tried.count - 1]
                if abs(q.ev - p.ev) > 0.01 { slope = ((p.err - q.err) / (q.ev - p.ev)).clamped(to: 0.25...1.5) }
            }
            let next = (ev + (err / slope).clamped(to: -1.5...1.5)).clamped(to: -3...3)
            if abs(next - ev) < 0.02 { break }               // at the limit: nothing more to try
            ev = next
        }
        guard let best = tried.min(by: { abs($0.err) < abs($1.err) }) else {
            raw.exposure = 0
            MatchDebug.log(line + " · no reading, exposure 0")
            return 0
        }
        raw.exposure = best.ev
        MatchDebug.log(line + String(format: " → chose %+.2f (%@%.2f st left)", best.ev,
                                     abs(best.err) < 0.15 ? "" : "NOT CONVERGED, ", best.err))
        return best.ev
    }

    /// Long side of the develops the exposure is measured on (ProRAW's Smart HDR behaves like the full
    /// photo from about this size; the editor shows 1,400 px).
    static let measureSide: CGFloat = 1400

    private static func srgbToLinear(_ v: Float) -> Float {
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    // MARK: - Highlight roll-off

    /// Brightest-channel shoulder: below the knee nothing changes; above it, the RAW's highlight
    /// headroom is compressed smoothly into white (and gently desaturated, like film),
    /// instead of being cut off.
    private static let shoulder = CIColorKernel(source: """
        kernel vec4 shaiShoulder(__sample p, float k, float W) {
            float L = max(max(p.r, p.g), p.b);
            if (L <= k) { return p; }
            float s = 1.0 - k;
            float x = (L - k) / s;
            float y = x * (1.0 + x / (W * W)) / (1.0 + x);
            float Lo = k + s * min(y, 1.0);
            vec3 c = p.rgb * (Lo / L);
            float t = clamp((L - k) / (s * W), 0.0, 1.0);
            c = mix(c, vec3(Lo), t * t * 0.6);
            return vec4(c, p.a);
        }
        """)

    static func rollOffHighlights(_ image: CIImage) -> CIImage {
        rollOffHighlights(image, peak: measurePeak(image))
    }

    /// Brightest channel value in the image (measured on a small copy; one GPU readback).
    static func measurePeak(_ image: CIImage) -> Float {
        let e = image.extent
        guard e.width > 0 else { return 1 }
        let scale = min(1, 512 / max(e.width, e.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let m = CIFilter.areaMaximum()
        m.inputImage = small
        m.extent = small.extent
        guard let out = m.outputImage else { return 1 }
        var px = [Float](repeating: 0, count: 4)
        context.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBAf, colorSpace: nil)   // working space: linear, unclamped
        return max(px[0], px[1], px[2])
    }

    static func rollOffHighlights(_ image: CIImage, peak: Float) -> CIImage {
        let e = image.extent
        guard e.width > 0, let kernel = shoulder, peak > 1.01 else { return image }
        let knee: Float = 0.5                              // linear (≈ 73% in sRGB)
        let W = max((min(peak, 16) - knee) / (1 - knee), 1.01)
        return kernel.apply(extent: e, arguments: [image, knee, W])?.cropped(to: e) ?? image
    }

    private static func recoverHighlights(_ image: CIImage) -> CIImage {
        let e = image.extent
        let f = CIFilter.highlightShadowAdjust()
        f.inputImage = image.clampedToExtent()
        f.highlightAmount = 0.6                                   // 1 = unchanged
        f.shadowAmount = 0
        f.radius = Float(max(e.width, e.height) / 150)           // local, scales with output size
        return f.outputImage?.cropped(to: e) ?? image
    }

    // MARK: - Shared steps

    // For the multiple exposure (MultiExposure.swift).
    static func anchorFirstFrame(_ raw: CIRAWFilter, target: Float, crop c: CGFloat, native: CGSize) -> Float {
        anchorExposure(raw, target: target, crop: c, native: native)
    }
    static func centreCrop(_ image: CIImage, by factor: CGFloat) -> CIImage { crop(image, by: factor) }
    static func finishMulti(_ image: CIImage, base: CIImage, metadata: [String: Any], options: DevelopOptions) -> Output? {
        finish(image, base: base, metadata: metadata, options: options, thumbnailOnly: false)
    }

    private static func crop(_ image: CIImage, by factor: CGFloat) -> CIImage {
        guard factor > 1 else { return image }
        let e = image.extent
        let w = (e.width / factor).rounded(), h = (e.height / factor).rounded()
        let rect = CGRect(x: (e.midX - w / 2).rounded(), y: (e.midY - h / 2).rounded(), width: w, height: h)
        return image.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
    }

    private static func finish(_ input: CIImage, base inputBase: CIImage? = nil, metadata: [String: Any],
                               options: DevelopOptions, thumbnailOnly: Bool) -> Output? {
        func mirrored(_ img: CIImage) -> CIImage {
            guard options.mirror else { return img }
            let e = img.extent
            return img.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -e.maxX - e.minX, y: 0))
        }
        var image = mirrored(input)
        let base: CIImage
        if let inputBase {
            base = mirrored(inputBase)                       // look already applied to `image`
        } else {
            base = image
            if let grade = options.grade, !thumbnailOnly { image = LUTApplier(grade: grade).apply(image) }
        }

        let thumbnail = makeThumbnail(image)
        if thumbnailOnly {
            let preview = context.jpegRepresentation(
                of: image, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.85])
            return Output(heic: nil, thumbnail: thumbnail, base: base, preview: preview)
        }

        // Keep EXIF (lens, ISO, shutter…), but pixels are already rotated.
        var props = metadata
        props[kCGImagePropertyOrientation as String] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            props[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        if options.crop > 1, var exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            if let f = exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? Int {
                exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] = Int(CGFloat(f) * options.crop)
            }
            exif[kCGImagePropertyExifDigitalZoomRatio as String] = Double(options.crop)
            props[kCGImagePropertyExifDictionary as String] = exif
        }
        props.removeValue(forKey: kCGImagePropertyDNGDictionary as String)
        props.removeValue(forKey: kCGImagePropertyMakerAppleDictionary as String)
        image = image.settingProperties(props)

        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let heic = context.heifRepresentation(
            of: image, format: .RGBA8, colorSpace: p3,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.9])
        return Output(heic: heic, thumbnail: thumbnail, base: base)
    }

    private static func makeThumbnail(_ image: CIImage) -> UIImage? {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return nil }
        let s = 240 / max(e.width, e.height)
        let small = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        guard let cg = context.createCGImage(small, from: small.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
