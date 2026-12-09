import Foundation

/// One unit of the script: a Chinese character (as toneless pinyin) or a Latin word.
struct ScriptToken: Equatable {
    let key: String
    let range: NSRange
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

    static func tokenize(_ text: String) -> [ScriptToken] {
        var out: [ScriptToken] = []
        var word = ""
        var wordStart: String.Index?
        var wordEnd = text.startIndex

        func flush() {
            if let s = wordStart, !word.isEmpty {
                out.append(ScriptToken(key: word, range: NSRange(s..<wordEnd, in: text)))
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
final class ScriptMatcher {
    let tokens: [ScriptToken]
    private(set) var position = 0 // index of the next token to say

    static let tailLength = 8
    static let lookBack = 3
    static let lookAhead = 60
    static let minScore = 5 // about three matched tokens

    init(script: String) { tokens = Tokenizer.tokenize(script) }

    func reset() { position = 0 }

    @discardableResult
    func update(transcript: String) -> Bool {
        let tail = Tokenizer.tokenize(transcript).suffix(Self.tailLength).map(\.key)
        guard tail.count >= 3, !tokens.isEmpty else { return false }
        let lo = max(0, position - Self.lookBack)
        let hi = min(tokens.count, position + Self.lookAhead)
        guard lo < hi else { return false }
        let window = tokens[lo..<hi].map(\.key)

        // Local alignment (Smith-Waterman): match +2, miss or skip -1.
        let n = tail.count, m = window.count
        var prev = [Int](repeating: 0, count: m + 1)
        var bestScore = 0, bestEnd = 0
        for i in 1...n {
            var cur = [Int](repeating: 0, count: m + 1)
            for j in 1...m {
                let diag = prev[j - 1] + (tail[i - 1] == window[j - 1] ? 2 : -1)
                cur[j] = max(0, diag, prev[j] - 1, cur[j - 1] - 1)
                // Only alignments that end on the last heard words say where the speaker is now.
                if i >= n - 1, cur[j] > bestScore {
                    bestScore = cur[j]
                    bestEnd = j
                }
            }
            prev = cur
        }
        guard bestScore >= Self.minScore else { return false }
        let newPos = lo + bestEnd
        guard newPos > position else { return false }
        position = newPos
        return true
    }
}
