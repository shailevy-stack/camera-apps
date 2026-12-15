import CoreImage
import CoreImage.CIFilterBuiltins
import Photos
import UIKit

/// What the editor starts from.
struct EditBase {
    /// Linear (master) or the developed JPG.
    let image: CIImage
    /// Already carries a tone curve (JPG, LIVE ND video frames): errorcam's curve isn't applied again.
    let toned: Bool
    /// The look the photo was shot with, for "as shot".
    let shotMode: FilmMode?
    /// "RAW", "STACK", "LIVE ND" or "JPG".
    let label: String
    /// The look already baked in (JPG): "as shot" then means no extra look.
    let lookBaked: Bool
}

enum EditPipeline {
    static let context = CIContext(options: [.cacheIntermediates: false])

    // MARK: - Loading

    /// Where the editor starts:
    /// 1. errorcam's own copy of the shot (the master, kept in the app while RAW is on);
    /// 2. otherwise the DNG in Photos, developed by errorcam the way the shot was (shots from before a
    ///    reinstall or a [CLEAR] have no master, but Photos still holds their DNG);
    /// 3. otherwise the JPG errorcam saved.
    /// Photos is never asked for "the original picture": for a RAW+JPG photo that can be Apple's own
    /// rendering of the DNG (Apple's colour, no look, no lens crop, front camera unmirrored).
    static func loadBase(asset: PHAsset, completion: @escaping (EditBase?) -> Void) {
        if let m = MasterStore.load(assetID: asset.localIdentifier) {
            DispatchQueue.global(qos: .userInitiated).async {
                completion(loadMaster(url: m.url, info: m.info))
            }
            return
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let jpgRes = resources.first(where: { $0.type == .photo && $0.uniformTypeIdentifier != "com.adobe.raw-image" })
        let rawRes = GalleryModel.rawResource(asset)
        guard let jpgRes else {
            // Not a photo errorcam saved the usual way: the DNG alone if there is one, nothing else.
            guard let rawRes else { completion(nil); return }
            resourceData(rawRes) { dng in
                completion(dng.flatMap { developFromPhotos(dng: $0, jpg: nil) })
            }
            return
        }
        resourceData(jpgRes) { jpg in
            guard let jpg else { completion(nil); return }
            guard let rawRes else { completion(jpgBase(jpg)); return }
            resourceData(rawRes) { dng in
                completion(dng.flatMap { developFromPhotos(dng: $0, jpg: jpg) } ?? jpgBase(jpg))
            }
        }
    }

    /// One file of a photo, as stored in Photos (downloaded from iCloud if needed). Answers off the main thread.
    private static func resourceData(_ res: PHAssetResource, completion: @escaping (Data?) -> Void) {
        let buffer = Box(Data())
        let o = PHAssetResourceRequestOptions()
        o.isNetworkAccessAllowed = true
        PHAssetResourceManager.default().requestData(for: res, options: o, dataReceivedHandler: { chunk in
            buffer.value.append(chunk)
        }, completionHandler: { error in
            let data = error == nil && !buffer.value.isEmpty ? buffer.value : nil
            DispatchQueue.global(qos: .userInitiated).async { completion(data) }
        })
    }

    /// The JPG errorcam saved, as is (look baked in).
    private static func jpgBase(_ data: Data) -> EditBase? {
        guard let img = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        let e = img.extent
        let base = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        return EditBase(image: base, toned: true, shotMode: nil, label: "JPG", lookBaked: true)
    }

    /// The DNG from Photos, developed the way the shot was. Push and look come from errorcam's note in
    /// the JPG's EXIF, the lens crop from the JPG's size, the mirror from the lens (front camera);
    /// brightness is then matched to the JPG, so an unedited photo looks like the one in the library.
    private static func developFromPhotos(dng: Data, jpg: Data?) -> EditBase? {
        var props: [String: Any] = [:]
        if let jpg, let src = CGImageSourceCreateWithData(jpg as CFData, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] { props = p }
        var dngProps: [String: Any] = [:]
        if let src = CGImageSourceCreateWithData(dng as CFData, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] { dngProps = p }
        let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let dngExif = dngProps[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let note = exif[kCGImagePropertyExifUserComment as String] as? String ?? ""
        // Notes start "KORN" since the 2026-12-15 rename, "errorcam" before.
        let fromErrorcam = note.hasPrefix("KORN") || note.hasPrefix("errorcam")

        // The push actually applied: "gain" in notes since 2026-12-13 (where "push" is the PUSH asked for),
        // "push" in older notes (which called the asked value "depth").
        var push = 0.0
        if let r = note.range(of: "gain ") ?? (note.contains("depth ") ? note.range(of: "push ") : nil) {
            let tail = note[r.upperBound...].prefix(while: { $0 != " " })
            push = Double(tail) ?? 0
        }
        var mode: FilmMode? = fromErrorcam ? .colour : nil
        if let r = note.range(of: "look ") {
            let stock = String(note[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            mode = FilmMode.allCases.first(where: { $0.stock == stock }) ?? mode
        }
        let lens = (exif[kCGImagePropertyExifLensModel as String] as? String)
            ?? (dngExif[kCGImagePropertyExifLensModel as String] as? String) ?? ""
        let mirror = fromErrorcam && lens.lowercased().contains("front")

        guard var img = ErrorDeveloper.develop(dng: dng, push: push) else { return nil }
        // Lens crop (48 / 100 / 200 mm are centre crops): the DNG's long side over the JPG's.
        let jpgW = (props[kCGImagePropertyPixelWidth as String] as? NSNumber)?.doubleValue ?? 0
        let jpgH = (props[kCGImagePropertyPixelHeight as String] as? NSNumber)?.doubleValue ?? 0
        let f = img.extent
        let jpgLong = max(jpgW, jpgH)
        if jpgLong > 0 {
            let c = Double(max(f.width, f.height)) / jpgLong
            if c > 1.01 && c < 12 {
                let w = (f.width / CGFloat(c)).rounded(), h = (f.height / CGFloat(c)).rounded()
                img = img.cropped(to: CGRect(x: (f.midX - w / 2).rounded(), y: (f.midY - h / 2).rounded(), width: w, height: h))
            }
        }
        if mirror {
            let m = img.extent
            img = img.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -m.maxX - m.minX, y: 0))
        }
        let e = img.extent
        img = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        var base = EditBase(image: img, toned: false, shotMode: mode, label: "RAW", lookBaked: false)

        // The push in the note is the plan's; the shot used the frame's own EXIF (a hair different).
        if let jpg, let target = CIImage(data: jpg, options: [.applyOrientationProperty: true]) {
            let t = ErrorDeveloper.meanLuma(target)
            var trim = 0.0
            for _ in 0..<3 {
                var r = EditRecipe()
                r.exposure = trim
                let m = ErrorDeveloper.meanLuma(process(preview(base, longSide: 400), r, crop: false))
                guard t > 0.0005, m > 0.0005 else { break }
                let step = log2(t / m)
                if abs(step) < 0.02 { break }
                trim = min(max(trim + step, -1), 1)
            }
            if abs(trim) > 0.01 {
                let g = CIFilter.exposureAdjust()
                g.inputImage = img
                g.ev = Float(trim)
                img = (g.outputImage ?? img).cropped(to: img.extent)
                base = EditBase(image: img, toned: false, shotMode: mode, label: "RAW", lookBaked: false)
            }
        }
        return base
    }

    private static func loadMaster(url: URL, info: MasterInfo) -> EditBase? {
        let mode = FilmMode(rawValue: info.mode)
        switch info.kind {
        case "dng":
            guard let data = try? Data(contentsOf: url),
                  var img = ErrorDeveloper.develop(dng: data, push: info.push) else { return nil }
            if info.crop > 1.001 {
                let f = img.extent, c = CGFloat(info.crop)
                let w = (f.width / c).rounded(), h = (f.height / c).rounded()
                img = img.cropped(to: CGRect(x: (f.midX - w / 2).rounded(), y: (f.midY - h / 2).rounded(), width: w, height: h))
            }
            if info.mirror {
                let m = img.extent
                img = img.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -m.maxX - m.minX, y: 0))
            }
            let e = img.extent
            img = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            return EditBase(image: img, toned: false, shotMode: mode, label: "RAW", lookBaked: false)
        default:
            guard let img = CIImage(contentsOf: url) else { return nil }
            let video = info.kind == "video"
            return EditBase(image: img, toned: video, shotMode: mode, label: video ? "LIVE ND STACK" : "RAW STACK", lookBaked: false)
        }
    }

