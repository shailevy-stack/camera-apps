import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

/// errorcam's camera: sensor RAW only, main back camera, the sensor deliberately starved (DEPTH)
/// and pushed back up, long shutters rebuilt from short frames.
///
/// Metering: the camera's own meter is read once on auto, then the scene's light (`k`, ISO × seconds
/// for a correct exposure) is tracked from `exposureTargetOffset` while errorcam drives the sensor itself.
/// @Published properties are main-thread only; everything touching AVCaptureDevice runs on `sessionQueue`.
final class ErrorCamera: NSObject, ObservableObject {

    // MARK: - Controls (main)

    @Published var depth: Double = UserDefaults.standard.object(forKey: "depth") as? Double ?? 4 {
        didSet { UserDefaults.standard.set(depth, forKey: "depth"); pushControls() }
    }
    /// nil = automatic: one frame, as short as DEPTH asks.
    @Published var shutter: Double? = UserDefaults.standard.object(forKey: "shutter") as? Double {
        didSet { UserDefaults.standard.set(shutter, forKey: "shutter"); pushControls() }
    }
    @Published var ev: Double = UserDefaults.standard.object(forKey: "ev") as? Double ?? 0 {
        didSet { UserDefaults.standard.set(ev, forKey: "ev"); pushControls() }
    }
    @Published var longMode: LongMode = LongMode(rawValue: UserDefaults.standard.string(forKey: "longMode") ?? "") ?? .confetti {
        didSet { UserDefaults.standard.set(longMode.rawValue, forKey: "longMode"); pushControls() }
    }
    /// RAW on: keep a master for the editor (single frames also save their DNG to Photos).
    /// Flash: ON / OFF only (never AUTO), remembered. Never on the selfie camera; LIVE ND (video frames)
    /// can't take it. Read at each press, so in MULTI FREE it can change from shot to shot.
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
    @Published var saveRaw: Bool = UserDefaults.standard.bool(forKey: "saveRaw") {
        didSet { UserDefaults.standard.set(saveRaw, forKey: "saveRaw") }
    }
    @Published var mode: FilmMode = FilmMode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .colour {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "mode"); updateLook() }
    }
    /// Multiple exposure: number of presses merged into one photo (1 = off), seconds between them, blend.
    @Published var multiCount: Int = max(1, min(5, UserDefaults.standard.integer(forKey: "multiCount"))) {
        didSet { UserDefaults.standard.set(multiCount, forKey: "multiCount") }
    }
    /// Seconds between exposures, or `freeInterval`: one press per exposure, at the user's pace.
    /// (A new key: the old interval list is gone, so everyone starts fresh.)
    @Published var multiInterval: Double = {
        let v = UserDefaults.standard.double(forKey: "multiPace")
        return ErrorCamera.multiIntervals.contains(v) ? v : 0.5
    }() {
        didSet {
            UserDefaults.standard.set(multiInterval, forKey: "multiPace")
            if multiInterval != Self.freeInterval { UserDefaults.standard.set(multiInterval, forKey: "multiTimedPace") }
        }
    }
    static let timedIntervals: [Double] = [0.2, 0.5, 1.0]
    /// The panel's FREE chip (Shai, 2026-12-17): MULTI on, FREE, no count.
    func chooseFree() {
        if multiCount < 2 { multiCount = 2 }                // only arms MULTI; FREE has no count
        multiInterval = Self.freeInterval
    }
    /// A ×N chip: a timed multiple of N; from FREE, back to the last timed interval.
    func chooseCount(_ n: Int) {
        multiCount = n
        if multiIsFree {
            let v = UserDefaults.standard.double(forKey: "multiTimedPace")
            multiInterval = Self.timedIntervals.contains(v) ? v : 0.5
        }
    }
    static let freeInterval: Double = -1
    static let multiIntervals: [Double] = [0.2, 0.5, 1.0, freeInterval]
    var multiIsFree: Bool { multiInterval == Self.freeInterval }
    /// FREE has no set count: shoot until [DONE], up to this many (Shai, 2026-12-17).
    static let freeMax = 100
    /// FREE multiple exposure in progress: exposures taken so far (0 = no run) and how many it takes.
    @Published private(set) var freeTaken = 0
    @Published private(set) var freeCount = 0
    /// main: the run being shot, and the run the counter shows.
    private var freeRun: FreeMultiStack?
    private var freeShown: ObjectIdentifier?
    @Published var multiBlend: MultiBlend = MultiBlend(rawValue: UserDefaults.standard.string(forKey: "multiBlend") ?? "") ?? .average {
        didSet { UserDefaults.standard.set(multiBlend.rawValue, forKey: "multiBlend") }
    }

    // MARK: - Readouts (main)

    @Published private(set) var limits = SensorLimits()
    /// What the next press will do.
    @Published private(set) var plan: ExposurePlan?
    /// What the viewfinder runs at.
    @Published private(set) var previewPlan: ExposurePlan?
    /// Scene light, ISO × seconds for a correct exposure (EV comp not included). nil while metering.
    @Published private(set) var sceneK: Double?
    @Published private(set) var meterOffset: Double = 0
    /// e.g. "EXPOSE 03/12" or "DEVELOP 2/12" while a press is being worked on.
    @Published private(set) var status: String?
    /// True from the press until the last frame is taken.
    @Published private(set) var exposing = false
    @Published private(set) var processingCount = 0
    @Published private(set) var lastThumbnail: UIImage?
    /// The library's newest photo was deleted (Shai, 2026-12-16): drop the thumbnail of the last shot, so the
    /// viewfinder shows the newest photo still there.
    func clearThumbnail() { lastThumbnail = nil }
    /// The developed photo, shown over the viewfinder for a moment after each shot.
    @Published var reviewImage: UIImage?
    @Published private(set) var shutterBlink = false
    @Published var errorMessage: String?
    @Published private(set) var histogram: [Float] = []
    @Published private(set) var isFocusing = false
    @Published private(set) var lenses: [Lens] = []
    @Published private(set) var currentLensID: String?
    @Published private(set) var isFront = false

    let renderer = PreviewRenderer()

    // MARK: - Session internals (sessionQueue)

    private struct Controls { var depth: Double; var shutter: Double?; var ev: Double; var longMode: LongMode = .confetti }

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "error.session")
    private let videoQueue = DispatchQueue(label: "error.video", qos: .userInteractive)
    private let developQueue = DispatchQueue(label: "error.develop", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()

    private var configured = false
    private var device: AVCaptureDevice?
    private var sensor = SensorLimits()
    private var controls = Controls(depth: 4, shutter: nil, ev: 0)
    /// log2 of the scene's k.
    private var logK: Double?
    /// The last reading taken on auto exposure.
    private var anchorK: Double?
    private var meterStart = Date()
    private var appliedPreview: (iso: Double, duration: Double, at: Date)?
    private var capturing = false
    private var inFlight: [Int64: FrameDelegate] = [:]
    private var input: AVCaptureDeviceInput?
    private var devices: [String: AVCaptureDevice] = [:]
    private var frontDevice: AVCaptureDevice?
    private var lensTable: [String: Lens] = [:]
    /// Centre crop of the current lens (2 = 48 mm from the main camera, 200 mm from the tele).
    private var currentZoom: CGFloat = 1
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    /// Each camera's upright angle (the 17 Pro's selfie sensor is mounted differently).
    private var portraitAngle: [String: CGFloat] = [:]
    private var deviceIsPortrait = true

    /// LIVE ND frame slot.
    private let liveNDFrame: Double = 1.0 / 30

    // videoQueue only
    /// LIVE ND in progress: frames at or after `from` go into the stack.
    private var collector: (stack: FrameStack, from: CMTime, needed: Int, exposure: Int)?
    private var liveNDSeen = 0
    /// Average linear brightness of the viewfinder (correctly exposed, EXP.COMP included) — LIVE ND's target.
    private var viewfinderMean: Double = 0
    private var livePush: Double = 0
    private var previewCrop: CGFloat = 1
    private var lookApplier: LUTApplier?
    private var frameCount = 0
    private let histogramFilter = CIFilter.areaHistogram()
    private let histogramContext = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    // main only
    private var pollTimer: Timer?
    private var lastBackLensID: String?

    override init() {
        super.init()
        controls = Controls(depth: depth, shutter: shutter, ev: ev, longMode: longMode)
        updateLook()
        NotificationCenter.default.addObserver(self, selector: #selector(subjectAreaChanged),
                                               name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        NotificationCenter.default.addObserver(self, selector: #selector(orientationChanged),
                                               name: UIDevice.orientationDidChangeNotification, object: nil)
        // Leaving the app drops a FREE multiple exposure in progress (no moment to ask).
        NotificationCenter.default.addObserver(self, selector: #selector(appLeft),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    @objc private func appLeft() { stopFree(keep: false) }

    /// main: stop the FREE run — keep blends the exposures taken so far, discard drops them.
    func stopFree(keep: Bool) {
        guard let run = freeRun else { return }
        freeRun = nil
        freeShown = nil
        freeTaken = 0
        freeCount = 0
        run.end(keep: keep)
    }

    /// main: a new FREE run.
    private func startFree() -> FreeMultiStack {
        let run = FreeMultiStack(count: Self.freeMax, blend: multiBlend)
        run.onSettled = { [weak self] run, keep in
            self?.developQueue.async { self?.settleFree(run, keep: keep) }
        }
        freeRun = run
        return run
    }

    /// developQueue: every exposure of the run is in.
    private func settleFree(_ run: FreeMultiStack, keep: Bool) {
        guard keep else { run.discard(); return }
        DispatchQueue.main.async { self.processingCount += 1; self.status = "SAVE" }
        guard let out = run.finish() else { fail(CamError.developFailed); return }
        save(out.result, stack: out.stack)
    }

    @objc private func orientationChanged() {
        let o = UIDevice.current.orientation
        guard o.isPortrait || o.isLandscape else { return }
        let portrait = o == .portrait
        sessionQueue.async { self.deviceIsPortrait = portrait }
    }

    // MARK: - Start / pause

    func start() async {
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            await MainActor.run { self.errorMessage = "ERR camera access denied. Settings › KORN" }
            return
        }
        sessionQueue.async { [self] in
            if !configured { configureSession() }
            if !session.isRunning {
                session.startRunning()
                remeter()
            }
            DispatchQueue.main.async { self.startPolling() }
        }
    }

    func pause() {
        pollTimer?.invalidate()
        pollTimer = nil
        sessionQueue.async { [self] in
            if session.isRunning && !capturing { session.stopRunning() }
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

        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        if session.canAddOutput(videoOutput) {
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            session.addOutput(videoOutput)
        }
        photoOutput.isAppleProRAWEnabled = false                 // sensor RAW only: one frame, no Apple fusion
        photoOutput.maxPhotoQualityPrioritization = .speed
        session.commitConfiguration()
        deviceChanged(wide)

        // Lens row in 35 mm equivalents: 13 · 24 · 48 (2× crop of the main camera) · 100 · 200 (2× crop of the tele).
        let wideFOV = Double(wide.activeFormat.videoFieldOfView)
        var lensList: [Lens] = []
        for d in found {
            let fov = Double(d.activeFormat.videoFieldOfView)
            let rel = tan(wideFOV * .pi / 360) / tan(fov * .pi / 360)
            let focal: Int
            switch d.deviceType {
            case .builtInUltraWideCamera: focal = 13
            case .builtInWideAngleCamera: focal = 24
            default: focal = Int((24 * rel / 5).rounded() * 5)
            }
            lensList.append(Lens(id: "\(d.uniqueID)@1", deviceID: d.uniqueID, zoom: 1, focal: focal))
            // MACRO, like Apparat and Apple's Camera: the ultra-wide (where it focuses close) cropped to the
            // main camera's view, about 1.85×.
            if d.deviceType == .builtInUltraWideCamera, d.isFocusModeSupported(.continuousAutoFocus),
               d.minimumFocusDistance > 0, d.minimumFocusDistance < 60, rel > 0 {
                let crop = min(1 / rel, d.activeFormat.videoMaxZoomFactor)
                lensList.append(Lens(id: "\(d.uniqueID)@macro", deviceID: d.uniqueID, zoom: crop, focal: 24, macro: true))
            }
            if d.deviceType == .builtInWideAngleCamera || d.deviceType == .builtInTelephotoCamera, Self.has48MP(d) {
                lensList.append(Lens(id: "\(d.uniqueID)@2", deviceID: d.uniqueID, zoom: 2, focal: focal * 2))
            }
        }
        lensList.sort { ($0.macro ? 0 : $0.focal) < ($1.macro ? 0 : $1.focal) }   // MACRO first
        lensTable = Dictionary(uniqueKeysWithValues: lensList.map { ($0.id, $0) })
        let startID = "\(wide.uniqueID)@1"
        DispatchQueue.main.async {
            self.lenses = lensList
            self.currentLensID = startID
            self.lastBackLensID = startID
        }
        configured = true
    }

    /// sessionQueue, inside a configuration block.
    private func attach(_ newDevice: AVCaptureDevice) {
        if let input { session.removeInput(input) }
        guard let newInput = try? AVCaptureDeviceInput(device: newDevice), session.canAddInput(newInput) else {
            if let input, session.canAddInput(input) { session.addInput(input) }
            DispatchQueue.main.async { self.errorMessage = CamError.noCamera.localizedDescription }
            return
        }
        session.addInput(newInput)
        input = newInput
        device = newDevice
    }

    /// sessionQueue: a new camera is live — rotation, limits, focus, and a fresh meter reading.
    private func deviceChanged(_ d: AVCaptureDevice) {
        rotationObservation = nil
        let rc = AVCaptureDevice.RotationCoordinator(device: d, previewLayer: nil)
        rotationCoordinator = rc
        let id = d.uniqueID
        rotationObservation = rc.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] rc, _ in
            let angle = rc.videoRotationAngleForHorizonLevelCapture
            self?.sessionQueue.async { self?.learnPortraitAngle(angle, deviceID: id) }
        }
        configureVideoConnection()

        let fmt = d.activeFormat
        sensor = SensorLimits(minISO: Double(fmt.minISO), maxISO: Double(max(fmt.maxISO, fmt.minISO + 1)),
                              minDuration: fmt.minExposureDuration.seconds,
                              maxDuration: max(min(fmt.maxExposureDuration.seconds, 1.0), fmt.minExposureDuration.seconds * 2))
        let s = sensor
        DispatchQueue.main.async { self.limits = s }

        if (try? d.lockForConfiguration()) != nil {
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            d.unlockForConfiguration()
        }
        if session.isRunning { remeter() }
        // Say it right away when this camera has no sensor RAW (some selfie cameras), not on the shutter.
        sessionQueue.async { [self] in
            let raw = photoOutput.availableRawPhotoPixelFormatTypes.contains(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) })
            if !raw { DispatchQueue.main.async { self.errorMessage = "ERR no sensor RAW on this camera. Pick another lens" } }
        }
    }

    /// A 2× crop only makes sense on a 48 MP sensor (12 MP left); on 12 MP sensors it would be 3 MP.
    private static func has48MP(_ d: AVCaptureDevice) -> Bool {
        let widest = d.formats.flatMap { $0.supportedMaxPhotoDimensions }.map { Int($0.width) }.max() ?? 0
        return widest >= 7000
    }

    /// The viewfinder is portrait-locked: learn each camera's upright angle once, while the phone is upright.
    private func learnPortraitAngle(_ angle: CGFloat, deviceID: String) {
        guard device?.uniqueID == deviceID, portraitAngle[deviceID] == nil, deviceIsPortrait else { return }
        portraitAngle[deviceID] = angle
        configureVideoConnection()
    }

    private func configureVideoConnection() {
        guard let c = videoOutput.connection(with: .video) else { return }
        let angle = device.flatMap { portraitAngle[$0.uniqueID] } ?? 90
        if c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
        if c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = device?.position == .front                 // selfie view mirrors
        }
    }

    // MARK: - Lenses / flip

    func selectLens(_ id: String) {
        guard !exposing, id != currentLensID || isFront else { return }
        currentLensID = id
        lastBackLensID = id
        isFront = false
        sessionQueue.async { [self] in
            guard let lens = lensTable[id], let d = devices[lens.deviceID] else { return }
            switchTo(d, zoom: lens.zoom)
            // MACRO holds autofocus to close range; any other lens lets it go.
            if d.isAutoFocusRangeRestrictionSupported, (try? d.lockForConfiguration()) != nil {
                d.autoFocusRangeRestriction = lens.macro ? .near : .none
                d.unlockForConfiguration()
            }
        }
    }

    /// Flip between the selfie camera and the last back lens.
    func toggleFront() {
        guard !exposing else { return }
        if isFront {
            if let id = lastBackLensID { selectLens(id) }
            return
        }
        isFront = true
        sessionQueue.async { [self] in
            guard let d = frontDevice else {
                DispatchQueue.main.async { self.isFront = false; self.errorMessage = "ERR no front camera" }
                return
            }
            switchTo(d, zoom: 1)
        }
    }

    /// sessionQueue: swap the camera (if needed) and set its crop. The crop is errorcam's own, on the
    /// viewfinder and on the developed RAW; the DNG keeps the whole sensor.
    private func switchTo(_ d: AVCaptureDevice, zoom: CGFloat) {
        guard !capturing else { return }
        if d.uniqueID != device?.uniqueID {
            session.beginConfiguration()
            attach(d)
            session.commitConfiguration()
            deviceChanged(d)
        }
        currentZoom = zoom
        videoQueue.async { self.previewCrop = zoom }
        // AUTO's handheld shutter follows the focal length (crop included).
        let focal = d.position == .front ? 24.0 : (lensTable.values.first { $0.deviceID == d.uniqueID && abs($0.zoom - zoom) < 0.001 }
            .map { Double($0.focal) } ?? 24)
        sensor.handheld = min(1.0 / 30, 1 / (2 * focal))
        applyPlans()
    }

    // MARK: - Metering (sessionQueue)

    /// The viewfinder is neutral: the camera's own auto exposure runs it, unaffected by DEPTH, SHUTTER
    /// and EV. errorcam reads the scene from that meter and takes the sensor over only to capture.
    private func remeter() {
        guard !capturing, let d = device, (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        meterStart = Date()
        applyBias(d)
        if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
    }

    private func meterStep() {
        guard let d = device, !capturing else { return }
        if d.exposureMode != .continuousAutoExposure { remeter(); return }
        let iso = Double(d.iso), dur = d.exposureDuration.seconds
        let off = Double(d.exposureTargetOffset)
        guard iso > 0, dur > 0, dur.isFinite, off.isFinite, abs(off) < 4 else { return }
        // What a correct exposure takes right now. The viewfinder runs at EXP.COMP's bias: take it out,
        // since the plan adds EV itself.
        let reading = log2(iso * dur) - off - Double(d.exposureTargetBias)

        if logK == nil {
            let waited = Date().timeIntervalSince(meterStart)
            guard (!d.isAdjustingExposure && waited > 0.3) || waited > 1.2 else { return }
            logK = reading
        } else {
            let delta = reading - logK!
            if abs(delta) > 0.05 { logK! += delta * (abs(delta) > 1 ? 0.6 : 0.3) }
        }
        applyPlans()
    }

    /// Recompute what the next press will do. The viewfinder isn't touched.
    private func applyPlans() {
        guard let lk = logK else {
            DispatchQueue.main.async { self.plan = nil }
            return
        }
        let c = controls
        let k = pow(2, lk + c.ev)
        var capture = ExposurePlanner.plan(k: k, depth: c.depth, shutter: c.shutter, limits: sensor)
        if capture.stacked, c.longMode == .liveND, let t = c.shutter {
            capture = ExposurePlanner.liveND(k: k, depth: c.depth, shutter: t, limits: sensor, frameDuration: liveNDFrame)
        }
        let off = Double(device?.exposureTargetOffset ?? 0)
        DispatchQueue.main.async {
            if self.plan != capture { self.plan = capture }
            self.sceneK = pow(2, lk)
            if off.isFinite, abs(self.meterOffset - off) > 0.05 { self.meterOffset = off }
        }
    }

    /// EXP.COMP shows in the viewfinder: it biases the camera's auto exposure. Caller holds the lock.
    private func applyBias(_ d: AVCaptureDevice) {
        let b = Float(controls.ev).clamped(to: d.minExposureTargetBias...d.maxExposureTargetBias)
        if d.exposureTargetBias != b { d.setExposureTargetBias(b, completionHandler: nil) }
    }

    /// Caller holds the configuration lock.
    private func setCustom(_ d: AVCaptureDevice, iso: Double, duration: Double, completion: ((CMTime) -> Void)?) {
        guard d.isExposureModeSupported(.custom) else { return }
        let fmt = d.activeFormat
        let durRange = fmt.minExposureDuration.seconds...max(fmt.maxExposureDuration.seconds, fmt.minExposureDuration.seconds)
        let isoValue = Float(iso).clamped(to: fmt.minISO...max(fmt.maxISO, fmt.minISO))
        d.setExposureModeCustom(duration: CMTime(seconds: duration.clamped(to: durRange), preferredTimescale: 1_000_000_000),
                                iso: isoValue, completionHandler: completion)
    }

    private func pushControls() {
        let c = Controls(depth: depth, shutter: shutter, ev: ev, longMode: longMode)
        sessionQueue.async { [self] in
            controls = c
            if !capturing {
                if let d = device, (try? d.lockForConfiguration()) != nil {
                    applyBias(d)
                    d.unlockForConfiguration()
                }
                applyPlans()
            }
        }
    }

    // MARK: - Focus / meter point

    /// Tap: point in portrait image coordinates, 0...1, top-left origin.
    func focusAndMeter(atPortraitPoint p: CGPoint) {
        let z = isFront ? 1 : (lenses.first(where: { $0.id == currentLensID })?.zoom ?? 1)
        let q = CGPoint(x: 0.5 + (p.x - 0.5) / z, y: 0.5 + (p.y - 0.5) / z)      // undo the crop
        let poi = isFront ? CGPoint(x: q.y, y: q.x) : CGPoint(x: q.y, y: 1 - q.x)
        sessionQueue.async { [self] in
            guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }
            if d.isFocusPointOfInterestSupported, d.isFocusModeSupported(.autoFocus) {
                d.focusPointOfInterest = poi
                d.focusMode = .autoFocus
                d.isSubjectAreaChangeMonitoringEnabled = true
            }
            if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = poi }
        }
        sessionQueue.async { self.remeter() }
    }

    @objc private func subjectAreaChanged() {
        sessionQueue.async { [self] in
            guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }
            d.isSubjectAreaChangeMonitoringEnabled = false
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5) }
        }
    }

    // MARK: - Polling

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func poll() {
        sessionQueue.async { [weak self] in
            guard let self, let d = self.device else { return }
            self.meterStep()
            let focusing = d.isAdjustingFocus
            DispatchQueue.main.async { if self.isFocusing != focusing { self.isFocusing = focusing } }
        }
    }

    // MARK: - Look

    private func updateLook() {
        let g = Looks.grade(mode)
        videoQueue.async { self.lookApplier = g.map { LUTApplier(grade: $0) } }
    }

    // MARK: - Controls helpers (main)

    /// Shutter choices: real exposures up to the sensor's limit, longer ones are stacks.
    var shutterRange: ClosedRange<Double> { max(limits.minDuration, 1.0 / 32000)...ExposurePlanner.maxShutter }

    func step(_ c: Control, _ direction: Int) {
        let third = Double(direction) / 3
        switch c {
        case .depth: depth = (((depth + third) * 3).rounded() / 3).clamped(to: 0...ExposurePlanner.maxDepth)
        case .shutter:
            let base = shutter ?? plan?.span ?? 1.0 / 125
            shutter = Self.snapShutter(base * pow(2, third)).clamped(to: shutterRange)
        case .ev: ev = (((ev + third) * 3).rounded() / 3).clamped(to: -3...3)
        }
    }

    func reset(_ c: Control) {
        switch c {
        case .depth: depth = 0
        case .shutter: shutter = nil
        case .ev: ev = 0
        }
    }

    func isDefault(_ c: Control) -> Bool {
        switch c {
        case .depth: depth == 0
        case .shutter: shutter == nil
        case .ev: abs(ev) < 0.01
        }
    }

    /// Dial position in stops (the shutter in log2 seconds), and its range.
    func dialValue(_ c: Control) -> Double {
        switch c {
        case .depth: depth
        case .shutter: log2(shutter ?? plan?.span ?? 1.0 / 125)
        case .ev: ev
        }
    }

    func dialRange(_ c: Control) -> ClosedRange<Double> {
        switch c {
        case .depth: 0...ExposurePlanner.maxDepth
        case .shutter: log2(shutterRange.lowerBound)...log2(shutterRange.upperBound)
        case .ev: -3...3
        }
    }

    /// Set from the dial, snapped to 1/3 stop.
    func setDial(_ c: Control, _ u: Double) {
        let v = ((u.clamped(to: dialRange(c))) * 3).rounded() / 3
        switch c {
        case .depth: if v != depth { depth = v }
        case .shutter:
            let s = pow(2, v).clamped(to: shutterRange)
            if s != shutter { shutter = s }
        case .ev: if v != ev { ev = v }
        }
    }

    /// Whole-stop labels under the dial.
    func dialLabel(_ c: Control, _ u: Double) -> String {
        switch c {
        case .depth: String(format: "%.0f", u)
        case .shutter: Self.shutterText(pow(2, u))
        case .ev: u == 0 ? "0" : String(format: "%+.0f", u)
        }
    }

    func valueText(_ c: Control) -> String {
        switch c {
        case .depth: return String(format: "%04.1f", depth)
        case .shutter: return shutter.map(Self.shutterText) ?? "AUTO"
        case .ev: return String(format: "%+.1f", ev)
        }
    }

    /// Snap to 1/3-stop steps from 1 s so values repeat exactly.
    private static func snapShutter(_ s: Double) -> Double {
        pow(2, (log2(s) * 3).rounded() / 3)
    }

    static func shutterText(_ s: Double) -> String {
        if s >= 0.3 { return String(format: s < 10 ? "%.1fs" : "%.0fs", s) }
        return "1/\(Int((1 / s).rounded()))"
    }

    static func isoText(_ iso: Double) -> String {
        let v = Int(iso.rounded())
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = " "
        f.usesGroupingSeparator = true
        return f.string(from: NSNumber(value: v)) ?? "\(v)"
    }

    // MARK: - Capture

    func capture() {
        guard !exposing else { errorMessage = CamError.busy.localizedDescription; return }
        guard let plan, let sceneK else { errorMessage = "ERR still metering"; return }
        // Multiple exposure: each exposure is a whole errorcam exposure (one frame, CONFETTI or LIVE ND).
        // FREE: one press per exposure, each with its own settings, blended when the run ends.
        let free = multiCount > 1 && multiIsFree
        let multi = multiCount > 1 && !free
        let k = sceneK * pow(2, ev)
        let stack = FrameStack(plan: plan, k: k, mode: mode, depth: depth, ev: ev)
        if multi {
            stack.exposures = multiCount
            stack.blend = multiBlend
            stack.gap = multiInterval
        }
        stack.mirror = isFront
        stack.flash = flashOn && !isFront && !plan.video
        // RAW means a real DNG: only a single frame has one. Multiples and long-shutter stacks are
        // baked into the JPG (their linear masters are 50–100 MB; switched off for now).
        stack.keepMaster = saveRaw
            && (!multi || FrameStack.multiKeepsMaster)
            && (!plan.stacked || FrameStack.stacksKeepMaster)
            && !free
        if let id = currentLensID, !isFront, let lens = lenses.first(where: { $0.id == id }) {
            stack.crop = lens.zoom
            stack.focal = lens.focal
        }
        if free {
            let run = freeRun ?? startFree()
            stack.free = run
            let n = run.press()
            let id = ObjectIdentifier(run)
            freeShown = id
            freeTaken = n
            freeCount = run.count
            if n >= run.count {                                  // the last one: the run ends by itself
                freeRun = nil
                run.end(keep: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {   // N / N stays up a moment
                    if self.freeShown == id { self.freeShown = nil; self.freeTaken = 0; self.freeCount = 0 }
                }
            }
        }
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        processingCount += 1
        exposing = true
        status = Self.exposeStatus(exposure: 0, of: stack.exposures, frame: 0, of: plan.stacked ? plan.frames : 1)

        sessionQueue.async { [self] in
            guard configured, let d = device else { stack.free?.lost(); endCapture(); fail(CamError.noCamera); return }
            capturing = true
            stack.log.add(String(format: "press  logK %@  bias %+.2f  device ISO %.0f  t %.6fs  offset %+.2f  livePush %+.2f  limits ISO %.0f-%.0f  t %.6f-%.3f",
                                 logK.map { String(format: "%.3f", $0) } ?? "nil", Double(d.exposureTargetBias), Double(d.iso), d.exposureDuration.seconds,
                                 Double(d.exposureTargetOffset), videoQueue.sync { livePush },
                                 sensor.minISO, sensor.maxISO, sensor.minDuration, sensor.maxDuration))
            if let c = photoOutput.connection(with: .video),
               var angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture {
                // Held upside down, the photo stays upside down — true to how it was shot (Shai,
                // 2026-12-11). Sideways turns as iOS reports them.
                let upright = portraitAngle[d.uniqueID] ?? 90
                if (Int((angle - upright).rounded()) % 360 + 360) % 360 == 180 { angle = upright }
                if c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
            }
            guard (try? d.lockForConfiguration()) != nil else { stack.free?.lost(); endCapture(); fail(CamError.noCamera); return }
            // One roll: the colour stays the same across the exposures of a multiple.
            if multi, d.isWhiteBalanceModeSupported(.locked) { d.whiteBalanceMode = .locked }
            if plan.video {
                // LIVE ND: lock the frame rate to the slot, set the exposure, and collect frames from the
                // first one that carries it.
                let slot = CMTime(seconds: liveNDFrame, preferredTimescale: 600)
                let fits = d.activeFormat.videoSupportedFrameRateRanges.contains {
                    $0.minFrameDuration <= slot && $0.maxFrameDuration >= slot
                }
                if fits {
                    d.activeVideoMinFrameDuration = slot
                    d.activeVideoMaxFrameDuration = slot
                }
                stack.refMean = videoQueue.sync { viewfinderMean }
                // The stream is portrait-locked: turn its frames the way the phone is held.
                if let shot = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture {
                    let upright = portraitAngle[d.uniqueID] ?? 90
                    var turn = (Double(shot - upright).truncatingRemainder(dividingBy: 360) + 360)
                        .truncatingRemainder(dividingBy: 360)
                    if d.position == .front { turn = (360 - turn).truncatingRemainder(dividingBy: 360) }   // mirrored stream
                    turn = ((turn / 90).rounded() * 90).truncatingRemainder(dividingBy: 360)
                    // Upside down stays upside down, like errorcam's photos: true to how it was shot.
                    stack.videoTurn = turn == 180 ? 0 : turn
                    stack.log.add(String(format: "live nd turn  shot %.0f  upright %.0f  turn %.0f", Double(shot), Double(upright), stack.videoTurn))
                }
                stack.log.add("live nd  slot \(fits ? "locked" : "NOT supported") 1/\(Int(1 / liveNDFrame))s")
                setCustom(d, iso: plan.iso, duration: plan.duration) { [weak self] sync in
                    self?.videoQueue.async { self?.collector = (stack, sync, plan.frames, 0) }
                }
                d.unlockForConfiguration()
                return
            }
            setCustom(d, iso: plan.iso, duration: plan.duration) { [weak self] _ in
                // The sensor now runs at the capture exposure.
                self?.sessionQueue.async { self?.fire(index: 0, exposure: 0, stack: stack, start: Date()) }
            }
            d.unlockForConfiguration()
        }
    }

    /// "EXPOSE", "EXPOSE 03/12", "EXPOSE 2/3", "EXPOSE 2/3 · 03/12" (exposure of a multiple · frame).
    static func exposeStatus(exposure: Int, of exposures: Int, frame: Int, of frames: Int) -> String {
        var parts: [String] = []
        if exposures > 1 { parts.append("\(exposure + 1)/\(exposures)") }
        if frames > 1 { parts.append(String(format: "%02d/%02d", frame, frames)) }
        return parts.isEmpty ? "EXPOSE" : "EXPOSE " + parts.joined(separator: " · ")
    }

    /// sessionQueue: take frame `index` of exposure `exposure`, at its slot in the shutter span.
    private func fire(index: Int, exposure: Int, stack: FrameStack, start: Date) {
        let plan = stack.plan
        let due = start.addingTimeInterval(plan.interval * Double(index))
        let wait = due.timeIntervalSinceNow
        if wait > 0.002 {
            sessionQueue.asyncAfter(deadline: .now() + wait) { self.fire(index: index, exposure: exposure, stack: stack, start: start) }
            return
        }
        guard let format = photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
            AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
        }) else { stack.free?.lost(); endCapture(); fail(CamError.rawUnavailable); return }

        let settings = AVCapturePhotoSettings(rawPixelFormatType: format)
        settings.photoQualityPrioritization = .speed
        if stack.flash && index == 0 { armFlash(settings, stack: stack, exposure: exposure) }
        let id = settings.uniqueID
        let total = plan.frames
        let exposures = stack.exposures
        let lastExposure = exposure == exposures - 1
        DispatchQueue.main.async {
            self.status = Self.exposeStatus(exposure: exposure, of: exposures, frame: index + 1, of: total)
        }
        let delegate = FrameDelegate(
            willCapture: { [weak self] in self?.blink() },
            gotRaw: { [weak self] dng, metadata in
                self?.developQueue.async {
                    let ok = stack.add(dng: dng, metadata: metadata)
                    if !ok { DispatchQueue.main.async { self?.errorMessage = "ERR frame \(index + 1) skipped" } }
                    if index == total - 1 && lastExposure {
                        self?.finish(stack)
                    } else if index == total - 1 {
                        stack.closeExposure()
                    } else {
                        DispatchQueue.main.async {      // frames left to develop once exposing is over
                            if self?.status?.hasPrefix("DEVELOP") == true {
                                self?.status = String(format: "DEVELOP %02d/%02d", index + 2, total)
                            }
                        }
                    }
                }
            },
            done: { [weak self] error in
                guard let self else { return }
                self.sessionQueue.async {
                    self.inFlight[id] = nil
                    if let error {
                        stack.free?.lost()
                        self.endCapture()
                        self.fail(error)
                        return
                    }
                    if index + 1 < total {
                        self.fire(index: index + 1, exposure: exposure, stack: stack, start: start)
                    } else if !lastExposure {
                        // Next exposure of the multiple, after the gap.
                        self.fire(index: 0, exposure: exposure + 1, stack: stack, start: Date().addingTimeInterval(stack.gap))
                    } else {
                        self.endCapture()
                    }
                }
            })
        inFlight[id] = delegate
        photoOutput.capturePhoto(with: settings, delegate: delegate)
    }

    /// sessionQueue: flash on this frame (the first of an exposure) if it can fire. iOS then picks this
    /// frame's ISO and shutter itself, whatever the plan says; the develop pushes from its EXIF.
    private func armFlash(_ settings: AVCapturePhotoSettings, stack: FrameStack, exposure: Int) {
        guard let d = device, d.position != .front, d.hasFlash,
              photoOutput.supportedFlashModes.contains(.on) else { return }
        guard d.isFlashAvailable else {
            stack.log.add("flash  not available (hot / battery)")
            DispatchQueue.main.async { self.errorMessage = "ERR flash not available (hot / battery): shot without it" }
            return
        }
        settings.flashMode = .on
        stack.log.add(String(format: "flash  exposure %d  plan ISO %.0f  t %.6fs", exposure + 1, stack.plan.iso, stack.plan.duration))
    }

    /// sessionQueue: the sensor goes back to the viewfinder.
    private func endCapture() {
        capturing = false
        if let d = device, (try? d.lockForConfiguration()) != nil {
            d.activeVideoMaxFrameDuration = .invalid      // undo any slowdown a long exposure caused
            d.activeVideoMinFrameDuration = .invalid      // and LIVE ND's locked frame rate
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            if d.whiteBalanceMode == .locked, d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                d.whiteBalanceMode = .continuousAutoWhiteBalance      // after a multiple exposure
            }
            applyBias(d)
            d.unlockForConfiguration()
        }
        applyPlans()
        DispatchQueue.main.async {
            self.exposing = false
            if self.status?.hasPrefix("EXPOSE") == true { self.status = "DEVELOP" }
        }
    }

    /// developQueue: the last frame is in.
    private func finish(_ stack: FrameStack) {
        if let run = stack.free {
            // One exposure of a FREE multiple exposure: blended into the run, saved when it ends.
            run.add(stack)
            DispatchQueue.main.async {
                self.processingCount = max(0, self.processingCount - 1)
                if !self.exposing { self.status = nil }
            }
            return
        }
        save(stack.finish(), stack: stack)
    }

    /// developQueue: save a finished picture.
    private func save(_ result: FrameStack.Result, stack: FrameStack) {
        DispatchQueue.main.async {
            if let t = result.thumbnail { self.lastThumbnail = t }
            if let r = result.review { self.reviewImage = r }
            self.status = "SAVE"
        }
        guard let heic = result.heic else { fail(CamError.developFailed); return }
        Task {
            do {
                let id = try await PhotoSaver.save(dng: result.firstDNG, graded: heic)
                if let id {
                    let info = MasterInfo(kind: stack.plan.video ? "video" : (stack.isStack ? "stack" : "dng"),
                                          push: stack.usedPush, mode: stack.mode.rawValue,
                                          crop: Double(stack.crop), mirror: stack.mirror)
                    if let dng = result.firstDNG { MasterStore.save(assetID: id, data: dng, info: info) }
                    else if let m = result.master { MasterStore.save(assetID: id, data: m, info: info) }
                }
                await MainActor.run {
                    self.processingCount = max(0, self.processingCount - 1)
                    if !self.exposing { self.status = nil }
                }
            } catch {
                fail(error)
            }
        }
    }

    private func fail(_ error: Error) {
        DispatchQueue.main.async {
            self.processingCount = max(0, self.processingCount - 1)
            if !self.exposing { self.status = nil }
            self.errorMessage = (error as? LocalizedError)?.errorDescription ?? "ERR \(error.localizedDescription)"
        }
    }

    private func blink() {
        DispatchQueue.main.async {
            self.shutterBlink = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { self.shutterBlink = false }
        }
    }
}

