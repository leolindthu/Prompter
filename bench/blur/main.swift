// Runs the app's blur over a video file on a Mac: blurtool in.mp4 out-folder [strength] [frames] [Matte.mlmodelc]
// Without the model file it tests the lighter way, Apple's own person search.
// Writes blurred.mov, plain.mov (same frames, same encoder, no blur), mask.raw (width, height, count as Int32, then one byte per pixel)
// and found.raw: the same before the steady filter.
import AVFoundation
import CoreImage
import CoreML

enum Log { static func add(_ s: String) { print(s) } }

let a = CommandLine.arguments
let source = AVURLAsset(url: URL(fileURLWithPath: a[1]))
let folder = URL(fileURLWithPath: a[2])
let blur = PortraitBlur()
blur.mayUseLighterSearch = false
blur.strength = a.count > 3 ? Double(a[3])! : 0.6
let limit = a.count > 4 ? Int(a[4])! : 150
if a.count > 5 { blur.matte = PersonMatte(try MLModel(contentsOf: URL(fileURLWithPath: a[5])))! }

let track = try await source.loadTracks(withMediaType: .video)[0]
let size = try await track.load(.naturalSize)
let reader = try AVAssetReader(asset: source)
let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    kCVPixelBufferMetalCompatibilityKey as String: true])
reader.add(out)
reader.startReading()
func movie(_ name: String) throws -> (AVAssetWriter, AVAssetWriterInput) {
    let url = folder.appendingPathComponent(name)
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 40_000_000]])
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    return (writer, input)
}
let blurred = try movie("blurred.mov"), plain = try movie("plain.mov")
var masks = Data(), found = Data(), w = 0, h = 0, n = 0
while n < limit, let sb = out.copyNextSampleBuffer() {
    guard let done = blur.apply(to: sb) else { print("blur failed at frame \(n): \(blur.problem ?? "no mask")"); exit(1) }
    for (movie, frame) in [(blurred, done), (plain, sb)] {
        while !movie.1.isReadyForMoreMediaData { usleep(1000) }
        movie.1.append(frame)
    }
    func bytes(_ m: CVPixelBuffer) -> Data {
        CVPixelBufferLockBaseAddress(m, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(m, .readOnly) }
        (w, h) = (CVPixelBufferGetWidth(m), CVPixelBufferGetHeight(m))
        var d = Data()
        for y in 0..<h { d.append(CVPixelBufferGetBaseAddress(m)!.assumingMemoryBound(to: UInt8.self) + y * CVPixelBufferGetBytesPerRow(m), count: w) }
        return d
    }
    masks.append(bytes(blur.person!))
    found.append(bytes(blur.found!))
    n += 1
}
for movie in [blurred, plain] {
    movie.1.markAsFinished()
    await movie.0.finishWriting()
}
var head = Data()
for v in [w, h, n] { withUnsafeBytes(of: Int32(v)) { head.append(contentsOf: $0) } }
try (head + masks).write(to: folder.appendingPathComponent("mask.raw"))
try (head + found).write(to: folder.appendingPathComponent("found.raw"))
print(String(format: "%d frames, mask %dx%d, %.1f ms per frame", n, w, h, blur.averageMilliseconds))

