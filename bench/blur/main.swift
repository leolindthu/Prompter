// Runs the app's blur over a video file on a Mac: blurtool in.mp4 out-folder [strength] [frames]
// Writes blurred.mov and mask.raw (width, height, count as Int32, then one byte per pixel).
import AVFoundation
import CoreImage

enum Log { static func add(_ s: String) { print(s) } }

let a = CommandLine.arguments
let source = AVURLAsset(url: URL(fileURLWithPath: a[1]))
let folder = URL(fileURLWithPath: a[2])
let blur = PortraitBlur()
blur.mayUseLighterSearch = false
blur.strength = a.count > 3 ? Double(a[3])! : 0.6
let limit = a.count > 4 ? Int(a[4])! : 150

let track = try await source.loadTracks(withMediaType: .video)[0]
let size = try await track.load(.naturalSize)
let reader = try AVAssetReader(asset: source)
let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    kCVPixelBufferMetalCompatibilityKey as String: true])
reader.add(out)
reader.startReading()
let url = folder.appendingPathComponent("blurred.mov")
try? FileManager.default.removeItem(at: url)
let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 40_000_000]])
writer.add(input)
writer.startWriting()
writer.startSession(atSourceTime: .zero)
var masks = Data(), w = 0, h = 0, n = 0
while n < limit, let sb = out.copyNextSampleBuffer() {
    guard let done = blur.apply(to: sb) else { print("blur failed at frame \(n): \(blur.problem ?? "no mask")"); exit(1) }
    while !input.isReadyForMoreMediaData { usleep(1000) }
    input.append(done)
    let m = blur.person!
    CVPixelBufferLockBaseAddress(m, .readOnly)
    (w, h) = (CVPixelBufferGetWidth(m), CVPixelBufferGetHeight(m))
    for y in 0..<h { masks.append(CVPixelBufferGetBaseAddress(m)!.assumingMemoryBound(to: UInt8.self) + y * CVPixelBufferGetBytesPerRow(m), count: w) }
    CVPixelBufferUnlockBaseAddress(m, .readOnly)
    n += 1
}
input.markAsFinished()
await writer.finishWriting()
var head = Data()
for v in [w, h, n] { withUnsafeBytes(of: Int32(v)) { head.append(contentsOf: $0) } }
try (head + masks).write(to: folder.appendingPathComponent("mask.raw"))
print(String(format: "%d frames, mask %dx%d, %.1f ms per frame", n, w, h, blur.averageMilliseconds))

