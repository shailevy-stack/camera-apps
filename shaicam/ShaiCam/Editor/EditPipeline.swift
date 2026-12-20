import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Photos
import UIKit
import MetalKit
import SwiftUI

/// The RAW editor's processing chain, Lightroom order:
/// RAW develop (WB, exposure, headroom) → highlight roll-off → local highlights/shadows
/// → tone (contrast, whites, blacks…) → profile (LUT) at its strength → vibrance / saturation.
enum EditPipeline {
    static let context = CIContext(options: [.cacheIntermediates: false])

    struct AsShot { var temperature: Float; var tint: Float }

    /// RAW-stage settings: only the white balance (exposure is applied afterwards, on the
    /// developed image's full headroom, so the RAW only has to be re-developed when WB changes).
    static func configure(_ raw: CIRAWFilter, _ r: EditRecipe, asShot: AsShot) {
        raw.extendedDynamicRangeAmount = 1
        raw.exposure = 0
        let wb = r.effectiveWB(asShotTemp: Double(asShot.temperature), asShotTint: Double(asShot.tint))
        raw.neutralTemperature = Float(wb.temp)
        raw.neutralTint = Float(wb.tint)
        setSourceDetail(raw, r)
        setSourceNoise(raw, r)
    }

    // MARK: Noise reduction
    //
    // Night shots from a phone sensor carry two kinds of noise, handled separately (as Lightroom does):
    //  · colour noise — the red/green/blue speckle. The eye barely resolves fine colour detail, so it can
    //    be smoothed hard: the colour part (sRGB-encoded, opponent "colour minus luminance") is blurred
    //    over a few pixels, except across edges, where the original colour is kept (no bleeding).
    //  · luminance noise — the grain. Smoothed gently with Core Image's edge-preserving noise filter,
    //    luminance only, so colours don't smear and edges stay crisp.
    // Where the RAW engine supports it (sensor RAW), its own noise reduction is used too: that runs before
    // demosaicing, the best place. ProRAW arrives already merged from several frames, so there only the
    // output layer applies. Automatic strength follows the photo's ISO; the sliders override it.
    // It all runs before exposure, curves and the LUT, which would otherwise amplify the noise.

    struct NoiseContext {
        var iso: Double
        /// The RAW engine does its own noise reduction for this file (then the output layer works lighter).
        var rawNR: Bool
        /// A processed photo (HEIC/JPEG): already denoised by the camera, so automatic is off.
        var preDenoised = false
        /// Automatic strengths for this ISO.
        var autoLuma: Double { preDenoised ? 0 : min(1, max(0, log2(max(iso, 50) / 200) / 4)) * (rawNR ? 0.35 : 0.7) }
        var autoColor: Double { preDenoised ? 0 : min(1, max(0, log2(max(iso, 50) / 80) / 4)) * (rawNR ? 0.5 : 1) }

