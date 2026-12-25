import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML
import QuartzCore
import Vision

/// Blurs what is behind the person, in every frame. Works with any camera, zoom and light,
/// because it looks for the person in the picture and needs no depth data.
/// PersonMatte does the search. Apple's own search does it while that loads, and on a phone where it is too slow.
/// Use it from one queue.
final class PortraitBlur {
    /// 0 = a little, 1 = strong.
    var strength = 0.6
    private(set) var averageMilliseconds = 0.0
    /// Off in the tests, where the Mac is slower than a phone.
    #if targetEnvironment(simulator)
    var mayUseLighterSearch = false
    #else
    var mayUseLighterSearch = true
    #endif
    var matte: PersonMatte?
    private var asked = false
    private let door = NSLock()
    private var loaded: PersonMatte?
    private var frames = 0
    private var lastTime = CMTime.invalid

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
        let time = sb.presentationTimeStamp
        if lastTime.isValid, abs((time - lastTime).seconds) > 0.3 { matte?.forget() } // another camera, or a break
        lastTime = time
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
        loadMatte()
        let t = CACurrentMediaTime()
        let image = CIImage(cvPixelBuffer: source)
        guard let (raw, mask) = search(source, image), let target = newBuffer(like: source) else { return nil }
        found = raw
        person = mask
        let somebody = Self.cover(raw) > 0.01
        let before = presence ?? (somebody ? 1 : 0)
        if before == (somebody ? 0 : 1) || presence == nil { Log.add(somebody ? "blur: person found" : "blur: nobody in the picture") }
        let presence = min(1, max(0, before + (somebody ? 0.08 : -0.08)))
        self.presence = presence
        var result = image
        if presence > 0 {
            result = Self.compose(image, mask: CIImage(cvPixelBuffer: mask, options: [.colorSpace: NSNull()]), fine: matte != nil, strength: strength)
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
        watch((CACurrentMediaTime() - t) * 1000)
        return target
    }

    private func search(_ source: CVPixelBuffer, _ image: CIImage) -> (CVPixelBuffer, CVPixelBuffer)? {
        if let matte {
            do {
                if let mask = try matte.find(in: image, context) { return (mask, mask) }
                Log.add("blur: the search gave no mask")
            } catch { Log.add("blur: the search failed, \(error.localizedDescription)") }
            self.matte = nil
        }
        do { try handler.perform([request], on: source) } catch { problem = error.localizedDescription; return nil }
        guard let raw = request.results?.first?.pixelBuffer else { return nil }
        return (raw, calm(raw, source) ?? raw)
    }

    /// Loads the good search once, when the blur is first used. The first time on a phone this takes some seconds.
    private func loadMatte() {
        door.lock()
        if let new = loaded { matte = new; loaded = nil; frames = 0; Log.add("blur: video search on") }
        door.unlock()
        guard !asked, matte == nil else { return }
        asked = true
        guard let url = Bundle.main.url(forResource: "Matte", withExtension: "mlmodelc") else { return }
        MLModel.load(contentsOf: url, configuration: MLModelConfiguration()) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let model):
                self.door.lock()
                self.loaded = PersonMatte(model)
                self.door.unlock()
            case .failure(let error): Log.add("blur: video search does not load, \(error.localizedDescription)")
            }
        }
    }

    /// A hot or older phone: use a lighter search before frames get lost. The first frames do not count,
    /// because the phone still gets the search ready then.
    private func watch(_ ms: Double) {
        frames += 1
        guard frames > 15 else { return }
        averageMilliseconds = frames == 16 ? ms : averageMilliseconds * 0.95 + ms * 0.05
        guard mayUseLighterSearch, frames > 75, averageMilliseconds > 27 else { return }
        if matte != nil {
            matte = nil
        } else if request.qualityLevel == .balanced {
            request.qualityLevel = .fast
        } else { return }
        Log.add(String(format: "blur: lighter person search, %.1f ms was too slow", averageMilliseconds))
        frames = 0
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

    /// Person sharp, background as through a wide lens. A fine mask comes from PersonMatte and shows single hairs.
    static func compose(_ image: CIImage, mask: CIImage, fine: Bool = false, strength: Double) -> CIImage {
        let size = image.extent
        let full: CIImage?
        if fine {
            full = mask.clampedToExtent().transformed(by: CGAffineTransform(scaleX: size.width / mask.extent.width, y: size.height / mask.extent.height))
        } else {
            // Apple's mask has 512 points on its long side. This brings it to full size along the edges
            // of the picture, so single hairs stay and the outline has no steps.
            let up = CIFilter.edgePreserveUpsample()
            up.inputImage = image
            up.smallImage = mask
            up.spatialSigma = 3
            up.lumaSigma = 0.15
            full = up.outputImage
        }
        // 0.25 ... 0.95 (0.15 ... 0.95) becomes 0 ... 1: no grey veil, and no rim of sharp background
        let low = fine ? 0.15 : 0.25
        let clear = CIFilter.colorMatrix()
        clear.inputImage = full
        clear.rVector = CIVector(x: 1 / (0.95 - low), y: 0, z: 0, w: 0)
        clear.biasVector = CIVector(x: -low / (0.95 - low), y: 0, z: 0, w: 0)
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
        // Fill the hole with the background left and right of it, at the same height. So a line behind the head,
        // as the edge of a ceiling, goes on behind it, and no light or dark arch stands around the hair.
        // A row that is nearly all person takes the background from all sides. Only a picture that is nearly all person
        // takes the simply blurred picture, else the shirt would glow in the gap beside a raised arm.
        var filled = small.clampedToExtent().applyingGaussianBlur(sigma: 8).cropped(to: smallExtent)
        let holed = cut.outputImage?.cropped(to: smallExtent)
        func along(_ radius: Float) -> CIImage? {
            let row = CIFilter.motionBlur()
            row.inputImage = holed
            row.angle = 0
            row.radius = radius
            return row.outputImage
        }
        for (wide, sure) in [(holed?.applyingGaussianBlur(sigma: 30), 20.0), (along(60), 20), (along(12), 6)] { // from far to near
            let known = CIFilter.colorMatrix() // red = cover, made stronger
            known.inputImage = wide
            known.rVector = CIVector(x: 0, y: 0, z: 0, w: sure)
            known.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
            known.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            let layer = CIFilter.blendWithRedMask()
            layer.inputImage = wide?.unpremultiplyingAlpha().settingAlphaOne(in: smallExtent).cropped(to: smallExtent)
            layer.backgroundImage = filled
            layer.maskImage = known.outputImage?.applyingFilter("CIColorClamp").cropped(to: smallExtent)
            filled = layer.outputImage?.cropped(to: smallExtent) ?? filled
        }
        // A round lens blur, so lamps become discs.
        let lens = CIFilter.bokehBlur()
        lens.inputImage = (holed?.composited(over: filled) ?? filled).cropped(to: smallExtent).clampedToExtent()
        lens.radius = Float(3 + 13 * strength)
        lens.ringSize = 0.1
        lens.ringAmount = 0
        lens.softness = 1
        let background = lens.outputImage?.cropped(to: smallExtent).clampedToExtent()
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
