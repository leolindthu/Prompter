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
///   matcher keeps its context across the change.
final class SpeechTracker {
    var onTranscript: ((String) -> Void)? // called on the main queue
    var onStatus: ((String) -> Void)?     // called on the main queue
    var contextualStrings: [String] = []

    static let rotateAfter: TimeInterval = 45
    static let carryLength = 30 // characters of old text kept as context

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
        init?(locale: String) {
            guard let r = SFSpeechRecognizer(locale: Locale(identifier: locale)) else { return nil }
            self.locale = locale
            recognizer = r
        }
    }

    private var lanes: [Lane] = []
    private let lock = NSLock() // guards request / retiring, read on the capture queue
    private var active = false

    func requestAccess() async -> Bool {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
        }
    }

    /// mode: "zh", "en" or "both". Call on the main queue.
    func start(mode: String) {
        let locales = mode == "en" ? ["en-US"] : mode == "both" ? ["zh-CN", "en-US"] : ["zh-CN"]
        lock.lock()
        lanes = locales.compactMap { Lane(locale: $0) }
        lock.unlock()
        active = true
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            status("Speech recognition is off: Settings > Prompter > Speech Recognition")
            return
        }
        if lanes.isEmpty { status("No speech recognizer for this language on this iPhone") }
        lanes.forEach { begin($0) }
    }

    func stop() {
        active = false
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
        lock.lock()
        for lane in lanes {
            lane.request?.appendAudioSampleBuffer(buffer)
            lane.retiring.forEach { $0.appendAudioSampleBuffer(buffer) }
        }
        lock.unlock()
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
        // Let iOS choose on-device or server. Forcing on-device fails silently
        // when the language model is not downloaded.

        // Keep the last words heard (from this task or, after a silent task, the one before).
        lane.carry = String((lane.carry + " " + lane.lastText).suffix(Self.carryLength))
        lane.lastText = ""
        lane.currentHasText = false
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
            if self.active, lane.request === req { self.begin(lane, overlap: true) }
        }
    }

    /// Runs on the main queue.
    private func handle(_ lane: Lane, _ req: SFSpeechAudioBufferRecognitionRequest,
                        _ result: SFSpeechRecognitionResult?, _ error: Error?) {
        guard active else { return }
        let current = lane.request === req
        if let result {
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
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if self.active, lane.request === req { self.begin(lane) }
            }
        }
    }
}
