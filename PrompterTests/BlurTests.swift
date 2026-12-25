import CoreImage
import CoreImage.CIFilterBuiltins
import CoreML
import XCTest
@testable import Prompter

/// The masks are drawn here. How well the search finds people is tested on a Mac with films (bench/blur).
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

    /// Between two fingers there is no background close by. The gap must not turn black.
    func testNoBlackGaps() {
        let size = CGRect(x: 0, y: 0, width: 1080, height: 1920)
        let picture = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: size)
        let gap = CIImage(color: .black).cropped(to: CGRect(x: 190, y: 200, width: 4, height: 40))
        let mask = gap.composited(over: CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 384, height: 512)))
        let result = PortraitBlur.compose(picture, mask: mask, strength: 0.6)
        var px = [UInt8](repeating: 0, count: 60 * 4)
        CIContext().render(result, toBitmap: &px, rowBytes: 240, bounds: CGRect(x: 510, y: 820, width: 60, height: 1), format: .RGBA8, colorSpace: nil)
        var before = px
        CIContext().render(picture, toBitmap: &before, rowBytes: 240, bounds: CGRect(x: 510, y: 820, width: 60, height: 1), format: .RGBA8, colorSpace: nil)
        for i in 0..<60 { XCTAssertEqual(Int(px[i * 4]), Int(before[i * 4]), accuracy: 6) }
    }

    /// The person search is in the app, runs, and finds nobody in an empty picture.
    func testVideoSearch() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "Matte", withExtension: "mlmodelc"))
        let matte = try XCTUnwrap(PersonMatte(MLModel(contentsOf: url)))
        let wall = CIImage(color: CIColor(red: 0.5, green: 0.55, blue: 0.6)).cropped(to: CGRect(x: 0, y: 0, width: 1080, height: 1920))
        for _ in 0..<3 {
            let mask = try XCTUnwrap(matte.find(in: wall, CIContext()))
            XCTAssertEqual(CVPixelBufferGetWidth(mask), 540)
            XCTAssertLessThan(PortraitBlur.cover(mask), 0.05)
        }
    }

    /// One odd mask changes nothing while the picture stands still. A picture that changes counts at once.
    func testSteadyMask() {
        let w = 128, h = 96
        let wall = (0..<w * h / 4).map { UInt8(60 + ($0 * 37) % 90) }, other = wall.map { 255 - $0 }
        let empty = [UInt8](repeating: 0, count: w * h), full = [UInt8](repeating: 255, count: w * h)
        let steady = SteadyMask()
        func run(_ mask: [UInt8], _ light: [UInt8]) -> UInt8 {
            var out = empty
            steady.apply(mask: mask, maskRow: w, width: w, height: h, light: light, out: &out, outRow: w)
            return out[w * h / 2 + w / 2]
        }
        XCTAssertEqual(run(full, wall), 255)
        XCTAssertEqual(run(empty, wall), 255, "one frame without the hand")
        XCTAssertEqual(run(full, wall), 255)
        XCTAssertEqual(run(empty, other), 0, "the hand is gone and the picture changed")
        XCTAssertEqual(run(full, other), 0, "one frame with a wrong hand")
        for _ in 0..<12 { _ = run(full, other) }
        XCTAssertEqual(run(full, other), 255, "it stays, so it is real")
    }
}
