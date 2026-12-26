import AVFoundation

/// Writes one take to a .mov file. The file is closed in short pieces while it grows,
/// so a crash or an empty battery loses about two seconds, not the take.
/// Use it from one queue.
final class TakeWriter {
    let url: URL
    private(set) var frames = 0
    private(set) var lostFrames = 0
    private(set) var longestGap = 0.0 // seconds without a new picture, as after a change of camera
    private var lastPicture = CMTime.invalid
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput
    private let start: CMTime
    private var started = false
    private var waitingSound: [CMSampleBuffer] = []
    private var soundFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var convertedUpTo = CMTime.invalid

    /// `start`: when record was pressed. Stabilized frames from before that are left out.
    init(url: URL, video videoSettings: [String: Any], audio audioSettings: [String: Any], start: CMTime) throws {
        self.url = url
        self.start = start
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        audio = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        for input in [video, audio] {
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
            writer.add(input)
        }
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    var problem: Error? { writer.status == .failed ? writer.error : nil }

    func add(video sb: CMSampleBuffer) {
        guard writer.status == .writing, sb.presentationTimeStamp >= start else { return }
        if !started {
            writer.startSession(atSourceTime: sb.presentationTimeStamp)
            started = true
        }
        if video.isReadyForMoreMediaData, video.append(sb) {
            if lastPicture.isValid { longestGap = max(longestGap, (sb.presentationTimeStamp - lastPicture).seconds) }
            lastPicture = sb.presentationTimeStamp
            frames += 1
        } else { lostFrames += 1 }
        flushSound()
    }

    /// Stabilized video arrives one or two seconds after its sound, and the writer then refuses sound
    /// for a moment. The sound waits here, so nothing is lost.
    func add(audio sb: CMSampleBuffer) {
        if let sound = inFirstFormat(sb) { waitingSound.append(sound) }
        flushSound()
    }

    /// The writer takes all sound in the format of the first piece. When another mic takes over in
    /// the middle, its sound can have another sample rate and would play too slowly. So it is converted.
    private func inFirstFormat(_ sb: CMSampleBuffer) -> CMSampleBuffer? {
        guard let description = sb.formatDescription else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard let first = soundFormat else { soundFormat = format; return sb }
        if format == first { return sb }
        if converter?.inputFormat != format {
            converter = AVAudioConverter(from: format, to: first)
            converter?.downmix = true
            if format.channelCount < first.channelCount { // one mic on both sides
                converter?.channelMap = Array(repeating: 0, count: Int(first.channelCount))
            }
            convertedUpTo = .invalid
        }
        let n = AVAudioFrameCount(sb.numSamples)
        guard let converter, let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n),
              let output = AVAudioPCMBuffer(pcmFormat: first, frameCapacity: AVAudioFrameCount(Double(n) * first.sampleRate / format.sampleRate) + 64)
        else { return nil }
        input.frameLength = n
        CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(n), into: input.mutableAudioBufferList)
        let once = Once(input)
        converter.convert(to: output, error: nil) { _, status in
            let piece = once.take()
            status.pointee = piece == nil ? .noDataNow : .haveData
            return piece
        }
        guard output.frameLength > 0 else { return nil }
        if !convertedUpTo.isValid || abs((sb.presentationTimeStamp - convertedUpTo).seconds) > 0.05 { convertedUpTo = sb.presentationTimeStamp }
        let sound = Self.sample(output, at: convertedUpTo)
        convertedUpTo = convertedUpTo + CMTime(value: CMTimeValue(output.frameLength), timescale: CMTimeScale(first.sampleRate))
        return sound
    }

    private final class Once {
        private var buffer: AVAudioPCMBuffer?
        init(_ b: AVAudioPCMBuffer) { buffer = b }
        func take() -> AVAudioPCMBuffer? { defer { buffer = nil }; return buffer }
    }

    private func flushSound() {
        while started, let sb = waitingSound.first, writer.status == .writing, audio.isReadyForMoreMediaData {
            audio.append(sb)
            waitingSound.removeFirst()
        }
    }

    /// `done` gets the file, or nil with the reason.
    func finish(_ done: @escaping (URL?, String?) -> Void) {
        guard started else {
            writer.cancelWriting()
            done(nil, "No picture arrived.")
            return
        }
        // A writer that broke in the middle leaves a file that plays up to that point.
        guard writer.status == .writing else { done(url, nil); return }
        video.markAsFinished()
        close(tries: 40, done)
    }

    /// The last sound can still wait for the writer. Two seconds at most.
    private func close(tries: Int, _ done: @escaping (URL?, String?) -> Void) {
        flushSound()
        if !waitingSound.isEmpty, tries > 0, writer.status == .writing {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { self.close(tries: tries - 1, done) }
            return
        }
        guard writer.status == .writing else { done(url, nil); return }
        audio.markAsFinished()
        writer.finishWriting { [writer, url] in
            done(url, writer.error?.localizedDescription)
        }
    }

    /// Sound from memory in the form that the camera gives it.
    static func sample(_ b: AVAudioPCMBuffer, at time: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(b.format.sampleRate)),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: b.format.formatDescription, sampleCount: CMItemCount(b.frameLength),
                             sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
                             sampleSizeArray: nil, sampleBufferOut: &sb)
        guard let sb else { return nil }
        CMSampleBufferSetDataBufferFromAudioBufferList(sb, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                       flags: 0, bufferList: b.audioBufferList)
        return sb
    }

    static let plainVideo: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 1080, AVVideoHeightKey: 1920]
    static let plainAudio: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000]
}
