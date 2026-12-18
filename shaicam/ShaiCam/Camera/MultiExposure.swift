import AVFoundation
import CoreImage
import UIKit

/// How the frames of a multiple exposure are combined. All of it happens in linear light
/// (the RAW develop's scene light), before the look, like light landing on one piece of film.
enum MultiBlend: String, CaseIterable, Identifiable {
    /// Each frame gets 1/N of the exposure and they add up: what a film shooter does by
    /// underexposing each frame. Overall brightness stays as metered.
    case average = "Average"
    /// Every frame at full exposure, added: brighter, highlights pile up and roll off.
    case add = "Add"
    /// Per channel, the brightest of the frames wins: the bright parts of each frame show.
    case lighten = "Lighten"
    /// Per channel, the darkest wins: silhouettes cut into each other.
    case darken = "Darken"

    var id: String { rawValue }

    /// On the MULTI panel's chips (same names as errorcam).
    var short: String {
        switch self {
        case .average: "AVG"
        case .add: "ADD"
        case .lighten: "LIGHT"
        case .darken: "DARK"
        }
    }

    var label: String {
        switch self {
        case .average: "Average · film"
        case .add: "Add · brighter"
        case .lighten: "Lighten"
        case .darken: "Darken"
        }
    }
}

/// Collects one multiple-exposure run: N RAW captures fired on a schedule, then developed
/// and merged into one HEIC (no RAW is saved — the result exists only as the merge).
final class MultiExposureCollector: NSObject, AVCapturePhotoCaptureDelegate {
    private let count: Int
    private let interval: Double
    private let blend: MultiBlend
    private let options: DevelopOptions
    private let developQueue: DispatchQueue
    private let willCapture: () -> Void
    /// All captures are done (the camera can be unlocked).
    private let captured: () -> Void
    private let finished: (Result<UIImage?, Error>) -> Void

    private let lock = NSLock()
    private var indexByID: [Int64: Int] = [:]
    private var frames: [Int: (dng: Data, meta: [String: Any], time: Double)] = [:]
    private var done = 0
    private var firstError: Error?

    init(count: Int, interval: Double, blend: MultiBlend, options: DevelopOptions, developQueue: DispatchQueue,
         willCapture: @escaping () -> Void, captured: @escaping () -> Void,
         finished: @escaping (Result<UIImage?, Error>) -> Void) {
        self.count = count
        self.interval = interval
        self.blend = blend
        self.options = options
        self.developQueue = developQueue
        self.willCapture = willCapture
        self.captured = captured
        self.finished = finished
    }

    /// Called before each capture is requested, so its frame lands in the right place.
    func expect(_ id: Int64, index: Int) {
        lock.withLock { indexByID[id] = index }
    }

