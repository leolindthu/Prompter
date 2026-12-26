import AVFoundation
import Photos
import UIKit

/// Camera and microphone: picture on the screen, take on the phone, sound to the speech engine.
/// The camera can flip and zoom while it records; the take goes on in one file.
final class Camera: NSObject, ObservableObject {
    enum BlurKind: String { case everywhere, apple }
    enum Stabilization: String { case off, light, strong }

    // MARK: What the screen shows (main queue)

    @Published private(set) var isRecording = false
    @Published private(set) var recordingSince: Date?
    @Published private(set) var front = true
    @Published private(set) var zoom = 1.0            // as the Camera app shows it: 0.5, 1, 2, 3 ...
    @Published private(set) var zoomSteps: [Double] = [1]
    @Published private(set) var mics: [AVAudioSessionPortDescription] = []
    @Published private(set) var micName = ""
    @Published private(set) var micIsExternal = false
    @Published private(set) var level: Float = 0      // 0 ... 1
    @Published private(set) var notice = ""
    @Published private(set) var lastTake: URL?
    @Published private(set) var hasAppleBlur = false // this iPhone and iOS can do Apple Cinematic

    @Published var blurOn = UserDefaults.standard.bool(forKey: "blurOn") {
        didSet { UserDefaults.standard.set(blurOn, forKey: "blurOn"); blurChanged() }
    }
    /// Apple Cinematic, on an iPhone that can do it. Else the blur of this app does the work.
    @Published var blurKind = BlurKind(rawValue: UserDefaults.standard.string(forKey: "blurKind") ?? "") ?? .apple {
        didSet { UserDefaults.standard.set(blurKind.rawValue, forKey: "blurKind"); blurChanged() }
    }
    @Published var blurStrength = UserDefaults.standard.object(forKey: "blurStrength") as? Double ?? 0.6 {
        didSet { UserDefaults.standard.set(blurStrength, forKey: "blurStrength"); blurStrengthChanged() }
    }
    @Published var stabilization = Settings.savedStabilization {
        didSet {
            UserDefaults.standard.set(stabilization.rawValue, forKey: "stabilization")
            let kind = stabilization
            queue.async {
                self.config.stabilization = kind
                if self.session.outputs.isEmpty { return } // simulator run: no camera
                self.useCamera(front: self.usingFront)
            }
        }
    }

    let session = AVCaptureSession()
    let speech = SpeechEngine()
    /// Shows the frames that go into the take: same crop, same blur. The preview view puts it on top of
    /// the camera's own preview layer. That one is seen before the first frame, and with strong
    /// stabilization: the frames of the take then come one or two seconds late.
    let screen = AVSampleBufferDisplayLayer()

    // MARK: Only touched on `queue`

