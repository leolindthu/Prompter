import Foundation

/// Follows a speaker through a script.
///
/// Every place in the script keeps a running score: "how well does what I heard fit if the
/// speaker is here now". Each heard word moves all scores one step. The speaker can go on,
/// skip a few words, add own words, start a sentence again, or jump to another part; each has
/// a price. The place with the best score wins. So one wrong word never moves the script,
/// own words hold it still, and three or four clear words from another line move it there.
public final class Follower {
    public struct Tuning {
        public var leave: Float = 1.2           // first heard word that is not in the script
        public var stayAway: Float = 0.28       // each more word that is not in the script
        public var comeBack: Float = 0.6        // first script word after own words
        public var wrongWord: Float = 1.2       // another word in place of the script's word
        public var skippedWord: Float = 0.9    // each script word left out
        public var maxSkip = 5
        public var jump: Float = 4.0            // to any place
        public var midSentence: Float = 1.6     // extra, when the place is not the start of a clause
        public var perDistance: Float = 0.65    // extra, times log2(1 + words away / 8)
        public var backExtra: Float = 0.2       // extra for going back
        public var nearLead: Float = 0.1        // lead needed to move a little
        public var farLead: Float = 0.5         // lead needed to move far
        public var farDistance = 12
        public init() {}
    }

    public let tokens: [Token]
    public var tuning: Tuning
    /// Index of the next word to say (0 ... tokens.count).
    public private(set) var position = 0

    private let splitter: Splitter
    private let count: Int
    private var glyphs: [Character?] = []
    private var loose: [String] = []
    private var weight: [Float] = []
    private var entry: [Float] = []

    private struct State {
        var on: [Float]      // the last heard word was script word j
        var off: [Float]     // the speaker says own words after script word j
        var place: Int       // index into score: 0 = nothing said yet, j + 1 = word j said
    }
    private var state: State
    /// States before each word of the current segment, so a changed word can be taken back.
    private var history: [(token: Token, before: State)] = []
    private var segment = Int.min

    public init(script: String, tuning: Tuning = Tuning()) {
        self.tuning = tuning
        splitter = Splitter(script: script)
        tokens = splitter.tokens(script)
        count = tokens.count
        glyphs = tokens.map(\.glyph)
        loose = tokens.map { $0.isHan ? Pinyin.loose($0.key) : $0.key }
        var seen: [String: Int] = [:]
        for t in tokens { seen[t.key, default: 0] += 1 }
        weight = tokens.map { Self.weight($0, seen: seen[$0.key] ?? 1) }
        entry = tokens.map { $0.startsClause ? 0 : tuning.midSentence }
        state = Self.fresh(at: 0, count: count, tuning: tuning)
    }

    /// Puts the place by hand: `index` is the next word to say.
    public func jump(to index: Int) {
        let place = max(0, min(count, index))
        state = Self.fresh(at: place, count: count, tuning: tuning)
        history = []
        segment = Int.min
        position = place
    }