        static func iso(from props: [String: Any]) -> Double {
            let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
            if let a = exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber], let v = a.first { return v.doubleValue }
            if let v = exif?[kCGImagePropertyExifISOSpeedRatings as String] as? NSNumber { return v.doubleValue }
            return 100
        }
    }

    static func denoise(_ input: CIImage, _ r: EditRecipe, _ n: NoiseContext) -> CIImage {
        let luma = r.noiseReduction ?? n.autoLuma
        let color = r.colorNoiseReduction ?? n.autoColor
        guard luma > 0.01 || color > 0.01 else { return input }
        let e = input.extent
        let scale = max(e.width, e.height) / 4032          // pixel sizes relative to a 12 MP frame
        let enc = CIFilter.linearToSRGBToneCurve()
        enc.inputImage = input
        guard var img = enc.outputImage else { return input }

        if color > 0.01, let k = chromaKernel {
            // A median first takes out isolated coloured pixels (hot/odd photosites). Then three blur
            // sizes: fine speckle, the few-pixel blotches, broad mottling. Each is only used where the
            // brightness says there's no edge. A very wide blur measures the colour cast that creeps into
            // dark areas at high ISO (the blue/purple at the frame's sides) — that cast is removed from
            // the shadows.
            let med = CIFilter.median()
            med.inputImage = img.clampedToExtent()
            let src = med.outputImage?.cropped(to: e) ?? img
            func blur(_ px: CGFloat) -> CIImage? {
                let b = CIFilter.gaussianBlur()
                b.inputImage = src.clampedToExtent()
                b.radius = Float(px * scale)
                return b.outputImage?.cropped(to: e)
            }
            if let b1 = blur(2 + 2 * color), let b2 = blur(6 + 6 * color), let b3 = blur(14 + 18 * color),
               let cast = blur(160),
               let out = k.apply(extent: e, arguments: [img, src, b1, b2, b3, cast, Float(color)]) {
                img = out
            }
        }
        if luma > 0.01, let k = lumaNRKernel {
            // 1. a 3×3 median knocks out the single-pixel sparkle (impulse noise) that reads as "digital";
            // 2. an edge-aware blend toward two blur sizes smooths the remaining grain, but only where
            //    the difference is within what noise at that brightness would cause (edges stay).
            let med = CIFilter.median()
            med.inputImage = img.clampedToExtent()
            func blur(_ src: CIImage, _ px: CGFloat) -> CIImage? {
                let b = CIFilter.gaussianBlur()
                b.inputImage = src.clampedToExtent()
                b.radius = Float(max(0.5, px * scale))
                return b.outputImage?.cropped(to: e)
            }
            if let m = med.outputImage?.cropped(to: e),
               let b1 = blur(m, 1 + 1.5 * luma), let b2 = blur(m, 3 + 5 * luma),
               let out = k.apply(extent: e, arguments: [img, m, b1, b2, Float(luma)]) {
                img = out
            }
        }
        let dec = CIFilter.sRGBToneCurveToLinear()
        dec.inputImage = img
        return dec.outputImage?.cropped(to: e) ?? input
    }

    /// Colour (opponent: rgb − luma) replaced from fine to coarse by the blurred versions, each only
    /// where its brightness matches the pixel's (so no colour bleeds across edges). Brightness untouched.
    private static let chromaKernel = CIColorKernel(source: """
        kernel vec4 shaiChromaNR(__sample p, __sample md, __sample b1, __sample b2, __sample b3, __sample cast, float amt) {
            vec3 w = vec3(0.2126, 0.7152, 0.0722);
            float y = dot(p.rgb, w);
            float k = clamp(amt * 1.15, 0.0, 1.0);
            vec3 c = mix(p.rgb - y, md.rgb - dot(md.rgb, w), k);        // isolated coloured pixels
            float tol = 0.06 + 0.08 * amt;
            float y1 = dot(b1.rgb, w), y2 = dot(b2.rgb, w), y3 = dot(b3.rgb, w);
            float s1 = exp(-pow((y - y1) / ((y + 0.04) * tol), 2.0));
            float s2 = exp(-pow((y - y2) / ((y + 0.04) * tol), 2.0));
            float s3 = exp(-pow((y - y3) / ((y + 0.04) * tol * 1.3), 2.0));
            c = mix(c, b1.rgb - y1, k * s1);
            c = mix(c, b2.rgb - y2, k * s2);
            c = mix(c, b3.rgb - y3, k * s3 * smoothstep(0.3, 0.8, amt));
            // shadow colour cast: the wide-area colour of dark regions is taken out of the dark pixels
            float yc = dot(cast.rgb, w);
            float dark = 1.0 - smoothstep(0.05, 0.3, max(y, yc));
            c -= (cast.rgb - yc) * dark * k * 0.9;
            return vec4((y + c) * step(0.0001, p.a), p.a);
        }
        """)

    /// Luminance noise reduction (brightness only; colour comes from the input):
    /// median for sparkle, then a bilateral-style blend toward the blurs, tolerance ∝ expected noise.
    private static let lumaNRKernel = CIColorKernel(source: """
        kernel vec4 shaiLumaNR(__sample p, __sample m, __sample b1, __sample b2, float amt) {
            vec3 w = vec3(0.2126, 0.7152, 0.0722);
            float y = dot(p.rgb, w), ym = dot(m.rgb, w), y1 = dot(b1.rgb, w), y2 = dot(b2.rgb, w);
            float target = mix(y, ym, clamp(amt * 1.5, 0.0, 1.0));             // de-sparkle
            float tol = (0.05 + 0.20 * amt) * sqrt(y1 + 0.02);                 // noise grows with √signal
            float s1 = exp(-pow((ym - y1) / tol, 2.0));
            float s2 = exp(-pow((ym - y2) / (tol * 1.4), 2.0));
            target = mix(target, y1, amt * s1);
            target = mix(target, y2, amt * amt * s2);
            return vec4((p.rgb + (target - y)) * step(0.0001, p.a), p.a);
        }
        """)

    /// RAW-stage noise reduction: only when a slider is set by hand (auto = the engine's own ISO-based default).
    static func setSourceNoise(_ raw: CIRAWFilter, _ r: EditRecipe) {
        let key = ObjectIdentifier(raw)
        let d: (luma: Float, color: Float) = detailLock.withLock {
            if let d = noiseDefaults[key] { return d }
            let d = (raw.luminanceNoiseReductionAmount, raw.colorNoiseReductionAmount)
            noiseDefaults[key] = d
            return d
        }
        if raw.isLuminanceNoiseReductionSupported {
            let v = r.noiseReduction.map { Float($0) } ?? d.luma
            if raw.luminanceNoiseReductionAmount != v { raw.luminanceNoiseReductionAmount = v }
        }
        if raw.isColorNoiseReductionSupported {
            let v = r.colorNoiseReduction.map { Float($0) } ?? d.color
            if raw.colorNoiseReductionAmount != v { raw.colorNoiseReductionAmount = v }
        }
    }
    private static var noiseDefaults: [ObjectIdentifier: (luma: Float, color: Float)] = [:]

    static func noiseContext(_ raw: CIRAWFilter, iso: Double) -> NoiseContext {
        NoiseContext(iso: iso, rawNR: raw.isLuminanceNoiseReductionSupported || raw.isColorNoiseReductionSupported)
    }

    // MARK: Sharpening and local contrast at the source
    //
    // Zero on the Sharpen slider is neutral: no sharpening anywhere. The RAW engine's own sharpening is
    // switched off and its micro-detail boost turned well down (both are on by default, and together
    // with Smart HDR they make the typical crunchy iPhone edge). Nothing is added that must be undone.
    //  · above zero: our own luminance sharpening, applied last, at the output size (amount + radius).
    //  · below zero ("softer than neutral"): the micro-detail boost goes the rest of the way down and an
    //    inverse unsharp mask on luminance — L' = L − a·(L − Gσ*L) — lowers fine edge contrast.
    // ProRAW files also carry Apple's Smart HDR local tone map, which lifts shadows and holds highlights
    // region by region. It's on at Apple's amount by default (the live view shows it too); the Smart HDR
    // slider (Light tab) dials it down to off. ProRAW is then translated towards the sensor-RAW develop
    // (ProRAWTranslation). All of it is deterministic, so preview, capture and export agree.

    /// Per-filter defaults, read before anything is changed.
    private static var detailDefaults: [ObjectIdentifier: (sharp: Float, detail: Float, ltm: Float, boost: Float, shadow: Float, bias: Float)] = [:]
    private static let detailLock = NSLock()

    /// Micro-detail boost at neutral (fraction of the engine's default) and at the bottom of the slider.
    private static let detailAtZero: Float = 0.4
    private static let detailAtBottom: Float = 0.1

    // MARK: Vignette (Shai, 2026-12-15): post-crop, centred on the framed photo.

    private static let vignetteKernel = CIColorKernel(source: """
        kernel vec4 shaiVignette(__sample p, vec2 c, vec2 hs, float stops, float mid, float rnd, float feather) {
            vec2 e = (destCoord() - c) / hs;                          // oval following the frame
            vec2 k = (destCoord() - c) / length(hs) * 1.41421356;     // circle, same reach at the corners
            vec2 q = abs(mix(e, k, max(rnd, 0.0)));
            float n = 2.0 + max(-rnd, 0.0) * 6.0;                     // below 0: towards a rectangle
            float r = pow(pow(q.x, n) + pow(q.y, n), 1.0 / n);
            float r0 = mix(0.15, 1.25, mid);
            float t = smoothstep(r0, r0 + mix(0.05, 1.2, feather), r);
            float L = max(max(p.r, p.g), p.b);
            float protect = stops < 0.0 ? 1.0 - 0.6 * smoothstep(0.7, 1.4, L) : 1.0;
            return vec4(p.rgb * exp2(stops * t * protect), p.a);
        }
        """)

    /// Exposure in stops towards the frame's edges (±2 at full strength), highlights kept bright.
    static func vignetted(_ image: CIImage, _ r: EditRecipe) -> CIImage {
        let e = image.extent
        guard abs(r.vignette) > 0.001, e.width > 0, e.height > 0, !e.isInfinite, let k = vignetteKernel else { return image }
        return k.apply(extent: e, arguments: [image, CIVector(x: e.midX, y: e.midY),
                                              CIVector(x: e.width / 2, y: e.height / 2),
                                              Float(r.vignette * 2), Float(r.vignetteMidpoint),
                                              Float(r.vignetteRoundness), Float(r.vignetteFeather)]) ?? image
    }

    /// Core Image's own Smart HDR amount for this file (the slider's 100 %).
    static func defaultLocalToneMap(_ raw: CIRAWFilter) -> Float {
        detailLock.withLock { detailDefaults[ObjectIdentifier(raw)]?.ltm } ?? raw.localToneMapAmount
    }

    static func setSourceDetail(_ raw: CIRAWFilter, _ r: EditRecipe) {
        let key = ObjectIdentifier(raw)
        let d: (sharp: Float, detail: Float, ltm: Float, boost: Float, shadow: Float, bias: Float) = detailLock.withLock {
            if let d = detailDefaults[key] { return d }
            let d = (raw.sharpnessAmount, raw.detailAmount, raw.localToneMapAmount, raw.boostAmount, raw.boostShadowAmount, raw.shadowBias)
            detailDefaults[key] = d
            return d
        }
        // Flat develop (2026-12-20): no Core Image curve, no shadow boost, no automatic black point
        // (shadowBias: Core Image sets 5 on sensor RAW — a fixed 0.0049 off the linear data, which
        // crushed dark shots: black −2.4 stops at −1.5 EV in Lab test 3; 0 on ProRAW). ProRAWBase then
        // gives both one fixed black point and the measured curve. ProRAW since develop 1, sensor RAW
        // since develop 2; older edits keep Core Image's defaults.
        let flat = r.proRAWBase >= (raw.isLocalToneMapSupported ? 1 : 2)
        let b = flat ? 0 : d.boost, s = flat ? 0 : d.shadow, sb = flat ? 0 : d.bias
        if raw.boostAmount != b { raw.boostAmount = b }
        if raw.boostShadowAmount != s { raw.boostShadowAmount = s }
        if raw.shadowBias != sb { raw.shadowBias = sb }
        let n = Float(max(0, min(1, -r.sharpness / 0.25)))        // 0 at/above zero, 1 at the bottom
        if raw.isSharpnessSupported, raw.sharpnessAmount != 0 { raw.sharpnessAmount = 0 }
        if raw.isDetailSupported {
            let v = d.detail * (detailAtZero + (detailAtBottom - detailAtZero) * n)
            if raw.detailAmount != v { raw.detailAmount = v }
        }
        if raw.isLocalToneMapSupported {
            let v = d.ltm * Float(max(0, min(1, r.smartHDR)))
            if raw.localToneMapAmount != v { raw.localToneMapAmount = v }
        }
    }

    /// Inverse unsharp mask on luminance (the output layer of below-zero sharpening).
    static func soften(_ input: CIImage, amount n: Double) -> CIImage {
        guard n > 0, let k = softenKernel else { return input }
        let e = input.extent
        let b = CIFilter.gaussianBlur()
        b.inputImage = input.clampedToExtent()
        b.radius = Float(1.1 * max(e.width, e.height) / 4032)
        guard let blurred = b.outputImage?.cropped(to: e),
              let out = k.apply(extent: e, arguments: [input, blurred, Float(0.65 * n)]) else { return input }
        return out
    }

    private static let softenKernel = CIColorKernel(source: """
        kernel vec4 shaiSoften(__sample p, __sample b, float a) {
            vec3 w = vec3(0.2126, 0.7152, 0.0722);
            float d = dot(b.rgb, w) - dot(p.rgb, w);     // luminance high-pass, inverted
            return vec4((p.rgb + d * a) * step(0.0001, p.a), p.a);
        }
        """)

    /// Live view only (video frames have no RAW to re-balance): a look's WB bias as channel gains,
    /// from the Planckian white points before/after the shift. The photo itself gets the real RAW WB.
    static func previewWBShift(_ image: CIImage, _ r: EditRecipe, base: Double = 5500) -> CIImage {
        guard r.hasWBShift else { return image }
        let shifted = 1_000_000 / max(1_000_000 / base + r.tempShift, 40)
        let a = planckRGB(base), b = planckRGB(shifted)
        // Telling the develop the light was bluer (higher K) makes the image warmer: divide by the new white.
        var g = (a.0 / b.0, a.1 / b.1, a.2 / b.2)
        g.1 *= 1 - r.tintShift * 0.0025                   // +tint = magenta
        let n = 0.2126 * g.0 + 0.7152 * g.1 + 0.0722 * g.2
        let f = CIFilter.colorMatrix()
        f.inputImage = image
        f.rVector = CIVector(x: CGFloat(g.0 / n), y: 0, z: 0, w: 0)
        f.gVector = CIVector(x: 0, y: CGFloat(g.1 / n), z: 0, w: 0)
        f.bVector = CIVector(x: 0, y: 0, z: CGFloat(g.2 / n), w: 0)
        f.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return f.outputImage?.cropped(to: image.extent) ?? image
    }

    /// Linear sRGB of a black body at `k` Kelvin (Kim et al. Planckian locus), normalised to G = 1.
    private static func planckRGB(_ k: Double) -> (Double, Double, Double) {
        let t = min(max(k, 1667), 25000)
        let t1 = 1e3 / t, t2 = t1 * t1, t3 = t2 * t1
        let x = t <= 4000 ? -0.2661239 * t3 - 0.2343589 * t2 + 0.8776956 * t1 + 0.179910
                          : -3.0258469 * t3 + 2.1070379 * t2 + 0.2226347 * t1 + 0.240390
        let x2 = x * x, x3 = x2 * x
        let y: Double
        if t <= 2222 { y = -1.1063814 * x3 - 1.34811020 * x2 + 2.18555832 * x - 0.20219683 }
        else if t <= 4000 { y = -0.9549476 * x3 - 1.37418593 * x2 + 2.09137015 * x - 0.16748867 }
        else { y = 3.0817580 * x3 - 5.87338670 * x2 + 3.75112997 * x - 0.37001483 }
        let X = x / y, Y = 1.0, Z = (1 - x - y) / y
        let r = 3.2404542 * X - 1.5371385 * Y - 0.4985314 * Z
        let g = -0.9692660 * X + 1.8760108 * Y + 0.0415560 * Z
        let b = 0.0556434 * X - 0.2040259 * Y + 1.0572252 * Z
        return (max(r, 0.001) / g, 1, max(b, 0.001) / g)
    }

    /// Everything after the RAW develop. `peak` is the developed image's brightest value (before exposure),
    /// if already known. With `stopBeforeProfile`, returns the image the profile goes onto.
    static func process(_ developed: CIImage, _ recipe: EditRecipe, applier: LUTApplier?, peak: Float? = nil,
                        stopBeforeProfile: Bool = false, noise: NoiseContext? = nil) -> CIImage {
        var r = recipe
        r.highlights = max(-1, r.highlights + r.baseHighlights)     // the camera's highlight recovery
        r.baseHighlights = 0
        var image = developed
        // Noise first: everything after (exposure, curves, the LUT, split toning) would amplify it.
        if let noise { image = denoise(image, r, noise) }
        if r.exposure != 0 {
            let f = CIFilter.exposureAdjust()
            f.inputImage = image
            f.ev = Float(r.exposure)
            if let out = f.outputImage { image = out }
        }
        // Sharpening before MIST (Shai, 2026-12-16): the mist's glow stays soft, as a real filter's would.
        image = sharpen(image, r)
        if r.mistAmount > 0 { image = mist(image, r) }
        let p = peak.map { $0 * Float(pow(2, r.exposure)) } ?? RawDeveloper.measurePeak(image)
        image = RawDeveloper.rollOffHighlights(image, peak: p)
        let e = image.extent

        // Local: pull highlights down / open shadows (neighbourhood-aware, like Lightroom).
        if r.highlights < 0 || r.shadows > 0 {
            let f = CIFilter.highlightShadowAdjust()
            f.inputImage = image.clampedToExtent()
            f.highlightAmount = Float(1 + min(r.highlights, 0) * 0.5)
            f.shadowAmount = Float(max(r.shadows, 0) * 0.45)
            f.radius = Float(max(e.width, e.height) / 120)
            if let out = f.outputImage { image = out.cropped(to: e) }
        }

        // Global tone curve (contrast, highlights, shadows, whites, blacks), on sRGB-encoded luma.
        if r.contrast != 0 || r.highlights != 0 || r.shadows != 0 || r.whites != 0 || r.blacks != 0,
           let kernel = curveKernel {
            let curve = toneCurveImage(r)
            let enc = CIFilter.linearToSRGBToneCurve()
            enc.inputImage = image
            if let encoded = enc.outputImage,
               let toned = kernel.apply(extent: e, roiCallback: { index, rect in
                   index == 0 ? rect : CGRect(x: 0, y: 0, width: curveSize, height: 1)
               }, arguments: [encoded, curve]) {
                let dec = CIFilter.sRGBToneCurveToLinear()
                dec.inputImage = toned
                if let out = dec.outputImage { image = out.cropped(to: e) }
            }
        }

        if stopBeforeProfile { return image }
        if let applier { image = applier.apply(image) }
        return finishing(image, r)
    }

    /// Everything after the profile: vibrance / saturation, curves, split toning. (Sharpening now runs
    /// earlier, before MIST.)
    static func finishing(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        toned(color(input, r), r)
    }

    /// Sharpening on luminance only (no colour fringes), before MIST. The radius scales with the image,
    /// so the screen preview and the full-size export look alike.
    static func sharpen(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        if r.sharpness < 0 { return soften(input, amount: min(1, -r.sharpness / 0.25)) }
        guard r.sharpness > 0 else { return input }
        let e = input.extent
        let f = CIFilter.sharpenLuminance()
        f.inputImage = input.clampedToExtent()
        f.sharpness = Float(r.sharpness * 2)
        f.radius = Float((0.6 + r.sharpRadius * 2.4) * max(e.width, e.height) / 4032)
        return f.outputImage?.cropped(to: e) ?? input
    }

    /// The region of the image a crop keeps (Core Image coordinates: origin bottom-left).
    static func cropRect(_ c: CropRect?, in e: CGRect) -> CGRect? {
        guard let c, !c.isFull else { return nil }
        return CGRect(x: e.minX + c.x * e.width, y: e.minY + (1 - c.y - c.h) * e.height,
                      width: c.w * e.width, height: c.h * e.height).integral.intersection(e)
    }

    /// The photo turned, mirrored and straightened as the recipe says (before the crop), with its origin at zero.
    static func oriented(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        guard r.isReoriented else { return input }
        var img = input
        if r.mirrored { img = img.oriented(.upMirrored) }
        switch ((r.rotation % 4) + 4) % 4 {
        case 1: img = img.oriented(.right)        // a quarter turn clockwise
        case 2: img = img.oriented(.down)
        case 3: img = img.oriented(.left)
        default: break
        }
        let e = img.extent
        img = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        return straightened(img, degrees: r.straighten)
    }

    /// Turned by a few degrees (positive = clockwise) and cropped to the largest rectangle of the same
    /// shape that fits inside, so no empty corners show. Origin at zero.
    static func straightened(_ input: CIImage, degrees: Double) -> CIImage {
        guard abs(degrees) > 0.01 else { return input }
        let e = input.extent
        let a: Double = abs(degrees) * Double.pi / 180
        let c: Double = cos(a)
        let s: Double = sin(a)
        let W = Double(e.width)
        let H = Double(e.height)
        let k: Double = min(W / (W * c + H * s), H / (W * s + H * c))
        let w = CGFloat((W * k).rounded(.down))
        let h = CGFloat((H * k).rounded(.down))
        let cx = e.midX
        let cy = e.midY
        // Core Image's y points up: a clockwise turn on screen is a negative angle here.
        let angle = CGFloat(-degrees * Double.pi / 180)
        let t = CGAffineTransform(translationX: cx, y: cy).rotated(by: angle).translatedBy(x: -cx, y: -cy)
        let turned = input.clampedToExtent().transformed(by: t)
        let rect = CGRect(x: (cx - w / 2).rounded(), y: (cy - h / 2).rounded(), width: w, height: h)
        return turned.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
    }

    /// Orientation, then the crop: how the photo is shown and exported.
    static func framed(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        let img = oriented(input, r)
        guard let c = cropRect(r.crop, in: img.extent) else { return vignetted(img, r) }
        return vignetted(img.cropped(to: c).transformed(by: CGAffineTransform(translationX: -c.minX, y: -c.minY)), r)
    }

    /// Curves and split toning.
    private static func toned(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        var image = input
        let e = image.extent
        let curves = r.hasCurves
        let split = r.shadowAmount > 0 || r.highlightAmount > 0
        guard curves || split else { return image }
        let enc = CIFilter.linearToSRGBToneCurve()
        enc.inputImage = image
        guard var encoded = enc.outputImage else { return image }
        if curves, let k = rgbCurveKernel,
           let out = k.apply(extent: e, roiCallback: { i, rect in
               i == 0 ? rect : CGRect(x: 0, y: 0, width: curveSize, height: 1)
           }, arguments: [encoded, rgbCurveImage(r)]) {
            encoded = out
        }
        if split, let k = splitKernel {
            let sh = hueVector(r.shadowHue), hi = hueVector(r.highlightHue)
            if let out = k.apply(extent: e, arguments: [encoded, sh, Float(r.shadowAmount), hi,
                                                         Float(r.highlightAmount), Float(r.splitPoint)]) {
                encoded = out
            }
        }
        let dec = CIFilter.sRGBToneCurveToLinear()
        dec.inputImage = encoded
        if let out = dec.outputImage { image = out.cropped(to: e) }
        return image
    }

    /// Vibrance and saturation in OKLab (a perceptual model): colourfulness changes,
    /// brightness and hue stay put. Vibrance favours muted colours and spares skin tones.
    static func color(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        guard r.vibrance != 0 || r.saturation != 0, let kernel = colorKernel else { return input }
        return kernel.apply(extent: input.extent, arguments: [input, Float(r.vibrance), Float(r.saturation)])?
            .cropped(to: input.extent) ?? input
    }

    private static let colorKernel = CIColorKernel(source: """
        float cbrtS(float v) { return v < 0.0 ? -pow(-v, 1.0 / 3.0) : pow(v, 1.0 / 3.0); }
        kernel vec4 shaiColorOK(__sample p, float vib, float sat) {
            vec3 c = p.rgb;   // linear
            float l = 0.4122214708 * c.r + 0.5363325363 * c.g + 0.0514459929 * c.b;
            float m = 0.2119034982 * c.r + 0.6806995451 * c.g + 0.1073969566 * c.b;
            float s = 0.0883024619 * c.r + 0.2817188376 * c.g + 0.6299787005 * c.b;
            l = cbrtS(l); m = cbrtS(m); s = cbrtS(s);
            float L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s;
            float A = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s;
            float B = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s;
            float C = sqrt(A * A + B * B);
            float h = atan(B, A);                                   // radians
            // skin: warm hues around 40-70 degrees
            float skin = exp(-pow((h - 0.95) / 0.35, 2.0));
            float rel = clamp(C / 0.22, 0.0, 1.0);                  // how colourful already
            float v = vib > 0.0 ? vib * pow(1.0 - rel, 1.5) * (1.0 - 0.65 * skin) * 1.6
                                : vib * (0.35 + 0.65 * rel);
            float k = max(1.0 + sat + v, 0.0);
            A *= k; B *= k;
            l = L + 0.3963377774 * A + 0.2158037573 * B;
            m = L - 0.1055613458 * A - 0.0638541728 * B;
            s = L - 0.0894841775 * A - 1.2914855480 * B;
            l = l * l * l; m = m * m * m; s = s * s * s;
            vec3 o = vec3( 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                          -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                          -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s);
            return vec4(o * step(0.0001, p.a), p.a);
        }
        """)

    // MARK: Curves

    /// Monotone cubic (Fritsch–Carlson) through the points, sampled at `n` steps.
    static func sampleCurve(_ pts: [CurvePoint], n: Int) -> [Double] {
        let p = pts.sorted { $0.x < $1.x }
        guard p.count >= 2 else { return (0..<n).map { Double($0) / Double(n - 1) } }
        let k = p.count
        var d = [Double](repeating: 0, count: k - 1), m = [Double](repeating: 0, count: k)
        for i in 0..<(k - 1) { d[i] = (p[i + 1].y - p[i].y) / max(p[i + 1].x - p[i].x, 1e-6) }
        m[0] = d[0]; m[k - 1] = d[k - 2]
        for i in 1..<(k - 1) { m[i] = d[i - 1] * d[i] <= 0 ? 0 : (d[i - 1] + d[i]) / 2 }
        for i in 0..<(k - 1) where d[i] == 0 { m[i] = 0; m[i + 1] = 0 }
        for i in 0..<(k - 1) where d[i] != 0 {
            let a = m[i] / d[i], b = m[i + 1] / d[i], t = a * a + b * b
            if t > 9 { let s3 = 3 / t.squareRoot(); m[i] = s3 * a * d[i]; m[i + 1] = s3 * b * d[i] }
        }
        var out = [Double](repeating: 0, count: n)
        var seg = 0
        for j in 0..<n {
            let x = Double(j) / Double(n - 1)
            if x <= p[0].x { out[j] = p[0].y; continue }
            if x >= p[k - 1].x { out[j] = p[k - 1].y; continue }
            while seg < k - 2 && x > p[seg + 1].x { seg += 1 }
            let h = p[seg + 1].x - p[seg].x, t = (x - p[seg].x) / h
            let t2 = t * t, t3 = t2 * t
            out[j] = (2 * t3 - 3 * t2 + 1) * p[seg].y + (t3 - 2 * t2 + t) * h * m[seg]
                + (-2 * t3 + 3 * t2) * p[seg + 1].y + (t3 - t2) * h * m[seg + 1]
            out[j] = min(max(out[j], 0), 1)
        }
        return out
    }

    /// One 1024×1 texture: R = red∘master, G = green∘master, B = blue∘master.
    private static func rgbCurveImage(_ r: EditRecipe) -> CIImage {
        let n = curveSize
        let master = sampleCurve(r.curveRGB, n: n)
        let cr = sampleCurve(r.curveR, n: n), cg = sampleCurve(r.curveG, n: n), cb = sampleCurve(r.curveB, n: n)
        func lookup(_ c: [Double], _ v: Double) -> Double {
            let f = v * Double(n - 1), i = Int(f), t = f - Double(i)
            return i >= n - 1 ? c[n - 1] : c[i] * (1 - t) + c[i + 1] * t
        }
        var px = [Float](repeating: 1, count: n * 4)
        for i in 0..<n {
            px[i * 4] = Float(lookup(cr, master[i]))
            px[i * 4 + 1] = Float(lookup(cg, master[i]))
            px[i * 4 + 2] = Float(lookup(cb, master[i]))
        }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: n * 16, size: CGSize(width: n, height: 1),
                       format: .RGBAf, colorSpace: nil)
    }

    private static let rgbCurveKernel = CIKernel(source: """
        kernel vec4 shaiRGBCurve(sampler img, sampler curve) {
            vec4 p = sample(img, samplerCoord(img));
            vec3 c = clamp(p.rgb, 0.0, 1.0) * 1023.0 + 0.5;
            float r = sample(curve, samplerTransform(curve, vec2(c.r, 0.5))).r;
            float g = sample(curve, samplerTransform(curve, vec2(c.g, 0.5))).g;
            float b = sample(curve, samplerTransform(curve, vec2(c.b, 0.5))).b;
            return vec4(vec3(r, g, b) * p.a, p.a);
        }
        """)

    // MARK: Split toning

    /// A hue as a zero-luma colour offset (so toning shifts colour, not brightness).
    private static func hueVector(_ degrees: Double) -> CIVector {
        let h = (degrees.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 60
        let x = 1 - abs(h.truncatingRemainder(dividingBy: 2) - 1)
        var rgb: (Double, Double, Double)
        switch Int(h) {
        case 0: rgb = (1, x, 0)
        case 1: rgb = (x, 1, 0)
        case 2: rgb = (0, 1, x)
        case 3: rgb = (0, x, 1)
        case 4: rgb = (x, 0, 1)
        default: rgb = (1, 0, x)
        }
        let y = 0.2126 * rgb.0 + 0.7152 * rgb.1 + 0.0722 * rgb.2
        return CIVector(x: rgb.0 - y, y: rgb.1 - y, z: rgb.2 - y)
    }

    private static let splitKernel = CIColorKernel(source: """
        kernel vec4 shaiSplit(__sample p, vec3 sh, float sa, vec3 hi, float ha, float split) {
            vec3 c = p.rgb;
            float Y = clamp(dot(c, vec3(0.2126, 0.7152, 0.0722)), 0.0, 1.0);
            float wh = smoothstep(split - 0.3, split + 0.3, Y);
            float ws = 1.0 - wh;
            // strongest in the body of each range, fading at pure black and white
            float body = smoothstep(0.0, 0.12, Y) * (1.0 - smoothstep(0.9, 1.0, Y));
            c += (sh * sa * ws + hi * ha * wh) * 0.32 * body;
            return vec4(clamp(c, 0.0, 1.0) * p.a, p.a);
        }
        """)

    // MARK: Mist

    /// Mist filter, modelled the way the glass works: a fraction of ALL the light is scattered into a
    /// wide, soft spread (a few blur sizes, heavy tail), the rest passes sharp. So:
    /// · bright areas lose a little value and bloom into their surroundings (halation) — strongest
    ///   for light sources, because it runs on scene light with full highlight headroom;
    /// · overall contrast drops and fine detail (skin) softens slightly;
    /// · Black mist: the black specks hold back the veil in the shadows → contrast lowered
    ///   "with less lightening of shadows". White mist: the full milky veil.
    /// Strength 0…1 spans roughly the 1/8 … 1 filter densities.
    static func mist(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        let e = input.extent
        let long = max(e.width, e.height)
        let size = CGFloat(0.5 + r.mistSize * 1.5)
        func blur(_ img: CIImage, _ fraction: CGFloat) -> CIImage {
            let b = CIFilter.gaussianBlur()
            b.inputImage = img.clampedToExtent()
            b.radius = Float(long * fraction * size)
            return b.outputImage?.cropped(to: e) ?? img
        }
        let near = blur(input, 0.004)     // fine diffusion: detail and skin
        let mid = blur(input, 0.015)      // the glow around highlights
        let wide = blur(input, 0.05)      // halation spread / veil
        let white = r.mistWhite
        let k = Float(r.mistAmount) * (white ? 0.45 : 0.32)
        guard let kernel = mistKernel,
              let out = kernel.apply(extent: e, arguments: [
                  input, near, mid, wide, k,
                  white ? CIVector(x: 0.25, y: 0.35, z: 0.40) : CIVector(x: 0.35, y: 0.42, z: 0.23),
                  white ? Float(0) : Float(0.75)])
        else { return input }
        return out
    }

    private static let mistKernel = CIColorKernel(source: """
        kernel vec4 shaiMist(__sample p, __sample near, __sample mid, __sample wide, float k, vec3 w,
                             float holdShadows) {
            vec3 scatter = near.rgb * w.x + mid.rgb * w.y + wide.rgb * w.z;   // the filter's spread
            vec3 delta = (scatter - p.rgb) * k;                              // light moved by the filter
            // Black mist: where the pixel is dark and light would be added, hold most of it back.
            float y = dot(p.rgb, vec3(0.2126, 0.7152, 0.0722));
            float keep = mix(1.0, smoothstep(0.0, 0.2, y), holdShadows);
            vec3 lifted = max(delta, vec3(0.0)) * keep;
            vec3 lowered = min(delta, vec3(0.0));
            return vec4((p.rgb + lifted + lowered) * step(0.0001, p.a), p.a);
        }
        """)

    static let curveSize = 1024

    private static func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// The tone sliders as one curve (input luma → output luma), Lightroom-style regions:
    /// blacks / shadows / highlights / whites each own a band; contrast is an S around the midtone.
    static func toneCurve(_ r: EditRecipe) -> [Float] {
        let n = curveSize
        var out = [Float](repeating: 0, count: n)
        var last: Double = 0
        for i in 0..<n {
            let x = Double(i) / Double(n - 1)
            var y = x
            // Soft, overlapping bands (no hard edges between them).
            if x < 0.55 { y += r.blacks * 0.16 * pow(1 - x / 0.55, 2.2) }
            y += r.shadows * 0.17 * exp(-pow((x - 0.25) / 0.19, 2) / 2) * smoothstep(0, 0.12, x)
            y += r.highlights * 0.17 * exp(-pow((x - 0.72) / 0.19, 2) / 2) * (1 - smoothstep(0.9, 1, x))
            if x > 0.4 { y += r.whites * 0.16 * pow((x - 0.4) / 0.6, 2.2) }
            let pv = 0.45, d = y - pv, rr = d < 0 ? pv : 1 - pv
            y += r.contrast * 0.6 * d * (1 - min(abs(d) / rr, 1))
            y = min(max(y, last), 1)              // keep it monotonic
            y = max(y, 0)
            last = y
            out[i] = Float(y)
        }
        return out
    }

    private static func toneCurveImage(_ r: EditRecipe) -> CIImage {
        let curve = toneCurve(r)
        var px = [Float](repeating: 1, count: curve.count * 4)
        for (i, v) in curve.enumerated() { px[i * 4] = v; px[i * 4 + 1] = v; px[i * 4 + 2] = v }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: curve.count * 16,
                       size: CGSize(width: curve.count, height: 1), format: .RGBAf, colorSpace: nil)
    }

    private static let curveKernel = CIKernel(source: """
        kernel vec4 shaiCurve(sampler img, sampler curve) {
            vec4 p = sample(img, samplerCoord(img));
            vec3 rgb = clamp(p.rgb, 0.0, 1.0);
            float Y = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
            float T = sample(curve, samplerTransform(curve, vec2(Y * 1023.0 + 0.5, 0.5))).r;
            float k = smoothstep(0.02, 0.1, Y);
            vec3 added = rgb + (T - Y);
            vec3 scaled = rgb * (T / max(Y, 0.0001));
            return vec4(clamp(mix(added, scaled, k), 0.0, 1.0) * p.a, p.a);
        }
        """)

    // MARK: - Export

    enum Format: String, CaseIterable, Identifiable {
        case heic = "HEIC", jpeg = "JPEG"
        var id: String { rawValue }
    }

    /// Full-resolution render of the edit, with the photo's EXIF.
    static func export(source data: Data, isRaw: Bool, recipe: EditRecipe, grade: Grade?, format: Format) -> Data? {
        guard let src = EditSource(data: data, isRaw: isRaw, previewSide: nil) else { return nil }
        guard let developed = src.developed(recipe) else { return nil }
        var props = src.props
        var image = process(developed, recipe, applier: grade.map { LUTApplier(grade: $0) }, noise: src.noise)
        props[kCGImagePropertyOrientation as String] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            tiff[kCGImagePropertyTIFFSoftware as String] = "Apparat"
            props[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        props.removeValue(forKey: kCGImagePropertyDNGDictionary as String)
        props.removeValue(forKey: kCGImagePropertyMakerAppleDictionary as String)
        props.removeValue(forKey: kCGImagePropertyPixelWidth as String)
        props.removeValue(forKey: kCGImagePropertyPixelHeight as String)
        image = framed(image, recipe)
        image = image.settingProperties(props)

        switch format {
        case .heic:
            return context.heifRepresentation(
                of: image, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
        case .jpeg:
            return context.jpegRepresentation(
                of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.93])
        }
    }
}