    private let queue = DispatchQueue(label: "prompter.capture", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let videoOut = AVCaptureVideoDataOutput()
    private let audioOut = AVCaptureAudioDataOutput()
    private let faceOut = AVCaptureMetadataOutput() // Apple Cinematic needs the faces and bodies it finds
    private var config = Settings()
    private var videoInput: AVCaptureDeviceInput?
    private var usingFront = true
    private var appleBlurRuns = false
    private var zoomBase: CGFloat = 1                // device zoom that the Camera app calls 1x
    private var zoomRange: ClosedRange<CGFloat> = 1...1
    private var pinchStart: CGFloat = 1
    private let blur = PortraitBlur()
    private var blurFailed = false
    private var writer: TakeWriter?
    private var closing: Closing?                    // the take before: its last pictures still come in
    private var isLive = false                       // the screen shows the camera, not the frames of the take
    private var canDoApple = false
    private var delay = 0.0                          // seconds from the lens to the app, last frame
    private var dropBefore = CMTime.zero // after a change of camera: frames from before the zoom is set
    private var lightWatch: NSKeyValueObservation?

    private var saveTask = UIBackgroundTaskIdentifier.invalid
    private var levelTimer: Timer?
    private var noticeNumber = 0
    private var modelPercent = 0

    private struct Settings {
        var blurOn = UserDefaults.standard.bool(forKey: "blurOn")
        var blurKind = BlurKind(rawValue: UserDefaults.standard.string(forKey: "blurKind") ?? "") ?? .apple
        var blurStrength = UserDefaults.standard.object(forKey: "blurStrength") as? Double ?? 0.6
        var stabilization = Settings.savedStabilization

        /// Before build 8 it was only on or off.
        static var savedStabilization: Stabilization {
            let saved = UserDefaults.standard
            return Stabilization(rawValue: saved.string(forKey: "stabilization") ?? "")
                ?? (saved.object(forKey: "stabilize") as? Bool == false ? .off : .strong)
        }
    }

    private final class Closing {
        let writer: TakeWriter, stop: CMTime
        var hasAllPictures = false
        init(_ w: TakeWriter, _ t: CMTime) { writer = w; stop = t }
    }

    // MARK: Start

    func start() async {
        Task { await getSpeechModel() }
        await MainActor.run { saveForgottenTakes() }
        let camera = await AVCaptureDevice.requestAccess(for: .video)
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        guard camera, mic else {
            await MainActor.run { say("Allow Camera and Microphone in Settings > Prompter.", stay: true) }
            return
        }
        await MainActor.run {
            setUpSound()
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(routeChanged(_:)),
                               name: AVAudioSession.routeChangeNotification, object: nil)
            center.addObserver(self, selector: #selector(interrupted(_:)),
                               name: AVCaptureSession.wasInterruptedNotification, object: session)
            center.addObserver(self, selector: #selector(interruptionEnded),
                               name: AVCaptureSession.interruptionEndedNotification, object: session)
            center.addObserver(self, selector: #selector(sessionFailed(_:)),
                               name: AVCaptureSession.runtimeErrorNotification, object: session)
            levelTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.readLevel() }
        }
        queue.async {
            let can = self.cinematicCamera(front: true) != nil || self.cinematicCamera(front: false) != nil
            self.canDoApple = can
            DispatchQueue.main.async { self.hasAppleBlur = can }
            self.buildSession()
            self.session.startRunning()
        }
    }

    /// First start only: gets the speech model. The camera works meanwhile. Goes on by itself when the internet comes back.
    @MainActor func getSpeechModel() async {
        let isFirst = SpeechModel.folder == nil
        while SpeechModel.folder == nil {
            do {
                try await SpeechModel.fetch { part in
                    DispatchQueue.main.async {
                        self.modelPercent = Int(part * 100)
                        let line = "Downloading voice tracking: "
                        guard self.notice.isEmpty || self.notice.hasPrefix(line) || self.notice.hasPrefix("Voice tracking") else { return }
                        self.say(line + "\(self.modelPercent)%. You can film now.", stay: true)
                    }
                }
            } catch {
                Log.add("speech model: \(error.localizedDescription)")
                say("Voice tracking needs the internet once (\(modelPercent)% is here).", stay: true)
                try? await Task.sleep(for: .seconds(4))
            }
        }
        speech.load()
        if isFirst, notice.isEmpty || notice.hasPrefix("Downloading") || notice.hasPrefix("Voice") { say("Voice tracking is ready.") }
    }

    private func buildSession() {
        session.beginConfiguration()
        session.automaticallyConfiguresApplicationAudioSession = false // keep the mic we chose
        if let mic = AVCaptureDevice.default(for: .audio),
           let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
            session.addInput(input)
        }
        videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        videoOut.setSampleBufferDelegate(self, queue: queue)
        audioOut.setSampleBufferDelegate(self, queue: queue)
        for out in [videoOut, audioOut, faceOut] where session.canAddOutput(out) { session.addOutput(out) }
        session.commitConfiguration()
        useCamera(front: true)
    }

    // MARK: Camera

    /// Flip between front and back. Works while recording.
    func flip() {
        let toFront = !front
        queue.async { self.useCamera(front: toFront) }
    }

    /// Back: the multi-lens camera, so 0.5x and the tele lens work like the Camera app.
    private func plainCamera(front: Bool) -> AVCaptureDevice? {
        if front { return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) }
        return AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera],
            mediaType: .video, position: .back).devices.first
    }

    /// A camera and its 1080p format that can do Apple Cinematic, or nil on older phones and iOS.
    private func cinematicCamera(front: Bool) -> (AVCaptureDevice, AVCaptureDevice.Format)? {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let types: [AVCaptureDevice.DeviceType] = front ? [.builtInTrueDepthCamera]
                : [.builtInDualWideCamera, .builtInTripleCamera]
            for dev in AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video,
                                                        position: front ? .front : .back).devices {
                let formats = dev.formats.filter {
                    let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                    return $0.isCinematicVideoCaptureSupported && d.width == 1920 && d.height == 1080
                }
                let plain = formats.first {
                    CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                }
                if let f = plain ?? formats.first { return (dev, f) }
            }
        }
        #endif
        return nil
    }

    /// Puts a camera into the session with all settings. Runs on `queue`.
    private func useCamera(front toFront: Bool) {
        let wantsApple = config.blurOn && config.blurKind == .apple
        let cinematic = wantsApple ? cinematicCamera(front: toFront) : nil
        guard let dev = cinematic?.0 ?? plainCamera(front: toFront), let input = try? AVCaptureDeviceInput(device: dev) else {
            tell("This camera is not available.")
            return
        }
        lightWatch = nil
        session.beginConfiguration()
        if let old = videoInput { session.removeInput(old) }
        // Only now: Apple throws when the list changes while a cinematic input is in the session.
        if let problem = PRTry({ self.faceOut.metadataObjectTypes = [] }) { Log.add("metadata: \(problem)") }
        guard session.canAddInput(input) else {
            if let old = videoInput { session.addInput(old) }
            session.commitConfiguration()
            tell("This camera is not available.")
            return
        }
        session.addInput(input)
        videoInput = input
        appleBlurRuns = false
        if let format = cinematic?.1 {
            appleBlurRuns = turnOnCinematic(dev, format, input)
        }
        if !appleBlurRuns, session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
        // Own blur when chosen, and also when Apple's does not run: the button must never do nothing.
        let own = config.blurOn && !appleBlurRuns
        _ = setUpConnections(own: own)
        session.commitConfiguration()
        let isStrong = setUpConnections(own: own) // again: only now the camera is surely in its 1080p format
        if isStrong { holdFrameRate(dev) }
        showLive(isStrong)
        usingFront = toFront
        setUpZoom(dev, front: toFront)
        if appleBlurRuns { watchLight(dev) }
        blur.strength = config.blurStrength
        videoOut.alwaysDiscardsLateVideoFrames = own
        if wantsApple && !appleBlurRuns && canDoApple { tell("Apple Cinematic does not run on this camera. Standard blur is on.") }
        let d = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription)
        Log.add("camera \(dev.deviceType.rawValue) \(toFront ? "front" : "back") \(d.width)x\(d.height), blur \(own ? "own" : appleBlurRuns ? "apple" : "off"), stabilization \(config.stabilization.rawValue)\(isStrong ? ", live screen" : "")")
        dropBefore = now
        DispatchQueue.main.async { self.front = toFront }
    }

    /// Apple Cinematic, inside a session change. Every step here can throw an Objective-C exception.
    private func turnOnCinematic(_ dev: AVCaptureDevice, _ format: AVCaptureDevice.Format, _ input: AVCaptureDeviceInput) -> Bool {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let problem = PRTry {
                guard (try? dev.lockForConfiguration()) != nil else { return }
                dev.activeFormat = format
                dev.unlockForConfiguration()
                guard input.isCinematicVideoCaptureSupported else { return }
                input.isCinematicVideoCaptureEnabled = true
                self.faceOut.metadataObjectTypes = self.faceOut.requiredMetadataObjectTypesForCinematicVideoCapture
            }
            if let problem {
                Log.add("cinematic: \(problem)")
                _ = PRTry { input.isCinematicVideoCaptureEnabled = false }
                return false
            }
            setAperture(input, isNew: true)
            return input.isCinematicVideoCaptureEnabled
        }
        #endif
        return false
    }

    /// Not while recording, Apple throws then. A camera that just came in takes it.
    private func setAperture(_ input: AVCaptureDeviceInput, isNew: Bool = false) {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), input.isCinematicVideoCaptureEnabled, (writer == nil && closing == nil) || isNew {
            let f = input.device.activeFormat
            let lo = f.minSimulatedAperture, hi = f.maxSimulatedAperture
            guard lo > 0, hi > lo else { return }
            let value = min(hi, max(lo, hi * powf(lo / hi, Float(config.blurStrength))))
            if let p = PRTry({ input.simulatedAperture = value }) { Log.add("aperture: \(p)") }
        }
        #endif
    }

    private func watchLight(_ dev: AVCaptureDevice) {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            lightWatch = dev.observe(\.cinematicVideoCaptureSceneMonitoringStatuses, options: [.initial, .new]) { [weak self] dev, _ in
                if dev.cinematicVideoCaptureSceneMonitoringStatuses.contains(.notEnoughLight) {
                    Log.add("cinematic: not enough light")
                    self?.tell("Too dark for Apple Cinematic. Add light or use standard blur.")
                }
            }
        }
        #endif
    }

    /// Portrait, mirrored in front, and steady. True when the frames get the strong stabilization.
    ///
    /// Strong looks one or two seconds ahead, so its frames come that late. The screen then shows the
    /// preview layer, which has a fast stabilization of its own. The own blur is drawn into the frames
    /// and must be seen at once, so with it the light kind runs.
    private func setUpConnections(own: Bool) -> Bool {
        let format = videoInput?.device.activeFormat
        let isFront = videoInput?.device.position == .front
        var isStrong = false
        for c in session.connections where c.output === videoOut || c.videoPreviewLayer != nil {
            let problem = PRTry {
                if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 } // portrait
                if c.isVideoMirroringSupported {
                    c.automaticallyAdjustsVideoMirroring = false
                    c.isVideoMirrored = isFront // the take looks like the preview
                }
                guard c.isVideoStabilizationSupported, let format else { return }
                guard c.output === self.videoOut else {
                    let fast = self.config.stabilization != .off && format.isVideoStabilizationModeSupported(.previewOptimized)
                    c.preferredVideoStabilizationMode = fast ? .previewOptimized : .off
                    return
                }
                let strong: [AVCaptureVideoStabilizationMode] = [.cinematicExtended, .cinematic]
                if self.config.stabilization == .strong, !own, let best = strong.first(where: { format.isVideoStabilizationModeSupported($0) }) {
                    c.preferredVideoStabilizationMode = best
                    isStrong = true
                } else if self.config.stabilization != .off {
                    c.preferredVideoStabilizationMode = format.isVideoStabilizationModeSupported(.standard) ? .standard : .auto
                } else {
                    c.preferredVideoStabilizationMode = .off
                }
            }
            if let problem { Log.add("connection: \(problem)") }
        }
        return isStrong
    }

    /// Apple asks for one steady frame rate with the strong stabilization.
    private func holdFrameRate(_ dev: AVCaptureDevice) {
        let one = CMTime(value: 1, timescale: 30)
        guard dev.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }),
              (try? dev.lockForConfiguration()) != nil else { return }
        let problem = PRTry {
            dev.activeVideoMinFrameDuration = one
            dev.activeVideoMaxFrameDuration = one
        }
        dev.unlockForConfiguration()
        if let problem { Log.add("frame rate: \(problem)") }
    }

    private func showLive(_ live: Bool) {
        isLive = live
        DispatchQueue.main.async {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.screen.isHidden = live
            CATransaction.commit()
            if live { self.screen.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil) }
        }
    }

    /// For the problem report: what runs now, 0 off, 1 standard, 2 and 3 strong, 4 the fast one of the screen.
    private func logStabilization() {
        for c in session.connections where c.output === videoOut || c.videoPreviewLayer != nil {
            Log.add("stabilization of the \(c.output === videoOut ? "take" : "screen"): \(c.activeVideoStabilizationMode.rawValue), asked \(c.preferredVideoStabilizationMode.rawValue)")
        }
    }

    private func setUpZoom(_ dev: AVCaptureDevice, front: Bool) {
        let lenses = dev.constituentDevices.map(\.deviceType)
        let switches = dev.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        let wide = lenses.contains(.builtInUltraWideCamera)
        zoomBase = wide ? (switches.first ?? 2) : 1
        var lo = dev.minAvailableVideoZoomFactor
        var hi = min(dev.maxAvailableVideoZoomFactor, zoomBase * 10)
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), appleBlurRuns {
            lo = max(lo, dev.activeFormat.videoMinZoomFactorForCinematicVideo)
            hi = min(hi, dev.activeFormat.videoMaxZoomFactorForCinematicVideo)
        }
        #endif
        zoomRange = lo...max(lo, hi)
        var steps: [Double] = wide ? [0.5, 1, 2] : [1, 2]
        if lenses.contains(.builtInTelephotoCamera), let tele = switches.last { steps.append(Double(tele / zoomBase)) }
        steps = steps.filter { zoomRange.contains(CGFloat($0) * zoomBase) }
        let first = min(max(zoomBase, lo), max(lo, hi))
        setDeviceZoom(dev, first, smooth: false)
        let shown = Double(first / zoomBase)
        DispatchQueue.main.async {
            self.zoomSteps = steps.isEmpty ? [shown] : steps
            self.zoom = shown
        }
    }

    private func setDeviceZoom(_ dev: AVCaptureDevice, _ factor: CGFloat, smooth: Bool) {
        let f = min(max(factor, zoomRange.lowerBound), zoomRange.upperBound)
        guard (try? dev.lockForConfiguration()) != nil else { return }
        let problem = PRTry { smooth ? dev.ramp(toVideoZoomFactor: f, withRate: 8) : (dev.videoZoomFactor = f) }
        dev.unlockForConfiguration()
        if let problem { Log.add("zoom: \(problem)") }
    }

    func setZoom(_ value: Double) {
        zoom = value
        queue.async {
            guard let dev = self.videoInput?.device else { return }
            self.setDeviceZoom(dev, CGFloat(value) * self.zoomBase, smooth: true)
        }
    }

    /// Pinch on the picture. `scale` counts from the start of the pinch.
    func pinch(began: Bool, scale: CGFloat) {
        queue.async {
            guard let dev = self.videoInput?.device else { return }
            if began { self.pinchStart = dev.videoZoomFactor }
            self.setDeviceZoom(dev, self.pinchStart * scale, smooth: false)
            let shown = Double(dev.videoZoomFactor / self.zoomBase)
            DispatchQueue.main.async { self.zoom = shown }
        }
    }

    /// Tap on the picture: focus and light on that point. `point` is in camera coordinates, 0 ... 1.
    func focus(at point: CGPoint) {
        queue.async {
            guard let dev = self.videoInput?.device, (try? dev.lockForConfiguration()) != nil else { return }
            let problem = PRTry {
                #if compiler(>=6.2)
                if #available(iOS 26.0, *), self.appleBlurRuns {
                    dev.setCinematicVideoTrackingFocus(at: point, focusMode: .strong)
                    return
                }
                #endif
                if dev.isFocusPointOfInterestSupported, dev.isFocusModeSupported(.continuousAutoFocus) {
                    dev.focusPointOfInterest = point
                    dev.focusMode = .continuousAutoFocus
                }
                if dev.isExposurePointOfInterestSupported, dev.isExposureModeSupported(.continuousAutoExposure) {
                    dev.exposurePointOfInterest = point
                    dev.exposureMode = .continuousAutoExposure
                }
            }
            dev.unlockForConfiguration()
            if let problem { Log.add("focus: \(problem)") }
        }
    }

    // MARK: Blur

    private func blurChanged() {
        let on = blurOn, kind = blurKind
        queue.async {
            let before = self.config
            self.config.blurOn = on
            self.config.blurKind = kind
            guard before.blurOn != on || (on && before.blurKind != kind) else { return }
            if self.session.outputs.isEmpty { return } // simulator run: no camera
            self.useCamera(front: self.usingFront)
        }
    }

    private func blurStrengthChanged() {
        let value = blurStrength
        queue.async {
            self.config.blurStrength = value
            self.blur.strength = value
            if self.appleBlurRuns, let input = self.videoInput { self.setAperture(input) }
        }
    }

    // MARK: Microphone

    private func setUpSound() {
        let s = AVAudioSession.sharedInstance()
        do {
            // .default, not .videoRecording: only so iOS takes a Bluetooth mic as input.
            try s.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .defaultToSpeaker])
            try s.setActive(true)
        } catch { say("Sound setup failed: \(error.localizedDescription)") }
        chooseMic()
    }

    /// The mic picked last time, else Bluetooth (DJI Mic), then USB, then wired, then the iPhone.
    private func chooseMic() {
        let s = AVAudioSession.sharedInstance()
        let found = s.availableInputs ?? []
        let saved = UserDefaults.standard.string(forKey: "mic")
        let order: [AVAudioSession.Port] = [.bluetoothHFP, .usbAudio, .headsetMic]
        let best = found.first { $0.portName == saved }
            ?? order.compactMap { type in found.first { $0.portType == type } }.first
        if let best { try? s.setPreferredInput(best) }
        refreshMics()
    }

    func select(_ port: AVAudioSessionPortDescription) {
        UserDefaults.standard.set(port.portName, forKey: "mic")
        do { try AVAudioSession.sharedInstance().setPreferredInput(port) } catch { say("Could not use \(port.portName).") }
        refreshMics()
    }

    @objc private func routeChanged(_ note: Notification) {
        let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
        DispatchQueue.main.async {
            let before = self.micName
            // A mic that is switched on later becomes the input, but never in the middle of a take.
            if reason == .newDeviceAvailable, !self.isRecording { self.chooseMic() } else { self.refreshMics() }
            if self.isRecording, self.micName != before {
                Log.add("mic changed: \(before) -> \(self.micName)")
                self.say("Mic is now \(self.micName).")
            }
        }
    }

    private func refreshMics() {
        let s = AVAudioSession.sharedInstance()
        mics = s.availableInputs ?? []
        let now = s.currentRoute.inputs.first
        micIsExternal = now != nil && now?.portType != .builtInMic
        micName = micIsExternal ? now?.portName ?? "" : "iPhone mic"
    }

    private func readLevel() {
        guard let db = audioOut.connection(with: .audio)?.audioChannels.first?.averagePowerLevel else { return }
        level = max(0, min(1, (db + 50) / 50))
    }

    // MARK: Record

    static let takesFolder: URL = {
        let u = URL.documentsDirectory.appendingPathComponent("Takes")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    /// The clock of the frames and the sound.
    private var now: CMTime { CMClockGetTime(session.synchronizationClock ?? CMClockGetHostTimeClock()) }

    func startRecording() {
        guard !isRecording else { return }
        #if !targetEnvironment(simulator)
        guard session.isRunning, !session.isInterrupted else { say("The camera is not running yet. Try again in a moment."); return }
        #endif
        let free = (try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? .max
        guard free > 500_000_000 else { say("The iPhone is full. Free some space first."); return }
        if free < 3_000_000_000 { say("Little space left: about \(free / 150_000_000) minutes.") }
        isRecording = true
        recordingSince = Date()
        Log.begin()
        Log.add("mic \(micName)")
        speech.start()
        let start = now
        let url = Self.takesFolder.appendingPathComponent("take-\(Int(Date().timeIntervalSince1970)).mov")
        queue.async {
            self.logStabilization()
            var video = TakeWriter.plainVideo
            if self.videoOut.connection(with: .video) != nil,
               let best = self.videoOut.recommendedVideoSettingsForAssetWriter(writingTo: .mov) { video = best }
            // The frames are 1080p and upright, whatever size the recommendation names.
            for key in [AVVideoWidthKey, AVVideoHeightKey] { video[key] = TakeWriter.plainVideo[key] }
            var compression = video[AVVideoCompressionPropertiesKey] as? [String: Any] ?? [:]
            compression[AVVideoAverageBitRateKey] = max(18_000_000, compression[AVVideoAverageBitRateKey] as? Int ?? 0)
            video[AVVideoCompressionPropertiesKey] = compression
            var audio = TakeWriter.plainAudio
            if self.audioOut.connection(with: .audio) != nil,
               let best = self.audioOut.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any] { audio = best }
            do {
                self.writer = try TakeWriter(url: url, video: video, audio: audio, start: start)
            } catch {
                self.speech.stop()
                DispatchQueue.main.async {
                    self.isRecording = false
                    self.recordingSince = nil
                    self.say("Could not start: \(error.localizedDescription)")
                }
            }
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        recordingSince = nil
        speech.stop()
        let stop = now
        // The save must finish when the app goes to the background.
        endSaveTask()
        saveTask = UIApplication.shared.beginBackgroundTask { self.endSaveTask() }
        queue.async {
            guard let mine = self.writer else { DispatchQueue.main.async { self.endSaveTask() }; return }
            self.finishTake() // the take before, if it is still open
            // Stabilized video comes in late. Take its frames up to the stop time, then close the file.
            self.writer = nil
            self.closing = Closing(mine, stop)
            #if targetEnvironment(simulator)
            let wait = 3.0
            #else
            let wait = self.session.isRunning ? 3.0 : 0
            #endif
            self.queue.asyncAfter(deadline: .now() + wait) {
                if self.closing?.writer === mine { self.finishTake() }
            }
        }
    }

    /// The take is in Photos, or cannot go there now. Main queue.
    private func endSaveTask() {
        guard saveTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(saveTask)
        saveTask = .invalid
    }

    /// Runs on `queue`.
    private func finishTake() {
        guard let w = closing?.writer else { return }
        closing = nil
        if appleBlurRuns, let videoInput { setAperture(videoInput) } // a change made during the take
        Log.add(String(format: "take finished: %d frames, %d lost, longest gap %.2f s, picture %.2f s late, blur %.1f ms, heat %d",
                       w.frames, w.lostFrames, w.longestGap, delay, blur.averageMilliseconds, ProcessInfo.processInfo.thermalState.rawValue))
        Log.save()
        w.finish { url, reason in
            DispatchQueue.main.async {
                guard let url else { self.say("Take not saved: \(reason ?? "")", stay: true); self.endSaveTask(); return }
                self.saveToPhotos(url)
            }
        }
    }

    func capture(video sb: CMSampleBuffer) {
        guard sb.presentationTimeStamp >= dropBefore else { return }
        var frame = sb
        if config.blurOn, !appleBlurRuns {
            if let blurred = blur.apply(to: sb) { frame = blurred } else if !blurFailed {
                blurFailed = true
                Log.add("blur failed: \(blur.problem ?? "no mask")")
                tell("The blur does not run on this iPhone.")
            }
        }
        if !isLive { show(frame) }
        delay = (now - sb.presentationTimeStamp).seconds
        if let c = closing {
            if sb.presentationTimeStamp < c.stop {
                c.writer.add(video: frame)
            } else if !c.hasAllPictures { // a moment for the last sound
                c.hasAllPictures = true
                queue.asyncAfter(deadline: .now() + 0.3) { if self.closing === c { self.finishTake() } }
            }
        }
        writer?.add(video: frame)
        if let problem = writer?.problem {
            Log.add("writer: \(problem)")
            DispatchQueue.main.async { self.stopRecording() }
        }
    }

    func capture(audio sb: CMSampleBuffer) {
        if let c = closing, sb.presentationTimeStamp < c.stop { c.writer.add(audio: sb); return }
        guard let writer else { return }
        speech.append(sb)
        writer.add(audio: sb)
    }

    private func show(_ sb: CMSampleBuffer) {
        var copy: CMSampleBuffer?
        CMSampleBufferCreateCopy(allocator: nil, sampleBuffer: sb, sampleBufferOut: &copy)
        guard let copy else { return }
        if let list = CMSampleBufferGetSampleAttachmentsArray(copy, createIfNecessary: true) as? [NSMutableDictionary] {
            list.first?[kCMSampleAttachmentKey_DisplayImmediately as String] = true
        }
        let r = screen.sampleBufferRenderer
        if r.status == .failed { r.flush() }
        r.enqueue(copy)
    }

    // MARK: Keep the take

    /// The take goes to Photos. The newest one also stays in the app for a quick look.
    private func saveToPhotos(_ url: URL) {
        #if targetEnvironment(simulator)
        if let pretendPhotos { pretendPhotos(url); endSaveTask(); return }
        #endif
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self.lastTake = url
                    self.say("Allow Photos in Settings > Prompter. The take is safe in the app.", stay: true)
                    self.endSaveTask()
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { ok, error in
                DispatchQueue.main.async {
                    defer { self.endSaveTask() }
                    guard ok else {
                        self.lastTake = url
                        self.say("Photos did not take it: \(error?.localizedDescription ?? "unknown"). The take is safe in the app.", stay: true)
                        return
                    }
                    // take-….mov becomes last-….mov; the older one goes.
                    for old in Self.files("last-") { try? FileManager.default.removeItem(at: old) }
                    let last = Self.takesFolder.appendingPathComponent(
                        url.lastPathComponent.replacingOccurrences(of: "take-", with: "last-"))
                    try? FileManager.default.moveItem(at: url, to: last)
                    self.lastTake = last
                    self.say("Saved to Photos")
                }
            }
        }
    }

    static func isInPhotos(_ take: URL) -> Bool { take.lastPathComponent.hasPrefix("last-") }

    private static func files(_ prefix: String) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: takesFolder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
    }

    /// Takes that a crash or a missing Photos permission left behind.
    func saveForgottenTakes() {
        lastTake = Self.files("last-").first
        for f in Self.files("take-") {
            Log.add("found an unsaved take: \(f.lastPathComponent)")
            saveToPhotos(f)
        }
    }

    // MARK: Interruptions

    @objc private func interrupted(_ note: Notification) {
        let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int ?? 0
        Log.add("camera interrupted, reason \(raw)")
        DispatchQueue.main.async {
            if self.isRecording { self.stopRecording(); self.say("Stopped by a call or another app. The take is saved.") }
        }
    }

    @objc private func interruptionEnded() {
        try? AVAudioSession.sharedInstance().setActive(true) // a call switched it off
        queue.async { if !self.session.isRunning { self.session.startRunning() } }
    }

    @objc private func sessionFailed(_ note: Notification) {
        let e = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
        Log.add("camera error \(e?.code ?? 0) \(e?.localizedDescription ?? "")")
        DispatchQueue.main.async {
            if self.isRecording { self.stopRecording() }
            if e?.code == AVError.mediaServicesWereReset.rawValue { self.setUpSound() }
        }
        queue.asyncAfter(deadline: .now() + 1) { if !self.session.isRunning { self.session.startRunning() } }
    }

    // MARK: Notices

    /// A short line above the controls. Goes away by itself unless `stay`.
    func say(_ text: String, stay: Bool = false) {
        notice = text
        noticeNumber += 1
        let mine = noticeNumber
        guard !stay else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if self.noticeNumber == mine { self.notice = "" } }
    }

    private func tell(_ text: String) { DispatchQueue.main.async { self.say(text) } }

    #if targetEnvironment(simulator)
    var pretendPhotos: ((URL) -> Void)?

    /// The simulator has no camera: TestRun gives names and numbers that a phone would give.
    func pretend(mic: String, zoomSteps: [Double]) {
        hasAppleBlur = true
        micName = mic
        micIsExternal = true
        self.zoomSteps = zoomSteps
    }

    func pretend(level: Float) { self.level = level }

    func onCaptureQueue(_ work: @escaping () -> Void) { queue.async(execute: work) }
    #endif
}

extension Camera: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOut { capture(video: sb) } else { capture(audio: sb) }
    }
}
