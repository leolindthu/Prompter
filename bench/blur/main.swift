// Runs the app's blur over a video file on a Mac: blurtool in.mp4 out-folder [strength] [frames]
// Writes blurred.mov and mask.raw (width, height, count as Int32, then one byte per pixel).
import AVFoundation
import CoreImage
import Vision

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

// EXPERIMENT: edge methods on single frames
let ctx = CIContext()
func full(_ m: CIImage, _ i: CIImage) -> CIImage { m.transformed(by: CGAffineTransform(scaleX: i.extent.width / m.extent.width, y: i.extent.height / m.extent.height)) }
func levels(_ m: CIImage, _ lo: CGFloat, _ hi: CGFloat) -> CIImage {
    let s = 1 / (hi - lo)
    return m.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: s, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: s, y: 0, z: 0, w: 0),
        "inputBVector": CIVector(x: s, y: 0, z: 0, w: 0), "inputBiasVector": CIVector(x: -lo * s, y: -lo * s, z: -lo * s, w: 0)]).applyingFilter("CIColorClamp")
}
let variants: [(String, (CIImage, CIImage) -> CIImage)] = [
    ("plain", { m, i in full(m, i) }),
    ("smooth", { m, i in levels(m.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: ["inputRadius": 0.8]).cropped(to: m.extent).applyingFilter("CIBicubicScaleTransform", parameters: ["inputScale": i.extent.height / m.extent.height, "inputAspectRatio": (i.extent.width / m.extent.width) / (i.extent.height / m.extent.height)]), 0.15, 0.85) }),
    ("edge", { m, i in levels(i.applyingFilter("CIEdgePreserveUpsampleFilter", parameters: ["inputSmallImage": m, "inputSpatialSigma": 3, "inputLumaSigma": 0.15]), 0.1, 0.9) }),
    ("edge2", { m, i in levels(i.applyingFilter("CIEdgePreserveUpsampleFilter", parameters: ["inputSmallImage": m, "inputSpatialSigma": 5, "inputLumaSigma": 0.05]), 0.1, 0.9) }),
    ("guided", { m, i in levels(m.applyingFilter("CIGuidedFilter", parameters: ["inputGuideImage": i, "inputRadius": 4, "inputEpsilon": 0.0004]), 0.15, 0.85) }),
]
for level in [VNGeneratePersonSegmentationRequest.QualityLevel.balanced, .accurate] {
    let r2 = try AVAssetReader(asset: source)
    let o2 = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    r2.add(o2); r2.startReading()
    let rq = VNGeneratePersonSegmentationRequest(); rq.qualityLevel = level; rq.outputPixelFormat = kCVPixelFormatType_OneComponent8
    let hd = VNSequenceRequestHandler()
    var k = 0, ms = 0.0
    while k <= 48, let sb = o2.copyNextSampleBuffer() {
        k += 1
        if k < 40 { continue }
        let t = Date()
        try hd.perform([rq], on: sb.imageBuffer!)
        ms += Date().timeIntervalSince(t) * 100
        guard k == 48 else { continue }
        let i = CIImage(cvPixelBuffer: sb.imageBuffer!), m = CIImage(cvPixelBuffer: rq.results![0].pixelBuffer, options: [.colorSpace: NSNull()])
        print("quality \(level.rawValue): mask \(m.extent.size), \(ms) ms")
        for (name, f) in variants {
            let out = PortraitBlur.compose(i, mask: f(m, i), strength: 0.6)
            try ctx.writeJPEGRepresentation(of: out, to: folder.appendingPathComponent("q\(level.rawValue)-\(name).jpg"), colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95])
        }
    }
}