/// What a photo is edited from: its RAW, developed by the RAW engine, or — for a photo without one —
/// the processed HEIC/JPEG. A processed photo has no RAW white balance to re-develop, so its WB is
/// shifted from an assumed daylight white, and its noise reduction starts at zero (already done).
final class EditSource {
    let raw: CIRAWFilter?
    let props: [String: Any]
    let asShot: EditPipeline.AsShot
    let noise: EditPipeline.NoiseContext
    /// Processed photos: the decoded image (linear, upright), at preview size when asked.
    private let processed: CIImage?
    /// ProRAW: log2 of the develop's median luminance at an as-shot exposure, for the ProRAW translation.
    private var proMidtone: (ev: Float, mid: Float)?
    /// ProRAW, flat develop: exposure (stops) that keeps the mid grey in place, at a few Smart HDR amounts.
    private var smartHDRTable: (s0: Float, table: [(s: Float, shift: Float)])?
    private static let smartHDRAmounts: [Float] = [0, 0.0625, 0.125, 0.25, 0.5, 0.75, 1]

    /// How much Smart HDR lifts the mid grey compared with the as-shot amount `s0`, at each of
    /// `smartHDRAmounts` (stops to take off). Small develops, filter settings put back afterwards.
    /// Limit ±6 stops (2026-12-20: ±3 was reached at 61 % on a dark ProRAW, which then still brightened).
    private func measureSmartHDRTable(_ raw: CIRAWFilter, s0: Float) -> [(s: Float, shift: Float)] {
        let keepScale = raw.scaleFactor, keepLTM = raw.localToneMapAmount
        let full = EditPipeline.defaultLocalToneMap(raw)
        let native = raw.nativeSize
        raw.scaleFactor = Float(min(1, 1000 / max(native.width, native.height, 1)))
        defer { raw.scaleFactor = keepScale; raw.localToneMapAmount = keepLTM }
        func mid(_ amount: Float) -> Float? {
            raw.localToneMapAmount = full * amount
            guard let img = raw.outputImage else { return nil }
            return ProRAWTranslation.midtone(of: ProRAWBase.apply(img))
        }
        guard let a = mid(s0) else { return [(0, 0), (1, 0)] }
        var t: [(s: Float, shift: Float)] = []
        for s in Self.smartHDRAmounts {
            let shift = abs(s - s0) < 0.005 ? 0 : (mid(s).map { max(-6, min(6, a - $0)) } ?? 0)
            t.append((s, shift))
        }
        MatchDebug.log("smart HDR table (shot \(Int(s0 * 100)) %): " +
                       t.map { String(format: "%.0f %% %+.2f", $0.s * 100, $0.shift) }.joined(separator: " · "))
        return t
    }

