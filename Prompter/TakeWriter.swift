import AVFoundation

/// Writes one take to a .mov file. The file is closed in short pieces while it grows,
/// so a crash or an empty battery loses about two seconds, not the take.
/// Use it from one queue.
final class TakeWriter {
    let url: URL
    private(set) var frames = 0
    private(set) var lostFrames = 0
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput
    private let start: CMTime
    private var started = false
    private var waitingSound: [CMSampleBuffer] = []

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
        if video.isReadyForMoreMediaData, video.append(sb) { frames += 1 } else { lostFrames += 1 }
        flushSound()
    }

    /// Stabilized video arrives up to a second after its sound, and the writer then refuses sound
    /// for a moment. The sound waits here, so nothing is lost.
    func add(audio sb: CMSampleBuffer) {
        waitingSound.append(sb)
        flushSound()
    }

    private func flushSound() {
        while started, let sb = waitingSound.first, writer.status == .writing, audio.isReadyForMoreMediaData {
            audio.append(sb)
            waitingSound.removeFirst()
        }
    }

    /// `done` gets the file, or nil with the reason.
    func finish(_ done: @escaping (URL?, String?) -> Void) {
        guard started, writer.status == .writing else {
            let reason = writer.error?.localizedDescription ?? "No picture arrived."
            if writer.status == .writing { writer.cancelWriting() }
            done(nil, reason)
            return
        }
        flushSound()
        video.markAsFinished()
        audio.markAsFinished()
        writer.finishWriting { [writer, url] in
            writer.status == .completed ? done(url, nil) : done(nil, writer.error?.localizedDescription ?? "unknown")
        }
    }

    static let plainVideo: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 1080, AVVideoHeightKey: 1920]
    static let plainAudio: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000]
}
