import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

/// Owns the capture session, manual controls, live LUT preview and RAW capture.
/// @Published properties are only touched on the main thread; everything that
/// talks to AVCaptureDevice runs on `sessionQueue`.
final class CameraController: NSObject, ObservableObject {

    // MARK: - Published UI state (main thread)

    @Published private(set) var lenses: [Lens] = []
    @Published private(set) var currentLensID: String?
    @Published private(set) var isoRange: ClosedRange<Float> = 25...6400
    @Published private(set) var shutterRange: ClosedRange<Double> = (1.0 / 8000)...1
    @Published private(set) var evRange: ClosedRange<Float> = -3...3

    @Published private(set) var isoAuto = true
    @Published private(set) var shutterAuto = true
    @Published private(set) var wbAuto = true
    @Published private(set) var focusAuto = true
    /// Face detection (settings menu, Shai, 2026-12-14): a face anywhere in the frame drives focus and
    /// exposure; a tap still sets the spot. On by default (it was iOS's own default before).
    @Published var faceDetection: Bool = UserDefaults.standard.object(forKey: "faceDetection") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(faceDetection, forKey: "faceDetection")
            let on = faceDetection
            sessionQueue.async { self.applyFaceDetection(on) }
        }
    }
    /// Where the face that focus follows sits, in portrait image coords (0...1, top-left); nil = no face
    /// in charge (none found, a tap chose the spot, or Face detection off). The focus square follows it.
    @Published private(set) var facePoint: CGPoint?
    /// ISO / shutter / WB frozen with the dial's lock (Shai, 2026-12-22): manual at the value auto was on.
    /// Moving the dial makes it a plain manual setting; the lock again (or AUTO) goes back to auto.
    @Published private(set) var locked: Set<Param> = []
    /// WB lock: the exact gains auto WB was on (its tint too, which the kelvin dial can't hold).
    private var wbLockGains: [Float]?
    @Published private(set) var iso: Float = 100
    @Published private(set) var shutter: Double = 1.0 / 125
    @Published private(set) var temperature: Float = 5500
    @Published private(set) var lensPosition: Float = 0.5
    @Published private(set) var evBias: Float = 0
    /// Metered exposure vs. target, in stops (+ = brighter than target).
    @Published private(set) var meterOffset: Float = 0

    /// ProRAW is the default; existing installs are moved back to it once.
    private static func initialRawMode() -> RawMode {
        let d = UserDefaults.standard
        if !d.bool(forKey: "rawModeResetV2") {
            d.set(true, forKey: "rawModeResetV2")
            d.set(RawMode.proRAW.rawValue, forKey: "rawMode")
        }
        return RawMode(rawValue: d.string(forKey: "rawMode") ?? "") ?? .proRAW
    }
    @Published var rawMode: RawMode = CameraController.initialRawMode() {
        didSet {
            UserDefaults.standard.set(rawMode.rawValue, forKey: "rawMode")
            reconfigureRaw()
            refreshMatch()
        }
    }
    @Published var saveMode: SaveMode = SaveMode(rawValue: UserDefaults.standard.string(forKey: "saveMode") ?? "") ?? .rawPlusGraded {
        didSet {
            UserDefaults.standard.set(saveMode.rawValue, forKey: "saveMode")
        }
    }
    /// One develop: Apple's own RAW rendering (what Lightroom shows for a ProRAW DNG by default).
    /// Contrast / flatness will become a setup control.
    @Published var baseLook: BaseLook = .natural
    /// Shots the current preview match has learned from.
    @Published private(set) var matchShots = 0
    /// Shots the RAW match (Apple's processed photo → the sensor-RAW develop, for cameras without RAW)
    /// has learned from, for the current base look.
    @Published private(set) var bridgeShots = 0

    /// Multiple exposure: number of frames (1 = off), seconds between them, how they're combined.
    @Published var multiCount: Int = max(1, min(5, UserDefaults.standard.integer(forKey: "multiCount"))) {
        didSet { UserDefaults.standard.set(multiCount, forKey: "multiCount") }
    }
    /// Seconds between frames, or `freeInterval`: one shutter press per frame, at the user's pace.
    /// (A new key: the old interval list is gone, so everyone starts fresh.)
    @Published var multiInterval: Double = {
        let v = UserDefaults.standard.double(forKey: "multiPace")
        return CameraController.multiIntervals.contains(v) ? v : 0.5
    }() {
        didSet { UserDefaults.standard.set(multiInterval, forKey: "multiPace") }
    }
    static let freeInterval: Double = -1
    static let multiIntervals: [Double] = [0.2, 0.5, 1.0, freeInterval]
    var multiIsFree: Bool { multiInterval == Self.freeInterval }
    /// FREE multiple exposure in progress: frames taken so far (0 = no run) and how many it takes.
    @Published private(set) var freeTaken = 0
    @Published private(set) var freeCount = 0
    /// main: the run the counter shows.
    private var freeShown: ObjectIdentifier?
    @Published var multiBlend: MultiBlend = MultiBlend(rawValue: UserDefaults.standard.string(forKey: "multiBlend") ?? "") ?? .average {
        didSet { UserDefaults.standard.set(multiBlend.rawValue, forKey: "multiBlend") }
    }
    @Published var heicSize: HeicSize = HeicSize(rawValue: UserDefaults.standard.string(forKey: "heicSize") ?? "") ?? .mp24 {
        didSet { UserDefaults.standard.set(heicSize.rawValue, forKey: "heicSize") }
    }
    @Published private(set) var isFront = false
    /// Flash: ON / OFF only (never AUTO), remembered across launches. Never on the selfie camera.
    /// Read at each press, so in MULTI FREE it can change from shot to shot.
    /// Off when the app comes back after 3+ minutes away, also when iOS closed it meanwhile.
    @Published var flashOn: Bool = {
        let d = UserDefaults.standard
        guard d.bool(forKey: "flashOn") else { return false }
        if let left = d.object(forKey: "leftAt") as? Date, Date().timeIntervalSince(left) >= 180 {
            d.set(false, forKey: "flashOn")
            return false
        }
        return true
    }() {
        didSet { UserDefaults.standard.set(flashOn, forKey: "flashOn") }
    }
    /// True while the lens is still hunting after a tap or a scene change.
    @Published private(set) var isFocusing = false

    @Published private(set) var proRAWSupported = true
    /// What the selected camera really delivers (megapixels per format), for the labels.
    @Published private(set) var resolution = CaptureResolution()
    /// sessionQueue: sizes real shots came out at, per camera and format — they win over what the
    /// hardware reports up front, so a label is never more than one shot away from the truth.
    private var measuredMP: [String: Double] =
        (UserDefaults.standard.dictionary(forKey: "measuredMP") as? [String: Double]) ?? [:]
    /// Whether this iPhone can shoot ProRAW at all (checked once with the main camera).
    private var phoneHasProRAW: Bool?
    @Published private(set) var processingCount = 0
    @Published private(set) var lastThumbnail: UIImage?
    /// The library's newest photo was deleted (Shai, 2026-12-16): drop the thumbnail of the last shot, so the
    /// viewfinder shows the newest photo still there.
    func clearThumbnail() { lastThumbnail = nil; lastShotID = nil }
    /// The photo behind `lastThumbnail` once it's saved, so the thumbnail can follow that photo's delete.
    @Published private(set) var lastShotID: String?
    @Published private(set) var shutterBlink = false
    @Published var errorMessage: String?
    /// Developer › ProRAW calibration (Shai, 2026-12-18): while on, one shutter press shoots the same scene
    /// in ProRAW, then in sensor RAW (both saved), and the pair teaches the ProRAW → sensor RAW
    /// translation. Off at every launch.
    @Published var pairCalibration = false
    /// Pairs the ProRAW translation has learned on this phone.
    @Published private(set) var translationPairs = ProRAWTranslation.shared.pairCount
    /// Developer switch: apply the translation to ProRAW (for comparing).
    @Published var proRAWTranslationOn = ProRAWTranslation.shared.enabled {
        didSet { ProRAWTranslation.shared.enabled = proRAWTranslationOn }
    }
    /// main: a calibration pair is being shot.
    private var pairInFlight = false
    /// Luminance histogram of the graded preview, 0...1 per bin.
    @Published private(set) var histogram: [Float] = []

    let renderer = PreviewRenderer()

    // videoQueue only: histogram sampling
    private var frameCount = 0
    private let histogramFilter = CIFilter.areaHistogram()
    private let histogramContext = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    // MARK: - Session internals (sessionQueue)

    private struct ManualState: Equatable {
        var isoAuto = true, shutterAuto = true, wbAuto = true, focusAuto = true
        var iso: Float = 100
        var shutter: Double = 1.0 / 125
        var temperature: Float = 5500
        var lensPosition: Float = 0.5
        var evBias: Float = 0
        var wbGains: [Float]? = nil
    }

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "shaicam.session")
    private let videoQueue = DispatchQueue(label: "shaicam.video", qos: .userInteractive)
    private let developQueue = DispatchQueue(label: "shaicam.develop", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let metadataOutput = AVCaptureMetadataOutput()

    // sessionQueue: focus spot state (Shai, 2026-12-15)
    /// Face detection as the session sees it.
    private var facesOn = true
    /// A tap chose the spot: faces leave focus alone until the next lens switch.
    private var tapChoseSpot = false
    /// The spot focus and exposure are on now (sensor coords), nil = the centre.
    private var focusSpot: CGPoint?
    /// The face focus is following (sensor coords) and when a face was last seen.
    private var followedFace: CGPoint?
    private var lastFaceSeen = Date.distantPast

    private var configured = false
    private var devices: [String: AVCaptureDevice] = [:]
    private var frontDevice: AVCaptureDevice?
    private var lensTable: [String: Lens] = [:]
    private var currentZoom: CGFloat = 1
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var portraitAngle: [String: CGFloat] = [:]
    private var deviceIsPortrait = true
    private var device: AVCaptureDevice?
    private var input: AVCaptureDeviceInput?
    private var manual = ManualState()
    private var sessionRawMode: RawMode = .proRAW
    private var inFlight: [Int64: PhotoCaptureProcessor] = [:]

    // videoQueue only
    private var lookRecipe = EditRecipe()
    private var lookApplier: LUTApplier?
    private var matchApplier: LUTApplier?
    /// videoQueue: receives small matched frames while the LUT strip is open.
    private var stripSink: ((CIImage) -> Void)?
    func setLUTStripSink(_ sink: ((CIImage) -> Void)?) { videoQueue.async { self.stripSink = sink } }
    private var lastFrame: CIImage?
    private var previewCrop: CGFloat = 1

    // matchQueue only
    private let matchQueue = DispatchQueue(label: "shaicam.match", qos: .utility)
    private var matchers: [String: PreviewMatcher] = [:]
    private var bridges: [String: InputProfile] = [:]
    /// sessionQueue: RAW shots since the last calibration companion; the camera the last
    /// "no RAW" notice was shown for.
    private var shotsSinceBridge = 0
    private var noRawNoticeFor: String?
    /// sessionQueue: the multiple exposure being shot (one at a time), and the auto-exposure hold during it.
    private var multiInFlight: MultiExposureCollector?
    /// sessionQueue: the FREE multiple exposure being shot.
    private var freeRun: FreeMultiRun?
    /// sessionQueue: ended runs still waiting for frames or their develop. The photo output only holds
    /// its delegate weakly, so without this a run vanished with its last frame in flight.
    private var freeEnding: [ObjectIdentifier: FreeMultiRun] = [:]
    private var bursting = false

    /// main: crop factor of the selected lens (2 for 48 mm).
    private var currentZoomForUI: CGFloat {
        guard !isFront, let id = currentLensID else { return 1 }
        return lenses.first(where: { $0.id == id })?.zoom ?? 1
    }

    // main only
    private var lastBackLensID: String?
    private var grade: Grade?
    private var look = EditRecipe()
    /// Called (main thread) with a new photo's identifier and the look it was shot with, when a RAW was saved.
    var onRawSaved: ((String, EditRecipe, Data?) -> Void)?
    /// Every saved shot: its id and how it was shot (source, look).
    var onShotSaved: ((String, ShotInfo) -> Void)?
    private var captureAngle: CGFloat = 90
    private var pollTimer: Timer?

    /// Longest shutter the semi-auto loop will choose on its own (keeps the preview usable).
    private let autoShutterLimit: Double = 1.0 / 8

    override init() {
        super.init()
        sessionRawMode = rawMode
        refreshMatch()
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        NotificationCenter.default.addObserver(self, selector: #selector(orientationChanged),
                                               name: UIDevice.orientationDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(subjectAreaChanged),
                                               name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
        // Leaving the app drops a FREE multiple exposure in progress (no moment to ask).
        NotificationCenter.default.addObserver(self, selector: #selector(appLeft),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    @objc private func appLeft() { stopFree(keep: false) }

    // MARK: - Start

    func start() async {
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            await MainActor.run { self.errorMessage = "Camera access denied. Allow it in Settings › Apparat." }
            return
        }
        sessionQueue.async { [self] in
            if !configured { configureSession() }
            if !session.isRunning { session.startRunning() }
            DispatchQueue.main.async { self.startPolling() }
        }
    }

    /// Stop the camera while the gallery / editor is open: frees the GPU and saves battery.
    func pause() {
        pollTimer?.invalidate()
        pollTimer = nil
        sessionQueue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    private func configureSession() {
        session.beginConfiguration()
        session.sessionPreset = .photo

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .back)
        let found = discovery.devices
        guard let wide = found.first(where: { $0.deviceType == .builtInWideAngleCamera }) ?? found.first else {
            session.commitConfiguration()
            DispatchQueue.main.async { self.errorMessage = CamError.noCamera.localizedDescription }
            return
        }
        devices = Dictionary(uniqueKeysWithValues: found.map { ($0.uniqueID, $0) })
        frontDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)

        attach(wide)
        setupRotation(for: wide)

        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        if session.canAddOutput(videoOutput) {
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            session.addOutput(videoOutput)
        }
        if session.canAddOutput(metadataOutput) {
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: sessionQueue)
        }
        configureMetadata()
        configurePhotoOutput()
        configureVideoConnection()
        session.commitConfiguration()
        configured = true
        publishResolution()

        // Lens row in 35 mm equivalents: 13 · 24 · 48/35 (crops of the main camera, one button) · 100 · 200 (2× crop of the tele).
        let wideFOV = Double(wide.activeFormat.videoFieldOfView)
        var lensList: [Lens] = []
        for d in found {
            let fov = Double(d.activeFormat.videoFieldOfView)
            let rel = tan(wideFOV * .pi / 360) / tan(fov * .pi / 360)
            let focal: Int
            switch d.deviceType {
            case .builtInUltraWideCamera: focal = 13
            case .builtInWideAngleCamera: focal = 24
            default: focal = Int((24 * rel / 5).rounded() * 5)      // tele → 100
            }
            lensList.append(Lens(id: "\(d.uniqueID)@1", deviceID: d.uniqueID, zoom: 1, focal: focal,
                                 slot: "\(d.uniqueID)@1"))
            // 48 mm and 35 mm: centre crops of the 48 MP main camera, sharing one button (tap again to switch).
            if d.deviceType == .builtInWideAngleCamera, d.activeFormat.videoMaxZoomFactor >= 2, Self.has48MP(d) {
                let slot = "\(d.uniqueID)@crop"
                lensList.append(Lens(id: "\(d.uniqueID)@2", deviceID: d.uniqueID, zoom: 2, focal: 48, slot: slot))
                lensList.append(Lens(id: "\(d.uniqueID)@35", deviceID: d.uniqueID, zoom: 35.0 / 24.0, focal: 35,
                                     slot: slot))
            }
            // MACRO (Shai, 2026-12-14): like Apple's — the ultra-wide cropped to the 24 mm view (≈1.85×),
            // focusing close. Only where the ultra-wide has autofocus (13 Pro and later).
            if d.deviceType == .builtInUltraWideCamera, d.isFocusModeSupported(.continuousAutoFocus),
               d.minimumFocusDistance > 0, d.minimumFocusDistance < 60, rel > 0 {
                let crop = min(1 / rel, d.activeFormat.videoMaxZoomFactor)
                lensList.append(Lens(id: "\(d.uniqueID)@macro", deviceID: d.uniqueID, zoom: crop, focal: 24,
                                     slot: "\(d.uniqueID)@macro", macro: true))
            }
            // 200 mm: the centre 12 MP of the 48 MP telephoto (what the Camera app calls 8×).
            if d.deviceType == .builtInTelephotoCamera, d.activeFormat.videoMaxZoomFactor >= 2, Self.has48MP(d) {
                lensList.append(Lens(id: "\(d.uniqueID)@2", deviceID: d.uniqueID, zoom: 2, focal: focal * 2,
                                     slot: "\(d.uniqueID)@2"))
            }
        }
        lensList.sort { ($0.macro ? 0 : $0.focal) < ($1.macro ? 0 : $1.focal) }   // MACRO first
        lensTable = Dictionary(uniqueKeysWithValues: lensList.map { ($0.id, $0) })
        let startID = "\(wide.uniqueID)@1"

        publishDeviceRanges()
        DispatchQueue.main.async {
            self.lenses = lensList
            self.currentLensID = startID
            self.lastBackLensID = startID
        }
        applyManual(force: true)
    }

    /// A 2× crop only makes sense on a 48 MP sensor (12 MP left); on 12 MP sensors it would be 3 MP.
    private static func has48MP(_ d: AVCaptureDevice) -> Bool {
        let widest = d.formats.flatMap { $0.supportedMaxPhotoDimensions }.map { Int($0.width) }.max() ?? 0
        return widest >= 7000
    }

    private func attach(_ newDevice: AVCaptureDevice) {
        if let input { session.removeInput(input) }
        do {
            let newInput = try AVCaptureDeviceInput(device: newDevice)
            if session.canAddInput(newInput) {
                session.addInput(newInput)
                input = newInput
                device = newDevice
                let faces = UserDefaults.standard.object(forKey: "faceDetection") as? Bool ?? true
                applyFaceDetection(faces)
            }
        } catch {
            DispatchQueue.main.async { self.errorMessage = error.localizedDescription }
        }
    }

    private func configurePhotoOutput() {
        photoOutput.maxPhotoQualityPrioritization = .balanced
        // Shutter lag (Shai, 2026-12-15): take the photo from frames buffered just before the press, and
        // let the next shot start while the last one is still processing, wherever the phone allows.
        if photoOutput.isZeroShutterLagSupported { photoOutput.isZeroShutterLagEnabled = true }
        if photoOutput.isResponsiveCaptureSupported { photoOutput.isResponsiveCaptureEnabled = true }
        let pro = photoOutput.isAppleProRAWSupported
        photoOutput.isAppleProRAWEnabled = pro && sessionRawMode == .proRAW
        if let d = device,
           let best = d.activeFormat.supportedMaxPhotoDimensions.max(by: {
               Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
           }) {
            photoOutput.maxPhotoDimensions = best   // 48 MP where available
        }
        let zsl = photoOutput.isZeroShutterLagSupported ? (photoOutput.isZeroShutterLagEnabled ? "on" : "off") : "not supported"
        let responsive = photoOutput.isResponsiveCaptureSupported ? (photoOutput.isResponsiveCaptureEnabled ? "on" : "off") : "not supported"
        MatchDebug.log("shutter: zero lag \(zsl) · responsive \(responsive) · \(sessionRawMode == .proRAW ? "ProRAW" : "sensor RAW")")
        if phoneHasProRAW == nil {
            phoneHasProRAW = pro
            // Phones without ProRAW (non-Pro iPhones) start in sensor RAW and never offer ProRAW.
            DispatchQueue.main.async {
                self.proRAWSupported = pro
                if !pro && self.rawMode == .proRAW { self.rawMode = .bayer }
            }
        }
    }

    private func configureVideoConnection() {
        guard let c = videoOutput.connection(with: .video) else { return }
        // Portrait angle as the rotation coordinator reports it for THIS camera
        // (the 17 Pro's selfie sensor is mounted differently from the back cameras).
        let angle = device.flatMap { portraitAngle[$0.uniqueID] } ?? 90
        if c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
        if c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = device?.position == .front                   // selfie preview mirrors
        }
    }

    private func publishDeviceRanges() {
        guard let d = device else { return }
        let fmt = d.activeFormat
        let iso = fmt.minISO...max(fmt.maxISO, fmt.minISO + 1)
        let minDur = fmt.minExposureDuration.seconds
        let maxDur = max(min(fmt.maxExposureDuration.seconds, 1.0), minDur * 2)
        let ev = d.minExposureTargetBias...d.maxExposureTargetBias
        DispatchQueue.main.async {
            self.isoRange = iso
            self.shutterRange = minDur...maxDur
            self.evRange = max(ev.lowerBound, -3)...min(ev.upperBound, 3)
        }
    }

    private func reconfigureRaw() {
        let mode = rawMode
        sessionQueue.async { [self] in
            sessionRawMode = mode
            guard configured else { return }
            session.beginConfiguration()
            configurePhotoOutput()
            session.commitConfiguration()
            publishResolution()
        }
    }

    // MARK: - Rotation

    /// sessionQueue
    private func setupRotation(for d: AVCaptureDevice) {
        rotationObservation = nil
        let rc = AVCaptureDevice.RotationCoordinator(device: d, previewLayer: nil)
        rotationCoordinator = rc
        let id = d.uniqueID
        rotationObservation = rc.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] rc, _ in
            let angle = rc.videoRotationAngleForHorizonLevelCapture
            self?.sessionQueue.async { self?.rotationUpdated(angle, deviceID: id) }
        }
    }

    /// sessionQueue: each camera's upright angle, as the rotation coordinator reports it while the phone
    /// is upright. It's a property of how that sensor is mounted (the 17 Pro's selfie sensor differs from
    /// the back cameras), so it's learned once per camera and then kept — later reports while the phone
    /// is being turned sideways can never flip the (portrait-locked) viewfinder.
    private func rotationUpdated(_ angle: CGFloat, deviceID: String) {
        guard device?.uniqueID == deviceID, deviceIsPortrait, portraitAngle[deviceID] == nil else { return }
        portraitAngle[deviceID] = angle
        configureVideoConnection()
    }

    // MARK: - Lenses

    /// The lens-row button for a slot: tapping the selected lens switches to the next one in its slot
    /// (48 ↔ 35); tapping another slot goes to the lens last used there.
    func tapLensSlot(_ slot: String) {
        let inSlot = lenses.filter { $0.slot == slot }
        guard !inSlot.isEmpty else { return }
        if !isFront, let cur = inSlot.firstIndex(where: { $0.id == currentLensID }) {
            guard inSlot.count > 1 else { return }
            selectLens(inSlot[(cur + 1) % inSlot.count].id)
        } else {
            let remembered = UserDefaults.standard.string(forKey: "lensInSlot.\(slotKind(slot))")
            selectLens((inSlot.first(where: { $0.id == remembered }) ?? Self.slotDefault(inSlot)).id)
        }
    }

    /// The lens a slot's button shows: the selected one, else the one last used there.
    func lensShown(inSlot slot: String) -> Lens? {
        let inSlot = lenses.filter { $0.slot == slot }
        if !isFront, let cur = inSlot.first(where: { $0.id == currentLensID }) { return cur }
        let remembered = UserDefaults.standard.string(forKey: "lensInSlot.\(slotKind(slot))")
        return inSlot.first(where: { $0.id == remembered }) ?? (inSlot.isEmpty ? nil : Self.slotDefault(inSlot))
    }

    /// A slot starts on its longest focal length (48 before 35).
    private static func slotDefault(_ inSlot: [Lens]) -> Lens {
        inSlot.max(by: { $0.focal < $1.focal })!
    }

    /// Slot names without the camera's ID (device IDs can change between installs).
    private func slotKind(_ slot: String) -> String { slot.components(separatedBy: "@").last ?? slot }

    func selectLens(_ id: String) {
        guard id != currentLensID || isFront else { return }
        if let lens = lenses.first(where: { $0.id == id }) {
            UserDefaults.standard.set(id, forKey: "lensInSlot.\(slotKind(lens.slot))")
        }
        currentLensID = id
        lastBackLensID = id
        if isFront { isFront = false; refreshMatch() }
        sessionQueue.async { [self] in
            guard let lens = lensTable[id], let d = devices[lens.deviceID] else { return }
            switchTo(d, zoom: lens.zoom)
            focusOnCentre()                                    // a new lens starts on the centre
            // MACRO: autofocus prefers close distances, so it doesn't wander to the background.
            if d.isAutoFocusRangeRestrictionSupported, (try? d.lockForConfiguration()) != nil {
                d.autoFocusRangeRestriction = lens.macro ? .near : .none
                d.unlockForConfiguration()
            }
        }
    }

    /// Flip between the selfie camera and the last back lens.
    func toggleFront() {
        if isFront {
            if let id = lastBackLensID { selectLens(id) }
            return
        }
        isFront = true
        refreshMatch()
        sessionQueue.async { [self] in
            guard let d = frontDevice else {
                DispatchQueue.main.async { self.isFront = false; self.errorMessage = "No front camera found." }
                return
            }
            switchTo(d, zoom: 1)
            focusOnCentre()
        }
    }

    /// sessionQueue: swap the camera (if needed) and set its crop.
    private func switchTo(_ d: AVCaptureDevice, zoom: CGFloat) {
        if d.uniqueID != device?.uniqueID {
            session.beginConfiguration()
            attach(d)
            setupRotation(for: d)
            configurePhotoOutput()
            configureVideoConnection()
            configureMetadata()
            session.commitConfiguration()
            configureMetadata()          // again once committed: the new camera's face type is available now
            publishDeviceRanges()
            applyManual(force: true)
        }
        // The crop (48 mm) is done by ShaiCam itself, on the preview and on the developed RAW,
        // so the DNG always keeps the full sensor and the result is predictable.
        currentZoom = zoom
        videoQueue.async { self.previewCrop = zoom }
        publishResolution()
    }

    // MARK: - Resolution (what the labels say)

    private static func megapixels(_ d: CMVideoDimensions) -> Double {
        Double(d.width) * Double(d.height) / 1_000_000
    }

    /// The main (24 mm) camera's whole sensor, read once from the hardware: its largest photo size is what
    /// ProRAW gives, its smallest (default) what sensor RAW gives. For the source menu only.
    private static let mainCameraMP: (pro: Double, sensor: Double) = {
        guard let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            return (12, 12)
        }
        let sizes = wide.activeFormat.supportedMaxPhotoDimensions.map(megapixels)
        let bigOnAnyFormat = wide.formats.flatMap { $0.supportedMaxPhotoDimensions }.map(megapixels).max()
        return (max(sizes.max() ?? 12, bigOnAnyFormat ?? 12), sizes.min() ?? 12)
    }()

    /// sessionQueue: read what the selected camera can really do, from the hardware (never the model name).
    private func publishResolution() {
        guard let d = device else { return }
        let id = d.uniqueID
        let largest = Self.megapixels(photoOutput.maxPhotoDimensions)
        let smallest = d.activeFormat.supportedMaxPhotoDimensions.map(Self.megapixels).min() ?? largest
        let hasPro = photoOutput.isAppleProRAWSupported
        // With ProRAW switched on the output only lists ProRAW formats; sensor RAW comes with ProRAW.
        let hasBayer = photoOutput.availableRawPhotoPixelFormatTypes.contains(where: {
            AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
        }) || (hasPro && photoOutput.isAppleProRAWEnabled)
        // From the hardware only: ProRAW is always taken at the largest size, sensor RAW at the camera's
        // default (smallest), Apple's photo at the largest. No remembered shot sizes: a 12 MP HEIC-only shot
        // once made a 48 MP camera look like a 12 MP one (and then capped its HEIC sizes at 12).
        _ = id
        let res = CaptureResolution(
            proRAW: hasPro ? largest : nil,
            sensorRAW: hasBayer ? smallest : nil,
            processed: largest,
            zoom: Double(currentZoom),
            sourceProRAW: Self.mainCameraMP.pro,
            sourceSensorRAW: Self.mainCameraMP.sensor)
        DispatchQueue.main.async { if self.resolution != res { self.resolution = res } }
    }

    /// sessionQueue: remember the size a shot really came out at.
    private func recordMeasured(deviceID: String, rawMode: RawMode?, raw: CMVideoDimensions,
                                processed: CMVideoDimensions, processedIsFull: Bool) {
        var changed = false
        func put(_ key: String, _ dims: CMVideoDimensions) {
            guard dims.width > 0, dims.height > 0 else { return }
            let mp = Self.megapixels(dims)
            if measuredMP[key] != mp { measuredMP[key] = mp; changed = true }
        }
        if let rawMode { put("\(deviceID)|\(rawMode.rawValue)", raw) }
        if processedIsFull { put("\(deviceID)|processed", processed) }
        guard changed else { return }
        UserDefaults.standard.set(measuredMP, forKey: "measuredMP")
        if device?.uniqueID == deviceID { publishResolution() }
    }

    // MARK: - Manual controls (called from UI)

    func isAuto(_ p: Param) -> Bool {
        switch p {
        case .iso: isoAuto
        case .shutter: shutterAuto
        case .wb: wbAuto
        case .focus: focusAuto
        case .ev: evBias == 0
        }
    }

    func setAuto(_ p: Param) {
        locked.remove(p)
        if p == .wb { wbLockGains = nil }
        switch p {
        case .iso: isoAuto = true
        case .shutter: shutterAuto = true
        case .wb: wbAuto = true
        case .focus: focusAuto = true
        case .ev: evBias = 0
        }
        pushState()
    }

    func setManual(_ p: Param, value: Double) {
        locked.remove(p)                                 // a dial move: plain manual from here
        if p == .wb { wbLockGains = nil }
        switch p {
        case .iso: iso = Float(value).clamped(to: isoRange); isoAuto = false
        case .shutter: shutter = value.clamped(to: shutterRange); shutterAuto = false
        case .wb: temperature = Float(value).clamped(to: 2000...10000); wbAuto = false
        case .focus: lensPosition = Float(value).clamped(to: 0...1); focusAuto = false
        case .ev: evBias = Float(value).clamped(to: evRange)
        }
        pushState()
    }

    /// The dial's lock: auto → frozen at the current value; frozen or manual → auto.
    func toggleLock(_ p: Param) {
        guard p == .iso || p == .shutter || p == .wb else { return }
        if !isAuto(p) { setAuto(p); return }
        switch p {
        case .iso: setManual(.iso, value: Double(iso))
        case .shutter: setManual(.shutter, value: shutter)
        default:
            setManual(.wb, value: Double(temperature))
            sessionQueue.async { [self] in
                guard let d = device else { return }
                let g = d.deviceWhiteBalanceGains
                DispatchQueue.main.async {
                    guard !self.wbAuto else { return }
                    self.wbLockGains = [g.redGain, g.greenGain, g.blueGain]
                    self.pushState()
                }
            }
        }
        locked.insert(p)
    }

    /// One click = 1/3 stop (ISO, shutter, EV), 100 K (WB), 0.01 (focus).
    func step(_ p: Param, _ direction: Int) {
        let third = pow(2.0, Double(direction) / 3)
        switch p {
        case .iso: setManual(.iso, value: Double(iso) * third)
        case .shutter: setManual(.shutter, value: shutter * third)
        case .wb: setManual(.wb, value: Double(temperature) + Double(direction) * 100)
        case .focus: setManual(.focus, value: Double(lensPosition) + Double(direction) * 0.01)
        case .ev: setManual(.ev, value: Double(evBias) + Double(direction) / 3)
        }
    }

    /// 0...1 slider position (log scale for ISO and shutter).
    func normalized(_ p: Param) -> Double {
        switch p {
        case .iso:
            let lo = Double(isoRange.lowerBound), hi = Double(isoRange.upperBound)
            return (log(Double(iso) / lo) / log(hi / lo)).clamped(to: 0...1)
        case .shutter:
            let lo = shutterRange.lowerBound, hi = shutterRange.upperBound
            return (log(shutter / lo) / log(hi / lo)).clamped(to: 0...1)
        case .wb: return (Double(temperature) - 2000) / 8000
        case .focus: return Double(lensPosition)
        case .ev:
            let lo = Double(evRange.lowerBound), hi = Double(evRange.upperBound)
            return (Double(evBias) - lo) / (hi - lo)
        }
    }

    func setNormalized(_ p: Param, _ t: Double) {
        switch p {
        case .iso:
            let lo = Double(isoRange.lowerBound), hi = Double(isoRange.upperBound)
            setManual(.iso, value: lo * pow(hi / lo, t))
        case .shutter:
            let lo = shutterRange.lowerBound, hi = shutterRange.upperBound
            setManual(.shutter, value: lo * pow(hi / lo, t))
        case .wb: setManual(.wb, value: 2000 + t * 8000)
        case .focus: setManual(.focus, value: t)
        case .ev:
            let lo = Double(evRange.lowerBound), hi = Double(evRange.upperBound)
            let raw = lo + t * (hi - lo)
            setManual(.ev, value: (raw * 3).rounded() / 3)   // snap to 1/3 stops
        }
    }

    func valueLabel(_ p: Param) -> String {
        switch p {
        case .iso: return "\(Int(iso.rounded()))"
        case .shutter: return Self.shutterText(shutter)
        case .wb: return "\(Int((temperature / 50).rounded()) * 50)K"
        case .focus: return focusAuto ? "AF" : String(format: "%.2f", lensPosition)
        case .ev: return String(format: "%+.1f", evBias)
        }
    }

    static func shutterText(_ s: Double) -> String {
        if s >= 0.25 { return String(format: "%.1f\"", s) }
        return "1/\(Int((1 / s).rounded()))"
    }

    private func pushState() {
        let m = ManualState(isoAuto: isoAuto, shutterAuto: shutterAuto, wbAuto: wbAuto, focusAuto: focusAuto,
                            iso: iso, shutter: shutter, temperature: temperature,
                            lensPosition: lensPosition, evBias: evBias, wbGains: wbAuto ? nil : wbLockGains)
        sessionQueue.async { [self] in
            let old = manual
            manual = m
            applyManual(from: old)
        }
    }

    // MARK: - Applying to the device (sessionQueue)

    private func applyManual(from old: ManualState? = nil, force: Bool = false) {
        guard let d = device else { return }
        do { try d.lockForConfiguration() } catch { return }
        defer { d.unlockForConfiguration() }
        let m = manual

        // Values that the live readout updates while a setting is on auto must not count as changes,
        // or every EV drag would reset a tapped focus point back to the centre.
        let exposureChanged = force || old == nil || old!.isoAuto != m.isoAuto || old!.shutterAuto != m.shutterAuto
            || (!m.isoAuto && old!.iso != m.iso) || (!m.shutterAuto && old!.shutter != m.shutter)
            || old!.evBias != m.evBias
        let wbChanged = force || old == nil || old!.wbAuto != m.wbAuto || (!m.wbAuto && old!.temperature != m.temperature)
            || old!.wbGains != m.wbGains
        let focusChanged = force || old == nil || old!.focusAuto != m.focusAuto || (!m.focusAuto && old!.lensPosition != m.lensPosition)

        if exposureChanged {
            let fmt = d.activeFormat
            let durRange = fmt.minExposureDuration.seconds...max(fmt.maxExposureDuration.seconds, fmt.minExposureDuration.seconds)
            let isoRange = fmt.minISO...max(fmt.maxISO, fmt.minISO)
            if m.isoAuto && m.shutterAuto {
                if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            } else if d.isExposureModeSupported(.custom) {
                // Fully manual, or semi-auto (the auto half is then driven by semiAutoStep).
                let isoValue = m.isoAuto ? d.iso : m.iso
                let durValue = m.shutterAuto ? min(d.exposureDuration.seconds, autoShutterLimit) : m.shutter
                d.setExposureModeCustom(duration: CMTime(seconds: durValue.clamped(to: durRange), preferredTimescale: 1_000_000_000),
                                        iso: isoValue.clamped(to: isoRange), completionHandler: nil)
            }
            d.setExposureTargetBias(m.evBias.clamped(to: d.minExposureTargetBias...d.maxExposureTargetBias), completionHandler: nil)
        }

        if wbChanged {
            if m.wbAuto {
                if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            } else if let lockGains = m.wbGains, d.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                // Locked: exactly where auto WB was.
                let maxGain = d.maxWhiteBalanceGain
                let g = AVCaptureDevice.WhiteBalanceGains(redGain: lockGains[0].clamped(to: 1...maxGain),
                                                          greenGain: lockGains[1].clamped(to: 1...maxGain),
                                                          blueGain: lockGains[2].clamped(to: 1...maxGain))
                d.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
            } else if d.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                let tt = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: m.temperature, tint: 0)
                var g = d.deviceWhiteBalanceGains(for: tt)
                let maxGain = d.maxWhiteBalanceGain
                g.redGain = g.redGain.clamped(to: 1...maxGain)
                g.greenGain = g.greenGain.clamped(to: 1...maxGain)
                g.blueGain = g.blueGain.clamped(to: 1...maxGain)
                d.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
            }
        }

        if focusChanged {
            if m.focusAuto {
                if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = focusSpot ?? CGPoint(x: 0.5, y: 0.5) }
                if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            } else if d.isLockingFocusWithCustomLensPositionSupported {
                d.setFocusModeLocked(lensPosition: m.lensPosition, completionHandler: nil)
            }
        }
    }

    /// Shutter priority / ISO priority: nudge the auto half towards the meter target.
    private func semiAutoStep(_ d: AVCaptureDevice) {
        let m = manual
        guard !bursting, m.isoAuto != m.shutterAuto, d.exposureMode == .custom else { return }
        let off = d.exposureTargetOffset
        guard off.isFinite, abs(off) > 0.08 else { return }
        let factor = pow(2.0, -Double(off) * 0.6)
        let fmt = d.activeFormat
        do { try d.lockForConfiguration() } catch { return }
        defer { d.unlockForConfiguration() }
        if m.isoAuto {
            let newISO = (Double(d.iso) * factor).clamped(to: Double(fmt.minISO)...Double(max(fmt.maxISO, fmt.minISO)))
            d.setExposureModeCustom(duration: AVCaptureDevice.currentExposureDuration, iso: Float(newISO), completionHandler: nil)
        } else {
            let hi = max(min(fmt.maxExposureDuration.seconds, autoShutterLimit), fmt.minExposureDuration.seconds)
            let newDur = (d.exposureDuration.seconds * factor).clamped(to: fmt.minExposureDuration.seconds...hi)
            d.setExposureModeCustom(duration: CMTime(seconds: newDur, preferredTimescale: 1_000_000_000),
                                    iso: AVCaptureDevice.currentISO, completionHandler: nil)
        }
    }

    /// sessionQueue: face-driven focus and exposure on or off, decided by the app, not by iOS.
    private func applyFaceDetection(_ on: Bool) {
        let wasOn = facesOn
        facesOn = on
        if let d = device, (try? d.lockForConfiguration()) != nil {
            d.automaticallyAdjustsFaceDrivenAutoFocusEnabled = false
            d.isFaceDrivenAutoFocusEnabled = on
            d.automaticallyAdjustsFaceDrivenAutoExposureEnabled = false
            d.isFaceDrivenAutoExposureEnabled = on
            d.unlockForConfiguration()
        }
        guard on != wasOn, configured else { return }
        configureMetadata()
        // Switched off while a face had focus: back to the centre (a tapped spot stays).
        if !on, followedFace != nil { dropFace() }
    }

    /// sessionQueue: ask for faces only while Face detection is on. Coordinates stay the sensor's own
    /// (no rotation, no mirroring), the same space as the focus point.
    private func configureMetadata() {
        guard session.outputs.contains(metadataOutput) else { return }
        let faces = facesOn && metadataOutput.availableMetadataObjectTypes.contains(.face)
        metadataOutput.metadataObjectTypes = faces ? [.face] : []
        MatchDebug.log("face: detection \(faces ? "on" : "off") · asked \(facesOn) · camera offers faces \(metadataOutput.availableMetadataObjectTypes.contains(.face))")
        if let c = metadataOutput.connection(with: .metadata), c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = false
        }
    }

    /// sessionQueue: focus and exposure on a sensor point, continuous.
    private func pointFocus(at poi: CGPoint) {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        d.isSubjectAreaChangeMonitoringEnabled = false
        if manual.focusAuto, d.isFocusPointOfInterestSupported, d.isFocusModeSupported(.continuousAutoFocus) {
            d.focusPointOfInterest = poi
            d.focusMode = .continuousAutoFocus
        }
        if manual.isoAuto && manual.shutterAuto, d.isExposurePointOfInterestSupported {
            d.exposurePointOfInterest = poi
            d.exposureMode = .continuousAutoExposure
        }
    }

    /// sessionQueue: the face is gone (or face detection off): focus back on the centre.
    private func dropFace() {
        if followedFace != nil { MatchDebug.log("face: lost, focus back to the centre") }
        followedFace = nil
        focusSpot = nil
        pointFocus(at: CGPoint(x: 0.5, y: 0.5))
        publishFace(nil)
    }

    /// sessionQueue: sensor point → portrait image point (the inverse of the tap mapping).
    private func portraitPoint(fromSensor c: CGPoint) -> CGPoint {
        let front = device?.position == .front
        let q = front ? CGPoint(x: c.y, y: c.x) : CGPoint(x: 1 - c.y, y: c.x)
        let z = front ? 1 : currentZoom
        return CGPoint(x: 0.5 + (q.x - 0.5) * z, y: 0.5 + (q.y - 0.5) * z)
    }

    private func publishFace(_ sensor: CGPoint?) {
        let p = sensor.map(portraitPoint(fromSensor:))
        DispatchQueue.main.async {
            if let p, let old = self.facePoint, hypot(p.x - old.x, p.y - old.y) < 0.008 { return }
            self.facePoint = p
        }
    }

    /// sessionQueue: focus and exposure back on the centre, continuous (lens switch, startup).
    private func focusOnCentre() {
        tapChoseSpot = false
        focusSpot = nil
        followedFace = nil
        publishFace(nil)
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        d.isSubjectAreaChangeMonitoringEnabled = false
        if manual.focusAuto, d.isFocusModeSupported(.continuousAutoFocus) {
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
            d.focusMode = .continuousAutoFocus
        }
        if manual.isoAuto && manual.shutterAuto, d.isExposurePointOfInterestSupported {
            d.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
            d.exposureMode = .continuousAutoExposure
        }
    }

    /// Tap on the preview: point in portrait image coordinates, 0...1, top-left origin.
    func focusAndExpose(atPortraitPoint p: CGPoint) {
        // To sensor (landscape) coordinates; the selfie preview is mirrored.
        let z = currentZoomForUI
        let q = CGPoint(x: 0.5 + (p.x - 0.5) / z, y: 0.5 + (p.y - 0.5) / z)   // undo the 48 mm crop
        let poi = isFront ? CGPoint(x: q.y, y: q.x) : CGPoint(x: q.y, y: 1 - q.x)
        sessionQueue.async { [self] in
            // A tap wins over faces until the next lens switch.
            if facesOn, !tapChoseSpot { MatchDebug.log("face: a tap chose the spot, faces wait for the next lens switch") }
            tapChoseSpot = true
            focusSpot = poi
            followedFace = nil
            publishFace(nil)
            guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }
            if manual.focusAuto, d.isFocusPointOfInterestSupported, d.isFocusModeSupported(.continuousAutoFocus) {
                // Continuous on that spot (Shai, 2026-12-14): keeps refocusing there as the distance
                // changes, until the next tap or a lens switch — no more jumping back to the centre.
                d.focusPointOfInterest = poi
                d.focusMode = .continuousAutoFocus
                d.isSubjectAreaChangeMonitoringEnabled = false
            }
            if manual.isoAuto && manual.shutterAuto, d.isExposurePointOfInterestSupported {
                d.exposurePointOfInterest = poi
                d.exposureMode = .continuousAutoExposure
            }
        }
    }

    @objc private func subjectAreaChanged() {
        sessionQueue.async { [self] in
            guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }
            d.isSubjectAreaChangeMonitoringEnabled = false
            if manual.focusAuto, d.isFocusModeSupported(.continuousAutoFocus) {
                if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                d.focusMode = .continuousAutoFocus
            }
            if manual.isoAuto && manual.shutterAuto, d.isExposurePointOfInterestSupported {
                d.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
                d.exposureMode = .continuousAutoExposure
            }
        }
    }

    // MARK: - Live readouts

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func poll() {
        sessionQueue.async { [weak self] in
            guard let self, let d = self.device else { return }
            self.semiAutoStep(d)
            // Gains can sit outside the 1...max range under strong tungsten light;
            // converting those throws an ObjC exception, so clamp them first.
            var gains = d.deviceWhiteBalanceGains
            let maxGain = d.maxWhiteBalanceGain
            gains.redGain = gains.redGain.clamped(to: 1...maxGain)
            gains.greenGain = gains.greenGain.clamped(to: 1...maxGain)
            gains.blueGain = gains.blueGain.clamped(to: 1...maxGain)
            let temp = d.temperatureAndTintValues(for: gains).temperature
            let isoNow = d.iso, durNow = d.exposureDuration.seconds, lensNow = d.lensPosition
            let off = d.exposureTargetOffset
            let focusing = d.isAdjustingFocus
            DispatchQueue.main.async {
                if self.isFocusing != focusing { self.isFocusing = focusing }
                if self.isoAuto, abs(self.iso - isoNow) > 0.5 { self.iso = isoNow }
                if self.shutterAuto, durNow.isFinite, abs(self.shutter - durNow) > 1e-6 { self.shutter = durNow }
                if self.wbAuto, temp.isFinite, abs(self.temperature - temp) > 20 { self.temperature = temp }
                if self.focusAuto, abs(self.lensPosition - lensNow) > 0.005 { self.lensPosition = lensNow }
                if off.isFinite, abs(self.meterOffset - off) > 0.05 { self.meterOffset = off }
            }
        }
    }

    /// sessionQueue: the rotation for this shot. Upright and the two sideways turns as iOS reports them;
    /// held upside down, the photo stays upside down — true to how it was shot, not corrected
    /// (Shai, 2026-12-11), like errorcam.
    private func shotRotation(fallback: CGFloat) -> CGFloat {
        let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? fallback
        let upright = device.flatMap { portraitAngle[$0.uniqueID] } ?? 90
        let turn = (Int((angle - upright).rounded()) % 360 + 360) % 360
        return turn == 180 ? upright : angle
    }

    @objc private func orientationChanged() {
        let o = UIDevice.current.orientation
        if o.isPortrait || o.isLandscape {
            let portrait = o == .portrait
            sessionQueue.async { self.deviceIsPortrait = portrait }
        }
        switch o {
        case .portrait: captureAngle = 90
        case .portraitUpsideDown: captureAngle = 270
        case .landscapeLeft: captureAngle = 0
        case .landscapeRight: captureAngle = 180
        default: break
        }
    }

    // MARK: - Look (preset or LUT)

    /// The look to shoot with: shown live and rendered into the photo by the editor's engine.
    /// `g` is the LUT for the recipe's profile.
    func setLook(_ recipe: EditRecipe, grade g: Grade?) {
        var recipe = recipe
        // New shots always take the 2026-12-20 ProRAW develop, even from a look saved before it; a look's
        // own Smart HDR from before (Apple's full amount, the old default) becomes off.
        if recipe.proRAWBase < EditRecipe.neutral.proRAWBase {
            if recipe.proRAWBase == 0, abs(recipe.smartHDR - 1) < 0.0001 { recipe.smartHDR = 0 }
            recipe.proRAWBase = EditRecipe.neutral.proRAWBase
        }
        recipe.asShotSmartHDR = nil
        look = recipe
        grade = g
        videoQueue.async { [self] in
            lookRecipe = recipe
            guard let g else { lookApplier = nil; return }
            if let a = lookApplier, a.lutID == g.lutID, a.space == g.space {
                a.intensity = g.intensity
            } else {
                lookApplier = LUTApplier(grade: g)
            }
        }
    }

    // MARK: - Preview match

    /// Back camera: one viewfinder match for both RAW formats (Shai, 2026-12-22) — since develop 2 they
    /// develop alike, and switching formats changed the preview. It learns from sensor RAW shots only
    /// (`learnsMatch`); ProRAW's own match (v16) is no longer used. The selfie camera keeps one per format.
    private func matchKey(look: BaseLook, mode: RawMode, front: Bool) -> String {
        let format = front && mode == .proRAW ? "proraw" : "raw"
        return "\(look.rawValue)-\(format)-\(front ? "front" : "back")"
    }
    /// Whether a shot in this format feeds the viewfinder match (ProRAW on the back camera: logged only).
    private func learnsMatch(mode: RawMode, front: Bool) -> Bool { front || mode != .proRAW }

    /// Load the match for the current base / RAW format / camera and put it on the live view.
    private func refreshMatch() {
        let look = baseLook
        let mode = rawMode
        let key = matchKey(look: look, mode: mode, front: isFront)
        matchQueue.async { [self] in
            let m = matcher(for: key)
            publishMatch(m)
            publishBridge(look: look, mode: mode)
        }
    }

    // MARK: - RAW match (cameras without RAW)

    /// Which camera of the phone: the RAW match is learned per camera and base look.
    private static func lensKind(_ d: AVCaptureDevice?) -> String {
        guard let d else { return "wide" }
        if d.position == .front { return "front" }
        switch d.deviceType {
        case .builtInUltraWideCamera: return "ultra"
        case .builtInTelephotoCamera: return "tele"
        default: return "wide"
        }
    }

    /// matchQueue. One RAW match per base look, RAW format and camera: it learns Apple's photo against
    /// the RAW develop you actually shoot (sensor RAW or ProRAW).
    private func bridge(look: BaseLook, mode: RawMode, kind: String) -> InputProfile {
        let key = "\(look.rawValue)-\(mode.rawValue)-\(kind)"
        if let b = bridges[key] { return b }
        let b = InputProfile(key: key, defaultName: "\(look.rawValue)-\(mode.rawValue)")
        bridges[key] = b
        storeLearnedShots(key, b.shots)
        return b
    }

    // Shutter lag (Shai, 2026-12-15): each shot needs to know how many shots the RAW match has learned,
    // to decide whether it's a learning shot. Asking matchQueue made the press wait for the previous
    // shot's learning to finish, so the count is kept here, readable at once from any queue.
    private let learnedShotsLock = NSLock()
    private var learnedShotsCache: [String: Int] = [:]

    private func storeLearnedShots(_ key: String, _ n: Int) {
        learnedShotsLock.lock(); learnedShotsCache[key] = n; learnedShotsLock.unlock()
    }

    private func learnedShots(look: BaseLook, mode: RawMode, kind: String) -> Int? {
        learnedShotsLock.lock(); defer { learnedShotsLock.unlock() }
        return learnedShotsCache["\(look.rawValue)-\(mode.rawValue)-\(kind)"]
    }

    private static let bridgeKinds = ["wide", "tele", "ultra", "front"]

    /// matchQueue. The bridge for a camera without RAW: its own if it has one (it can't learn without
    /// RAW, so normally not), else the main camera's (Apple renders every camera to the same colour
    /// target, and most shots, so most pairs, come from the main camera), else any other; the chosen RAW
    /// format first, then the other one. A match learned on this phone comes before the built-in default.
    private func bridgeFor(look: BaseLook, mode: RawMode, kind: String) -> InputProfile? {
        let other: RawMode = mode == .proRAW ? .bayer : .proRAW
        for ownOnly in [true, false] {
            for m in [mode, other] {
                for k in [kind] + Self.bridgeKinds {
                    let b = bridge(look: look, mode: m, kind: k)
                    if b.lut != nil && (!ownOnly || b.shots > 0) { return b }
                }
            }
        }
        return nil
    }

    /// Copies of every RAW match learned on this phone (for building the built-in default).
    func exportBridge(_ done: @escaping ([URL]) -> Void) {
        matchQueue.async {
            let urls = InputProfile.exportFiles()
            DispatchQueue.main.async { done(urls) }
        }
    }

    /// matchQueue. Shown in the menu: the most-learned camera for this look and RAW format.
    private func publishBridge(look: BaseLook, mode: RawMode) {
        var shots = 0
        if look != .apple {
            for k in Self.bridgeKinds { shots = max(shots, bridge(look: look, mode: mode, kind: k).shots) }
        }
        DispatchQueue.main.async { self.bridgeShots = shots }
    }

    /// matchQueue
    private func learnBridge(look: BaseLook, mode: RawMode, kind: String, processed: Data, developed: CIImage) {
        guard let img = CIImage(data: processed, options: [.applyOrientationProperty: true]) else {
            MatchDebug.log("input: processed photo unreadable"); return
        }
        let pe = img.extent, de = developed.extent
        guard pe.width > 0, pe.height > 0, de.width > 0, de.height > 0 else { return }
        // Same frame and framing only: same orientation and shape.
        let pAspect = pe.width / pe.height, dAspect = de.width / de.height
        guard abs(pAspect - dAspect) < 0.02 else {
            MatchDebug.log("input: shapes differ \(pe.size) vs \(de.size)"); return
        }
        guard let p = MatchSampler.sample(img), let d = MatchSampler.sample(developed), p.count == d.count else { return }
        let b = bridge(look: look, mode: mode, kind: kind)
        if !b.add(processed: p, developed: d) {
            MatchDebug.log("input: pair unusable (too dark?)")
        }
        storeLearnedShots("\(look.rawValue)-\(mode.rawValue)-\(kind)", b.shots)
        publishBridge(look: baseLookSnapshot, mode: rawModeSnapshot)
    }

    func resetBridge() {
        let look = baseLook, mode = rawMode
        matchQueue.async { [self] in
            for m in [RawMode.proRAW, .bayer] {
                for kind in Self.bridgeKinds {
                    let b = bridge(look: look, mode: m, kind: kind)
                    b.reset()
                    storeLearnedShots("\(look.rawValue)-\(m.rawValue)-\(kind)", b.shots)
                }
            }
            publishBridge(look: look, mode: mode)
        }
    }

    /// matchQueue
    private func matcher(for key: String) -> PreviewMatcher {
        if let m = matchers[key] { return m }
        let m = PreviewMatcher(key: key)
        matchers[key] = m
        return m
    }

    /// matchQueue
    private func learn(key: String, preview: [Float], developed: CIImage, learns: Bool = true, format: String = "") {
        guard let target = MatchSampler.sample(developed), target.count == preview.count else { return }
        MatchDebug.log("shape " + format + (learns ? "" : " (not learned)") + ": "
                       + PreviewMatcher.shapeLine(preview: preview, target: target))
        guard learns else { return }
        let m = matcher(for: key)
        m.add(preview: preview, target: target)
        let current = matchKey(look: baseLookSnapshot, mode: rawModeSnapshot, front: isFrontSnapshot)
        if current == key { publishMatch(m) }
    }

    /// matchQueue
    private func publishMatch(_ m: PreviewMatcher) {
        let lut = m.makeLUT()
        let shots = m.shots
        let applier = lut.map { LUTApplier(grade: Grade(lutID: "match-\(m.key)-\(shots)", lut: $0, space: .sRGB, intensity: 1)) }
        videoQueue.async { self.matchApplier = applier }
        DispatchQueue.main.async { self.matchShots = shots }
    }

    func resetMatch() {
        let key = matchKey(look: baseLook, mode: rawMode, front: isFront)
        matchQueue.async { [self] in
            let m = matcher(for: key)
            m.reset()
            publishMatch(m)
        }
    }

    // Thread-safe-enough copies of main-thread settings for the match queue.
    private var baseLookSnapshot: BaseLook { DispatchQueue.main.sync { baseLook } }
    private var rawModeSnapshot: RawMode { DispatchQueue.main.sync { rawMode } }
    private var isFrontSnapshot: Bool { DispatchQueue.main.sync { isFront } }

    // MARK: - Capture

    /// Double-tap on the viewfinder (Shai, 2026-12-14): focus there, everything AUTO (ISO, shutter, WB,
    /// focus, EV), one RAW + HEIC shot — whatever the save setting and MULTI say — then every setting back
    /// as it was: a bypass, not a change. Waits up to ~1.2 s for focus and exposure to settle on the spot.
    func quickShot(atPortraitPoint p: CGPoint) {
        let before: [(Param, Bool, Double)] = Param.allCases.map { param in
            let value: Double = switch param {
            case .iso: Double(iso)
            case .shutter: shutter
            case .wb: Double(temperature)
            case .focus: Double(lensPosition)
            case .ev: Double(evBias)
            }
            return (param, isAuto(param), value)
        }
        let lockedBefore = locked, gainsBefore = wbLockGains
        restoreAfterQuickShot = { [weak self] in
            guard let self else { return }
            for (param, auto, value) in before { auto ? self.setAuto(param) : self.setManual(param, value: value) }
            self.locked = lockedBefore
            self.wbLockGains = gainsBefore
            self.pushState()
        }
        for param in Param.allCases { setAuto(param) }
        focusAndExpose(atPortraitPoint: p)
        // Always ProRAW (Shai, 2026-12-15): from sensor RAW the photo output switches to ProRAW for this
        // shot and back once it's saved.
        let pro = rawMode == .bayer && proRAWSupported
        if pro { sessionQueue.async { [self] in setQuickProRAW(true) } }
        let started = Date()
        func waitThenShoot() {
            sessionQueue.asyncAfter(deadline: .now() + 0.15) { [self] in
                let busy = device.map { $0.isAdjustingFocus || $0.isAdjustingExposure || $0.isAdjustingWhiteBalance } ?? false
                if busy && Date().timeIntervalSince(started) < 1.2 { waitThenShoot(); return }
                DispatchQueue.main.async {
                    self.capture(saveOverride: .rawPlusGraded, single: true, rawOverride: pro ? .proRAW : nil)
                    // Back to the settings as they were, once the frame is taken (auto shutters indoors
                    // rarely pass 1/4 s; 1 s leaves room).
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        self.restoreAfterQuickShot?()
                        self.restoreAfterQuickShot = nil
                    }
                }
            }
        }
        waitThenShoot()
    }

    /// main: puts the settings back after a double-tap shot.
    private var restoreAfterQuickShot: (() -> Void)?

    /// sessionQueue: the photo output is in ProRAW for a double-tap shot while the source is sensor RAW.
    private var quickProRAW = false

    /// sessionQueue: switch the photo output to ProRAW for a double-tap shot, or back to sensor RAW.
    private func setQuickProRAW(_ on: Bool) {
        guard configured, quickProRAW != on else { return }
        quickProRAW = on
        sessionRawMode = on ? .proRAW : rawModeSnapshot
        session.beginConfiguration()
        configurePhotoOutput()
        session.commitConfiguration()
    }

    // MARK: - ProRAW calibration pairs (Shai, 2026-12-18)

    /// One press: the scene in ProRAW, then (once that's developed) in sensor RAW, both saved like any
    /// shot. Both develops, before the translation and the look, teach ProRAWTranslation.
    private func capturePair() {
        guard !pairInFlight else { return }
        guard proRAWSupported, !isFront else {
            errorMessage = "ProRAW calibration needs ProRAW on a back camera."
            return
        }
        pairInFlight = true
        errorMessage = "Calibration: ProRAW, then sensor RAW. Hold still."
        sessionQueue.async { [self] in
            setSessionRaw(.proRAW)
            DispatchQueue.main.async { [self] in
                capture(single: true, rawOverride: .proRAW, pairSample: { [weak self] proImage in
                    let pro = proImage.flatMap(ProRAWTranslation.sample)
                    guard let self else { return }
                    self.sessionQueue.async { [self] in
                        guard let pro else { endPair("Calibration: the ProRAW shot didn't develop."); return }
                        setSessionRaw(.bayer)
                        DispatchQueue.main.async { [self] in
                            capture(single: true, rawOverride: .bayer, pairSample: { [weak self] sensorImage in
                                guard let self else { return }
                                let sensor = sensorImage.flatMap(ProRAWTranslation.sample)
                                var text = "Calibration: the sensor RAW shot didn't develop."
                                if let sensor {
                                    text = ProRAWTranslation.shared.add(pro: pro, sensor: sensor) != nil
                                        ? "ProRAW calibration: pair \(ProRAWTranslation.shared.pairCount) learned."
                                        : "Calibration: pair unusable (too dark?). Try a brighter scene."
                                }
                                self.sessionQueue.async { self.endPair(text) }
                            })
                        }
                    }
                })
            }
        }
    }

    /// sessionQueue: back to the chosen RAW, report.
    private func endPair(_ text: String) {
        setSessionRaw(rawModeSnapshot)
        let pairs = ProRAWTranslation.shared.pairCount
        DispatchQueue.main.async {
            self.pairInFlight = false
            self.translationPairs = pairs
            self.errorMessage = text
        }
    }

    /// sessionQueue: the photo output in this RAW kind (calibration pairs).
    private func setSessionRaw(_ mode: RawMode) {
        guard configured, sessionRawMode != mode else { return }
        sessionRawMode = mode
        session.beginConfiguration()
        configurePhotoOutput()
        session.commitConfiguration()
    }

    func exportTranslation(_ done: @escaping ([URL]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let urls = ProRAWTranslation.shared.exportFiles()
            DispatchQueue.main.async { done(urls) }
        }
    }

    func resetTranslation() {
        ProRAWTranslation.shared.reset()
        translationPairs = ProRAWTranslation.shared.pairCount
    }

    func capture(saveOverride: SaveMode? = nil, single: Bool = false, rawOverride: RawMode? = nil,
                 pairSample: ((CIImage?) -> Void)? = nil) {
        if multiCount > 1 && !single {
            if multiIsFree { captureFree() } else { captureMulti() }
            return
        }
        if pairCalibration && !single && rawOverride == nil {
            capturePair()
            return
        }
        let chosenMode = rawOverride ?? rawMode, chosenSave = saveOverride ?? saveMode, chosenLook = baseLook, grade = grade, angle = captureAngle
        let recipe = self.look
        let zoom = currentZoom
        let heic = heicSize
        let flashWanted = flashOn
        let pressed = CACurrentMediaTime()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        processingCount += 1

        sessionQueue.async { [self] in
            guard configured else { captureFinished(id: nil, result: .failure(CamError.noCamera)); return }
            // The coordinator knows how each camera is mounted; fall back to the device orientation.
            let shotAngle = shotRotation(fallback: angle)
            if let c = photoOutput.connection(with: .video), c.isVideoRotationAngleSupported(shotAngle) {
                c.videoRotationAngle = shotAngle
            }
            // Fallbacks for cameras that can't do the chosen RAW: ProRAW → sensor RAW → Apple's processed
            // photo with the look on top (HEIC only), so a shot never fails just because of the hardware.
            var mode = chosenMode, save = chosenSave
            let look = chosenLook
            let kind = Self.lensKind(device)
            let available = photoOutput.availableRawPhotoPixelFormatTypes
            let hasPro = available.contains(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) })
            let hasBayer = available.contains(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) })
            if mode == .proRAW && !hasPro && hasBayer { mode = .bayer }
            let noRaw = (mode == .proRAW && !hasPro) || (mode == .bayer && !hasBayer)
            // No RAW: Apple's processed photo, turned back into (about) the sensor-RAW develop by the
            // learned RAW match, then the look. HEIC only.
            var bridgeLUT: CubeLUT? = nil
            if noRaw {
                save = .gradedOnly
                var learnedShots = 0, builtIn = false
                if look != .apple {
                    matchQueue.sync {
                        let b = bridgeFor(look: look, mode: mode, kind: kind)
                        bridgeLUT = b?.lut
                        learnedShots = b?.shots ?? 0
                        builtIn = b?.usesDefault ?? false
                    }
                }
                let notice = "\(kind)-\(look.rawValue)"
                if noRawNoticeFor != notice {
                    noRawNoticeFor = notice
                    let text: String
                    if look == .apple {
                        text = "No RAW on this camera: saved as HEIC with your look."
                    } else if bridgeLUT != nil && learnedShots == 0 {
                        text = "No RAW on this camera: Apple's photo, matched to your RAW develop (built-in match until this phone has learned its own), saved as HEIC."
                    } else if bridgeLUT != nil && builtIn {
                        text = "No RAW on this camera: Apple's photo, matched to your RAW develop (learned from \(learnedShots) shots, with the built-in match), saved as HEIC."
                    } else if bridgeLUT != nil {
                        text = "No RAW on this camera: Apple's photo, matched to your RAW develop (learned from \(learnedShots) shots), saved as HEIC."
                    } else {
                        text = "No RAW on this camera, and no RAW match learned yet: shoot a few photos in sensor RAW with the main camera. Saved as HEIC with your look on Apple's photo."
                    }
                    DispatchQueue.main.async { self.errorMessage = text }
                }
            } else {
                noRawNoticeFor = nil
            }
            // Calibration: on a camera with RAW (sensor RAW or ProRAW), now and then also take Apple's
            // processed photo of the same frame, to learn the RAW match (every shot for the first 30,
            // then every 10th).
            var learnMatch = false
            if !noRaw, look != .apple, device?.position != .front, zoom <= 1.001 {
                // Never wait on matchQueue here (shutter lag). Not loaded yet: load it in the background
                // and treat this shot as a learning shot.
                let learned: Int
                if let n = learnedShots(look: look, mode: mode, kind: kind) {
                    learned = n
                } else {
                    learned = 0
                    matchQueue.async { [self] in _ = bridge(look: look, mode: mode, kind: kind) }
                }
                shotsSinceBridge += 1
                if learned < InputProfile.maxShots || shotsSinceBridge >= 10 {
                    learnMatch = true
                    shotsSinceBridge = 0
                }
            }
            // RAW is needed when it's saved or when ShaiCam develops it itself. Apple's processed photo:
            // when the LUT goes on top of it ("as seen"), when there's no RAW, or to learn the RAW match.
            let wantRaw = !noRaw && (save != .gradedOnly || look != .apple)
            let wantProcessed = noRaw || (save != .rawOnly && look == .apple) || learnMatch
            let hevc: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.hevc]

            let settings: AVCapturePhotoSettings
            if wantRaw {
                let formats = photoOutput.availableRawPhotoPixelFormatTypes
                let format: OSType? = mode == .proRAW
                    ? formats.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) })
                    : formats.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) })
                guard let format else { captureFinished(id: nil, result: .failure(CamError.rawUnavailable)); return }
                settings = wantProcessed
                    ? AVCapturePhotoSettings(rawPixelFormatType: format, processedFormat: hevc)
                    : AVCapturePhotoSettings(rawPixelFormatType: format)
            } else {
                settings = AVCapturePhotoSettings(format: hevc)       // HEIC only, as seen: no RAW at all
            }
            // 12 MP HEIC-only doesn't need the 48 MP readout: much faster.
            let needBig = save != .gradedOnly || heic != .mp12 || currentZoom > 1
            // ProRAW is always the whole sensor (Shai, 2026-12-14: ProRAW and sensor RAW are two cameras,
            // chosen on purpose; the HEIC size only sets what comes out). Apple's photo: full when needed.
            if (wantRaw && mode == .proRAW) || (needBig && !wantRaw) {
                settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
            }
            // Sensor RAW is one frame anyway. A fallback with the RAW match is taken like the calibration
            // shots: Apple's single-frame rendering (no Smart HDR / Deep Fusion), the input the match knows.
            let bridged = noRaw && look != .apple
            let singleFrame = (wantRaw && mode == .bayer) || bridged
            settings.photoQualityPrioritization = singleFrame ? .speed : .balanced
            let flashed = applyFlash(settings, wanted: flashWanted, what: "single")
            // Grab the live frame of this moment: its brightness anchors the RAW develop's exposure,
            // and it's compared with the developed RAW later. Not with flash: the live view never saw
            // the flash, so anchoring to it would pull the photo back down to the room's light, and
            // the preview match would learn a wrong pair. A flash shot keeps the exposure it was shot at.
            let key = matchKey(look: look, mode: mode, front: device?.position == .front)
            let liveSample: [Float]? = flashed ? nil : videoQueue.sync { lastFrame.flatMap(MatchSampler.sample) }
            let previewSample: [Float]? = liveSample
            var options = DevelopOptions(look: look, grade: grade, heicMegapixels: heic.megapixels,
                                         crop: currentZoom, mirror: device?.position == .front)
            options.recipe = recipe
            options.bridge = bridgeLUT
            // Expose the develop to the camera's metering (the live view), for both RAW kinds:
            // sensor RAW has no Apple rendering, and ProRAW dialled down in Smart HDR comes out about
            // as dark as Apple exposed it for the highlights.
            options.targetMidtone = liveSample.flatMap(MatchSampler.midtone)
            options.recoverHighlights = !noRaw
            let previewPortrait = videoQueue.sync { (lastFrame?.extent.height ?? 0) >= (lastFrame?.extent.width ?? 1) }
            var bridgeHook: ((Data, CIImage) -> Void)? = nil
            if learnMatch {
                let learnMode = mode
                bridgeHook = { [weak self] (processed: Data, developed: CIImage) in
                    guard let self else { return }
                    self.matchQueue.async {
                        self.learnBridge(look: look, mode: learnMode, kind: kind, processed: processed, developed: developed)
                    }
                }
            }
            let id = settings.uniqueID
            let processor = PhotoCaptureProcessor(
                saveMode: save, options: options, developQueue: developQueue,
                willCapture: { [weak self] in
                    MatchDebug.log(String(format: "shutter: press → capture %.0f ms · %@%@", (CACurrentMediaTime() - pressed) * 1000,
                                          mode == .proRAW ? "ProRAW" : "sensor RAW", learnMatch ? " · learning shot" : ""))
                    self?.blink()
                },
                developed: { [weak self] thumb in
                    MatchDebug.log(String(format: "shutter: press → developed %.0f ms", (CACurrentMediaTime() - pressed) * 1000))
                    DispatchQueue.main.async { if let thumb { self?.lastThumbnail = thumb; self?.lastShotID = nil } }
                },
                calibrate: { [weak self] base in
                    guard let self, let previewSample else { return }
                    let basePortrait = base.extent.height >= base.extent.width
                    guard basePortrait == previewPortrait else { return }   // held sideways: skip
                    let learns = self.learnsMatch(mode: mode, front: key.hasSuffix("-front"))
                    let format = mode == .proRAW ? "ProRAW" : "sensor RAW"
                    self.matchQueue.async {
                        self.learn(key: key, preview: previewSample, developed: base, learns: learns, format: format)
                    }
                },
                rawSaved: { [weak self] assetID, out in
                    // The DNG keeps the whole sensor; the 48 / 200 mm framing travels with it as a crop,
                    // and the exposure anchor as the as-shot exposure, so Process, export and the library
                    // show the photo as it was shot.
                    var saved = recipe
                    let preview = out?.preview
                    saved.baseExposure = out?.anchorEV ?? 0
                    saved.asShotSmartHDR = recipe.smartHDR           // the anchor was measured with it
                    saved.baseHighlights = out?.recoveredHighlights == true ? RawDeveloper.recoveryHighlights : 0
                    if zoom > 1.001 {
                        let f = Double(1 / zoom)
                        saved.crop = CropRect(x: (1 - f) / 2, y: (1 - f) / 2, w: f, h: f)
                    }
                    DispatchQueue.main.async { self?.onRawSaved?(assetID, saved, preview) }
                },
                learnBridge: bridgeHook,
                shotSaved: { [weak self] assetID in
                    let info = ShotInfo(source: wantRaw ? (mode == .proRAW ? "ProRAW" : "Sensor RAW") : nil,
                                        look: recipe.lookName)
                    DispatchQueue.main.async {
                        self?.lastShotID = assetID
                        self?.onShotSaved?(assetID, info)
                    }
                },
                pairSample: pairSample,
                completion: { [weak self] result in self?.captureFinished(id: id, result: result) })
            if let shotDevice = device?.uniqueID {
                let rawUsed: RawMode? = wantRaw ? mode : nil
                let fullProcessed = (wantRaw && mode == .proRAW) || (needBig && !wantRaw)   // same rule as maxPhotoDimensions above
                processor.measured = { [weak self] raw, processed in
                    self?.sessionQueue.async {
                        self?.recordMeasured(deviceID: shotDevice, rawMode: rawUsed, raw: raw,
                                             processed: processed, processedIsFull: fullProcessed)
                    }
                }
            }
            inFlight[id] = processor
            photoOutput.capturePhoto(with: settings, delegate: processor)
        }
    }

    /// Multiple exposure: `multiCount` RAW frames, `multiInterval` seconds apart, exposure and white
    /// balance held for the run, merged into one HEIC (MultiExposure.swift).
    func captureMulti() {
        let chosenMode = rawMode, look = baseLook, grade = grade, angle = captureAngle
        let recipe = self.look
        let zoom = currentZoom, heic = heicSize
        let count = multiCount, interval = multiInterval, blend = multiBlend
        let flashWanted = flashOn
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        processingCount += 1

        sessionQueue.async { [self] in
            guard configured, let d = device else { captureFinished(id: nil, result: .failure(CamError.noCamera)); return }
            guard multiInFlight == nil else {                       // one run at a time
                DispatchQueue.main.async { self.processingCount = max(0, self.processingCount - 1) }
                return
            }
            let shotAngle = shotRotation(fallback: angle)
            if let c = photoOutput.connection(with: .video), c.isVideoRotationAngleSupported(shotAngle) {
                c.videoRotationAngle = shotAngle
            }
            let formats = photoOutput.availableRawPhotoPixelFormatTypes
            let proFormat = formats.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) })
            let bayerFormat = formats.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) })
            let mode: RawMode = (chosenMode == .proRAW && proFormat != nil) ? .proRAW : .bayer
            let format: OSType? = mode == .proRAW ? proFormat : bayerFormat
            guard let format else { captureFinished(id: nil, result: .failure(CamError.rawUnavailable)); return }

            // One camera, one roll: the same exposure and colour for every frame.
            let restore = holdExposure(d)
            bursting = true
            // Timed MULTI: every exposure follows the flash setting as it was at the press.
            let flashUsable = flashWanted && flashReady(notify: true)
            let liveSample: [Float]? = flashUsable ? nil : videoQueue.sync { lastFrame.flatMap(MatchSampler.sample) }
            var options = DevelopOptions(look: look, grade: grade, heicMegapixels: heic.megapixels,
                                         crop: zoom, mirror: d.position == .front)
            options.recipe = recipe
            options.targetMidtone = liveSample.flatMap(MatchSampler.midtone)
            options.recoverHighlights = true
            let needBig = heic != .mp12 || zoom > 1

            let collector = MultiExposureCollector(
                count: count, interval: interval, blend: blend, options: options, developQueue: developQueue,
                willCapture: { [weak self] in self?.blink() },
                captured: { [weak self] in
                    self?.sessionQueue.async { restore(); self?.bursting = false }
                },
                finished: { [weak self] result in
                    guard let self else { return }
                    self.sessionQueue.async { self.multiInFlight = nil }
                    self.captureFinished(id: nil, result: result)
                })
            multiInFlight = collector
            let start = DispatchTime.now()
            for i in 0..<count {
                sessionQueue.asyncAfter(deadline: start + interval * Double(i)) { [self] in
                    let s = AVCapturePhotoSettings(rawPixelFormatType: format)
                    if mode == .proRAW { s.maxPhotoDimensions = photoOutput.maxPhotoDimensions }   // always the whole sensor
                    s.photoQualityPrioritization = .speed
                    if flashUsable { _ = applyFlash(s, wanted: true, what: "multi \(i + 1)/\(count)") }
                    collector.expect(s.uniqueID, index: i)
                    photoOutput.capturePhoto(with: s, delegate: collector)
                }
            }
        }
    }

    /// FREE multiple exposure: each press takes the next frame, with whatever exposure and settings
    /// are on at that moment (nothing held). After the last frame the run is merged and saved.
    func captureFree() {
        let chosenMode = rawMode, look = baseLook, grade = grade, angle = captureAngle
        let recipe = self.look
        let zoom = currentZoom, heic = heicSize
        let count = multiCount, blend = multiBlend
        let flashWanted = flashOn
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        sessionQueue.async { [self] in
            guard configured, let d = device else {
                DispatchQueue.main.async { self.errorMessage = CamError.noCamera.localizedDescription }
                return
            }
            let shotAngle = shotRotation(fallback: angle)
            if let c = photoOutput.connection(with: .video), c.isVideoRotationAngleSupported(shotAngle) {
                c.videoRotationAngle = shotAngle
            }
            let formats = photoOutput.availableRawPhotoPixelFormatTypes
            let proFormat = formats.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) })
            let bayerFormat = formats.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) })
            let mode: RawMode = (chosenMode == .proRAW && proFormat != nil) ? .proRAW : .bayer
            guard let format = mode == .proRAW ? proFormat : bayerFormat else {
                DispatchQueue.main.async { self.errorMessage = CamError.rawUnavailable.localizedDescription }
                return
            }
            let run: FreeMultiRun
            if let r = freeRun { run = r } else {
                run = FreeMultiRun(count: count, blend: blend, developQueue: developQueue,
                                   willCapture: { [weak self] in self?.blink() })
                freeRun = run
            }
            let s = AVCapturePhotoSettings(rawPixelFormatType: format)
            if mode == .proRAW { s.maxPhotoDimensions = photoOutput.maxPhotoDimensions }   // always the whole sensor
            s.photoQualityPrioritization = .speed
            // FREE: flash per shot, as set at this press.
            let flashed = applyFlash(s, wanted: flashWanted, what: "free \(run.requested + 1)/\(run.count)")
            let liveSample: [Float]? = flashed ? nil : videoQueue.sync { lastFrame.flatMap(MatchSampler.sample) }
            var options = DevelopOptions(look: look, grade: grade, heicMegapixels: heic.megapixels,
                                         crop: zoom, mirror: d.position == .front)
            options.recipe = recipe
            options.targetMidtone = liveSample.flatMap(MatchSampler.midtone)
            options.recoverHighlights = true
            run.shoot(s, options: options, output: photoOutput)
            let taken = run.requested, total = run.count, id = ObjectIdentifier(run)
            DispatchQueue.main.async { self.freeShown = id; self.freeTaken = taken; self.freeCount = total }
            if taken >= total {
                // Let the counter show N / N for a moment before it goes.
                endFree(keep: true, resetAfter: 0.8)
            }
        }
    }

    /// Stop the FREE run: keep merges the frames taken so far, discard drops them.
    func stopFree(keep: Bool) {
        sessionQueue.async { self.endFree(keep: keep, resetAfter: 0) }
    }

    /// sessionQueue.
    private func endFree(keep: Bool, resetAfter delay: Double) {
        guard let run = freeRun else { return }
        freeRun = nil
        let id = ObjectIdentifier(run)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            // Only if the counter still shows this run (a new one may have started meanwhile).
            if self.freeShown == id { self.freeShown = nil; self.freeTaken = 0; self.freeCount = 0 }
        }
        if keep { DispatchQueue.main.async { self.processingCount += 1 } }
        freeEnding[id] = run
        run.end(keep: keep) { [weak self] result in
            self?.sessionQueue.async { self?.freeEnding[id] = nil }
            if keep { self?.captureFinished(id: nil, result: result) }
        }
    }

    // MARK: - Flash

    /// sessionQueue: can the flash fire now? Not on the selfie camera or a lens without one; iOS also
    /// switches it off for a while when the phone is hot or the battery low (then: a short notice).
    private func flashReady(notify: Bool) -> Bool {
        guard let d = device, d.position != .front, d.hasFlash,
              photoOutput.supportedFlashModes.contains(.on) else { return false }
        guard d.isFlashAvailable else {
            if notify {
                DispatchQueue.main.async {
                    self.errorMessage = "Flash not available right now (phone too hot or battery low): taken without flash."
                }
            }
            return false
        }
        return true
    }

    /// sessionQueue: switch the flash on for this shot if it's wanted and can fire. Returns whether it
    /// was set. Logs what the camera was set to (Debug › match-log.txt), so a test shows how iOS
    /// treats the flash with manual ISO / shutter.
    @discardableResult
    private func applyFlash(_ s: AVCapturePhotoSettings, wanted: Bool, what: String) -> Bool {
        guard wanted, flashReady(notify: true) else { return false }
        s.flashMode = .on
        let m = manual
        let exposure = m.isoAuto && m.shutterAuto ? "auto"
            : (!m.isoAuto && !m.shutterAuto ? "manual" : (m.isoAuto ? "shutter manual" : "ISO manual"))
        let iso = device.map { Int($0.iso.rounded()) } ?? 0
        let dur = device?.exposureDuration.seconds ?? 0
        let shutterText = dur > 0 ? (dur < 1 ? "1/\(Int((1 / dur).rounded()))" : String(format: "%.1f", dur)) : "?"
        let line = "flash asked · \(what) · exposure \(exposure) · before: ISO \(iso) \(shutterText) s"
        DispatchQueue.global(qos: .utility).async { MatchDebug.log(line) }
        return true
    }

    /// sessionQueue: lock auto exposure / auto white balance where they're on; returns how to undo it.
    private func holdExposure(_ d: AVCaptureDevice) -> () -> Void {
        guard (try? d.lockForConfiguration()) != nil else { return {} }
        let autoExposure = d.exposureMode == .continuousAutoExposure && d.isExposureModeSupported(.locked)
        let autoWB = d.whiteBalanceMode == .continuousAutoWhiteBalance && d.isWhiteBalanceModeSupported(.locked)
        if autoExposure { d.exposureMode = .locked }
        if autoWB { d.whiteBalanceMode = .locked }
        d.unlockForConfiguration()
        return {
            guard (try? d.lockForConfiguration()) != nil else { return }
            if autoExposure { d.exposureMode = .continuousAutoExposure }
            if autoWB { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            d.unlockForConfiguration()
        }
    }

    private func captureFinished(id: Int64?, result: Result<UIImage?, Error>) {
        sessionQueue.async {
            if let id { self.inFlight[id] = nil }
            // A double-tap ProRAW shot is saved: back to sensor RAW.
            if self.quickProRAW && self.inFlight.isEmpty { self.setQuickProRAW(false) }
        }
        DispatchQueue.main.async {
            self.processingCount = max(0, self.processingCount - 1)
            switch result {
            case .success(let thumb): if let thumb { self.lastThumbnail = thumb; self.lastShotID = nil }
            case .failure(let error): self.errorMessage = error.localizedDescription
            }
        }
    }

    private func blink() {
        DispatchQueue.main.async {
            self.shutterBlink = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { self.shutterBlink = false }
        }
    }
}