    /// A smaller copy for the screen (rendering stays fast while sliders move).
    static func preview(_ base: EditBase, longSide: CGFloat = 1600) -> EditBase {
        let e = base.image.extent
        let s = min(1, longSide / max(e.width, e.height))
        guard s < 1 else { return base }
        let img = base.image.samplingLinear().transformed(by: CGAffineTransform(scaleX: s, y: s))
        return EditBase(image: img, toned: base.toned, shotMode: base.shotMode, label: base.label, lookBaked: base.lookBaked)
    }

    // MARK: - Process

    static func lookMode(_ base: EditBase, _ r: EditRecipe) -> FilmMode? {
        if let l = r.look { return FilmMode(rawValue: l) }          // "NONE" → nil
        return base.lookBaked ? nil : base.shotMode
    }

    static func process(_ base: EditBase, _ r: EditRecipe, crop: Bool = true) -> CIImage {
        var image = base.image
        let e = image.extent
        image = whiteBalance(image, r)
        if r.exposure != 0 {
            let f = CIFilter.exposureAdjust()
            f.inputImage = image
            f.ev = Float(r.exposure)
            image = f.outputImage ?? image
        }
        if !base.toned { image = ErrorDeveloper.tone(image) }
        image = light(image, r)
        if let mode = lookMode(base, r) {
            image = ErrorDeveloper.look(image, mode: mode, toned: true, strength: r.lookStrength)
        }
        image = color(image, r)
        if r.invert > 0.001 { image = solarized(image, amount: r.invert) }
        if r.hasCurves { image = curves(image, r) }
        if r.halation > 0 { image = halation(image, r) }
        if r.melt > 0 { image = melt(image, r) }
        image = oriented(image.cropped(to: e), r)
        if crop, let rect = cropRect(r.crop, in: image.extent) {
            image = image.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        }
        return image
    }

