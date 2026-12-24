import Foundation

/// Toneless pinyin of a Han character, from the bundled table (pinyin.txt).
/// Homophones then match: the recognizer may write 线 as 县.
public enum Pinyin {
    private static var table: [Character: String] = [:]

    /// Text of pinyin.txt: one line per syllable, "syllable characters".
    public static func load(_ text: String) {
        guard table.isEmpty else { return }
        table.reserveCapacity(28_000)
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let syllable = String(parts[0])
            for c in parts[1] { table[c] = syllable }
        }
    }

    public static func of(_ c: Character) -> String { table[c] ?? String(c) }

    public static func isHan(_ c: Character) -> Bool {
        guard let s = c.unicodeScalars.first else { return false }
        switch s.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2EBEF: return true
        default: return false
        }
    }

    /// South and north accents and common recognizer slips: zh/z, ch/c, sh/s, l/n, ing/in, eng/en.
    static func loose(_ key: String) -> String {
        if key == "liang" { return "er" } // 两 / 二
        var k = key
        for (a, b) in [("zh", "z"), ("ch", "c"), ("sh", "s")] where k.hasPrefix(a) {
            k = b + k.dropFirst(2)
        }
        if k.hasPrefix("l") { k = "n" + k.dropFirst() }
        if k.hasSuffix("ing") || k.hasSuffix("eng") { k.removeLast() }
        return k
    }
}

/// One spoken unit: a Han character, a Latin word, one letter of a short form, or one number word.
public struct Token: Equatable {
    public let key: String      // pinyin, or lowercase word
    public let glyph: Character? // the Han character itself
    public let range: Range<Int> // UTF-16 offsets in the source text
    public var startsClause = false
    public var isHan: Bool { glyph != nil }
}

/// Cuts a script or a recognizer text into spoken units. Both sides use the same rules, so
/// "GPT-Ada", "G P T Ada" and "gpt ada" give the same units.
public struct Splitter {
    /// Latin words of the script that split into parts ("openai" -> open, a, i).
    private var compounds: [String: [String]] = [:]

    public init(script: String = "") {
        for w in Self.latinWords(in: script) {
            let parts = Self.parts(of: w)
            if parts.count > 1 { compounds[Self.clean(w)] = parts }
        }
    }

    public func tokens(_ text: String) -> [Token] {
        var out: [Token] = []
        let chars = Array(text)
        var offset = 0
        var offsets: [Int] = []
        offsets.reserveCapacity(chars.count + 1)
        for c in chars { offsets.append(offset); offset += String(c).utf16.count }
        offsets.append(offset)

        var clause = true
        func add(_ key: String, _ glyph: Character?, _ a: Int, _ b: Int) {
            out.append(Token(key: key, glyph: glyph, range: offsets[a]..<offsets[b], startsClause: clause))
            clause = false
        }

        var i = 0
        while i < chars.count {
            let c = chars[i]
            if Pinyin.isHan(c) {
                add(Pinyin.of(c), c, i, i + 1)
                i += 1
            } else if c.isASCII && c.isNumber {
                var j = i
                while j < chars.count, chars[j].isASCII, chars[j].isNumber || (chars[j] == "," && j + 1 < chars.count && chars[j + 1].isNumber && chars[j + 1].isASCII) { j += 1 }
                let digits = String(chars[i..<j].filter { $0 != "," })
                let chinese = Self.isChineseContext(chars, i, j)
                var keys = chinese ? Self.chineseNumber(digits) : Self.englishNumber(digits)
                // "6.3": the point is spoken.
                if j + 1 < chars.count, chars[j] == ".", chars[j + 1].isASCII, chars[j + 1].isNumber {
                    keys.append(chinese ? "dian" : "point")
                }
                for k in keys { add(k, nil, i, j) }
                i = j
            } else if c.isLetter {
                var j = i
                while j < chars.count, (chars[j].isLetter && !Pinyin.isHan(chars[j]))
                        || (Self.isApostrophe(chars[j]) && j > i && j + 1 < chars.count && chars[j + 1].isLetter && !Pinyin.isHan(chars[j + 1])) { j += 1 }
                let word = String(chars[i..<j])
                for p in compounds[Self.clean(word)] ?? Self.parts(of: word) { add(p, nil, i, j) }
                i = j
            } else {
                if Self.endsClause(c) { clause = true }
                i += 1
            }
        }
        return out
    }

    // MARK: Words

    static func isApostrophe(_ c: Character) -> Bool { c == "'" || c == "’" }

    static func endsClause(_ c: Character) -> Bool {
        c.isNewline || "，。！？；：、,.!?;:—…“”\"（）()《》".contains(c)
    }

    static func clean(_ word: String) -> String {
        word.lowercased().folding(options: .diacriticInsensitive, locale: nil).filter { !isApostrophe($0) }
    }