    private static func interpolate(_ t: [(s: Float, shift: Float)], at s: Float) -> Float {
        guard let first = t.first, let last = t.last else { return 0 }
        if s <= first.s { return first.shift }
        if s >= last.s { return last.shift }
        for i in 1..<t.count where s <= t[i].s {
            let a = t[i - 1], b = t[i]
            return a.shift + (b.shift - a.shift) * (s - a.s) / max(b.s - a.s, 1e-6)
        }
        return last.shift
    }
    var isRaw: Bool { raw != nil }

    /// White point a processed photo is taken to be balanced to.
    static let processedWhite = EditPipeline.AsShot(temperature: 6500, tint: 0)

    /// `previewSide`: develop at about this long side (the editor); nil = full resolution (export).
    init?(data: Data, isRaw: Bool, previewSide: CGFloat?, renderContext: CIContext? = nil) {
        var props: [String: Any] = [:]
        if let s = CGImageSourceCreateWithData(data as CFData, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [String: Any] { props = p }
        self.props = props
        let iso = EditPipeline.NoiseContext.iso(from: props)
        if isRaw {
            guard let raw = CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image") else { return nil }
            self.raw = raw
            self.processed = nil

            self.asShot = EditPipeline.AsShot(temperature: raw.neutralTemperature, tint: raw.neutralTint)
            if let side = previewSide {
                let native = raw.nativeSize
                raw.scaleFactor = Float(min(1, side / max(native.width, native.height)))
            }
            self.noise = EditPipeline.noiseContext(raw, iso: iso)
        } else {
            guard var img = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
            let e0 = img.extent
            img = img.transformed(by: CGAffineTransform(translationX: -e0.minX, y: -e0.minY))
            if let side = previewSide, max(img.extent.width, img.extent.height) > side {
                let f = CIFilter.lanczosScaleTransform()
                f.inputImage = img
                f.scale = Float(side / max(img.extent.width, img.extent.height))
                f.aspectRatio = 1
                if let out = f.outputImage { img = out }
                // Decode and scale once: later edits start from this small copy, not the full file.
                if let ctx = renderContext,
                   let cg = ctx.createCGImage(img, from: img.extent, format: .RGBAh,
                                              colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)) {
                    img = CIImage(cgImage: cg)
                }
            }
            self.raw = nil
            self.processed = img

            self.asShot = Self.processedWhite
            self.noise = EditPipeline.NoiseContext(iso: iso, rawNR: false, preDenoised: true)
        }
    }