    /// Index of the word at or after a UTF-16 offset of the script.
    public func index(atOffset offset: Int) -> Int {
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if tokens[mid].range.upperBound > offset { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }

    /// Takes the full text of the current speech segment, again each time it grows or changes.
    /// Returns true when the place moved.
    @discardableResult
    public func hear(_ text: String, segment id: Int) -> Bool {
        guard count > 0 else { return false }
        if id != segment { segment = id; history = [] }
        let heard = splitter.tokens(text)
        var same = 0
        while same < history.count, same < heard.count, Self.sameWord(history[same].token, heard[same]) { same += 1 }
        if same < history.count {
            state = history[same].before
            history.removeSubrange(same...)
        }
        for i in same..<max(same, heard.count) {
            let before = state
            let t = heard[i]
            step(t, newest: i == heard.count - 1)
            history.append((t, before))
        }
        let moved = state.place != position
        position = state.place
        return moved
    }

    // MARK: One heard word

    private func step(_ heard: Token, newest: Bool) {
        let n = count
        let old = state
        let match = matches(heard)
        // The newest Latin word may still grow ("mo" of "model"). If the script does not have it, it
        // proves nothing yet. It is not counted later either: measured, that is a little better.
        if newest, !heard.isHan, !match.contains(where: { $0 > 0 }) { return }

        var newOn = [Float](repeating: Self.never, count: n + 1)
        var newOff = [Float](repeating: Self.never, count: n + 1)
        let here = state.place
        let best = max(old.on[here], old.off[here])
        let t = tuning
        old.on.withUnsafeBufferPointer { on in
            old.off.withUnsafeBufferPointer { off in
                newOff[0] = max(on[0], off[0]) - t.stayAway
                for j in 1...n {
                    newOff[j] = max(on[j] - t.leave, off[j] - t.stayAway)
                    let m = match[j - 1]
                    guard m > 0 else { newOn[j] = on[j - 1] - t.wrongWord; continue }
                    var s = max(on[j - 1], off[j - 1] - t.comeBack)
                    var k = 2
                    while k <= t.maxSkip + 1, j - k >= 0 {
                        s = max(s, max(on[j - k], off[j - k] - t.comeBack) - t.skippedWord * Float(k - 1))
                        k += 1
                    }
                    newOn[j] = max(s, best - jumpCost(from: here, to: j)) + m
                }
            }
        }

        // The best place. A far one must lead clearly, so equal sentences do not flicker.
        let stay = max(newOn[here], newOff[here])
        var top = here
        var topScore = -Float.greatestFiniteMagnitude
        for j in 0...n where j != here {
            let s = max(newOn[j], newOff[j])
            let lead = j < here || j - here > t.farDistance ? t.farLead : t.nearLead
            if s > stay + lead, s > topScore { top = j; topScore = s }
        }
        if top == here { topScore = stay }
        for j in 0...n { newOn[j] -= topScore; newOff[j] -= topScore } // keep numbers small
        state = State(on: newOn, off: newOff, place: top)
    }

    private func jumpCost(from here: Int, to j: Int) -> Float {
        let d = j - 1 - here
        let far = Float(abs(d))
        return tuning.jump + entry[j - 1] + tuning.perDistance * log2f(1 + far / 8) + (d < 0 ? tuning.backExtra : 0)
    }

    private func matches(_ h: Token) -> [Float] {
        var out = [Float](repeating: 0, count: count)
        if let g = h.glyph {
            let l = Pinyin.loose(h.key)
            for j in 0..<count {
                guard let s = glyphs[j] else { continue }
                if s == g { out[j] = weight[j] }
                else if tokens[j].key == h.key { out[j] = weight[j] * 0.8 }
                else if loose[j] == l { out[j] = weight[j] * 0.5 }
            }
        } else {
            var near: [String: Float] = [:]
            for j in 0..<count where glyphs[j] == nil {
                let k = tokens[j].key
                if k == h.key { out[j] = weight[j]; continue }
                guard h.key.count >= 4, k.count >= 4 else { continue }
                let f = near[k] ?? Self.likeness(h.key, k)
                near[k] = f
                out[j] = weight[j] * f
            }
        }
        return out
    }

    // MARK: Helpers

    private static let never: Float = -1e6

    private static func fresh(at place: Int, count: Int, tuning: Tuning) -> State {
        var on = [Float](repeating: never, count: count + 1)
        on[place] = 0
        return State(on: on, off: [Float](repeating: never, count: count + 1), place: place)
    }

    private static func sameWord(_ a: Token, _ b: Token) -> Bool { a.key == b.key && a.glyph == b.glyph }

    /// How much one matching word proves. Small words prove little.
    private static func weight(_ t: Token, seen: Int) -> Float {
        if t.isHan {
            if commonHan.contains(t.glyph!) { return 1.0 }
            return seen <= 2 ? 1.9 : seen <= 6 ? 1.6 : 1.3
        }
        if t.key.count == 1 { return 1.0 }
        if commonWords.contains(t.key) { return 1.0 }
        let base: Float = t.key.count <= 3 ? 1.8 : 2.6
        return seen <= 2 ? base : base * 0.8
    }

    private static let commonHan = Set("的了是我你他她它们这那有在不就也都和说一个会要人来去上下里到着过得地对很么什吗呢吧啊")
    private static let commonWords: Set<String> = [
        "the", "a", "an", "and", "or", "but", "of", "to", "in", "on", "at", "for", "is", "are", "was", "were", "be",
        "it", "its", "i", "im", "you", "youre", "we", "they", "he", "she", "this", "that", "thats", "so", "like",
        "just", "not", "do", "dont", "have", "has", "with", "as", "if", "my", "your", "our", "their", "right", "think",
        "because", "what", "when", "can", "will", "about", "from", "by", "now", "one", "really", "very", "people"]

    /// 0.7 for close spellings ("spotify" / "shopify", "games" / "game"), else 0.
    static func likeness(_ a: String, _ b: String) -> Float {
        let x = Array(a.utf8), y = Array(b.utf8)
        if abs(x.count - y.count) > 3 { return 0 }
        var row = Array(0...y.count)
        for i in 1...x.count {
            var last = row[0]
            row[0] = i
            for j in 1...y.count {
                let up = row[j]
                row[j] = min(up + 1, row[j - 1] + 1, last + (x[i - 1] == y[j - 1] ? 0 : 1))
                last = up
            }
        }
        let d = row[y.count]
        return Float(d) <= Float(max(x.count, y.count)) * 0.34 ? 0.7 : 0
    }
}
