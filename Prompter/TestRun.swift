#if targetEnvironment(simulator)
import AVFoundation
import Combine

/// Runs the real app in the simulator, which has no camera and no microphone: a video file and a
/// sound file go in where the camera and the microphone go in on a phone. Used by CI.
/// Files come from the app's Documents folder:
/// -test -video v.mp4 -sound s.wav -scriptfile s.txt [-place 40] [-textlow 0.4] [-blur] [-record] [-open script|inbox|settings|take]
enum TestRun {
    static var isOn: Bool { CommandLine.arguments.contains("-test") }

    private static func value(_ name: String) -> String? {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
        return a[i + 1]
    }

    private static func file(_ name: String) -> URL? { value(name).map { URL.documentsDirectory.appendingPathComponent($0) } }

    @MainActor
    static func go(camera: Camera, prompter: Prompter, inbox: ScriptInbox, setScript: (String) -> Void,
                   toggle: () -> Void, open: (ContentView.Sheet) -> Void) async {
        var script = ""
        if let u = file("-scriptfile"), let s = try? String(contentsOf: u, encoding: .utf8) {
            script = s
            setScript(s)
            prompter.load(s)
        }
        if let low = value("-textlow").flatMap(Double.init) { UserDefaults.standard.set(low, forKey: "textLow") }
        camera.pretend(mic: "DJI Mic Mini", zoomSteps: [0.5, 1, 2, 3])
        camera.blurOn = CommandLine.arguments.contains("-blur")
        inbox.scripts = [
            SentScript(id: 3, title: "Why Tsinghua", text: "大家好，我是 Leo。很多人问我为什么去清华。", created_at: "2026-12-24T07:45:46+00:00"),
            SentScript(id: 2, title: "Three mistakes in a personal statement", text: "Most people start with a quote. Do not.", created_at: "2026-12-23T18:05:00+00:00"),
        ]
        camera.saveForgottenTakes()
        // A thread of its own: reading blocks, and the simulator gives Swift tasks very few threads.
        if let v = file("-video") { Thread.detachNewThread { playVideo(v, into: camera) } }
        Task { await camera.getSpeechModel() }
        try? await Task.sleep(for: .seconds(2))
        if let p = value("-place").flatMap(Int.init) { prompter.jump(toOffset: p) }
        if let s = value("-open"), let sheet = ContentView.Sheet(rawValue: s) { open(sheet) }
        guard CommandLine.arguments.contains("-record") else {
            try? await Task.sleep(for: .seconds(3))
            Log.save()
            return
        }

        toggle()
        var notes: [String] = []
        for (i, line) in lineEnds(script, prompter.follower).enumerated() { notes.append("lineEnd \(i + 1) \(line)") }
        try? await Task.sleep(for: .seconds(0.5))
        let start = Date()
        let watch = prompter.$position.sink { p in
            notes.append(String(format: "t=%.2f pos=%d", Date().timeIntervalSince(start), p))
        }
        // What the reader sees: the first and the last word that stand on the screen.
        let eyes = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect().sink { _ in
            guard let r = ScriptScroller.onScreen?.readable else { return }
            let f = prompter.follower
            notes.append(String(format: "at=%.2f see=%d-%d", Date().timeIntervalSince(start), f.index(atOffset: r.lowerBound), f.index(atOffset: r.upperBound)))
        }
        if let s = file("-sound") {
            // A thread of its own, like the film: Swift tasks wait up to 40 s here when the Mac is busy.
            await withCheckedContinuation { done in Thread.detachNewThread { playSound(s, into: camera); done.resume() } }
        }
        try? await Task.sleep(for: .seconds(3))
        watch.cancel()
        eyes.cancel()
        toggle()
        for _ in 0..<40 where camera.lastTake == nil { try? await Task.sleep(for: .seconds(0.25)) }
        notes.append("take \(camera.lastTake?.lastPathComponent ?? "none"), notice \(camera.notice)")
        try? notes.joined(separator: "\n").write(to: URL.documentsDirectory.appendingPathComponent("result.txt"), atomically: true, encoding: .utf8)
    }

    /// Number of words up to the end of each script line.
    private static func lineEnds(_ script: String, _ follower: Follower) -> [Int] {
        var ends: [Int] = [], offset = 0
        for line in script.split(separator: "\n", omittingEmptySubsequences: false) {
            offset += line.utf16.count
            if !line.isEmpty { ends.append(follower.index(atOffset: offset)) }
            offset += 1
        }
        return ends
    }

    /// Plays the file again and again at its own speed.
    private static func playVideo(_ url: URL, into camera: Camera) {
        let asset = AVURLAsset(url: url)
        while true {
            do {
                guard let track = asset.tracks(withMediaType: .video).first else { throw CocoaError(.fileReadUnknown) }
                let reader = try AVAssetReader(asset: asset)
                let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]])
                reader.add(out)
                guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
                var start = CMClockGetTime(CMClockGetHostTimeClock())
                var frames = 0
                while let frame = out.copyNextSampleBuffer() {
                    let wait = (start + frame.presentationTimeStamp - CMClockGetTime(CMClockGetHostTimeClock())).seconds
                    // A slow Mac: the film plays slower. A camera, too, always gives the newest frame.
                    if wait < -0.1 { start = start + CMTime(seconds: -wait, preferredTimescale: 90_000) }
                    if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                    var timing = CMSampleTimingInfo(duration: frame.duration, presentationTimeStamp: start + frame.presentationTimeStamp,
                                                    decodeTimeStamp: .invalid)
                    var copy: CMSampleBuffer?
                    CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: frame, sampleTimingEntryCount: 1,
                                                          sampleTimingArray: &timing, sampleBufferOut: &copy)
                    if let copy { camera.onCaptureQueue { camera.capture(video: copy) } }
                    frames += 1
                }
                if let e = reader.error { throw e }
                Log.add("test film: \(frames) frames")
            } catch {
                Log.add("test film: \(error)")
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }

    /// Plays 16-bit mono sound at its own speed, 20 ms at a time, like a microphone.
    private static func playSound(_ url: URL, into camera: Camera) {
        guard let f = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true) else { return }
        let rate = f.processingFormat.sampleRate
        let chunk = AVAudioFrameCount(rate / 50)
        let start = CMClockGetTime(CMClockGetHostTimeClock())
        var played = 0.0
        while let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: chunk),
              (try? f.read(into: b, frameCount: chunk)) != nil, b.frameLength > 0 {
            let due = start + CMTime(seconds: played / rate, preferredTimescale: 48_000)
            played += Double(b.frameLength)
            let wait = (due - CMClockGetTime(CMClockGetHostTimeClock())).seconds
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            var peak: Int16 = 0
            for i in 0..<Int(b.frameLength) { peak = max(peak, abs(max(-32767, b.int16ChannelData![0][i]))) }
            let level = max(0, min(1, (20 * log10(max(1, Float(peak)) / 32768) + 50) / 50))
            if let sb = TakeWriter.sample(b, at: due) { camera.onCaptureQueue { camera.capture(audio: sb) } }
            if Int(played / Double(chunk)) % 5 == 0 { DispatchQueue.main.async { camera.pretend(level: level) } }
        }
    }
}
#endif