    /// The photo before the edit's processing: the RAW developed with the recipe's white balance
    /// and source settings, or the processed photo with its WB shifted.
    func developed(_ r: EditRecipe) -> CIImage? {
        if let raw {
            let wb = r.effectiveWB(asShotTemp: Double(asShot.temperature), asShotTint: Double(asShot.tint))
            raw.extendedDynamicRangeAmount = 1
            let ev = Float(r.baseExposure)                               // the camera's exposure anchor
            if raw.exposure != ev { raw.exposure = ev }
            let temp = Float(wb.temp), tint = Float(wb.tint)
            if raw.neutralTemperature != temp { raw.neutralTemperature = temp }
            if raw.neutralTint != tint { raw.neutralTint = tint }
            EditPipeline.setSourceDetail(raw, r)
            EditPipeline.setSourceNoise(raw, r)
            // ProRAW, flat develop (2026-12-20): sensor RAW's curve on top (ProRAWBase). Smart HDR above what
            // the photo was shot with keeps the mid grey in place: its lift is measured once per amount on a
            // small develop and taken back off the exposure — BEFORE taking the output image (measuring
            // renders the RAW small; see the 2026-12-18 fix below).
            if ProRAWBase.isFlat(raw) {
                guard raw.isLocalToneMapSupported else {        // sensor RAW: no Smart HDR
                    guard let out = raw.outputImage else { return nil }
                    return ProRAWBase.apply(out)
                }
                let s = Float(max(0, min(1, r.smartHDR))), s0 = Float(max(0, min(1, r.asShotSmartHDR ?? 0)))
                if abs(s - s0) > 0.005 {
                    // One table per photo (2026-12-20: measuring at every 1 % made the slider lag and
                    // the correction arrive a frame late): a few amounts, in between interpolated.
                    if smartHDRTable == nil || smartHDRTable?.s0 != s0 { smartHDRTable = (s0, measureSmartHDRTable(raw, s0: s0)) }
                    let comp = Self.interpolate(smartHDRTable!.table, at: s)
                    let shifted = ev + comp
                    if raw.exposure != shifted { raw.exposure = shifted }
                }
                guard let out = raw.outputImage else { return nil }
                return ProRAWBase.apply(out)
            }
            // ProRAW: translated towards the sensor-RAW develop, around this photo's midtone at its as-shot
            // exposure. Measured BEFORE taking the output image (2026-12-18 fix): measuring renders the RAW
            // small, and an image taken before that came out with Smart HDR's map from the small render
            // (frames 2–5 stops too dark in high-contrast scenes). Same order as the exposure anchor.
            let translate = raw.isLocalToneMapSupported && ProRAWTranslation.shared.active
            if translate, proMidtone?.ev != ev {
                proMidtone = ProRAWTranslation.midtone(raw: raw).map { (ev: ev, mid: $0) }
            }
            guard let out = raw.outputImage else { return nil }
            guard translate, let mid = proMidtone?.mid else { return out }
            return ProRAWTranslation.apply(out, raw: raw, midtone: mid)
        }
        guard let img = processed else { return nil }
        guard r.hasWhiteBalance else { return img }
        // Same meaning as the RAW's white point: telling it the light was bluer makes the photo warmer.
        let wb = r.effectiveWB(asShotTemp: Double(asShot.temperature), asShotTint: Double(asShot.tint))
        let f = CIFilter.temperatureAndTint()
        f.inputImage = img
        f.neutral = CIVector(x: CGFloat(wb.temp), y: CGFloat(wb.tint))
        f.targetNeutral = CIVector(x: CGFloat(asShot.temperature), y: CGFloat(asShot.tint))
        return f.outputImage?.cropped(to: img.extent) ?? img
    }
}