// MARK: - One frame

/// Receives one sensor-RAW frame.
final class FrameDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let willCapture: () -> Void
    private let gotRaw: (Data, [String: Any]) -> Void
    private let done: (Error?) -> Void
    private var error: Error?
    private var gotData = false

    init(willCapture: @escaping () -> Void, gotRaw: @escaping (Data, [String: Any]) -> Void,
         done: @escaping (Error?) -> Void) {
        self.willCapture = willCapture
        self.gotRaw = gotRaw
        self.done = done
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        willCapture()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { self.error = error; return }
        guard photo.isRawPhoto, let data = photo.fileDataRepresentation() else { return }
        gotData = true
        gotRaw(data, photo.metadata)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let e = error ?? self.error ?? (gotData ? nil : CamError.noRawData)
        done(e)
    }
}

// MARK: - Live preview frames

extension ErrorCamera: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if let c = collector, CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sampleBuffer), c.from) >= 0 {
            collectLiveND(CIImage(cvPixelBuffer: buffer), c)
        }
        var image = CIImage(cvPixelBuffer: buffer)
        if previewCrop > 1 {
            let e = image.extent
            let w = e.width / previewCrop, h = e.height / previewCrop
            image = image.cropped(to: CGRect(x: e.midX - w / 2, y: e.midY - h / 2, width: w, height: h))
                .transformed(by: CGAffineTransform(translationX: -(e.midX - w / 2), y: -(e.midY - h / 2)))
        }
        let target = renderer.targetSize
        if target.width > 0 {
            let s = min(target.width / image.extent.width, target.height / image.extent.height)
            if s < 1 { image = image.transformed(by: CGAffineTransform(scaleX: s, y: s)) }
        }
        // The push, as the develop will do it: linear gain on what the sensor delivered.
        if abs(livePush) > 0.02 {
            let f = CIFilter.exposureAdjust()
            f.inputImage = image
            f.ev = Float(livePush)
            if let out = f.outputImage { image = out }
        }
        if collector == nil, frameCount % 8 == 0 { viewfinderMean = ErrorDeveloper.meanLuma(image) }
        if let look = lookApplier { image = look.apply(image) }
        renderer.push(image)

        frameCount += 1
        if frameCount % 8 == 0 { updateHistogram(image) }
    }

    /// videoQueue: one LIVE ND frame. Rendered into the stack right away (the buffer is reused).
    private func collectLiveND(_ frame: CIImage, _ c: (stack: FrameStack, from: CMTime, needed: Int, exposure: Int)) {
        liveNDSeen += 1
        if !c.stack.addVideo(frame) { c.stack.log.add("video frame \(liveNDSeen) skipped") }
        let n = liveNDSeen
        DispatchQueue.main.async {
            self.status = Self.exposeStatus(exposure: c.exposure, of: c.stack.exposures, frame: n, of: c.needed)
        }
        guard n >= c.needed else { return }
        collector = nil
        liveNDSeen = 0
        if c.exposure + 1 < c.stack.exposures {
            // Multiple exposure: this run is one exposure; the next starts after the gap, same settings.
            c.stack.closeExposure()
            videoQueue.asyncAfter(deadline: .now() + c.stack.gap) {
                self.collector = (c.stack, .zero, c.needed, c.exposure + 1)
            }
            return
        }
        sessionQueue.async { self.endCapture() }
        developQueue.async { self.finish(c.stack) }
    }

    private func updateHistogram(_ image: CIImage) {
        let count = 48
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
