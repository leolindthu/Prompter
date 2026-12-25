import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import QuartzCore
import Vision

/// Blurs what is behind the person, in every frame. Works with any camera, zoom and light,
/// because it looks for the person in the picture and needs no depth data.
/// Use it from one queue.
final class PortraitBlur {
    /// 0 = a little, 1 = strong.
    var strength = 0.6
    private(set) var averageMilliseconds = 0.0
    /// Off in the test tool, where the Mac is slower than a phone.
    var mayUseLighterSearch = true

    private let request: VNGeneratePersonSegmentationRequest = {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        #if targetEnvironment(simulator)
        r.usesCPUOnly = true // else the simulator gives an empty mask
        #endif
        return r
    }()
    private let handler = VNSequenceRequestHandler()
    private let context = CIContext(options: [.cacheIntermediates: false, .name: "PortraitBlur"])
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    /// 0 = nobody in the picture, 1 = somebody. Moves slowly, so the blur fades in and out.
    private var presence: Double?
    private(set) var problem: String?
    private(set) var found: CVPixelBuffer?  // the last mask as the search gave it
    private(set) var person: CVPixelBuffer? // and after the steady filter, for the test tool
    private let steady = SteadyMask()
    private var maskPool: CVPixelBufferPool?
    private var maskPoolSize = CGSize.zero