/// Holds one photo while it's open in the editor — Apple's recipe for interactive RAW editing:
/// one live CIRAWFilter at screen size, a CIContext that caches intermediates (so the expensive RAW
/// decode is reused while sliders move), rendering straight into a Metal view. No readbacks per change.
/// Photos without a RAW open from their HEIC/JPEG (decoded once at screen size).
final class ProcessEngine: ObservableObject {
    let renderer = PreviewRenderer(cacheIntermediates: true)
    @Published private(set) var loadError: String?
    @Published private(set) var asShot: EditPipeline.AsShot?
    @Published private(set) var ready = false
    /// Size of the developed preview before turning/mirroring (for drawing the crop frame).
    @Published private(set) var imageSize: CGSize = .zero
    /// Automatic noise-reduction strengths for this photo (what the sliders show until moved).
    @Published private(set) var autoNoise: (luma: Double, color: Double) = (0, 0)
    /// The photo is edited from its RAW (false: from the processed HEIC/JPEG).
    @Published private(set) var isRaw = true
    /// The file carries Apple's Smart HDR local tone map (ProRAW).
    @Published private(set) var hasSmartHDR = false
    /// What the edit is made from, for the header: PRORAW, RAW, HEIC or JPEG.
    @Published private(set) var sourceKind = ""

