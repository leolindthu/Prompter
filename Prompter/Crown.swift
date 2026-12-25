/// The person search likes to end a head at a level line of the background close above it, as a light ceiling
/// over a dark wall. A flat lid of wall then sits on the hair. Where the top of the person lies on such a line,
/// this takes out the points that look like the wall beside the head. Single hairs stay.
enum Crown {
    /// The mask (one byte a point) is changed in place. The picture has the same size, four bytes a point.
    static func clear(mask a: UnsafeMutablePointer<UInt8>, maskRow: Int, picture p: UnsafePointer<UInt8>, pictureRow: Int, width w: Int, height h: Int) {
        func smooth(_ x: Float, _ from: Float, _ to: Float) -> Float {
            let t = min(1, max(0, (x - from) / (to - from)))
            return t * t * (3 - 2 * t)
        }
        // The top of the person.
        guard let top = (0..<h).first(where: { y in
            var n = 0
            for x in 0..<w where a[y * maskRow + x] > 127 { n += 1 }
            return n * 50 >= w
        }), top >= 14, top + 90 < h else { return }
        let y0 = top - 14, y1 = top + 64, n = y1 - y0

        // The wall beside the person at each height: the colour left and right, and where the person starts and ends.
        var from = [Int](repeating: w, count: n), to = [Int](repeating: -1, count: n)
        for y in 0..<n {
            for x in 0..<w where a[(y + y0) * maskRow + x] > 25 { from[y] = min(from[y], x); to[y] = max(to[y], x) }
        }
        var left = [SIMD3<Float>?](repeating: nil, count: n), right = left
        for y in 0..<n {
            let near = max(0, y - 10)...min(n - 1, y + 10)
            let x0 = (near.map { from[$0] }.min() ?? w) - 10, x1 = (near.map { to[$0] }.max() ?? -1) + 10
            func mean(_ xs: Range<Int>) -> SIMD3<Float>? {
                let xs = xs.clamped(to: 0..<w)
                guard xs.count >= 8 else { return nil }
                var sum = SIMD3<Float>()
                for x in xs { let i = (y + y0) * pictureRow + x * 4; sum += SIMD3(Float(p[i]), Float(p[i + 1]), Float(p[i + 2])) }
                return sum / Float(xs.count)
            }
            left[y] = x1 < x0 ? mean(0..<w) : mean(x0 - 24..<x0)
            right[y] = x1 < x0 ? left[y] : mean(x1 + 1..<x1 + 25)
            if left[y] == nil { left[y] = right[y] } else if right[y] == nil { right[y] = left[y] }
        }
        let known = (0..<n).allSatisfy { left[$0] != nil }
        guard known, let x0 = from.min(), let x1 = to.max(), x1 > x0 else { return }
        let wallLeft = left.map { $0! }, wallRight = right.map { $0! }
        func side(_ x: Int) -> Float { Float(x - x0) / Float(x1 - x0) }

        // Where does the upper edge of the mask lie on a line of the wall?
        func jump(_ c: [SIMD3<Float>], _ y: Int) -> Float { ((c[y + 3] - c[y - 3]).sum() / 3).magnitude }
        var line = [(Float, Float)](repeating: (0, 0), count: n) // left, right
        for y in 6..<n - 6 {
            for d in -1...1 { line[y] = (max(line[y].0, jump(wallLeft, y + d)), max(line[y].1, jump(wallRight, y + d))) }
        }
        var lies = [Float](repeating: 0, count: w)
        for y in 6..<27 {
            let at = smooth(Float(y), 5, 9) * (1 - smooth(Float(y), 17, 22))
            for x in x0...x1 {
                let edge = min(1, max(0, (Float(a[(y + y0 + 2) * maskRow + x]) - Float(a[(y + y0 - 2) * maskRow + x])) / 170))
                let wall = min(1, max(0, (line[y].0 + (line[y].1 - line[y].0) * side(x) - 25) / 40))
                lies[x] = max(lies[x], edge * wall * at)
            }
        }
        func spread(_ v: [Float], _ r: Int, _ f: (ArraySlice<Float>) -> Float) -> [Float] {
            v.indices.map { f(v[max(0, $0 - r)...min(w - 1, $0 + r)]) }
        }
        let mean: (ArraySlice<Float>) -> Float = { $0.reduce(0, +) / Float($0.count) }
        let long = spread(lies, 18, mean).map { smooth($0, 0.3, 0.6) }
        guard long.contains(where: { $0 > 0 }) else { return }
        let act = spread(spread(long, 22) { $0.max()! }, 6, mean)

        // How much each point differs from the wall at its height.
        var differs = [Float](repeating: 0, count: n * w), loose = differs
        for x in 0..<w where act[x] > 0 {
            let first = (0..<n).first { a[($0 + y0) * maskRow + x] > 127 } ?? n
            for y in 2..<n - 2 {
                loose[y * w + x] = act[x] * (1 - smooth(Float(y - first), 18, 34)) * (1 - smooth(Float(y), 34, 52))
                var low = SIMD3<Float>(repeating: 255), high = SIMD3<Float>()
                for d in -2...2 {
                    let c = wallLeft[y + d] + (wallRight[y + d] - wallLeft[y + d]) * min(1, max(0, side(x)))
                    low = pointwiseMin(low, c); high = pointwiseMax(high, c)
                }
                let i = (y + y0) * pictureRow + x * 4
                let c = SIMD3(Float(p[i]), Float(p[i + 1]), Float(p[i + 2]))
                differs[y * w + x] = max(0, max((c - high).max(), (low - c).max()))
            }
        }
        for _ in 0..<2 { // against noise
            let v = differs
            for y in 1..<n - 1 {
                for x in 1..<w - 1 where act[x] > 0 {
                    var sum: Float = 0
                    for d in [-w, 0, w] { let i = y * w + x + d; sum += v[i - 1] + v[i] + v[i + 1] }
                    differs[y * w + x] = sum / 9
                }
            }
        }
        for y in 0..<n {
            for x in 0..<w where loose[y * w + x] > 0 {
                let i = (y + y0) * maskRow + x
                a[i] = UInt8(Float(a[i]) * (1 - loose[y * w + x] * (1 - smooth(differs[y * w + x], 10, 30))))
            }
        }
        // Hair needs hair below it: nothing may float. From the top down, so that the points below are not changed yet.
        for y in 0..<n {
            for x in 3..<w - 3 where loose[y * w + x] > 0 && a[(y + y0) * maskRow + x] > 0 {
                var sum = 0
                for below in y + 7...y + 17 { for d in -3...3 { sum += Int(a[(y + y0 + below - y) * maskRow + x + d]) } }
                let i = (y + y0) * maskRow + x
                a[i] = UInt8(Float(a[i]) * (1 - loose[y * w + x] * (1 - smooth(Float(sum) / Float(77 * 255), 0.3, 0.65))))
            }
        }
    }
}