    /// The same frame with a blurred background, or nil when the person search fails.
    func apply(to sb: CMSampleBuffer) -> CMSampleBuffer? {
        guard let source = sb.imageBuffer, let blurred = render(source) else { return nil }
        var info = CMSampleTimingInfo()
        CMSampleBufferGetSampleTimingInfo(sb, at: 0, timingInfoOut: &info)
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: blurred, formatDescriptionOut: &format)
        guard let format else { return nil }
        var out: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: blurred, formatDescription: format,
                                                 sampleTiming: &info, sampleBufferOut: &out)
        return out
    }

    func render(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let t = CACurrentMediaTime()
        do { try handler.perform([request], on: source) } catch { problem = error.localizedDescription; return nil }
        guard let raw = request.results?.first?.pixelBuffer, let target = newBuffer(like: source) else { return nil }
        let mask = calm(raw, source) ?? raw
        found = raw
        person = mask
        let somebody = Self.cover(raw) > 0.01
        let before = presence ?? (somebody ? 1 : 0)
        if before == (somebody ? 0 : 1) || presence == nil { Log.add(somebody ? "blur: person found" : "blur: nobody in the picture") }
        let presence = min(1, max(0, before + (somebody ? 0.08 : -0.08)))
        self.presence = presence
        let image = CIImage(cvPixelBuffer: source)
        var result = image
        if presence > 0 {
            result = Self.compose(image, mask: CIImage(cvPixelBuffer: mask, options: [.colorSpace: NSNull()]), strength: strength)
        }
        if presence > 0, presence < 1 { // nobody there: a picture that is only blur helps nobody
            let fade = CIFilter.dissolveTransition()
            fade.inputImage = image
            fade.targetImage = result
            fade.time = Float(presence)
            result = (fade.outputImage ?? result).cropped(to: image.extent)
        }
        CVBufferPropagateAttachments(source, target)
        context.render(result, to: target, bounds: image.extent, colorSpace: image.colorSpace)
        let ms = (CACurrentMediaTime() - t) * 1000
        averageMilliseconds = averageMilliseconds == 0 ? ms : averageMilliseconds * 0.95 + ms * 0.05
        // A hot or older phone: use the lighter search before frames get lost.
        if mayUseLighterSearch, averageMilliseconds > 27, request.qualityLevel == .balanced {
            request.qualityLevel = .fast
            averageMilliseconds = 0
            Log.add("blur: lighter person search")
        }
        return target
    }

    /// The mask without flicker, in a buffer of its own.
    private func calm(_ mask: CVPixelBuffer, _ picture: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(mask), h = CVPixelBufferGetHeight(mask)
        guard let light = Self.light(picture, w / 2, h / 2),
              let out = Self.buffer(from: &maskPool, CGSize(width: w, height: h), &maskPoolSize, kCVPixelFormatType_OneComponent8)
        else { return nil }
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly); CVPixelBufferUnlockBaseAddress(out, []) }
        guard let from = CVPixelBufferGetBaseAddress(mask), let to = CVPixelBufferGetBaseAddress(out) else { return nil }
        steady.apply(mask: from.assumingMemoryBound(to: UInt8.self), maskRow: CVPixelBufferGetBytesPerRow(mask), width: w, height: h,
                     light: light, out: to.assumingMemoryBound(to: UInt8.self), outRow: CVPixelBufferGetBytesPerRow(out))
        return out
    }

    /// Brightness of the picture, made small: the mean of nine points for each new point.
    static func light(_ picture: CVPixelBuffer, _ w: Int, _ h: Int) -> [UInt8]? {
        let format = CVPixelBufferGetPixelFormatType(picture)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return nil }
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(picture, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let W = CVPixelBufferGetWidthOfPlane(picture, 0), H = CVPixelBufferGetHeightOfPlane(picture, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(picture, 0)
        let xs = (0..<w * 3).map { ($0 * 2 + 1) * W / (w * 6) }
        var out = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            let r = (0..<3).map { base + ((y * 3 + $0) * 2 + 1) * H / (h * 6) * row }
            let (r0, r1, r2) = (r[0], r[1], r[2])
            for x in 0..<w {
                var sum = 0
                for i in x * 3..<x * 3 + 3 { sum += Int(r0[xs[i]]) + Int(r1[xs[i]]) + Int(r2[xs[i]]) }
                out[y * w + x] = UInt8(sum / 9)
            }
        }
        return out
    }

    /// How much of the picture the person fills, 0 ... 1.
    static func cover(_ mask: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask)?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        let w = CVPixelBufferGetWidth(mask), h = CVPixelBufferGetHeight(mask), row = CVPixelBufferGetBytesPerRow(mask)
        var sum = 0, count = 0
        for y in stride(from: 0, to: h, by: 4) {
            for x in stride(from: 0, to: w, by: 4) { sum += Int(base[y * row + x]); count += 1 }
        }
        return Double(sum) / Double(max(1, count) * 255)
    }

    /// Person sharp, background as through a wide lens.
    static func compose(_ image: CIImage, mask: CIImage, strength: Double) -> CIImage {
        let size = image.extent
        // The mask has 512 points on its long side. This brings it to full size along the edges
        // of the picture, so single hairs stay and the outline has no steps.
        let fine = CIFilter.edgePreserveUpsample()
        fine.inputImage = image
        fine.smallImage = mask
        fine.spatialSigma = 3
        fine.lumaSigma = 0.15
        let clear = CIFilter.colorMatrix() // 0.25 ... 0.95 becomes 0 ... 1: no grey veil, and no rim of sharp background
        clear.inputImage = fine.outputImage
        clear.rVector = CIVector(x: 1 / 0.7, y: 0, z: 0, w: 0)
        clear.biasVector = CIVector(x: -0.25 / 0.7, y: 0, z: 0, w: 0)
        let person = (clear.outputImage ?? mask).applyingFilter("CIColorClamp").cropped(to: size)
        // Work small: the background has no fine detail afterwards.
        let k = 0.25
        let down = CGAffineTransform(scaleX: k, y: k)
        let smallExtent = size.applying(down)
        let small = image.transformed(by: down, highQualityDownsample: true)
        // Take the person out before the blur, a little wider than the mask. Else skin and
        // hair colour leak into the background and make a halo.
        let grow = CIFilter.morphologyMaximum()
        grow.inputImage = person.transformed(by: down).clampedToExtent()
        grow.radius = 5
        let cut = CIFilter.blendWithRedMask()
        cut.inputImage = CIImage(color: .clear).cropped(to: smallExtent)
        cut.backgroundImage = small
        cut.maskImage = grow.outputImage
        // A round lens blur, so lamps become discs.
        let lens = CIFilter.bokehBlur()
        lens.inputImage = cut.outputImage?.cropped(to: smallExtent)
        lens.radius = Float(3 + 13 * strength)
        lens.ringSize = 0.1
        lens.ringAmount = 0
        lens.softness = 1
        // Dividing by the blurred cover fills the hole with background only.
        let filled = lens.outputImage?.unpremultiplyingAlpha().settingAlphaOne(in: smallExtent).cropped(to: smallExtent)
        // A small gap, as between two fingers, has no background close by, and would turn black.
        // There the simply blurred picture is used.
        let known = CIFilter.colorMatrix() // red = 6 x cover
        known.inputImage = lens.outputImage
        known.rVector = CIVector(x: 0, y: 0, z: 0, w: 6)
        known.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        known.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        let gap = CIFilter.blendWithRedMask()
        gap.inputImage = filled
        gap.backgroundImage = small.clampedToExtent().applyingGaussianBlur(sigma: 8).cropped(to: smallExtent)
        gap.maskImage = known.outputImage?.applyingFilter("CIColorClamp").cropped(to: smallExtent)
        let background = gap.outputImage?.cropped(to: smallExtent).clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: 1 / k, y: 1 / k)).cropped(to: size)
        let mix = CIFilter.blendWithRedMask()
        mix.inputImage = image
        mix.backgroundImage = background
        mix.maskImage = person
        return (mix.outputImage ?? image).cropped(to: size)
    }

    private func newBuffer(like source: CVPixelBuffer) -> CVPixelBuffer? {
        Self.buffer(from: &pool, CGSize(width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source)), &poolSize,
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    }

    private static func buffer(from pool: inout CVPixelBufferPool?, _ size: CGSize, _ poolSize: inout CGSize, _ format: OSType) -> CVPixelBuffer? {
        if pool == nil || size != poolSize {
            poolSize = size
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey: format,
                kCVPixelBufferWidthKey: Int(size.width), kCVPixelBufferHeightKey: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey: true,
            ] as [CFString: Any] as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        return out
    }
}
