import AVFoundation
import Photos
import SwiftUI

/// Front camera + chosen microphone, written to a .mov with AVAssetWriter.
/// The same audio buffers also go to the speech recognizers.
final class Recorder: NSObject, ObservableObject,
    AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {

    @Published var isRecording = false
    @Published var inputs: [AVAudioSessionPortDescription] = []
    @Published var inputName = ""
    @Published var isExternalMic = false
    @Published var level: Float = 0 // 0...1
    @Published var message = ""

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

        if let cam = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
           let input = try? AVCaptureDeviceInput(device: cam), session.canAddInput(input) {
            session.addInput(input)
        }
        if let mic = AVCaptureDevice.default(for: .audio),
           let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
            session.addInput(input)
        }

        videoOut.alwaysDiscardsLateVideoFrames = false
        videoOut.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(videoOut) { session.addOutput(videoOut) }
        if let c = videoOut.connection(with: .video) {
            if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 } // portrait
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = true // the take looks like the preview
            }
        }
        audioOut.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(audioOut) { session.addOutput(audioOut) }
        session.commitConfiguration()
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
            self.recording = false
            guard let w = self.writer else { return }
            self.writer = nil
            guard self.sessionStarted else { w.cancelWriting(); return }
            self.videoIn?.markAsFinished()
            self.audioIn?.markAsFinished()
            w.finishWriting {
                if w.status == .completed { self.saveToPhotos(w.outputURL) } else {
                    DispatchQueue.main.async { self.message = "Save failed: \(w.error?.localizedDescription ?? "unknown")" }
                }
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOut, recording { speech.append(sb) }
        guard recording, let w = writer, w.status == .writing else { return }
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
