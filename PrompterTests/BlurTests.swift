import CoreImage
import CoreImage.CIFilterBuiltins
import XCTest
@testable import Prompter

/// The simulator cannot search for people, so the mask is drawn here. The search itself is tested on a Mac (bench/blur).
final class BlurTests: XCTestCase {
    /// How much neighbouring points differ in a square: high when sharp, near 0 when blurred.
    private func detail(_ image: CIImage, _ square: CGRect) -> Double {
        let w = Int(square.width), h = Int(square.height)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        CIContext().render(image, toBitmap: &px, rowBytes: w * 4, bounds: square, format: .RGBA8, colorSpace: nil)
        var sum = 0
        for y in 0..<h { for x in 1..<w { sum += abs(Int(px[(y * w + x) * 4]) - Int(px[(y * w + x - 1) * 4])) } }
        return Double(sum) / Double(h * (w - 1))
    }

    func testPersonStaysSharpAndTheRestIsBlurred() {
        let size = CGRect(x: 0, y: 0, width: 1080, height: 1920)
        let board = CIFilter.checkerboardGenerator()
        board.width = 6
        board.sharpness = 1
        board.color0 = CIColor(red: 0.3, green: 0.3, blue: 0.3)
        board.color1 = CIColor(red: 0.6, green: 0.6, blue: 0.6)
        let picture = board.outputImage!.cropped(to: size)
        let mask = CIImage(color: .white).cropped(to: CGRect(x: 96, y: 0, width: 192, height: 340))
            .composited(over: CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 384, height: 512)))
        let result = PortraitBlur.compose(picture, mask: mask, strength: 0.6)
        let person = CGRect(x: 480, y: 500, width: 120, height: 120), wall = CGRect(x: 480, y: 1600, width: 120, height: 120)
        XCTAssertEqual(result.extent, size)
        XCTAssertGreaterThan(detail(result, person), detail(picture, person) * 0.9)
        XCTAssertLessThan(detail(result, wall), detail(picture, wall) * 0.1)
    }
}
