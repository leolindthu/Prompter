import AVFoundation
import Speech

/// Runs Apple speech recognition on the recording's audio.
/// Default: one Chinese recognizer (it also writes common English words).
/// "Both" runs a Chinese and an English recognizer on the same audio.
///
/// A recognition task ends after a pause and after about one minute. To avoid deaf gaps:
/// - a new task starts at once when one ends,
/// - every 45 s a fresh task starts while the old one still listens (overlap),
/// - the last words of the old task go in front of the new task's text, so the
///   matcher keeps its context across the change,
/// - a watchdog restarts a task that goes silent while the speaker talks
///   (Apple's service sometimes stops sending words for many seconds).
final class SpeechTracker {
    var onTranscript: ((String) -> Void)? // called on the main queue
    var onStatus: ((String) -> Void)?     // called on the main queue
    var onDebug: ((String) -> Void)?      // restarts and their reasons, for the speech test log
    var contextualStrings: [String] = []

    static let rotateAfter: TimeInterval = 45
    static let carryLength = 30 // characters of old text kept as context
    static let stallAfter: TimeInterval = 2.5 // speech heard, no words back for this long: restart

    private final class Lane {
        let locale: String
        let recognizer: SFSpeechRecognizer
        var request: SFSpeechAudioBufferRecognitionRequest?
        var task: SFSpeechRecognitionTask?
        var retiring: [SFSpeechAudioBufferRecognitionRequest] = []
        var gotText = false     // any text since start (for the status line)
        var currentHasText = false
        var carry = ""
        var lastText = ""
        var lastResultAt = Date()
        init?(locale: String) {
            guard let r = SFSpeechRecognizer(locale: Locale(identifier: locale)) else { return nil }
            self.locale = locale
            recognizer = r
        }
    }

    private var lanes: [Lane] = []
    private let lock = NSLock() // guards request / retiring, read on the capture queue
    private var active = false
    private var watchdog: Timer?
    // Loudness, written on the capture queue.
    private var lastLoudAt = Date.distantPast
    private var noiseFloor: Float = 0.01

