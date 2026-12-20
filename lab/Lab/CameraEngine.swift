import AVFoundation
import UIKit

enum LabError: LocalizedError {
    case noCamera, noFormat(String), noData, locked
    var errorDescription: String? {
        switch self {
        case .noCamera: return "No back camera."
        case .noFormat(let f): return "This camera has no \(f)."
        case .noData: return "The camera delivered no RAW data."
        case .locked: return "Couldn't lock the camera settings."
        }
    }
}

/// The main back camera, set up like Apparat's (photo preset, 48 MP for ProRAW, same quality settings),
/// but with nothing that takes frames from before the press (zero shutter lag off), so every frame of a
/// bracket is really shot at the exposure set for it.
final class CameraEngine: NSObject, ObservableObject {
    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "lab.session")
    private var device: AVCaptureDevice?
    private var inFlight: [Int64: RawDelegate] = [:]
    private let videoOutput = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "lab.video")
    /// Live frames for the checks (upright, about 3 per second), called on the video queue.
    var onFrame: ((CIImage) -> Void)?
    var frameInterval: Double = 0.33
    private var lastFrame: Double = 0
    /// video queue: centre brightness of every frame while the flicker test runs.
    private var flickerSamples: [Double]?

    @Published var status = "Starting the camera…"
    @Published var ready = false
    @Published var proRAWAvailable = false
    @Published var bayerAvailable = false
    /// Exposure range of the camera (for the bracket).
    private(set) var minDuration: Double = 1.0 / 8000
    private(set) var maxDuration: Double = 0.5
    private(set) var minISO: Float = 50

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            guard ok else {
                DispatchQueue.main.async { self.status = "No camera access. Allow it in Settings." }
                return
            }
            self.queue.async { self.configure() }
        }
    }

    private func configure() {
        session.beginConfiguration()
        session.sessionPreset = .photo
        guard let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: d), session.canAddInput(input),
              session.canAddOutput(photoOutput) else {
            session.commitConfiguration()
            DispatchQueue.main.async { self.status = LabError.noCamera.localizedDescription }
            return
        }
        session.addInput(input)
        session.addOutput(photoOutput)
        // Photos upright like the preview (the DNG's orientation tag), so the chart's position in the
        // live view carries over to the photos.
        if let c = photoOutput.connection(with: .video), c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
            if let c = videoOutput.connection(with: .video), c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        }
        photoOutput.maxPhotoQualityPrioritization = .balanced
        if photoOutput.isZeroShutterLagSupported { photoOutput.isZeroShutterLagEnabled = false }
        if photoOutput.isResponsiveCaptureSupported { photoOutput.isResponsiveCaptureEnabled = false }
        if let best = d.activeFormat.supportedMaxPhotoDimensions.max(by: {
            Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
        }) {
            photoOutput.maxPhotoDimensions = best
        }
        session.commitConfiguration()
        device = d
        let fmt = d.activeFormat
        minDuration = fmt.minExposureDuration.seconds
        maxDuration = min(fmt.maxExposureDuration.seconds, 0.5)
        minISO = fmt.minISO
        session.startRunning()
        // Which RAW kinds this camera gives (ProRAW has to be switched on to show its format).
        let pro = photoOutput.isAppleProRAWSupported
        let bayer = photoOutput.availableRawPhotoPixelFormatTypes.contains(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) })
        DispatchQueue.main.async {
            self.proRAWAvailable = pro
            self.bayerAvailable = bayer
            self.ready = true
            self.status = "Fill the square with the grey card, evenly lit. Phone on a tripod."
        }
    }

    /// Switch the photo output between sensor RAW and ProRAW.
    func setProRAW(_ on: Bool) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async {
                guard self.photoOutput.isAppleProRAWSupported, self.photoOutput.isAppleProRAWEnabled != on else {
                    c.resume(); return
                }
                self.session.beginConfiguration()
                self.photoOutput.isAppleProRAWEnabled = on
                self.session.commitConfiguration()
                c.resume()
            }
        }
    }

    /// Meter on the centre, then lock focus, white balance and exposure. Returns the metered exposure
    /// converted to base ISO (seconds at `minISO`).
    func meterAndLock() async throws -> Double {
        guard let d = device else { throw LabError.noCamera }
        try await onQueue {
            try d.lockForConfiguration()
            let centre = CGPoint(x: 0.5, y: 0.5)
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = centre }
            if d.isFocusModeSupported(.autoFocus) { d.focusMode = .autoFocus }
            if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = centre }
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            d.unlockForConfiguration()
        }
        try await Task.sleep(nanoseconds: 2_000_000_000)          // let focus, exposure and WB settle
        return try await onQueue {
            try d.lockForConfiguration()
            if d.isFocusModeSupported(.locked) { d.focusMode = .locked }
            if d.isWhiteBalanceModeSupported(.locked) { d.whiteBalanceMode = .locked }
            let metered = d.exposureDuration.seconds * Double(d.iso / self.minISO)
            if d.isExposureModeSupported(.locked) { d.exposureMode = .locked }
            d.unlockForConfiguration()
            return metered
        }
    }

    /// Fixed shutter time and ISO; returns once the camera reports it applied.
    func setExposure(duration: Double, iso: Float) async throws {
        guard let d = device else { throw LabError.noCamera }
        let t = CMTime(seconds: duration, preferredTimescale: 1_000_000_000)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try d.lockForConfiguration()
                    d.setExposureModeCustom(duration: t, iso: iso) { _ in c.resume() }
                    d.unlockForConfiguration()
                } catch { c.resume(throwing: error) }
            }
        }
    }

    /// iOS auto exposure with an exposure bias, as Apparat shoots (focus and white balance stay locked).
    /// Waits for the exposure to settle; returns the shutter time and ISO iOS chose.
    func autoExpose(bias: Float) async throws -> (duration: Double, iso: Float) {
        guard let d = device else { throw LabError.noCamera }
        try await onQueue {
            try d.lockForConfiguration()
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            let b = max(d.minExposureTargetBias, min(d.maxExposureTargetBias, bias))
            d.setExposureTargetBias(b, completionHandler: nil)
            d.unlockForConfiguration()
        }
        try await Task.sleep(nanoseconds: 2_500_000_000)          // let iOS settle on it
        return try await onQueue { (d.exposureDuration.seconds, d.iso) }
    }

    /// Back to auto after a run.
    func unlock() {
        guard let d = device else { return }
        queue.async {
            guard (try? d.lockForConfiguration()) != nil else { return }
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            d.setExposureTargetBias(0, completionHandler: nil)
            d.unlockForConfiguration()
        }
    }

    /// One RAW frame (DNG data). ProRAW: the whole sensor, quality as in Apparat; sensor RAW: one frame.
    func captureRAW(proRAW: Bool, fast: Bool = false) async throws -> Data {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
            queue.async {
                let formats = self.photoOutput.availableRawPhotoPixelFormatTypes
                let format = proRAW
                    ? formats.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) })
                    : formats.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) })
                guard let format else { c.resume(throwing: LabError.noFormat(proRAW ? "ProRAW" : "sensor RAW")); return }
                let s = AVCapturePhotoSettings(rawPixelFormatType: format)
                if proRAW { s.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions }
                // ProRAW as Apparat shoots it: balanced (Apple merges frames and evens out the brightness);
                // "fast": speed, to see whether a single unmerged ProRAW frame follows the exposure.
                s.photoQualityPrioritization = proRAW && !fast ? .balanced : .speed
                s.flashMode = .off
                let id = s.uniqueID
                let delegate = RawDelegate { [weak self] result in
                    self?.queue.async { self?.inFlight[id] = nil }
                    c.resume(with: result)
                }
                self.inFlight[id] = delegate
                self.photoOutput.capturePhoto(with: s, delegate: delegate)
            }
        }
    }

    /// Flicker: a second of frames at 1/2000 s (fast enough to catch LED or fluorescent pulsing);
    /// returns the frame-to-frame spread of the centre's brightness ÷ its mean. Exposure back to auto after.
    func flickerTest() async -> Double? {
        guard let d = device else { return nil }
        let fast = 1.0 / 2000
        let iso = min(max(d.iso * Float(d.exposureDuration.seconds / fast), d.activeFormat.minISO), d.activeFormat.maxISO)
        do { try await setExposure(duration: fast, iso: iso) } catch { return nil }
        try? await Task.sleep(nanoseconds: 300_000_000)
        videoQueue.sync { flickerSamples = [] }
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        let samples: [Double] = videoQueue.sync { let s = flickerSamples ?? []; flickerSamples = nil; return s }
        _ = try? await onQueue {
            try d.lockForConfiguration()
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            d.unlockForConfiguration()
        }
        guard samples.count >= 10 else { return nil }
        let m = samples.reduce(0, +) / Double(samples.count)
        let v = samples.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(samples.count)
        return m > 1 ? v.squareRoot() / m : nil
    }

    private func onQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
            queue.async {
                do { c.resume(returning: try work()) } catch { c.resume(throwing: error) }
            }
        }
    }
}

