import AVFoundation
import UIKit
import CoreImage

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
    private let completion: (Result<UIImage?, Error>) -> Void

    private var dng: Data?
    private var rawMetadata: [String: Any] = [:]
    private var processed: Data?
    private var processedMetadata: [String: Any] = [:]
    private var captureError: Error?

    init(saveMode: SaveMode, options: DevelopOptions, developQueue: DispatchQueue,
         willCapture: @escaping () -> Void,
         developed: @escaping (UIImage?) -> Void,
         calibrate: ((CIImage) -> Void)? = nil,
         rawSaved: ((String, RawDeveloper.Output?) -> Void)? = nil,
         completion: @escaping (Result<UIImage?, Error>) -> Void) {
        self.calibrate = calibrate
        self.rawSaved = rawSaved
        self.saveMode = saveMode
        self.options = options
        self.developQueue = developQueue
        self.willCapture = willCapture
        self.developed = developed
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        willCapture()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { captureError = error; return }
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
        // Serial queue: one develop at a time keeps memory in check.
        developQueue.async {
            let result: RawDeveloper.Output?
            if saveMode == .rawOnly, let dng {
                result = RawDeveloper.develop(dng: dng, metadata: rawMetadata, options: options, thumbnailOnly: true)
            } else if options.look == .apple, let processed {
                result = RawDeveloper.developProcessed(processed, metadata: processedMetadata, options: options)
            } else if let dng {
                result = RawDeveloper.develop(dng: dng, metadata: rawMetadata, options: options, thumbnailOnly: false)
            } else {
                result = nil
            }
            developed(result?.thumbnail)          // thumbnail shows before Photos is done
            if let base = result?.base { calibrate?(base) }
            if saveMode != .rawOnly && result?.heic == nil {
                completion(.failure(CamError.developFailed))
                return
            }
            Task {
                do {
                    let id = try await PhotoSaver.save(dng: dng, graded: result?.heic, mode: saveMode)
                    if saveMode != .gradedOnly, let id { rawSaved?(id, result) }
                    completion(.success(nil))
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }
}