    /// A capture couldn't even be requested: count it as done.
    func skip() {
        captureDone(error: nil)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        willCapture()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if error == nil, photo.isRawPhoto { FlashLog.shot(photo) }
        guard error == nil, photo.isRawPhoto, let data = photo.fileDataRepresentation() else {
            if let error { lock.withLock { if firstError == nil { firstError = error } } }
            return
        }
        let time = photo.timestamp.seconds
        lock.withLock {
            let i = indexByID[photo.resolvedSettings.uniqueID] ?? frames.count
            frames[i] = (data, photo.metadata, time)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        captureDone(error: error)
    }

    private func captureDone(error: Error?) {
        let all: Bool = lock.withLock {
            if let error, firstError == nil { firstError = error }
            done += 1
            return done == count
        }
        guard all else { return }
        captured()
        let list: [(dng: Data, meta: [String: Any], time: Double)] = lock.withLock {
            frames.keys.sorted().compactMap { frames[$0] }
        }
        let err = lock.withLock { firstError }
        guard list.count >= 2 else {
            finished(.failure(err ?? CamError.developFailed))
            return
        }
        let wanted = self.count, interval = self.interval, blend = self.blend, options = self.options, finished = self.finished
        developQueue.async {
            // The gaps the camera actually managed (it can't always keep up with the schedule).
            let times = list.map(\.time)
            let gaps = zip(times.dropFirst(), times).map { $0 - $1 }.filter { $0.isFinite && $0 >= 0 }
            let gapText = gaps.map { String(format: "%.2f", $0) }.joined(separator: ", ")
            var note = "Apparat multiple exposure · \(list.count) × " + String(format: "%.2g s", interval)
                + " · " + blend.rawValue
            if !gaps.isEmpty { note += " (actual gaps \(gapText) s)" }
            if list.count < wanted { note += " · \(wanted - list.count) frame(s) missing" }
            MatchDebug.log("multi " + note)

            guard let out = RawDeveloper.developMulti(dngs: list.map(\.dng), metadata: list[0].meta,
                                                      options: options, blend: blend, note: note),
                  let heic = out.heic else {
                finished(.failure(CamError.developFailed))
                return
            }
            Task {
                do {
                    try await PhotoSaver.save(dng: nil, graded: heic, mode: .gradedOnly)
                    finished(.success(out.thumbnail))
                } catch {
                    finished(.failure(error))
                }
            }
        }
    }
}

extension RawDeveloper {
    /// Develop the frames of a multiple exposure with the same settings (white balance and exposure
    /// anchor of the first frame — one camera, one roll), merge them in linear light, then apply
    /// the look once to the merged picture.
    static func developMulti(dngs: [Data], metadata: [String: Any], options: DevelopOptions,
                             blend: MultiBlend, note: String) -> Output? {
        let raws = dngs.compactMap { CIRAWFilter(imageData: $0, identifierHint: "com.adobe.raw-image") }
        guard raws.count >= 2, let first = raws.first else { return nil }
        let shot = EditPipeline.AsShot(temperature: first.neutralTemperature, tint: first.neutralTint)
        for raw in raws { EditPipeline.configure(raw, options.recipe, asShot: shot) }

        let c = max(options.crop, 1)
        let native = first.nativeSize
        var ev: Float = 0
        if let target = options.targetMidtone, target > 0.02 {
            ev = anchorFirstFrame(first, target: target, crop: c, native: native)
        }
        let nativeMP = Double(native.width * native.height) / 1_000_000
        let croppedMP = nativeMP / Double(c * c)
        let scale: Float = croppedMP > options.heicMegapixels * 1.05 ? Float(sqrt(options.heicMegapixels / croppedMP)) : 1
        var images: [CIImage] = []
        for raw in raws {
            raw.exposure = ev
            raw.scaleFactor = scale
            let mid = ProRAWTranslation.midtone(raw: raw, framed: { centreCrop($0, by: c) })
            if let img = raw.outputImage { images.append(centreCrop(ProRAWTranslation.apply(img, raw: raw, midtone: mid), by: c)) }
        }
        guard images.count >= 2, let merged = merge(images, blend: blend) else { return nil }

        var look = options.recipe
        if options.recoverHighlights { look.baseHighlights = recoveryHighlights }
        // Averaging N frames averages their noise away too: the noise reduction treats it like a lower ISO.
        var noise = EditPipeline.noiseContext(first, iso: EditPipeline.NoiseContext.iso(from: metadata))
        if blend == .average { noise.iso /= Double(images.count) }
        let image = EditPipeline.process(merged, look, applier: options.grade.map { LUTApplier(grade: $0) }, noise: noise)

        var meta = metadata
        var tiff = meta[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        tiff[kCGImagePropertyTIFFImageDescription as String] = note
        meta[kCGImagePropertyTIFFDictionary as String] = tiff
        return finishMulti(image, base: merged, metadata: meta, options: options)
    }

    /// The frames combined in linear light. Frames share a size (same sensor, same crop).
    static func merge(_ images: [CIImage], blend: MultiBlend) -> CIImage? {
        guard let k = mergeKernel, let firstImage = images.first else { return nil }
        let e = firstImage.extent
        let n = Float(images.count)
        let mode: Float
        switch blend {
        case .average, .add: mode = 0
        case .lighten: mode = 1
        case .darken: mode = 2
        }
        let w: Float = blend == .average ? 1 / n : 1
        var acc = firstImage
        if mode == 0, let scaled = k.apply(extent: e, arguments: [firstImage, firstImage, Float(0), w, Float(0)]) {
            acc = scaled                                   // first frame at its share
        }
        for img in images.dropFirst() {
            let aligned = img.transformed(by: CGAffineTransform(translationX: e.minX - img.extent.minX,
                                                                y: e.minY - img.extent.minY))
            guard let out = k.apply(extent: e, arguments: [acc, aligned, mode, Float(1), w]) else { return nil }
            acc = out
        }
        return acc.cropped(to: e)
    }

    /// mode 0: a·wa + b·wb (sum); 1: per-channel max; 2: per-channel min. Alpha from the first.
    private static let mergeKernel = CIColorKernel(source: """
        kernel vec4 shaiMultiMerge(__sample a, __sample b, float mode, float wa, float wb) {
            vec3 c;
            if (mode < 0.5) { c = a.rgb * wa + b.rgb * wb; }
            else if (mode < 1.5) { c = max(a.rgb, b.rgb); }
            else { c = min(a.rgb, b.rgb); }
            return vec4(c, a.a);
        }
        """)
}

// MARK: - FREE multiple exposure

/// A multiple exposure taken at the user's own pace: one shutter press per frame. Nothing is held
/// between frames — each keeps its own exposure, white balance and settings of its moment.
/// The run ends by itself after the last frame, or early with `end(keep:)` (✕, or leaving the app).
final class FreeMultiRun: NSObject, AVCapturePhotoCaptureDelegate {
    struct Frame { let dng: Data; let meta: [String: Any]; let options: DevelopOptions }

