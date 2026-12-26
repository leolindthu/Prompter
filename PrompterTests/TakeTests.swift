import AVFoundation
import XCTest
@testable import Prompter

final class TakeTests: XCTestCase {
    private let size = CGSize(width: 360, height: 640)
    private var video: [String: Any] {
        [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height]
    }

    private func newURL() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov") }

    private func frame(_ t: Double, bright: Bool) -> CMSampleBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary, &pb)
        CVPixelBufferLockBaseAddress(pb!, [])
        memset(CVPixelBufferGetBaseAddress(pb!)!, bright ? 255 : 0, CVPixelBufferGetDataSize(pb!))
        CVPixelBufferUnlockBaseAddress(pb!, [])
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb!, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: CMTime(seconds: t, preferredTimescale: 600), decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb!, formatDescription: format!,
                                                 sampleTiming: &timing, sampleBufferOut: &sb)
        return sb!
    }

    private func sound(_ t: Double, seconds: Double, loud: Bool, rate: Double = 48_000) -> CMSampleBuffer {
        let f = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true)!
        let n = AVAudioFrameCount(seconds * rate)
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: n)!
        b.frameLength = n
        for i in 0..<Int(n) { b.int16ChannelData![0][i] = loud ? (i / 24 % 2 == 0 ? 12_000 : -12_000) : 0 }
        return TakeWriter.sample(b, at: CMTime(seconds: t, preferredTimescale: 48_000))!
    }

    /// Ten seconds of talk, then the app dies: no stop, no finish. The file must still play.
    func testTakeSurvivesACrash() async throws {
        let url = newURL()
        let w = try TakeWriter(url: url, video: video, audio: TakeWriter.plainAudio, start: CMTime(seconds: 100, preferredTimescale: 600))
        for i in 0..<300 {
            let t = 100 + Double(i) / 30
            w.add(video: frame(t, bright: i % 2 == 0))
            w.add(audio: sound(t, seconds: 1.0 / 30, loud: true))
            try await Task.sleep(for: .milliseconds(4))
        }
        try await Task.sleep(for: .seconds(1))
        let copy = newURL()
        try FileManager.default.copyItem(at: url, to: copy)
        let asset = AVURLAsset(url: copy)
        let seconds = try await asset.load(.duration).seconds
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
        XCTAssertGreaterThan(seconds, 6)
        withExtendedLifetime(w) {}
    }

    /// With strong stabilization a picture comes 1.5 s after its sound. The end of a take must still be
    /// in it when the next take starts at once, and the next one must not hold pictures of the first.
    @MainActor func testStopAndStartAtOnceWithLatePictures() async throws {
        let camera = Camera()
        var takes: [URL] = []
        camera.pretendPhotos = { takes.append($0) }
        let clock = CMClockGetHostTimeClock()
        let source = Task.detached { [self] in
            var tick = Int(CMClockGetTime(clock).seconds * 30)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.0 / 30))
                // Short pieces without holes, as a camera and a mic give them, also when this Mac is slow.
                while tick < Int(CMClockGetTime(clock).seconds * 30) {
                    tick += 1
                    let t = Double(tick) / 30
                    let picture = frame(t - 1.5, bright: true), heard = sound(t - 1.0 / 30, seconds: 1.0 / 30, loud: true)
                    camera.onCaptureQueue { camera.capture(video: picture); camera.capture(audio: heard) }
                }
            }
        }
        var lengths: [Double] = []
        for _ in 0..<4 {
            let start = CMClockGetTime(clock).seconds
            camera.startRecording()
            try await Task.sleep(for: .seconds(3))
            lengths.append(CMClockGetTime(clock).seconds - start)
            camera.stopRecording()
            try await Task.sleep(for: .seconds(0.3))
        }
        for _ in 0..<80 where takes.count < 4 { try await Task.sleep(for: .seconds(0.1)) }
        source.cancel()
        XCTAssertEqual(takes.count, 4)
        for (url, length) in zip(takes, lengths) {
            let asset = AVURLAsset(url: url)
            for type in [AVMediaType.video, .audio] {
                let track = try await asset.loadTracks(withMediaType: type).first
                let range = try await XCTUnwrap(track).load(.timeRange)
                let what = String(format: "TAKE %@ %.2f to %.2f of %.2f s", type.rawValue, range.start.seconds, range.end.seconds, length)
                print(what)
                XCTAssertEqual(range.end.seconds, length, accuracy: 0.1, what) // nothing is missing at the end
                XCTAssertLessThan(range.start.seconds, 0.5, what) // the slow encoder of the test Mac can lose the first pictures
            }
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Stabilized pictures reach the app one or two seconds after their sound. A flash and a beep at the
    /// same moment must stay together in the file, and nothing from before the start may be in it.
    func testSoundAndPictureStayTogether() async throws {
        let url = newURL()
        let w = try TakeWriter(url: url, video: video, audio: TakeWriter.plainAudio, start: CMTime(seconds: 50, preferredTimescale: 600))
        for i in -30..<150 {
            let t = 50 + Double(i) / 30 // time of the picture; the sound is two seconds further
            if i < 90 { w.add(audio: sound(t + 2, seconds: 1.0 / 30, loud: t + 2 >= 52.999)) }
            w.add(video: frame(t, bright: t >= 52.999))
            try await Task.sleep(for: .milliseconds(6))
        }
        let saved = await withCheckedContinuation { c in w.finish { url, _ in c.resume(returning: url) } }
        let asset = AVURLAsset(url: try XCTUnwrap(saved))
        let flash = try await firstTime(asset, .video, [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]) { sb in
            let pb = sb.imageBuffer!
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            return CVPixelBufferGetBaseAddress(pb)!.load(as: UInt8.self) > 128 ? 0 : nil
        }
        let beep = try await firstTime(asset, .audio, [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
                                                       AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]) { sb in
            guard let (samples, rate) = SpeechEngine.mono(sb) else { return nil }
            return samples.firstIndex { abs($0) > 0.1 }.map { Double($0) / Double(rate) }
        }
        XCTAssertEqual(flash, 3, accuracy: 0.05)
        XCTAssertEqual(flash, beep, accuracy: 0.05)
        XCTAssertEqual(w.lostFrames, 0)
    }

    /// The wireless mic drops out and the iPhone's own mic takes over with another sample rate.
    func testMicChangesInTheMiddle() async throws {
        let url = newURL()
        let w = try TakeWriter(url: url, video: video, audio: TakeWriter.plainAudio, start: CMTime(seconds: 10, preferredTimescale: 600))
        for i in 0..<180 {
            let t = 10 + Double(i) / 30
            w.add(video: frame(t, bright: true))
            w.add(audio: sound(t, seconds: 1.0 / 30, loud: true, rate: i < 90 ? 24_000 : 48_000))
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(w.problem)
        let saved = await withCheckedContinuation { c in w.finish { url, _ in c.resume(returning: url) } }
        let asset = AVURLAsset(url: try XCTUnwrap(saved))
        let sound = try await asset.loadTracks(withMediaType: .audio)[0].load(.timeRange).duration.seconds
        XCTAssertEqual(sound, 6, accuracy: 0.1)
    }

    /// The speech library ends the app when the sample rate changes inside one stream.
    func testSpeechSurvivesAnotherMic() {
        let speech = SpeechEngine()
        speech.onProblem = { XCTFail($0) }
        speech.start()
        for rate in [24_000.0, 48_000, 16_000, 44_100] { speech.append(sound(0, seconds: 0.5, loud: true, rate: rate)) }
        speech.stop()
        speech.queue.sync {}
    }

    /// The download of the first start: small files for real, with a break in the middle and a damaged part.
    func testSpeechModelArrives() async throws {
        let home = newURL().deletingPathExtension()
        let small = SpeechModel.files.filter { $0.size < 20_000_000 }
        try await SpeechModel.fetch([small[0]], into: home) { _ in }
        let parts = home.appendingPathComponent("parts")
        try FileManager.default.createDirectory(at: parts, withIntermediateDirectories: true)
        try Data(count: small[1].size).write(to: parts.appendingPathComponent("\(small[1].name).0")) // right size, wrong content
        do { try await SpeechModel.fetch(small, into: home) { _ in }; XCTFail("took a damaged file") } catch {}
        var last = 0.0
        try await SpeechModel.fetch(small, into: home) { last = $0 }
        XCTAssertEqual(last, 1, accuracy: 0.001)
        for f in small {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(f.name).path)[.size] as? Int, f.size)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: parts.path))
    }

    private func firstTime(_ asset: AVAsset, _ type: AVMediaType, _ settings: [String: Any],
                           _ find: (CMSampleBuffer) -> Double?) async throws -> Double {
        let track = try await asset.loadTracks(withMediaType: type)[0]
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(out)
        reader.startReading()
        while let sb = out.copyNextSampleBuffer() {
            if sb.numSamples > 0, let d = find(sb) { return sb.presentationTimeStamp.seconds + d }
        }
        XCTFail("nothing found in \(type.rawValue)")
        return -1
    }

    func testTakeWithoutPictureSaysSo() async throws {
        let w = try TakeWriter(url: newURL(), video: video, audio: TakeWriter.plainAudio, start: .zero)
        let reason: String? = await withCheckedContinuation { c in w.finish { url, reason in XCTAssertNil(url); c.resume(returning: reason) } }
        XCTAssertEqual(reason, "No picture arrived.")
    }

    /// The camera code throws Objective-C exceptions for wrong settings. They must not end the app.
    func testCameraExceptionIsCaught() {
        let text = PRTry { NSException(name: .invalidArgumentException, reason: "test", userInfo: nil).raise() }
        XCTAssertEqual(text, "NSInvalidArgumentException: test")
    }
}