    /// The file the edit is made from (RAW or HEIC/JPEG), for export.
    private(set) var sourceData: Data?
    /// Small frames (before the profile) for the profile tiles; nil when the tiles aren't shown.
    var tileSink: ((CIImage) -> Void)? {
        get { queue.sync { _tileSink } }
        set { queue.async { self._tileSink = newValue; self.lastTilePush = .distantPast; self.pushTiles() } }
    }

    private let queue = DispatchQueue(label: "ws.shai.cam.process", qos: .userInitiated)
    // queue-confined:
    private var source: EditSource?
    private var peak: Float = 1
    private var originalImage: CIImage?
    private var editedImage: CIImage?
    private var tileImage: CIImage?
    private var showingOriginal = false
    private var cropEditing = false
    private var lastRecipe = EditRecipe()
    private var appliers: [String: LUTApplier] = [:]
    private var _tileSink: ((CIImage) -> Void)?
    private var lastTilePush = Date.distantPast
    private var pending: (EditRecipe, Grade?)?
    private var rendering = false
    /// The first develop of an opened RAW is logged (Debug › match-log.txt).
    private var openLogged = false

    // Zoom: the visible part rendered sharp from the full-resolution photo.
    /// Main thread.
    @Published private(set) var detail: ZoomDetail?
    /// Goes up with every render request (a stale sharp patch is dropped then). Main thread.
    @Published private(set) var version = 0
    private var detailGen = 0
    private let detailQueue = DispatchQueue(label: "ws.shai.cam.detail", qos: .userInitiated)
    // detailQueue-confined: the full-resolution source (opened on the first zoom) and its LUT.
    private var fullSource: EditSource?
    private var detailApplier: LUTApplier?
    /// The zoom render's own context, without cached intermediates (Shai, 2026-12-19: a ProRAW photo
    /// turned very bright after zooming and stayed so until SMART HDR moved). The full-size RAW and the
    /// preview's RAW are the same file with the same settings, so in the preview's caching context the
    /// full-size render's Smart HDR map could be cached and then reused by the preview, at the wrong
    /// size. Separate contexts can't share a cache.
    private lazy var detailContext = CIContext(mtlDevice: renderer.device, options: [.cacheIntermediates: false])

    func load(asset: PHAsset, completion: @escaping () -> Void) {
        let resources = PHAssetResource.assetResources(for: asset)
        if let res = resources.first(where: { $0.uniformTypeIdentifier == "com.adobe.raw-image" })
            ?? resources.first(where: { $0.type == .alternatePhoto }) {
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            var buffer = Data()
            PHAssetResourceManager.default().requestData(for: res, options: options, dataReceivedHandler: { chunk in
                buffer.append(chunk)
            }, completionHandler: { [weak self] error in
                guard let self else { return }
                if let error {
                    DispatchQueue.main.async { self.loadError = error.localizedDescription }
                    return
                }
                self.open(buffer, isRaw: true, completion: completion)
            })
        } else {
            // No RAW: edit the photo as it is in Photos (HEIC/JPEG).
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.version = .current
            options.deliveryMode = .highQualityFormat
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { [weak self] data, _, _, _ in
                guard let self else { return }
                guard let data else {
                    DispatchQueue.main.async { self.loadError = "Couldn't read this photo." }
                    return
                }
                self.open(data, isRaw: false, completion: completion)
            }
        }
    }