    /// The photo mirrored, turned and straightened as the recipe says (before the crop), origin at zero.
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

    /// Solarize, per channel in display (sRGB) values: tones below the threshold (1 − amount) are
    /// stretched up to white, tones above it flip back down to black. amount 1 = a plain negative.
    private static let solarize = CIColorKernel(source: """
        kernel vec4 errSolarize(__sample s, float th) {
            vec3 c = clamp(s.rgb, 0.0, 1.0);
            vec3 up = c / max(th, 0.0001);
            vec3 down = (1.0 - c) / max(1.0 - th, 0.0001);
            return vec4(mix(up, down, step(vec3(th), c)), s.a);
        }
        """)

    private static func solarized(_ input: CIImage, amount: Double) -> CIImage {
        guard let k = solarize else { return input }
        let th = Float(1 - min(max(amount, 0), 1))
        return encoded(input) { enc in
            k.apply(extent: input.extent, arguments: [enc.cropped(to: input.extent), th])
        }
    }

    /// Full resolution, as a JPEG for Photos.
    static func export(_ base: EditBase, _ r: EditRecipe) -> Data? {
        let img = process(base, r)
        return context.jpegRepresentation(of: img, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.85])
    }

    static func cropRect(_ c: CropRect?, in e: CGRect) -> CGRect? {
        guard let c, !c.isFull else { return nil }
        return CGRect(x: e.minX + c.x * e.width, y: e.minY + (1 - c.y - c.h) * e.height,
                      width: c.w * e.width, height: c.h * e.height).integral.intersection(e)
    }

    // MARK: - COLOR

    /// Warmer / cooler and tint as channel gains in linear light, brightness kept.
    private static func whiteBalance(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        guard r.temperature != 0 || r.tint != 0 else { return input }
        var g = (exp(0.45 * r.temperature), exp(-0.3 * r.tint), exp(-0.45 * r.temperature))
        let n = 0.2126 * g.0 + 0.7152 * g.1 + 0.0722 * g.2
        g = (g.0 / n, g.1 / n, g.2 / n)
        let f = CIFilter.colorMatrix()
        f.inputImage = input
        f.rVector = CIVector(x: CGFloat(g.0), y: 0, z: 0, w: 0)
        f.gVector = CIVector(x: 0, y: CGFloat(g.1), z: 0, w: 0)
        f.bVector = CIVector(x: 0, y: 0, z: CGFloat(g.2), w: 0)
        f.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return f.outputImage?.cropped(to: input.extent) ?? input
    }

    /// Vibrance and saturation in OKLab (ShaiCam's): colourfulness changes, brightness and hue stay.
    private static func color(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        guard r.vibrance != 0 || r.saturation != 0, let k = colorKernel else { return input }
        return k.apply(extent: input.extent, arguments: [input, Float(r.vibrance), Float(r.saturation)]) ?? input
    }

    private static let colorKernel = CIColorKernel(source: """
        float cbrtS(float v) { return v < 0.0 ? -pow(-v, 1.0 / 3.0) : pow(v, 1.0 / 3.0); }
        kernel vec4 errColorOK(__sample p, float vib, float sat) {
            vec3 c = p.rgb;
            float l = cbrtS(0.4122214708 * c.r + 0.5363325363 * c.g + 0.0514459929 * c.b);
            float m = cbrtS(0.2119034982 * c.r + 0.6806995451 * c.g + 0.1073969566 * c.b);
            float s = cbrtS(0.0883024619 * c.r + 0.2817188376 * c.g + 0.6299787005 * c.b);
            float L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s;
            float A = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s;
            float B = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s;
            float C = sqrt(A * A + B * B);
            float h = atan(B, A);
            float skin = exp(-pow((h - 0.95) / 0.35, 2.0));
            float rel = clamp(C / 0.22, 0.0, 1.0);
            float v = vib > 0.0 ? vib * pow(1.0 - rel, 1.5) * (1.0 - 0.65 * skin) * 1.6 : vib * (0.35 + 0.65 * rel);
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

    // MARK: - LIGHT (ShaiCam's tone sliders)

    private static let curveSize = 1024

    private static func light(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        var image = input
        let e = image.extent
        if r.highlights < 0 || r.shadows > 0 {
            let f = CIFilter.highlightShadowAdjust()
            f.inputImage = image.clampedToExtent()
            f.highlightAmount = Float(1 + min(r.highlights, 0) * 0.5)
            f.shadowAmount = Float(max(r.shadows, 0) * 0.45)
            f.radius = Float(max(e.width, e.height) / 120)
            if let out = f.outputImage { image = out.cropped(to: e) }
        }
        guard r.contrast != 0 || r.highlights != 0 || r.shadows != 0 || r.whites != 0 || r.blacks != 0,
              let kernel = toneKernel else { return image }
        let curve = lut1D(toneCurve(r).map { ($0, $0, $0) })
        return encoded(image) { enc in
            kernel.apply(extent: e, roiCallback: { i, rect in i == 0 ? rect : CGRect(x: 0, y: 0, width: curveSize, height: 1) },
                         arguments: [enc, curve])
        }
    }

    private static func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    static func toneCurve(_ r: EditRecipe) -> [Float] {
        var out = [Float](repeating: 0, count: curveSize)
        var last: Double = 0
        for i in 0..<curveSize {
            let x = Double(i) / Double(curveSize - 1)
            var y = x
            if x < 0.55 { y += r.blacks * 0.16 * pow(1 - x / 0.55, 2.2) }
            y += r.shadows * 0.17 * exp(-pow((x - 0.25) / 0.19, 2) / 2) * smoothstep(0, 0.12, x)
            y += r.highlights * 0.17 * exp(-pow((x - 0.72) / 0.19, 2) / 2) * (1 - smoothstep(0.9, 1, x))
            if x > 0.4 { y += r.whites * 0.16 * pow((x - 0.4) / 0.6, 2.2) }
            let pv = 0.45, d = y - pv, rr = d < 0 ? pv : 1 - pv
            y += r.contrast * 0.6 * d * (1 - min(abs(d) / rr, 1))
            y = max(min(max(y, last), 1), 0)
            last = y
            out[i] = Float(y)
        }
        return out
    }

    private static let toneKernel = CIKernel(source: """
        kernel vec4 errTone1D(sampler img, sampler curve) {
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

    // MARK: - CURVE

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

    private static func curves(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        guard let kernel = rgbCurveKernel else { return input }
        let n = curveSize
        let master = sampleCurve(r.curveRGB, n: n)
        let cr = sampleCurve(r.curveR, n: n), cg = sampleCurve(r.curveG, n: n), cb = sampleCurve(r.curveB, n: n)
        func lookup(_ c: [Double], _ v: Double) -> Float {
            let f = v * Double(n - 1), i = Int(f), t = f - Double(i)
            return Float(i >= n - 1 ? c[n - 1] : c[i] * (1 - t) + c[i + 1] * t)
        }
        let curve = lut1D((0..<n).map { (lookup(cr, master[$0]), lookup(cg, master[$0]), lookup(cb, master[$0])) })
        let e = input.extent
        return encoded(input) { enc in
            kernel.apply(extent: e, roiCallback: { i, rect in i == 0 ? rect : CGRect(x: 0, y: 0, width: n, height: 1) },
                         arguments: [enc, curve])
        }
    }

    private static let rgbCurveKernel = CIKernel(source: """
        kernel vec4 errRGBCurve(sampler img, sampler curve) {
            vec4 p = sample(img, samplerCoord(img));
            vec3 c = clamp(p.rgb, 0.0, 1.0) * 1023.0 + 0.5;
            float r = sample(curve, samplerTransform(curve, vec2(c.r, 0.5))).r;
            float g = sample(curve, samplerTransform(curve, vec2(c.g, 0.5))).g;
            float b = sample(curve, samplerTransform(curve, vec2(c.b, 0.5))).b;
            return vec4(vec3(r, g, b) * p.a, p.a);
        }
        """)

    private static func lut1D(_ v: [(Float, Float, Float)]) -> CIImage {
        var px = [Float](repeating: 1, count: v.count * 4)
        for (i, c) in v.enumerated() { px[i * 4] = c.0; px[i * 4 + 1] = c.1; px[i * 4 + 2] = c.2 }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: v.count * 16, size: CGSize(width: v.count, height: 1),
                       format: .RGBAf, colorSpace: nil)
    }

    /// Run `body` on the sRGB-encoded image and decode the result back to linear.
    private static func encoded(_ input: CIImage, _ body: (CIImage) -> CIImage?) -> CIImage {
        let enc = CIFilter.linearToSRGBToneCurve()
        enc.inputImage = input
        guard let e = enc.outputImage, let out = body(e) else { return input }
        let dec = CIFilter.sRGBToneCurveToLinear()
        dec.inputImage = out
        return dec.outputImage?.cropped(to: input.extent) ?? input
    }

    // MARK: - TEXTURE

    private static func blur(_ img: CIImage, _ radius: CGFloat) -> CIImage {
        let b = CIFilter.gaussianBlur()
        b.inputImage = img.clampedToExtent()
        b.radius = Float(radius)
        return b.outputImage?.cropped(to: img.extent) ?? img
    }

    /// Halation: film without an anti-halation layer. Light that's bright enough goes through the
    /// emulsion, bounces off the base and comes back red-orange, spread around the highlight.
    private static func halation(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        let e = input.extent
        let long = max(e.width, e.height)
        guard let pick = brightKernel, let add = halationKernel,
              let bright = pick.apply(extent: e, arguments: [input]) else { return input }
        let spread = blur(bright, long * CGFloat(0.006 + 0.03 * r.halationSize))
        let wide = blur(bright, long * CGFloat(0.02 + 0.08 * r.halationSize))
        return add.apply(extent: e, arguments: [input, spread, wide, Float(r.halation)]) ?? input
    }

    private static let brightKernel = CIColorKernel(source: """
        kernel vec4 errBright(__sample p) {
            float y = dot(clamp(p.rgb, 0.0, 4.0), vec3(0.2126, 0.7152, 0.0722));
            float k = smoothstep(0.55, 0.95, y);
            return vec4(p.rgb * k, p.a);
        }
        """)

    private static let halationKernel = CIColorKernel(source: """
        kernel vec4 errHalation(__sample p, __sample spread, __sample wide, float amount) {
            float s = dot(spread.rgb, vec3(0.2126, 0.7152, 0.0722));
            float w = dot(wide.rgb, vec3(0.2126, 0.7152, 0.0722));
            vec3 glow = vec3(1.0, 0.30, 0.10) * (s * 0.9 + w * 0.6);
            vec3 o = p.rgb + glow * amount * 1.4;
            return vec4(o, p.a);
        }
        """)

    /// Grain melt: the middle frequencies (shapes, edges, detail) dissolve, the finest ones (the grain)
    /// stay. The picture goes soft and dreamy, the noise stays crisp on top of it.
    private static func melt(_ input: CIImage, _ r: EditRecipe) -> CIImage {
        let e = input.extent
        let long = max(e.width, e.height)
        let fine = blur(input, long * 0.0006)                                // keeps the grain above this
        let soft = blur(input, long * CGFloat(0.003 + 0.02 * r.meltSize))    // what the shapes become
        guard let k = meltKernel else { return input }
        return k.apply(extent: e, arguments: [input, fine, soft, Float(r.melt)]) ?? input
    }

    private static let meltKernel = CIColorKernel(source: """
        kernel vec4 errMelt(__sample p, __sample fine, __sample soft, float amount) {
            return vec4(p.rgb + (soft.rgb - fine.rgb) * amount, p.a);
        }
        """)
}