    let count: Int
    let blend: MultiBlend
    private let developQueue: DispatchQueue
    private let willCapture: () -> Void

    private let lock = NSLock()
    /// sessionQueue: frames asked for so far.
    private(set) var requested = 0
    private var slotByID: [Int64: (index: Int, options: DevelopOptions)] = [:]
    private var frames: [Int: Frame] = [:]
    private var pending = 0
    private var firstError: Error?
    private var keep: Bool?
    private var done = false
    private var finished: ((Result<UIImage?, Error>) -> Void)?

    init(count: Int, blend: MultiBlend, developQueue: DispatchQueue, willCapture: @escaping () -> Void) {
        self.count = count
        self.blend = blend
        self.developQueue = developQueue
        self.willCapture = willCapture
    }

    /// sessionQueue: take the next frame.
    func shoot(_ settings: AVCapturePhotoSettings, options: DevelopOptions, output: AVCapturePhotoOutput) {
        let index = requested
        requested += 1
        lock.withLock {
            slotByID[settings.uniqueID] = (index, options)
            pending += 1
        }
        output.capturePhoto(with: settings, delegate: self)
    }

    /// Stop the run: keep merges what's been taken (once the frames in flight are in), discard drops it.
    func end(keep: Bool, finished: @escaping (Result<UIImage?, Error>) -> Void) {
        lock.withLock {
            self.keep = keep
            self.finished = finished
        }
        checkEnd()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        willCapture()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if error == nil, photo.isRawPhoto { FlashLog.shot(photo) }
        guard error == nil, photo.isRawPhoto, let data = photo.fileDataRepresentation() else {
            if let error { lock.withLock { if firstError == nil { firstError = error } } }
            return
        }
        lock.withLock {
            guard let slot = slotByID[photo.resolvedSettings.uniqueID] else { return }
            frames[slot.index] = Frame(dng: data, meta: photo.metadata, options: slot.options)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        lock.withLock {
            if let error, firstError == nil { firstError = error }
            pending -= 1
        }
        checkEnd()
    }

    private func checkEnd() {
        let state: (keep: Bool, finished: (Result<UIImage?, Error>) -> Void, list: [Frame], error: Error?)? = lock.withLock {
            guard !done, pending == 0, let keep, let finished else { return nil }
            done = true
            let list = frames.keys.sorted().compactMap { frames[$0] }
            frames = [:]
            return (keep, finished, list, firstError)
        }
        guard let state else { return }
        guard state.keep else { state.finished(.success(nil)); return }
        guard !state.list.isEmpty else { state.finished(.failure(state.error ?? CamError.developFailed)); return }
        let blend = self.blend, wanted = self.count, list = state.list, finished = state.finished
        developQueue.async {
            var note = "Apparat multiple exposure · FREE · \(list.count) × · " + blend.rawValue
            if list.count < wanted { note += " · stopped after \(list.count) of \(wanted)" }
            MatchDebug.log("multi " + note)
            guard let out = RawDeveloper.developFree(list, blend: blend, note: note), let heic = out.heic else {
                finished(.failure(CamError.developFailed))
                return
            }
            Task {
                do {
                    try await PhotoSaver.save(dng: nil, graded: heic, mode: .gradedOnly)
                    finished(.success(out.thumbnail))
                } catch {
                    finished(.failure(error))
                }
            }
        }
    }
}

extension RawDeveloper {
    /// FREE multiple exposure: every frame developed with its own settings (white balance, exposure
    /// anchor, crop, mirror), scaled to the first frame's size, merged in linear light; the look of
    /// the first frame goes on once. A single frame comes out as a plain photo.
    static func developFree(_ frames: [FreeMultiRun.Frame], blend: MultiBlend, note: String) -> Output? {
        guard let firstFrame = frames.first else { return nil }
        var images: [CIImage] = []
        var size: CGSize?
        var firstRaw: CIRAWFilter?
        for f in frames {
            guard let raw = CIRAWFilter(imageData: f.dng, identifierHint: "com.adobe.raw-image") else { continue }
            let o = f.options
            EditPipeline.configure(raw, o.recipe,
                                   asShot: EditPipeline.AsShot(temperature: raw.neutralTemperature, tint: raw.neutralTint))
            let c = max(o.crop, 1)
            let native = raw.nativeSize
            var ev: Float = 0
            if let target = o.targetMidtone, target > 0.02 {
                ev = anchorFirstFrame(raw, target: target, crop: c, native: native)
            }
            let croppedMP = Double(native.width * native.height) / 1_000_000 / Double(c * c)
            let mp = firstFrame.options.heicMegapixels
            raw.exposure = ev
            raw.scaleFactor = croppedMP > mp * 1.05 ? Float(sqrt(mp / croppedMP)) : 1
            let mid = ProRAWTranslation.midtone(raw: raw, framed: { centreCrop($0, by: c) })
            guard let out = raw.outputImage else { continue }
            var img = toOrigin(centreCrop(ProRAWTranslation.apply(out, raw: raw, midtone: mid), by: c))
            if o.mirror {
                img = img.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -img.extent.width, y: 0))
                img = toOrigin(img)
            }
            if let s = size {
                // Another lens or framing: fill the first frame's size, centred.
                let k = max(s.width / img.extent.width, s.height / img.extent.height)
                if abs(k - 1) > 0.001 { img = toOrigin(img.transformed(by: CGAffineTransform(scaleX: k, y: k))) }
                let x = ((img.extent.width - s.width) / 2).rounded(), y = ((img.extent.height - s.height) / 2).rounded()
                img = toOrigin(img.cropped(to: CGRect(x: x, y: y, width: s.width, height: s.height)))
            } else {
                size = img.extent.size
                firstRaw = raw
            }
            images.append(img)
        }
        guard let first = firstRaw, let merged = merge(images, blend: blend) else { return nil }

        var options = firstFrame.options
        options.mirror = false                                   // already mirrored per frame
        var look = options.recipe
        if options.recoverHighlights { look.baseHighlights = recoveryHighlights }
        var noise = EditPipeline.noiseContext(first, iso: EditPipeline.NoiseContext.iso(from: firstFrame.meta))
        if blend == .average { noise.iso /= Double(images.count) }
        let image = EditPipeline.process(merged, look, applier: options.grade.map { LUTApplier(grade: $0) }, noise: noise)

        var meta = firstFrame.meta
        var tiff = meta[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        tiff[kCGImagePropertyTIFFImageDescription as String] = note
        meta[kCGImagePropertyTIFFDictionary as String] = tiff
        return finishMulti(image, base: merged, metadata: meta, options: options)
    }

    private static func toOrigin(_ image: CIImage) -> CIImage {
        let e = image.extent
        guard e.minX != 0 || e.minY != 0 else { return image }
        return image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
    }
}
