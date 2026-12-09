import AVFoundation
import Speech

/// Runs Apple speech recognition on the recording's audio.
/// Default: one Chinese recognizer (it also writes common English words).
/// "Both" runs a Chinese and an English recognizer on the same audio.
final class SpeechTracker {
    var onTranscript: ((String) -> Void)? // called on the main queue
    var onStatus: ((String) -> Void)?     // called on the main queue
    var contextualStrings: [String] = []

    private final class Lane {
        let locale: String
        let recognizer: SFSpeechRecognizer
        var request: SFSpeechAudioBufferRecognitionRequest?
        var task: SFSpeechRecognitionTask?
        var gotText = false
        init?(locale: String) {
            guard let r = SFSpeechRecognizer(locale: Locale(identifier: locale)) else { return nil }
            self.locale = locale
            recognizer = r
        }
    }

    private var lanes: [Lane] = []
    private let lock = NSLock()
    private var active = false

    func requestAccess() async -> Bool {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
        }
    }

    /// mode: "zh", "en" or "both"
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
        lanes.forEach(begin)
    }

    func stop() {
        active = false
        lock.lock()
        for lane in lanes {
            lane.request?.endAudio()
            lane.task?.cancel()
            lane.request = nil
            lane.task = nil
        }
        lock.unlock()
    }

    /// Called from the capture queue with each microphone buffer.
    func append(_ buffer: CMSampleBuffer) {
        lock.lock()
        for lane in lanes { lane.request?.appendAudioSampleBuffer(buffer) }
        lock.unlock()
    }

    private func status(_ text: String) {
        DispatchQueue.main.async { self.onStatus?(text) }
    }

    private func begin(_ lane: Lane) {
        guard active else { return }
        guard lane.recognizer.isAvailable else {
            status("\(lane.locale) recognizer not available. Check Wi-Fi and Settings > General > Keyboard > Dictation.")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.begin(lane) }
            return
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        req.contextualStrings = contextualStrings
        // Let iOS choose on-device or server. Forcing on-device fails silently
        // when the language model is not downloaded.

        lock.lock()
        lane.task?.cancel()
        lane.request = req
        lane.task = lane.recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString
                if !lane.gotText { lane.gotText = true; self.status("Listening (\(lane.locale))") }
                DispatchQueue.main.async { self.onTranscript?(text) }
            }
            if let error, self.active, lane.request === req {
                let ns = error as NSError
                // 216 / 301: the task was cancelled by us; not worth showing.
                if ns.code != 216 && ns.code != 301 {
                    self.status("Speech \(lane.locale) error \(ns.code): \(ns.localizedDescription)")
                }
            }
            if error != nil || result?.isFinal == true {
                // A recognizer ends after a pause or a time limit. Start a new one while recording.
                DispatchQueue.main.asyncAfter(deadline: .now() + (error != nil ? 1 : 0)) {
                    if self.active, lane.request === req { self.begin(lane) }
                }
            }
        }
        lock.unlock()
        if !lane.gotText { status("Starting speech (\(lane.locale))…") }
    }
}
