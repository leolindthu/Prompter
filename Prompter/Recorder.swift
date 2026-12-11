import AVFoundation
import Photos
import SwiftUI

/// Front or back camera + chosen microphone, written to a .mov with AVAssetWriter.
/// The camera can flip and zoom while recording; the take continues in one file.
/// The same audio buffers also go to the speech recognizers.
final class Recorder: NSObject, ObservableObject,
    AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {

    @Published var isRecording = false
    @Published var inputs: [AVAudioSessionPortDescription] = []
    @Published var inputName = ""
    @Published var isExternalMic = false
    @Published var level: Float = 0 // 0...1
    @Published var message = ""
    @Published var front = true
    @Published var zoom: Double = 1          // as the Camera app shows it: 0.5, 1, 2, 3 ...
    @Published var zoomOptions: [Double] = [1]
    /// Cinematic mode (iOS 26+): background blur that follows the subject, on the
    /// TrueDepth front camera and the Dual Wide back camera, 1080p 30 fps.
    @Published var cinematic = UserDefaults.standard.bool(forKey: "cinematic") {
        didSet {
            UserDefaults.standard.set(cinematic, forKey: "cinematic")
            let want = cinematic
            queue.async { self.wantCinematic = want; self.useCamera(front: self.currentFront) }
        }
    }
    @Published var cinematicActive = false
    @Published var aperture: Double = 4          // f-number; smaller = more blur
    @Published var apertureRange: ClosedRange<Double> = 2...16
    @Published var stabilize = UserDefaults.standard.object(forKey: "stabilize") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(stabilize, forKey: "stabilize")
            queue.async { self.session.beginConfiguration(); self.configureVideoConnection(); self.session.commitConfiguration() }
        }
    }

    let session = AVCaptureSession()
    let speech = SpeechTracker()
    var speechMode = "zh" // "zh", "en" or "both"

    private let queue = DispatchQueue(label: "prompter.capture")
    private let videoOut = AVCaptureVideoDataOutput()
    private let audioOut = AVCaptureAudioDataOutput()
    private var levelTimer: Timer?

    // Only touched on `queue`.
    private var writer: AVAssetWriter?
    private var videoIn: AVAssetWriterInput?
    private var audioIn: AVAssetWriterInput?
    private var sessionStarted = false
    private var recording = false
    private var stopAt: CMTime?
    private var take = 0 // counts takes, so a late finish never ends the next take
    private var videoInput: AVCaptureDeviceInput?
    private var zoomBase: CGFloat = 1   // device zoom factor that the Camera app calls 1x
    private var pinchStart: CGFloat = 1
    private var currentFront = true                                        // on `queue`
    private lazy var wantCinematic = UserDefaults.standard.bool(forKey: "cinematic") // on `queue`

    // MARK: Setup

    func start() async {
        let cam = await AVCaptureDevice.requestAccess(for: .video)
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        guard cam, mic else {
            await MainActor.run { message = "Allow Camera and Microphone in Settings > Prompter." }
            return
        }
        if !(await speech.requestAccess()) {
            await MainActor.run { message = "Speech Recognition is off. The script will not scroll." }
        }
        await MainActor.run {
            configureAudioSession()
            NotificationCenter.default.addObserver(
                self, selector: #selector(routeChanged(_:)),
                name: AVAudioSession.routeChangeNotification, object: nil)
            levelTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                self?.readLevel()
            }
        }
        queue.async {
            self.configureCapture()
            self.session.startRunning()
        }
    }

    private func configureAudioSession() {
        let s = AVAudioSession.sharedInstance()
        do {
            // .default mode (not .videoRecording) so iOS accepts a Bluetooth mic as input.
            try s.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .defaultToSpeaker])
            try s.setActive(true)
            // Prefer a Bluetooth mic (DJI Mic paired to the iPhone), then USB, then wired.
            let order: [AVAudioSession.Port] = [.bluetoothHFP, .usbAudio, .headsetMic]
            for type in order {
                if let port = s.availableInputs?.first(where: { $0.portType == type }) {
                    try s.setPreferredInput(port)
                    break
                }
            }
        } catch {
            message = "Audio setup failed: \(error.localizedDescription)"
        }
        refreshInputs()
    }

    private func configureCapture() {
        session.beginConfiguration()
        // Keep our audio session so the capture uses the mic we picked.
        session.automaticallyConfiguresApplicationAudioSession = false
        session.sessionPreset = session.canSetSessionPreset(.hd1920x1080) ? .hd1920x1080 : .high

        if let mic = AVCaptureDevice.default(for: .audio),
           let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
            session.addInput(input)
        }

        videoOut.alwaysDiscardsLateVideoFrames = false
        videoOut.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(videoOut) { session.addOutput(videoOut) }
        audioOut.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(audioOut) { session.addOutput(audioOut) }
        session.commitConfiguration()
        useCamera(front: true)
    }

    // MARK: Camera, zoom, stabilization

    /// Back: the multi-lens camera, so 0.5x and the tele lens work like the Camera app.
    private func camera(front: Bool) -> AVCaptureDevice? {
        if front { return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) }
        let types: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera,
                                                   .builtInDualCamera, .builtInWideAngleCamera]
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back)
            .devices.first
    }

    /// Flip between front and back. Works while recording: the take continues.
    func flip() {
        let toFront = !front
        queue.async { self.useCamera(front: toFront) }
    }

    /// A camera and 1080p format that support Cinematic capture, or nil (older iOS or iPhone).
    private func cinematicCamera(front: Bool) -> (AVCaptureDevice, AVCaptureDevice.Format)? {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let types: [AVCaptureDevice.DeviceType] = front ? [.builtInTrueDepthCamera] : [.builtInDualWideCamera]
            for dev in AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video,
                                                        position: front ? .front : .back).devices {
                let formats = dev.formats.filter { f in
                    let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                    return f.isCinematicVideoCaptureSupported && d.width == 1920 && d.height == 1080
                }
                let videoRange = formats.first {
                    CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                }
                if let f = videoRange ?? formats.first { return (dev, f) }
            }
        }
        #endif
        return nil
    }

    /// Runs on `queue`.
    private func useCamera(front toFront: Bool) {
        let cine = wantCinematic ? cinematicCamera(front: toFront) : nil
        guard let dev = cine?.0 ?? camera(front: toFront), let input = try? AVCaptureDeviceInput(device: dev) else {
            DispatchQueue.main.async { self.message = "This camera is not available." }
            return
        }
        session.beginConfiguration()
        if let old = videoInput { session.removeInput(old) }
        if session.canAddInput(input) {
            session.addInput(input)
            videoInput = input
        } else if let old = videoInput {
            session.addInput(old)
        }
        var cineOn = false
        var apertureNow = 4.0, range: ClosedRange<Double> = 2...16
        if let format = cine?.1, (try? dev.lockForConfiguration()) != nil {
            dev.activeFormat = format
            dev.unlockForConfiguration()
            #if compiler(>=6.2)
            if #available(iOS 26.0, *), input.isCinematicVideoCaptureSupported {
                input.isCinematicVideoCaptureEnabled = true
                cineOn = true
                let lo = Double(format.minSimulatedAperture), hi = Double(format.maxSimulatedAperture)
                if lo > 0, hi > lo { range = lo...hi }
                apertureNow = Double(input.simulatedAperture)
            }
            #endif
        } else if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
        }
        configureVideoConnection()
        session.commitConfiguration()
        currentFront = toFront
        let wanted = wantCinematic
        DispatchQueue.main.async {
            self.cinematicActive = cineOn
            self.aperture = apertureNow
            self.apertureRange = range
            if wanted && !cineOn { self.message = "Cinematic needs iOS 26 and iPhone 13 or newer." }
        }

        // Zoom steps as the Camera app shows them.
        let lenses = dev.constituentDevices.map(\.deviceType)
        let switches = dev.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        let hasUltraWide = lenses.contains(.builtInUltraWideCamera)
        let base: CGFloat = hasUltraWide ? (switches.first ?? 2) : 1
        var options: [Double] = hasUltraWide ? [0.5, 1, 2] : [1, 2]
        if lenses.contains(.builtInTelephotoCamera), let tele = switches.last {
            options.append(Double(tele / base)) // 3x or 5x lens
        } else if !toFront {
            options.append(4)
        }
        let maxZoom = min(dev.maxAvailableVideoZoomFactor, dev.activeFormat.videoMaxZoomFactor)
        options = options.filter { CGFloat($0) * base <= maxZoom && CGFloat($0) * base >= dev.minAvailableVideoZoomFactor }
        if options.isEmpty { options = [1] }
        if (try? dev.lockForConfiguration()) != nil {
            dev.videoZoomFactor = max(dev.minAvailableVideoZoomFactor, min(base, maxZoom))
            dev.unlockForConfiguration()
        }
        zoomBase = base
        DispatchQueue.main.async {
            self.front = toFront
            self.zoomOptions = options
            self.zoom = 1
        }
    }

    /// Runs inside a session configuration on `queue`.
    private func configureVideoConnection() {
        guard let c = videoOut.connection(with: .video) else { return }
        if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 } // portrait
        if c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = videoInput?.device.position == .front // the take looks like the preview
        }
        if c.isVideoStabilizationSupported {
            c.preferredVideoStabilizationMode = stabilize ? bestStabilization() : .off
        }
    }

    private func bestStabilization() -> AVCaptureVideoStabilizationMode {
        guard let format = videoInput?.device.activeFormat else { return .auto }
        for mode in [AVCaptureVideoStabilizationMode.cinematicExtended, .cinematic, .standard]
        where format.isVideoStabilizationModeSupported(mode) { return mode }
        return .auto
    }

    /// Background blur strength in Cinematic mode (f-number: smaller = more blur).
    func setAperture(_ value: Double) {
        aperture = value
        queue.async {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *), let input = self.videoInput, input.isCinematicVideoCaptureEnabled {
                input.simulatedAperture = Float(value)
            }
            #endif
        }
    }

    /// Tap a zoom step: a smooth move to it.
    func setZoom(_ value: Double) {
        zoom = value
        queue.async {
            guard let dev = self.videoInput?.device, (try? dev.lockForConfiguration()) != nil else { return }
            let target = max(dev.minAvailableVideoZoomFactor,
                             min(CGFloat(value) * self.zoomBase, dev.maxAvailableVideoZoomFactor))
            dev.ramp(toVideoZoomFactor: target, withRate: 8)
            dev.unlockForConfiguration()
        }
    }

    /// Pinch on the camera image. `scale` is relative to the start of the pinch.
    func pinch(began: Bool, scale: CGFloat) {
        queue.async {
            guard let dev = self.videoInput?.device else { return }
            if began { self.pinchStart = dev.videoZoomFactor }
            let maxZoom = min(dev.maxAvailableVideoZoomFactor, self.zoomBase * 10)
            let f = max(dev.minAvailableVideoZoomFactor, min(self.pinchStart * scale, maxZoom))
            guard (try? dev.lockForConfiguration()) != nil else { return }
            dev.videoZoomFactor = f
            dev.unlockForConfiguration()
            let shown = Double(f / self.zoomBase)
            DispatchQueue.main.async { self.zoom = shown }
        }
    }

    // MARK: Microphone

    func select(_ port: AVAudioSessionPortDescription) {
        do { try AVAudioSession.sharedInstance().setPreferredInput(port) } catch {
            message = "Could not use \(port.portName)."
        }
        refreshInputs()
    }

    @objc private func routeChanged(_ note: Notification) {
        let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let newDevice = raw == AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue
        DispatchQueue.main.async {
            // A mic that connects after launch (DJI Mic turned on later) becomes the input.
            if newDevice, !self.isRecording,
               let bt = AVAudioSession.sharedInstance().availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
                try? AVAudioSession.sharedInstance().setPreferredInput(bt)
            }
            self.refreshInputs()
        }
    }

    private func refreshInputs() {
        let s = AVAudioSession.sharedInstance()
        inputs = s.availableInputs ?? []
        let current = s.currentRoute.inputs.first
        inputName = current?.portName ?? "No mic"
        isExternalMic = current != nil && current?.portType != .builtInMic
    }

    private func readLevel() {
        guard let db = audioOut.connection(with: .audio)?.audioChannels.first?.averagePowerLevel else { return }
        level = max(0, min(1, (db + 50) / 50))
    }

    // MARK: Recording

    func startRecording() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("take-\(Int(Date().timeIntervalSince1970)).mov")
        let vSettings = videoOut.recommendedVideoSettingsForAssetWriter(writingTo: .mov)
        let aSettings = audioOut.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any]
        isRecording = true
        message = ""
        speech.start(mode: speechMode)
        queue.async {
            do {
                let w = try AVAssetWriter(outputURL: url, fileType: .mov)
                let v = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
                v.expectsMediaDataInRealTime = true
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
                a.expectsMediaDataInRealTime = true
                if w.canAdd(v) { w.add(v) }
                if w.canAdd(a) { w.add(a) }
                w.startWriting()
                self.writer = w
                self.videoIn = v
                self.audioIn = a
                self.sessionStarted = false
                self.stopAt = nil
                self.take += 1
                self.recording = true
            } catch {
                DispatchQueue.main.async {
                    self.isRecording = false
                    self.message = "Could not start: \(error.localizedDescription)"
                }
            }
        }
    }

    func stopRecording() {
        isRecording = false
        speech.stop()
        queue.async {
            // Stabilized video comes in late. Keep its frames up to the stop time, then finish.
            self.stopAt = CMClockGetTime(self.session.synchronizationClock ?? CMClockGetHostTimeClock())
            let thisTake = self.take
            self.queue.asyncAfter(deadline: .now() + 1.5) { if self.take == thisTake { self.finishWriting() } }
        }
    }

    /// Runs on `queue`.
    private func finishWriting() {
        recording = false
        stopAt = nil
        guard let w = writer else { return }
        writer = nil
        guard sessionStarted else { w.cancelWriting(); return }
        videoIn?.markAsFinished()
        audioIn?.markAsFinished()
        w.finishWriting {
            if w.status == .completed { self.saveToPhotos(w.outputURL) } else {
                DispatchQueue.main.async { self.message = "Save failed: \(w.error?.localizedDescription ?? "unknown")" }
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOut, recording, stopAt == nil { speech.append(sb) }
        guard recording, let w = writer, w.status == .writing else { return }
        if let stop = stopAt, CMSampleBufferGetPresentationTimeStamp(sb) >= stop {
            if output === videoOut { finishWriting() }
            return
        }
        if output === videoOut {
            if !sessionStarted {
                w.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sb))
                sessionStarted = true
            }
            if let v = videoIn, v.isReadyForMoreMediaData { v.append(sb) }
        } else if sessionStarted, let a = audioIn, a.isReadyForMoreMediaData {
            a.append(sb)
        }
    }

    private func saveToPhotos(_ url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { self.message = "Allow Photos access to save takes." }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { ok, error in
                try? FileManager.default.removeItem(at: url)
                DispatchQueue.main.async {
                    self.message = ok ? "Saved to Photos" : "Save failed: \(error?.localizedDescription ?? "unknown")"
                }
            }
        }
    }
}
