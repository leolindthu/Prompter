import CoreImage
import CoreML

/// Finds the person with a small network made for video. It remembers the frames before,
/// so fast hands stay sharp and hair keeps its single strands.
/// Model: Alibaba DAMO, cv_effnetv2_video-human-matting, Apache License 2.0 (made with scripts/matte/convert.py).
final class PersonMatte {
    private let model: MLModel
    private let size: CGRect
    private let small: CVPixelBuffer
    private var memory: [MLMultiArray] = []

    init?(_ model: MLModel) {
        guard let picture = model.modelDescription.inputDescriptionsByName["picture"]?.imageConstraint else { return nil }
        self.model = model
        size = CGRect(x: 0, y: 0, width: picture.pixelsWide, height: picture.pixelsHigh)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, picture.pixelsWide, picture.pixelsHigh, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &buffer)
        guard let buffer else { return nil }
        small = buffer
        forget()
        guard memory.count == 4 else { return nil }
    }

    /// Start again, as after a change of camera.
    func forget() {
        memory = (0..<4).compactMap { i in
            guard let shape = model.modelDescription.inputDescriptionsByName["r\(i)"]?.multiArrayConstraint?.shape,
                  let a = try? MLMultiArray(shape: shape, dataType: .float16) else { return nil }
            a.withUnsafeMutableBytes { bytes, _ in _ = bytes.initializeMemory(as: UInt8.self, repeating: 0) }
            return a
        }
    }

    /// How much of each point is person, 0 ... 255.
    func find(in picture: CIImage, _ context: CIContext) throws -> CVPixelBuffer? {
        let fit = CGAffineTransform(scaleX: size.width / picture.extent.width, y: size.height / picture.extent.height)
        context.render(picture.transformed(by: fit, highQualityDownsample: true), to: small, bounds: size, colorSpace: picture.colorSpace)
        var input: [String: Any] = ["picture": MLFeatureValue(pixelBuffer: small)]
        for i in 0..<4 { input["r\(i)"] = MLFeatureValue(multiArray: memory[i]) }
        let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: input))
        let next = (0..<4).compactMap { out.featureValue(for: "n\($0)")?.multiArrayValue }
        guard next.count == 4 else { return nil }
        memory = next
        guard let person = out.featureValue(for: "person")?.imageBufferValue else { return nil }
        CVPixelBufferLockBaseAddress(person, [])
        CVPixelBufferLockBaseAddress(small, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(person, []); CVPixelBufferUnlockBaseAddress(small, .readOnly) }
        if let mask = CVPixelBufferGetBaseAddress(person), let look = CVPixelBufferGetBaseAddress(small) {
            Crown.clear(mask: mask.assumingMemoryBound(to: UInt8.self), maskRow: CVPixelBufferGetBytesPerRow(person),
                        picture: look.assumingMemoryBound(to: UInt8.self), pictureRow: CVPixelBufferGetBytesPerRow(small),
                        width: Int(size.width), height: Int(size.height))
        }
        return person
    }
}