private final class RawDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private var data: Data?
    private var error: Error?
    private let done: (Result<Data, Error>) -> Void
    init(done: @escaping (Result<Data, Error>) -> Void) { self.done = done }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { self.error = error; return }
        if photo.isRawPhoto { data = photo.fileDataRepresentation() }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let e = error ?? self.error { done(.failure(e)); return }
        if let data { done(.success(data)) } else { done(.failure(LabError.noData)) }
    }
}

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if flickerSamples != nil, let m = Self.centreMean(pb) { flickerSamples?.append(m) }
        let now = CACurrentMediaTime()
        guard now - lastFrame >= frameInterval, let cb = onFrame else { return }
        lastFrame = now
        cb(CIImage(cvPixelBuffer: pb))
    }

    /// Mean green (0…255) of the centre 40 % of a BGRA frame, sampled sparsely.
    private static func centreMean(_ pb: CVPixelBuffer) -> Double? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        let p = base.assumingMemoryBound(to: UInt8.self)
        var sum = 0, n = 0
        var y = h * 3 / 10
        while y < h * 7 / 10 {
            var x = w * 3 / 10
            while x < w * 7 / 10 { sum += Int(p[y * row + x * 4 + 1]); n += 1; x += 6 }
            y += 6
        }
        return n > 0 ? Double(sum) / Double(n) : nil
    }
}