// MARK: - Faces (Shai, 2026-12-15)

extension CameraController: AVCaptureMetadataOutputObjectsDelegate {
    /// sessionQueue. With Face detection on and no tapped spot, focus and exposure follow the biggest face
    /// in view, and the focus square with them. No face for a moment → back to the centre.
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard facesOn, !tapChoseSpot else { return }
        guard manual.focusAuto || (manual.isoAuto && manual.shutterAuto) else { return }
        // Only faces inside the visible frame (48 mm and MACRO are crops of the sensor).
        let half = 0.5 / max(currentZoom, 1)
        let faces = objects.compactMap { $0 as? AVMetadataFaceObject }.filter {
            abs($0.bounds.midX - 0.5) <= half && abs($0.bounds.midY - 0.5) <= half
        }
        guard let face = faces.max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })
        else {
            guard followedFace != nil else { return }
            // Faces flicker out for a frame or two; wait before giving up on it.
            sessionQueue.asyncAfter(deadline: .now() + 0.7) { [self] in
                if followedFace != nil, !tapChoseSpot, Date().timeIntervalSince(lastFaceSeen) > 0.6 { dropFace() }
            }
            return
        }
        lastFaceSeen = Date()
        let c = CGPoint(x: face.bounds.midX, y: face.bounds.midY)
        if let f = followedFace, hypot(c.x - f.x, c.y - f.y) < 0.015 { return }   // small moves: leave it
        if followedFace == nil { MatchDebug.log(String(format: "face: following (%.2f, %.2f)", c.x, c.y)) }
        followedFace = c
        focusSpot = c
        pointFocus(at: c)
        publishFace(c)
    }
}

