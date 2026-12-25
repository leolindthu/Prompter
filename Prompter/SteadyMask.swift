import Foundation

/// Keeps the person mask calm. The person search looks at each frame almost alone, so a hand can be
/// "person" in one frame and "background" in the next, and the blur flickers there.
/// This follows how the picture moves and keeps a slow memory of who is where:
/// where the picture stays the same, one odd frame cannot switch an area on or off.
/// Where the picture really changes, the new mask counts at once.
final class SteadyMask {
    private let block = 8, reach = 5            // points of the small picture, half as large as the mask
    private let slow: Float = 0.12              // how fast the memory learns in a calm area
    private let calm: Float = 6, changed: Float = 20 // mean difference in brightness, 0 ... 255
    private var w = 0, h = 0                    // small picture
    private let leave: Float = 0.5              // and when two masks in a row say that nobody is there
    private var last: [Float] = []              // the mask before, small
    private var memory: [Float] = [], before: [UInt8] = [], padded: [UInt8] = []
    /// The mask may not go below `low` or above `high` for a memory value.
    private let low = (0...255).map { UInt8(255 * SteadyMask.step(0.5, 0.8, Float($0) / 255)) }
    private let high = (0...255).map { UInt8(255 * SteadyMask.step(0.35, 0.6, Float($0) / 255)) }