    func requestAccess() async -> Bool {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
        }
    }

    /// mode: "zh", "en" or "both". Call on the main queue.
    func start(mode: String) {
        let locales = mode == "en" ? ["en-US"] : mode == "both" ? ["zh-CN", "en-US"] : ["zh-CN"]
        var newLanes = locales.compactMap { Lane(locale: $0) }
        if newLanes.count > 1, let en = newLanes.first(where: { $0.locale.hasPrefix("en") }),
           !en.recognizer.supportsOnDeviceRecognition {
            // Without on-device English, a second lane only breaks the first one.
            newLanes.removeAll { $0 === en }
            status("English on-device recognition not available; using Chinese only")
        }
        lock.lock()
        lanes = newLanes
        lock.unlock()
        active = true
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            status("Speech recognition is off: Settings > Prompter > Speech Recognition")
            return
        }
        if lanes.isEmpty { status("No speech recognizer for this language on this iPhone") }
        lanes.forEach { begin($0) }
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.checkStalls() }
    }

    /// Restart a lane whose task gives no words while the speaker is talking.
    private func checkStalls() {
        guard active else { return }
        lock.lock(); let loudAt = lastLoudAt; lock.unlock()
        let now = Date()
        for lane in lanes where lane.request != nil
            && now.timeIntervalSince(lane.lastResultAt) > Self.stallAfter
            && now.timeIntervalSince(loudAt) < 0.6 {
            onDebug?("restart \(lane.locale): no words for \(Int(Self.stallAfter * 10) / 10) s while speaking")
            begin(lane, overlap: true)
        }
    }

    func stop() {
        active = false
        watchdog?.invalidate()
        watchdog = nil
        lock.lock()
        for lane in lanes {
            lane.request?.endAudio()
            lane.task?.cancel()
            lane.retiring.forEach { $0.endAudio() }
            lane.retiring = []
            lane.request = nil
            lane.task = nil
        }
        lock.unlock()
    }

    /// Called from the capture queue with each microphone buffer.
    func append(_ buffer: CMSampleBuffer) {
        let rms = Self.rms(buffer)
        lock.lock()
        if let rms {
            // Slow-rising noise floor; "loud" means clearly above it.
            noiseFloor = rms < noiseFloor ? rms : noiseFloor * 0.999 + rms * 0.001
            if rms > max(0.004, noiseFloor * 2.5) { lastLoudAt = Date() }
        }
        for lane in lanes {
            lane.request?.appendAudioSampleBuffer(buffer)
            lane.retiring.forEach { $0.appendAudioSampleBuffer(buffer) }
        }
        lock.unlock()
    }

    /// Root mean square of 16-bit or 32-bit float PCM, 0...1. Nil for other formats.
    static func rms(_ sb: CMSampleBuffer) -> Float? {
        guard let fmt = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM,
              let block = CMSampleBufferGetDataBuffer(sb) else { return nil }
        var length = 0
        var ptr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &length, dataPointerOut: &ptr) == noErr,
              let ptr, length > 0 else { return nil }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        var sum: Float = 0
        var n = 0
        if isFloat && asbd.mBitsPerChannel == 32 {
            ptr.withMemoryRebound(to: Float.self, capacity: length / 4) { p in
                for i in stride(from: 0, to: length / 4, by: 4) { sum += p[i] * p[i]; n += 1 }
            }
        } else if !isFloat && asbd.mBitsPerChannel == 16 {
            let bigEndian = asbd.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
            ptr.withMemoryRebound(to: Int16.self, capacity: length / 2) { p in
                for i in stride(from: 0, to: length / 2, by: 4) {
                    let v = Float(bigEndian ? Int16(bigEndian: p[i]) : Int16(littleEndian: p[i])) / 32768
                    sum += v * v; n += 1
                }
            }
        } else {
            return nil
        }
        return n > 0 ? (sum / Float(n)).squareRoot() : nil
    }

    private func status(_ text: String) {
        DispatchQueue.main.async { self.onStatus?(text) }
    }

    /// Starts a new task on the lane. With `overlap`, the old task keeps listening for a moment.
    /// Runs on the main queue.
    private func begin(_ lane: Lane, overlap: Bool = false) {
        guard active else { return }
        guard lane.recognizer.isAvailable else {
            status("\(lane.locale) recognizer not available. Check Wi-Fi and Settings > General > Keyboard > Dictation.")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.begin(lane) }
            return
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        req.contextualStrings = contextualStrings
        // One language: iOS chooses on-device or server (forcing on-device fails silently
        // when the model is not downloaded). "Both": two server tasks at once kill each other
        // (error 209), so the English lane runs on the iPhone.
        if lanes.count > 1, lane.locale.hasPrefix("en"), lane.recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }

        // Keep the last words heard (from this task or, after a silent task, the one before).
        lane.carry = String((lane.carry + " " + lane.lastText).suffix(Self.carryLength))
        lane.lastText = ""
        lane.currentHasText = false
        lane.lastResultAt = Date()
        lock.lock()
        if overlap, let old = lane.request {
            lane.retiring.append(old)
            // The old task hears one more second, then finishes.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                self.lock.lock()
                lane.retiring.removeAll { $0 === old }
                self.lock.unlock()
                old.endAudio()
            }
        } else {
            lane.request?.endAudio()
            lane.task?.cancel()
        }
        lane.request = req
        lane.task = lane.recognizer.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async { self?.handle(lane, req, result, error) }
        }
        lock.unlock()
        if !lane.gotText { status("Starting speech (\(lane.locale))…") }

        // Fresh task before the time limit ends this one.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.rotateAfter) {
            if self.active, lane.request === req {
                self.onDebug?("restart \(lane.locale): time limit")
                self.begin(lane, overlap: true)
            }
        }
    }

    /// Runs on the main queue.
    private func handle(_ lane: Lane, _ req: SFSpeechAudioBufferRecognitionRequest,
                        _ result: SFSpeechRecognitionResult?, _ error: Error?) {
        guard active else { return }
        let current = lane.request === req
        if let result {
            if current { lane.lastResultAt = Date() }
            let text = result.bestTranscription.formattedString
            if !lane.gotText { lane.gotText = true; status("Listening (\(lane.locale))") }
            if current {
                lane.lastText = text
                if !text.isEmpty { lane.currentHasText = true }
                onTranscript?(lane.carry.isEmpty ? text : lane.carry + " " + text)
            } else if !lane.currentHasText {
                // Old task during the overlap: use it until the new one has words.
                onTranscript?(text)
            }
        }
        guard current else { return }
        if let error {
            let ns = error as NSError
            // 216 / 301: cancelled by us. 1110: no speech heard. Not worth showing.
            if ![216, 301, 1110].contains(ns.code) {
                status("Speech \(lane.locale) error \(ns.code): \(ns.localizedDescription)")
            }
        }
        if error != nil || result?.isFinal == true {
            // Ended after a pause, the time limit or an error: start again at once.
            let delay = error != nil && lane.lastText.isEmpty ? 0.5 : 0 // no fast loop on repeated errors
            onDebug?("restart \(lane.locale): \(error.map { "error \(($0 as NSError).code)" } ?? "final")")
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if self.active, lane.request === req { self.begin(lane) }
            }
        }
    }
}