    private static func latinWords(in text: String) -> [String] {
        var out: [String] = [], word = ""
        for c in text {
            if c.isLetter && !Pinyin.isHan(c) { word.append(c) } else if !word.isEmpty { out.append(word); word = "" }
        }
        if !word.isEmpty { out.append(word) }
        return out
    }

    /// "ChatGPT" -> chat g p t, "OpenAI" -> open a i, "AMD" -> a m d, "Shopify" -> shopify.
    static func parts(of word: String) -> [String] {
        let chars = Array(word)
        guard chars.contains(where: \.isUppercase), chars.count > 1 else { return [clean(word)] }
        var out: [String] = []
        var i = 0
        while i < chars.count {
            var j = i
            while j < chars.count, chars[j].isUppercase { j += 1 }
            let capitals = j - i
            if capitals >= 2 {
                // A capital run before lowercase gives its last letter to the next word ("GPTAda").
                let end = j < chars.count && chars[j].isLowercase ? j - 1 : j
                let run = chars[i..<end]
                if run.count <= 5 { out += run.map { clean(String($0)) } } else { out.append(clean(String(run))) }
                i = end
            } else {
                while j < chars.count, !chars[j].isUppercase { j += 1 }
                out.append(clean(String(chars[i..<j])))
                i = j
            }
        }
        return out.filter { !$0.isEmpty }
    }

    // MARK: Numbers

    /// The nearest letter on either side decides how a number is read.
    private static func isChineseContext(_ chars: [Character], _ a: Int, _ b: Int) -> Bool {
        for d in 0..<40 {
            if b + d < chars.count, chars[b + d].isLetter { return Pinyin.isHan(chars[b + d]) || (d == 0 && chineseBefore(chars, a)) }
            if a - 1 - d >= 0, chars[a - 1 - d].isLetter { return Pinyin.isHan(chars[a - 1 - d]) }
        }
        return false
    }

    /// "3D" inside a Chinese sentence.
    private static func chineseBefore(_ chars: [Character], _ a: Int) -> Bool {
        var i = a - 1
        while i >= 0, a - i < 12 { if Pinyin.isHan(chars[i]) { return true }; i -= 1 }
        return false
    }

    private static let zhDigits = ["ling", "yi", "er", "san", "si", "wu", "liu", "qi", "ba", "jiu"]

    /// 15 -> shi wu, 70 -> qi shi, 2000 -> er qian, 2026 -> er ling er liu.
    static func chineseNumber(_ digits: String) -> [String] {
        guard let n = Int(digits), digits.count <= 8, !(digits.hasPrefix("0") && digits.count > 1) else {
            return digits.compactMap { $0.wholeNumberValue }.map { zhDigits[$0] }
        }
        if n < 10 { return [zhDigits[n]] }
        if n < 100 { return (n / 10 == 1 ? [] : [zhDigits[n / 10]]) + ["shi"] + (n % 10 == 0 ? [] : [zhDigits[n % 10]]) }
        // A year or a code is read digit by digit; a round number with its units.
        guard n % 100 == 0 || (n < 1000 && n % 10 == 0) else { return digits.compactMap { $0.wholeNumberValue }.map { zhDigits[$0] } }
        if n >= 10_000 { return chineseNumber(String(n / 10_000)) + ["wan"] + (n % 10_000 == 0 ? [] : chineseNumber(String(n % 10_000))) }
        if n >= 1000 { return [zhDigits[n / 1000], "qian"] + (n % 1000 == 0 ? [] : chineseNumber(String(n % 1000))) }
        return [zhDigits[n / 100], "bai"] + (n % 100 == 0 ? [] : [zhDigits[(n % 100) / 10], "shi"])
    }

    private static let small = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
                                "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen"]
    private static let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]

    static func englishNumber(_ digits: String) -> [String] {
        guard let n = Int(digits), digits.count <= 9 else { return digits.compactMap { $0.wholeNumberValue }.map { small[$0] } }
        if (1100...1999).contains(n) || (2010...2099).contains(n) { // years
            return englishNumber(String(n / 100)) + (n % 100 == 0 ? ["hundred"] : n % 100 < 10 ? ["oh", small[n % 100]] : englishNumber(String(n % 100)))
        }
        if n < 20 { return [small[n]] }
        if n < 100 { return [tens[n / 10]] + (n % 10 == 0 ? [] : [small[n % 10]]) }
        if n < 1000 { return [small[n / 100], "hundred"] + (n % 100 == 0 ? [] : englishNumber(String(n % 100))) }
        if n < 1_000_000 { return englishNumber(String(n / 1000)) + ["thousand"] + (n % 1000 == 0 ? [] : englishNumber(String(n % 1000))) }
        return englishNumber(String(n / 1_000_000)) + ["million"] + (n % 1_000_000 == 0 ? [] : englishNumber(String(n % 1_000_000)))
    }
}