    private static func step(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(1, max(0, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    /// `mask` and `out`: width x height bytes. `light`: brightness, half as wide and half as high.
    func apply(mask: UnsafePointer<UInt8>, maskRow: Int, width: Int, height: Int, light: [UInt8],
               out: UnsafeMutablePointer<UInt8>, outRow: Int) {
        let first = w != width / 2 || h != height / 2
        w = width / 2
        h = height / 2
        var now = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let a = mask + 2 * y * maskRow, b = a + maskRow
            for x in 0..<w { now[y * w + x] = Float(Int(a[2 * x]) + Int(a[2 * x + 1]) + Int(b[2 * x]) + Int(b[2 * x + 1])) / 1020 }
        }
        if first { memory = now } else { learn(now, light) }
        before = light
        last = now
        let small = memory.map { UInt8(min(255, max(0, $0 * 255))) }
        small.withUnsafeBufferPointer { s in
            low.withUnsafeBufferPointer { low in
                high.withUnsafeBufferPointer { high in
                    for y in 0..<height {
                        let y1 = min(h - 1, y / 2), y2 = min(h - 1, max(0, y1 + (y & 1 == 0 ? -1 : 1)))
                        let near = s.baseAddress! + y1 * w, far = s.baseAddress! + y2 * w
                        let from = mask + y * maskRow, to = out + y * outRow
                        for x in 0..<width {
                            let x1 = min(w - 1, x / 2), x2 = min(w - 1, max(0, x1 + (x & 1 == 0 ? -1 : 1)))
                            let m = (9 * Int(near[x1]) + 3 * Int(near[x2]) + 3 * Int(far[x1]) + Int(far[x2])) >> 4
                            to[x] = min(max(from[x], low[m]), high[m])
                        }
                    }
                }
            }
        }
    }

    private func learn(_ now: [Float], _ light: [UInt8]) {
        let (mx, my, bw, bh) = motion(light)
        // The old memory and the old picture, moved to where things are now.
        var moved = [Float](repeating: 0, count: w * h), change = moved
        func place(_ i: Int, _ blocks: Int) -> (Int, Int, Float) {
            let f = min(Float(blocks - 1), max(0, (Float(i) + 0.5) / Float(block) - 0.5)), a = Int(f)
            return (a, min(blocks - 1, a + 1), f - Float(a))
        }
        let columns = (0..<w).map { place($0, bw) }
        memory.withUnsafeBufferPointer { memory in before.withUnsafeBufferPointer { before in
            for y in 0..<h {
                let (r1, r2, fy) = place(y, bh)
                for x in 0..<w {
                    let (c1, c2, fx) = columns[x]
                    func mix(_ m: [Float]) -> Float {
                        let a = m[r1 * bw + c1] * (1 - fx) + m[r1 * bw + c2] * fx
                        let b = m[r2 * bw + c1] * (1 - fx) + m[r2 * bw + c2] * fx
                        return a * (1 - fy) + b * fy
                    }
                    let px = min(Float(w - 1), max(0, Float(x) + mix(mx))), py = min(Float(h - 1), max(0, Float(y) + mix(my)))
                    let x1 = Int(px), y1 = Int(py), x2 = min(w - 1, x1 + 1), y2 = min(h - 1, y1 + 1)
                    let gx = px - Float(x1), gy = py - Float(y1)
                    let a = (1 - gx) * (1 - gy), b = gx * (1 - gy), c = (1 - gx) * gy, d = gx * gy
                    moved[y * w + x] = memory[y1 * w + x1] * a + memory[y1 * w + x2] * b + memory[y2 * w + x1] * c + memory[y2 * w + x2] * d
                    let old = Float(before[y1 * w + x1]) * a + Float(before[y1 * w + x2]) * b + Float(before[y2 * w + x1]) * c + Float(before[y2 * w + x2]) * d
                    change[y * w + x] = abs(Float(light[y * w + x]) - old)
                }
            }
        } }
        change = Self.soften(change, w, h, 2)
        for i in 0..<w * h {
            var a = slow + (1 - slow) * min(1, max(0, (change[i] - calm) / (changed - calm)))
            if now[i] < 0.5, last[i] < 0.5 { a = max(a, leave) }
            memory[i] = moved[i] + a * (now[i] - moved[i])
        }
    }

    /// Where each block of the picture was one frame ago.
    private func motion(_ light: [UInt8]) -> ([Float], [Float], Int, Int) {
        let bw = w / block, bh = h / block, pw = w + 2 * reach, ph = h + 2 * reach
        if padded.count != pw * ph { padded = [UInt8](repeating: 0, count: pw * ph) }
        for y in 0..<ph {
            let from = min(h - 1, max(0, y - reach)) * w
            for x in 0..<pw { padded[y * pw + x] = before[from + min(w - 1, max(0, x - reach))] }
        }
        var best = [Float](repeating: .infinity, count: bw * bh), mx = [Float](repeating: 0, count: bw * bh), my = mx
        var cost = mx
        light.withUnsafeBytes { now in
            padded.withUnsafeBytes { old in
                for dy in -reach...reach {
                    for dx in -reach...reach {
                        for by in 0..<bh {
                            for bx in 0..<bw {
                                var sum = SIMD8<UInt16>()
                                for y in by * block..<(by + 1) * block {
                                    let a = now.loadUnaligned(fromByteOffset: y * w + bx * block, as: SIMD8<UInt8>.self)
                                    let b = old.loadUnaligned(fromByteOffset: (y + dy + reach) * pw + bx * block + dx + reach, as: SIMD8<UInt8>.self)
                                    sum &+= SIMD8<UInt16>(truncatingIfNeeded: pointwiseMax(a, b) &- pointwiseMin(a, b))
                                }
                                cost[by * bw + bx] = Float(sum.wrappedSum()) / 64
                            }
                        }
                        // The neighbours vote too, so an even wall follows its surroundings.
                        let vote = Self.soften(cost, bw, bh, 1), extra = 0.1 * Float(dx * dx + dy * dy).squareRoot()
                        for i in 0..<bw * bh where vote[i] + extra < best[i] {
                            best[i] = vote[i] + extra
                            mx[i] = Float(dx)
                            my[i] = Float(dy)
                        }
                    }
                }
            }
        }
        return (mx, my, bw, bh)
    }

    /// Mean over a square of 2r + 1 points.
    private static func soften(_ v: [Float], _ w: Int, _ h: Int, _ r: Int) -> [Float] {
        var a = v, b = v
        let share = 1 / Float(2 * r + 1)
        for y in 0..<h { for x in 0..<w {
            var s: Float = 0
            for k in -r...r { s += v[y * w + min(w - 1, max(0, x + k))] }
            a[y * w + x] = s * share
        } }
        for y in 0..<h { for x in 0..<w {
            var s: Float = 0
            for k in -r...r { s += a[min(h - 1, max(0, y + k)) * w + x] }
            b[y * w + x] = s * share
        } }
        return b
    }
}
