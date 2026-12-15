import AVFoundation
import UIKit
import CoreImage
import ImageIO

/// Handles one shot: receives the DNG and/or Apple's processed photo, grades it, saves to Photos.
final class PhotoCaptureProcessor: NSObject, AVCapturePhotoCaptureDelegate {
    private let saveMode: SaveMode
    private let options: DevelopOptions
    private let developQueue: DispatchQueue
    private let willCapture: () -> Void
    private let developed: (UIImage?) -> Void
    private let calibrate: ((CIImage) -> Void)?
    /// Called with the new photo's identifier when a RAW was saved (to attach the look to it).
    private let rawSaved: ((String, RawDeveloper.Output?) -> Void)?
    /// Any save, RAW or not: the new photo's id.
    private let shotSaved: ((String) -> Void)?
    /// Calibration shots: Apple's processed photo of the same frame, and the RAW develop (before the
    /// look), for the RAW match of cameras without RAW (InputProfile).
    private let learnBridge: ((Data, CIImage) -> Void)?
    private let completion: (Result<UIImage?, Error>) -> Void
    /// The real sizes this shot is taken at (RAW, Apple's processed photo), as soon as they're known.
    var measured: ((CMVideoDimensions, CMVideoDimensions) -> Void)?

    private var dng: Data?
    private var rawMetadata: [String: Any] = [:]
    private var processed: Data?
    private var processedMetadata: [String: Any] = [:]
    private var captureError: Error?
    private var flashLogged = false

    init(saveMode: SaveMode, options: DevelopOptions, developQueue: DispatchQueue,
         willCapture: @escaping () -> Void,
         developed: @escaping (UIImage?) -> Void,
         calibrate: ((CIImage) -> Void)? = nil,
         rawSaved: ((String, RawDeveloper.Output?) -> Void)? = nil,
         learnBridge: ((Data, CIImage) -> Void)? = nil,
         shotSaved: ((String) -> Void)? = nil,
         completion: @escaping (Result<UIImage?, Error>) -> Void) {
        self.calibrate = calibrate
        self.rawSaved = rawSaved
        self.shotSaved = shotSaved
        self.learnBridge = learnBridge
        self.saveMode = saveMode
        self.options = options
        self.developQueue = developQueue
        self.willCapture = willCapture
        self.developed = developed
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willBeginCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        measured?(resolvedSettings.rawPhotoDimensions, resolvedSettings.photoDimensions)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        willCapture()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { captureError = error; return }
        if !flashLogged { flashLogged = true; FlashLog.shot(photo) }
        if photo.isRawPhoto {
            dng = photo.fileDataRepresentation()
            rawMetadata = photo.metadata
        } else {
            processed = photo.fileDataRepresentation()
            processedMetadata = photo.metadata
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let e = error ?? captureError { completion(.failure(e)); return }
        guard dng != nil || processed != nil else { completion(.failure(CamError.noRawData)); return }

        let saveMode = saveMode, options = options
        let dng = dng, rawMetadata = rawMetadata, processed = processed, processedMetadata = processedMetadata
        let developed = developed, completion = completion, calibrate = calibrate, rawSaved = rawSaved
        let shotSaved = shotSaved
        let learnBridge = learnBridge
        // Serial queue: one develop at a time keeps memory in check.
        developQueue.async {
            let result: RawDeveloper.Output?
            if saveMode == .rawOnly, let dng {
                result = RawDeveloper.develop(dng: dng, metadata: rawMetadata, options: options, thumbnailOnly: true)
            } else if options.look == .apple || dng == nil, let processed {   // Apple look, or no RAW
                result = RawDeveloper.developProcessed(processed, metadata: processedMetadata, options: options)
            } else if let dng {
                result = RawDeveloper.develop(dng: dng, metadata: rawMetadata, options: options, thumbnailOnly: false)
            } else {
                result = nil
            }
            developed(result?.thumbnail)          // thumbnail shows before Photos is done
            if let base = result?.base { calibrate?(base) }
            if options.look != .apple, dng != nil, let processed, let base = result?.base {
                learnBridge?(processed, base)
            }
            if saveMode != .rawOnly && result?.heic == nil {
                completion(.failure(CamError.developFailed))
                return
            }
            Task {
                do {
                    let id = try await PhotoSaver.save(dng: dng, graded: result?.heic, mode: saveMode)
                    if saveMode != .gradedOnly, let id { rawSaved?(id, result) }
                    if let id { shotSaved?(id) }
                    completion(.success(nil))
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }
}

/// Debug log line for a shot taken with the flash on: whether it fired, and the ISO / shutter the
/// photo actually got (Debug › match-log.txt). With the "flash asked" line before it, this shows
/// whether iOS changed the exposure for the flash.
enum FlashLog {
    static func shot(_ photo: AVCapturePhoto) {
        let r = photo.resolvedSettings
        guard r.isFlashEnabled else { return }
        let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.intValue ?? 0
        let t = (exif[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue ?? 0
        let shutter = t > 0 ? (t < 1 ? "1/\(Int((1 / t).rounded()))" : String(format: "%.1f", t)) : "?"
        let flashTag = (exif[kCGImagePropertyExifFlash as String] as? NSNumber)?.intValue ?? -1
        let line = "flash fired · shot: ISO \(iso) \(shutter) s · EXIF flash \(flashTag)"
        DispatchQueue.global(qos: .utility).async { MatchDebug.log(line) }
    }
}
