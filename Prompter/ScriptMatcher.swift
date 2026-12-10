import Foundation

/// One unit of the script: a Chinese character (as toneless pinyin) or a Latin word.
struct ScriptToken: Equatable {
    let key: String
    let range: NSRange
    /// Looser form for partial matches: zh/z, ch/c, sh/s, l/n, ing/in, eng/en; plural and past endings.
    var loose: String { Tokenizer.loose(key) }
}

enum Tokenizer {
    private static var pinyinCache: [Character: String] = [:]
    private static let cacheLock = NSLock()

    static func isHan(_ c: Character) -> Bool {
        guard let s = c.unicodeScalars.first else { return false }
        switch s.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2EBEF: return true
        default: return false
        }
    }

    /// Toneless pinyin, so homophones the recognizer picks ("辽" for "聊") still match.
    static func pinyin(_ c: Character) -> String {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let p = pinyinCache[c] { return p }
        let m = NSMutableString(string: String(c))
        CFStringTransform(m, nil, kCFStringTransformMandarinLatin, false)
        CFStringTransform(m, nil, kCFStringTransformStripDiacritics, false)
        let p = (m as String).lowercased().trimmingCharacters(in: .whitespaces)
        pinyinCache[c] = p
        return p
    }

    /// Chinese reading of a number the recognizer writes as digits ("5级" for "五级").
    /// Up to 99: "15" -> shi wu. Longer numbers (years) digit by digit: "2026" -> er ling er liu.
    static func numberKeys(_ digits: String) -> [String] {
        let d = ["ling", "yi", "er", "san", "si", "wu", "liu", "qi", "ba", "jiu"]
        guard let n = Int(digits), digits.count <= 2 else { return digits.compactMap { $0.wholeNumberValue }.map { d[$0] } }
        if n < 10 { return [d[n]] }
        return (n / 10 == 1 ? [] : [d[n / 10]]) + ["shi"] + (n % 10 == 0 ? [] : [d[n % 10]])
    }

    static func loose(_ key: String) -> String {
        var k = key
        if k == "liang" { return "er" } // 两 / 2
        if k.count >= 5 {
            for end in ["ing", "ed", "es", "s"] where k.hasSuffix(end) && k.count - end.count >= 3 {
                k.removeLast(end.count)
                return k
            }
        }
        for (a, b) in [("zh", "z"), ("ch", "c"), ("sh", "s")] where k.hasPrefix(a) {
            k = b + k.dropFirst(a.count)
        }
        if k.hasPrefix("l") { k = "n" + k.dropFirst() }
        if k.hasSuffix("ng"), k.count > 3, k.dropLast(2).last == "i" || k.dropLast(2).last == "e" { k.removeLast() }
        return k
    }

    static func tokenize(_ text: String) -> [ScriptToken] {
        var out: [ScriptToken] = []
        var word = ""
        var wordStart: String.Index?
        var wordEnd = text.startIndex

        func flush() {
            if let s = wordStart, !word.isEmpty {
                let range = NSRange(s..<wordEnd, in: text)
                if word.allSatisfy(\.isASCII), word.allSatisfy(\.isNumber) {
                    for k in numberKeys(word) { out.append(ScriptToken(key: k, range: range)) }
                } else {
                    out.append(ScriptToken(key: word, range: range))
                }
            }
            word = ""
            wordStart = nil
        }

        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            let next = text.index(after: i)
            if isHan(c) {
                flush()
                out.append(ScriptToken(key: pinyin(c), range: NSRange(i..<next, in: text)))
            } else if c.isLetter || c.isNumber {
                if wordStart == nil { wordStart = i }
                word += c.lowercased().folding(options: .diacriticInsensitive, locale: nil)
                wordEnd = next
            } else if (c == "'" || c == "’"), wordStart != nil {
                wordEnd = next // "don't" stays one word with key "dont"
            } else {
                flush()
            }
            i = next
        }
        flush()
        return out
    }
}