    private func open(_ data: Data, isRaw: Bool, completion: @escaping () -> Void) {
        queue.async { [self] in
            guard let src = EditSource(data: data, isRaw: isRaw, previewSide: 1400, renderContext: renderer.context) else {
                DispatchQueue.main.async { self.loadError = isRaw ? "Couldn't read the RAW file." : "Couldn't read this photo." }
                return
            }
            source = src
            let noise = src.noise
            let smartHDR = src.raw?.isLocalToneMapSupported ?? false
            let kind: String
            if isRaw {
                kind = smartHDR ? "PRORAW" : "RAW"
            } else {
                let type: String? = CGImageSourceCreateWithData(data as CFData, nil)
                    .flatMap { CGImageSourceGetType($0) }.map { $0 as String }
                switch type {
                case "public.heic", "public.heif": kind = "HEIC"
                case "public.jpeg": kind = "JPEG"
                case "public.png": kind = "PNG"
                default: kind = "PHOTO"
                }
            }
            DispatchQueue.main.async { self.autoNoise = (noise.autoLuma, noise.autoColor) }

            if let developed = src.developed(.neutral) {
                let size = developed.extent.size
                DispatchQueue.main.async { self.imageSize = size }
                peak = RawDeveloper.measurePeak(developed)      // once, at load
            }
            DispatchQueue.main.async {
                self.sourceData = data
                self.isRaw = isRaw
                self.hasSmartHDR = smartHDR
                self.sourceKind = kind
                self.asShot = src.asShot
                self.ready = true
                completion()
            }
        }
    }

    /// Latest request wins; requests in between are skipped. Building the image graph is cheap —
    /// the GPU work happens in the view, which only ever draws the newest one.
    func render(_ recipe: EditRecipe, grade: Grade?) {
        version += 1
        detailGen += 1
        detail = nil
        queue.async { [self] in
            pending = (recipe, grade)
            guard !rendering else { return }
            rendering = true
            while let job = pending {
                pending = nil
                let r = job.0
                guard let source, let developed = source.developed(r) else { break }
                if !openLogged, let raw = source.raw {
                    openLogged = true
                    let mid = MatchSampler.sample(developed).flatMap(MatchSampler.midtone) ?? -1
                    MatchDebug.log(String(format: "process open %@ · as-shot exposure %+.2f · exposure %+.2f · smart HDR %.0f · develop mid %.3f",
                                          raw.isLocalToneMapSupported ? "ProRAW" : "RAW", r.baseExposure, r.exposure,
                                          r.smartHDR * 100, mid))
                }
                if r.asShotOnly != lastRecipe.asShotOnly { originalImage = nil }
                let p = peak * Float(pow(2, r.baseExposure))      // peak was measured at the RAW's own exposure
                let before = EditPipeline.process(developed, r, applier: nil, peak: p, stopBeforeProfile: true,
                                                  noise: source.noise)
                var out = before
                if let a = applier(for: job.1) { out = a.apply(out) }
                out = EditPipeline.finishing(out, r)
                out = out.cropped(to: developed.extent)      // nothing may spill into the letterbox
                lastRecipe = r
                editedImage = out
                tileImage = before
                if !showingOriginal { renderer.push(displayed(out)) }
                pushTiles()
            }
            rendering = false
        }
    }

    /// Main thread. Render `n` (normalised, top-left origin, on the cropped picture) at full resolution,
    /// about `maxPixels` wide — the same processing as the preview, from the full-size file.
    func requestDetail(_ r: EditRecipe, grade: Grade?, rect n: CGRect, maxPixels: CGFloat) {
        guard let data = sourceData, n.width > 0, n.height > 0 else { return }
        detailGen += 1
        let gen = detailGen
        let isRaw = self.isRaw
        detailQueue.async { [weak self] in
            guard let self else { return }
            if self.fullSource == nil {
                self.fullSource = EditSource(data: data, isRaw: isRaw, previewSide: nil)
            }
            guard let src = self.fullSource, let developed = src.developed(r) else { return }
            let base = self.queue.sync { self.peak }
            let p = base * Float(pow(2, r.baseExposure))
            var out = EditPipeline.process(developed, r, applier: nil, peak: p, stopBeforeProfile: true, noise: src.noise)
            if let grade {
                if let a = self.detailApplier, a.lutID == grade.lutID, a.space == grade.space {
                    a.intensity = grade.intensity
                } else {
                    self.detailApplier = LUTApplier(grade: grade)
                }
                if let a = self.detailApplier { out = a.apply(out) }
            }
            out = EditPipeline.finishing(out, r).cropped(to: developed.extent)
            out = EditPipeline.framed(out, r)
            guard let region = detailRegion(n, in: out.extent) else { return }
            var img = out.cropped(to: region.pixels)
            let k = min(1, maxPixels / region.pixels.width)
            if k < 1 { img = img.transformed(by: CGAffineTransform(scaleX: k, y: k)) }
            guard let cg = self.detailContext.createCGImage(img, from: img.extent.integral, format: .RGBA8,
                                                                 colorSpace: CGColorSpace(name: CGColorSpace.displayP3))
            else { return }
            DispatchQueue.main.async {
                guard self.detailGen == gen else { return }
                self.detail = ZoomDetail(image: cg, rect: region.normalized)
            }
        }
    }

    func clearDetail() {
        detailGen += 1
        detail = nil
    }

    /// JPEG of the current edit (screen size), for the gallery.
    func snapshotJPEG(_ completion: @escaping (Data?) -> Void) {
        queue.async { [self] in
            let data = editedImage.flatMap { img -> Data? in
                renderer.context.jpegRepresentation(of: EditPipeline.framed(img, lastRecipe),
                    colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!,
                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.85])
            }
            DispatchQueue.main.async { completion(data) }
        }
    }

    func setShowOriginal(_ on: Bool) {
        queue.async { [self] in
            showingOriginal = on
            if on, originalImage == nil, let source {
                // The photo as shot (the camera's exposure anchor, no edit). Develops with the as-shot
                // settings; the next render puts the edit's own settings back on the RAW.
                let base = lastRecipe.asShotOnly
                if let d = source.developed(base) {
                    originalImage = EditPipeline.process(d, base, applier: nil,
                                                         peak: peak * Float(pow(2, base.baseExposure)), noise: source.noise)
                        .cropped(to: d.extent)
                }
            }
            if on, let img = originalImage ?? editedImage { renderer.push(displayed(img)) }
            else if let img = editedImage { renderer.push(displayed(img)) }
        }
    }

    /// While the crop tool is open the whole photo shows (turned/mirrored, with the frame drawn over it);
    /// otherwise the cropped result.
    func setCropEditing(_ on: Bool) {
        queue.async { [self] in
            cropEditing = on
            if let img = editedImage { renderer.push(displayed(img)) }
        }
    }

    private func displayed(_ img: CIImage) -> CIImage {
        cropEditing ? EditPipeline.oriented(img, lastRecipe) : EditPipeline.framed(img, lastRecipe)
    }

    // MARK: queue

    private func applier(for grade: Grade?) -> LUTApplier? {
        guard let grade else { return nil }
        if let a = appliers[grade.lutID], a.space == grade.space {
            a.intensity = grade.intensity
            return a
        }
        let a = LUTApplier(grade: grade)
        appliers[grade.lutID] = a
        return a
    }

    /// The tiles get a small, already-rendered copy (rendered with the caching context),
    /// so each tile doesn't decode the RAW again. At most ~4 times a second.
    private func pushTiles() {
        guard let sink = _tileSink, let img = tileImage, Date().timeIntervalSince(lastTilePush) > 0.25 else { return }
        lastTilePush = Date()
        let e = img.extent
        let f = CIFilter.lanczosScaleTransform()
        f.inputImage = img
        f.scale = Float(200 / max(e.width, e.height))
        f.aspectRatio = 1
        guard let small = f.outputImage,
              let cg = renderer.context.createCGImage(small, from: small.extent, format: .RGBAh,
                                                      colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        else { return }
        sink(CIImage(cgImage: cg))
    }
}

/// The editor's image: the GPU view the camera preview uses.
struct EditorCanvas: UIViewRepresentable {
    let renderer: PreviewRenderer

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: renderer.device)
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.backgroundColor = .black
        view.preferredFramesPerSecond = 60
        view.autoResizeDrawable = true
        view.isUserInteractionEnabled = false
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        view.delegate = renderer
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}
}