// MARK: - Live preview frames

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var image = CIImage(cvPixelBuffer: buffer)
        if previewCrop > 1 {
            let e = image.extent
            let w = e.width / previewCrop, h = e.height / previewCrop
            image = image.cropped(to: CGRect(x: e.midX - w / 2, y: e.midY - h / 2, width: w, height: h))
                .transformed(by: CGAffineTransform(translationX: -(e.midX - w / 2), y: -(e.midY - h / 2)))
        }
        // Downscale to screen size first so the LUT only runs on the pixels we show.
        let target = renderer.targetSize
        if target.width > 0 {
            let s = min(target.width / image.extent.width, target.height / image.extent.height)
            if s < 1 { image = image.transformed(by: CGAffineTransform(scaleX: s, y: s)) }
        }
        lastFrame = image                                       // un-graded, for calibration
        if let match = matchApplier { image = match.apply(image) }   // → looks like the RAW develop
        if let sink = stripSink, frameCount % 6 == 0 {        // ~5 fps to the LUT strip
            let e = image.extent
            let f = CIFilter.lanczosScaleTransform()
            f.inputImage = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            f.scale = Float(200 / max(e.width, e.height))
            f.aspectRatio = 1
            if let small = f.outputImage { sink(small) }
        }
        if !lookRecipe.isNeutral || lookApplier != nil {
            let e = image.extent
            image = EditPipeline.process(EditPipeline.previewWBShift(image, lookRecipe), lookRecipe,
                                         applier: lookApplier, peak: 1).cropped(to: e)
        }
        renderer.push(image)

        frameCount += 1
        if frameCount % 8 == 0 { updateHistogram(image) }
    }

    private func updateHistogram(_ image: CIImage) {
        let count = 32
        histogramFilter.inputImage = image
        histogramFilter.extent = image.extent
        histogramFilter.count = count
        histogramFilter.scale = 1
        guard let output = histogramFilter.outputImage else { return }
        var bins = [Float](repeating: 0, count: count * 4)
        histogramContext.render(output, toBitmap: &bins, rowBytes: count * 16,
                                bounds: CGRect(x: 0, y: 0, width: count, height: 1),
                                format: .RGBAf, colorSpace: nil)
        var lum = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let r: Float = bins[i * 4], g: Float = bins[i * 4 + 1], b: Float = bins[i * 4 + 2]
            lum[i] = 0.3 * r + 0.59 * g + 0.11 * b
        }
        let peak: Float = max(lum.max() ?? 1, 1e-6)
        lum = lum.map { (v: Float) -> Float in min(1, (v / peak).squareRoot()) }
        DispatchQueue.main.async { self.histogram = lum }
    }
}