/// Finds where the speaker is in the script from the latest recognizer transcript.
/// Looks far ahead so skipped or changed lines are found again, but asks for more
/// matching words the further it jumps. Jumps back only on a long, clear match (a retake).
final class ScriptMatcher {
    let tokens: [ScriptToken]
    private(set) var position = 0 // index of the next token to say

    static let tailLength = 12
    static let lookBack = 60
    static let lookAhead = 200
    static let nearDistance = 20

    private let looseKeys: [String]

    init(script: String) {
        tokens = Tokenizer.tokenize(script)
        looseKeys = tokens.map(\.loose)
    }

    func reset() { position = 0 }

    /// Sets the place by hand (tap on a word).
    func jump(to index: Int) { position = max(0, min(tokens.count, index)) }

    /// Index of the token at or after a character offset in the script.
    func tokenIndex(atCharacter offset: Int) -> Int {
        tokens.firstIndex { NSMaxRange($0.range) > offset } ?? tokens.count
    }

    /// Score needed to move by `distance` tokens (match +2, miss -1).
    static func requiredScore(_ distance: Int) -> Int {
        if distance == 0 { return 0 }                              // staying needs no proof
        if distance > 0 && distance <= nearDistance { return 5 }  // about 3 words
        if distance > nearDistance { return 8 }                    // about 4 words in a row
        return 10                                                  // back: about 5 words
    }

    @discardableResult
    func update(transcript: String) -> Bool {
        let heard = Tokenizer.tokenize(transcript).suffix(Self.tailLength)
        let tail = heard.map(\.key), tailLoose = heard.map(\.loose)
        guard tail.count >= 3, !tokens.isEmpty else { return false }
        let lo = max(0, position - Self.lookBack)
        let hi = min(tokens.count, position + Self.lookAhead)
        guard lo < hi else { return false }
        let window = tokens[lo..<hi].map(\.key), windowLoose = looseKeys[lo..<hi].map { $0 }

        // Local alignment (Smith-Waterman): match +2, near match +1, miss or skip -1.
        // best[j]: best alignment that ends at window[j-1] and on one of the last two heard tokens.
        let n = tail.count, m = window.count
        var prev = [Int](repeating: 0, count: m + 1)
        var best = [Int](repeating: 0, count: m + 1)
        var endsOnMatch = [Int](repeating: 0, count: m + 1) // alignments whose last heard token matches
        for i in 1...n {
            var cur = [Int](repeating: 0, count: m + 1)
            for j in 1...m {
                let score = tail[i - 1] == window[j - 1] ? 2 : tailLoose[i - 1] == windowLoose[j - 1] ? 1 : -1
                let diag = prev[j - 1] + score
                cur[j] = max(0, diag, prev[j] - 1, cur[j - 1] - 1)
                if i >= n - 1 { best[j] = max(best[j], cur[j]) }
                if i == n && score > 0 { endsOnMatch[j] = max(0, diag) }
            }
            prev = cur
        }

        // Pick the strongest end point that clears its distance bar; prefer near ones on ties.
        var chosen: Int?
        var chosenValue = Double.leastNormalMagnitude
        for j in 1...m where best[j] > 0 || endsOnMatch[j] > 0 {
            let newPos = lo + j
            let d = newPos - position
            // Back jumps only on a clean match up to the last word heard; garbage after
            // an old sentence must not pull the place back.
            let score = d < 0 ? endsOnMatch[j] : best[j]
            guard score >= Self.requiredScore(d) else { continue }
            let value = Double(score) - Double(abs(d)) / 50
            if chosen == nil || value > chosenValue {
                chosen = newPos
                chosenValue = value
            }
        }
        // Staying where we are can win: then a noise word after a match does not push us on.
        guard let newPos = chosen, newPos != position else { return false }
        position = newPos
        return true
    }
}
