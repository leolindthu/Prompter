import AVFoundation

/// Writes down what the speaker says, on the iPhone itself: one model for Chinese and English
/// (X-ASR zipformer, run by sherpa-onnx). No server listens, no time limit, no language to choose.
final class SpeechEngine {
    /// Text of the current stretch of speech, and its number. A new number starts after a pause.
    var onText: ((String, Int) -> Void)? // main queue
    var onProblem: ((String) -> Void)?   // main queue

    let queue = DispatchQueue(label: "prompter.speech", qos: .userInitiated)
    private var recognizer: OpaquePointer?
    private var stream: OpaquePointer?
    private var streamRate: Int32 = 0
    private var oddSound = false
    private var listening = false
    private var segment = 0
    private var lastText = ""
    private var heardSeconds = 0.0, workSeconds = 0.0

    /// Loads the model once, in the background. Sound that comes in before it is ready waits in the queue.
    func load() {
        queue.async {
            guard self.recognizer == nil else { return }
            let t = Date()
            guard let dir = SpeechModel.folder else { return } // the first start still gets it
            var strings: [UnsafeMutablePointer<CChar>] = []
            func c(_ s: String) -> UnsafePointer<CChar> {
                let p = strdup(s)!
                strings.append(p)
                return UnsafePointer(p)
            }
            defer { strings.forEach { free($0) } }
            var config = SherpaOnnxOnlineRecognizerConfig()
            config.feat_config.sample_rate = 16_000
            config.feat_config.feature_dim = 80
            config.model_config.transducer.encoder = c(dir.appendingPathComponent("encoder.int8.onnx").path)
            config.model_config.transducer.decoder = c(dir.appendingPathComponent("decoder.onnx").path)
            config.model_config.transducer.joiner = c(dir.appendingPathComponent("joiner.int8.onnx").path)
            config.model_config.tokens = c(dir.appendingPathComponent("tokens.txt").path)
            config.model_config.num_threads = 1
            config.model_config.provider = c("cpu")
            config.decoding_method = c("greedy_search")
            config.enable_endpoint = 1
            config.rule1_min_trailing_silence = 2.4
            config.rule2_min_trailing_silence = 0.8
            config.rule3_min_utterance_length = 20
            self.recognizer = SherpaOnnxCreateOnlineRecognizer(&config)
            guard self.recognizer != nil else { self.problem("The speech model did not load."); return }
            self.newStream()
            Log.add("speech model ready in \(t.secondsAgo) s")
        }
    }

    func start() {
        load()
        queue.async {
            self.newStream()
            self.heardSeconds = 0
            self.workSeconds = 0
            self.listening = true
        }
    }

    func stop() {
        queue.async {
            self.listening = false
            if self.heardSeconds > 0 {
                Log.add(String(format: "speech: %.0f s heard, load %.2f", self.heardSeconds, self.workSeconds / self.heardSeconds))
            }
        }
    }

    /// Called with each microphone buffer.
    func append(_ buffer: CMSampleBuffer) {
        guard let (samples, rate) = Self.mono(buffer) else {
            if !oddSound {
                oddSound = true
                Log.add("unknown sound: \(buffer.formatDescription.map { "\($0)" } ?? "?")")
                problem("Voice tracking cannot use the sound of this mic. Pick another one.")
            }
            return
        }
        queue.async { self.hear(samples, rate) }
    }

    private func newStream() {
        guard let r = recognizer else { return }
        if let s = stream { SherpaOnnxDestroyOnlineStream(s) }
        stream = SherpaOnnxCreateOnlineStream(r)
        streamRate = 0
        segment += 1
        lastText = ""
    }

    private func hear(_ samples: [Float], _ rate: Int32) {
        guard listening else { return }
        // Another mic took over. The library ends the app when one stream gets two sample rates.
        if streamRate != 0, streamRate != rate { newStream() }
        streamRate = rate
        guard let r = recognizer, let s = stream else { return }
        let t = Date()
        SherpaOnnxOnlineStreamAcceptWaveform(s, rate, samples, Int32(samples.count))
        while SherpaOnnxIsOnlineStreamReady(r, s) != 0 { SherpaOnnxDecodeOnlineStream(r, s) }
        if let result = SherpaOnnxGetOnlineStreamResult(r, s) {
            let text = result.pointee.text.map { String(cString: $0) } ?? ""
            SherpaOnnxDestroyOnlineRecognizerResult(result)
            if !text.isEmpty, text != lastText {
                lastText = text
                let id = segment
                DispatchQueue.main.async { self.onText?(text, id) }
            }
        }
        if SherpaOnnxOnlineStreamIsEndpoint(r, s) != 0 {
            SherpaOnnxOnlineStreamReset(r, s)
            if !lastText.isEmpty { Log.add("heard: \(lastText)"); segment += 1; lastText = "" }
        }
        heardSeconds += Double(samples.count) / Double(rate)
        workSeconds += Date().timeIntervalSince(t)
    }

    private func problem(_ text: String) {
        Log.add(text)
        DispatchQueue.main.async { self.onProblem?(text) }
    }

    /// One channel of samples, -1...1. Two channels (a two-person mic kit) are mixed.
    static func mono(_ sb: CMSampleBuffer) -> ([Float], Int32)? {
        guard let f = CMSampleBufferGetFormatDescription(sb),
              let d = CMAudioFormatDescriptionGetStreamBasicDescription(f)?.pointee,
              d.mFormatID == kAudioFormatLinearPCM else { return nil }
        let isFloat = d.mFormatFlags & kAudioFormatFlagIsFloat != 0 && d.mBitsPerChannel == 32
        guard isFloat || d.mBitsPerChannel == 16 else { return nil }
        var out: [Float] = []
        try? sb.withAudioBufferList { list, _ in
            for buffer in list {
                guard let data = buffer.mData else { continue }
                let channels = max(1, Int(buffer.mNumberChannels))
                let n = Int(buffer.mDataByteSize) / (isFloat ? 4 : 2)
                if out.isEmpty { out = [Float](repeating: 0, count: n / channels) }
                let share = 1 / Float(channels * list.count)
                if isFloat {
                    let p = data.assumingMemoryBound(to: Float.self)
                    for i in 0..<min(n, out.count * channels) { out[i / channels] += p[i] * share }
                } else {
                    let p = data.assumingMemoryBound(to: Int16.self)
                    for i in 0..<min(n, out.count * channels) { out[i / channels] += Float(p[i]) / 32768 * share }
                }
            }
        }
        return out.isEmpty ? nil : (out, Int32(d.mSampleRate))
    }
}

extension Date {
    var secondsAgo: String { String(format: "%.2f", Date().timeIntervalSince(self)) }
}
