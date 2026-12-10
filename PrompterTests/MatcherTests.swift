import XCTest
@testable import Prompter

final class MatcherTests: XCTestCase {
    func testPinyin() {
        XCTAssertEqual(Tokenizer.pinyin("清"), "qing")
        XCTAssertEqual(Tokenizer.pinyin("聊"), Tokenizer.pinyin("辽"))
    }

    func testTokenizeMixed() {
        let keys = Tokenizer.tokenize("我们用AI学English!").map(\.key)
        XCTAssertEqual(keys, ["wo", "men", "yong", "ai", "xue", "english"])
    }

    func testEnglishTracking() {
        let m = ScriptMatcher(script: "Hello everyone, welcome to my channel. Today we talk about admissions.")
        XCTAssertTrue(m.update(transcript: "Hello everyone welcome"))
        XCTAssertEqual(m.position, 3)
        m.update(transcript: "hello everyone welcome to my channel today")
        XCTAssertEqual(m.position, 7)
    }

    func testChineseHomophone() {
        let m = ScriptMatcher(script: "今天我们聊一聊清华的录取。")
        m.update(transcript: "今天我们辽一辽")
        XCTAssertEqual(m.position, 7)
    }

    func testMixedSentence() {
        let m = ScriptMatcher(script: "这个 semester 我们学 debate 和 AI，然后申请清华。")
        m.update(transcript: "这个semester我们学debate")
        XCTAssertEqual(m.position, 7)
        m.update(transcript: "和AI然后申请")
        XCTAssertEqual(m.position, 13)
    }

    func testSkippedWordStillTracks() {
        let m = ScriptMatcher(script: "today we talk about admissions in China")
        m.update(transcript: "today we about admissions")
        XCTAssertEqual(m.position, 5)
    }

    func testNoJumpOnNoise() {
        let m = ScriptMatcher(script: "Hello everyone welcome to my channel")
        XCTAssertFalse(m.update(transcript: "pizza is great tonight"))
        XCTAssertEqual(m.position, 0)
    }

    func testNeverMovesBackward() {
        let m = ScriptMatcher(script: "one two three four five six seven eight")
        m.update(transcript: "four five six seven")
        XCTAssertEqual(m.position, 7)
        XCTAssertFalse(m.update(transcript: "one two three"))
        XCTAssertEqual(m.position, 7)
    }

    private let zh = "今天我们聊一聊怎么申请清华。很多人觉得考试最难，其实不是。真正难的是你的个人陈述，因为它要讲清楚你为什么来中国。"
    private let en = "Most people think the hardest part is the exam. It is not. The real challenge is your personal statement, because it has to explain why you came to China."

    func testSkipAheadChinese() {
        let m = ScriptMatcher(script: zh)
        m.update(transcript: "今天我们聊一聊")
        XCTAssertEqual(m.position, 7)
        m.update(transcript: "今天我们聊一聊真正难的是你的个人") // skipped a whole sentence
        XCTAssertEqual(m.position, 35)
    }

    func testWeakFarMatchDoesNotJump() {
        let m = ScriptMatcher(script: zh)
        m.update(transcript: "今天我们聊一聊")
        XCTAssertFalse(m.update(transcript: "很多的是我们"))
        XCTAssertEqual(m.position, 7)
    }

    func testParaphraseThenResume() {
        let m = ScriptMatcher(script: en)
        m.update(transcript: "most people think the hardest part is the exam")
        XCTAssertEqual(m.position, 9)
        m.update(transcript: "most people think the hardest part is the exam honestly the thing that matters is your personal statement because it")
        XCTAssertEqual(m.position, 21)
        XCTAssertFalse(m.update(transcript: "most people think the hardest part is the exam honestly the thing that matters is your personal statement because it um"))
        XCTAssertEqual(m.position, 21)
    }

    func testRetakeJumpsBack() {
        let m = ScriptMatcher(script: en)
        m.update(transcript: "most people think the hardest part is the exam it is not the real challenge")
        XCTAssertEqual(m.position, 15)
        m.update(transcript: "most people think the hardest part is the exam")
        XCTAssertEqual(m.position, 9)
    }

    func testTapJump() {
        let m = ScriptMatcher(script: en)
        let offset = (en as NSString).range(of: "personal").location
        m.jump(to: m.tokenIndex(atCharacter: offset))
        XCTAssertEqual(m.tokens[m.position].key, "personal")
    }
    func testNumbersAsDigits() {
        XCTAssertEqual(Tokenizer.numberKeys("15"), ["shi", "wu"])
        XCTAssertEqual(Tokenizer.numberKeys("25"), ["er", "shi", "wu"])
        XCTAssertEqual(Tokenizer.numberKeys("2026"), ["er", "ling", "er", "liu"])
        let m = ScriptMatcher(script: "最好在申请之前就考到五级，然后再写文书。")
        m.update(transcript: "最好在申请之前就考到5级")
        XCTAssertEqual(m.position, 12)
    }

    func testLooseMatches() {
        XCTAssertEqual(Tokenizer.loose("shi"), Tokenizer.loose("si"))
        XCTAssertEqual(Tokenizer.loose("qing"), Tokenizer.loose("qin"))
        XCTAssertEqual(Tokenizer.loose("nan"), Tokenizer.loose("lan"))
        XCTAssertEqual(Tokenizer.loose("statements"), Tokenizer.loose("statement"))
        // Recognizer writes plural and flat-tongue forms; tracking still moves.
        let m = ScriptMatcher(script: "send your applications to three colleges before the deadline")
        m.update(transcript: "send your application to three college before")
        XCTAssertEqual(m.position, 7)
    }

    func testLooseDoesNotJumpFar() {
        // Near matches alone are too weak to jump far ahead.
        let script = (1...40).map { "word\($0)" }.joined(separator: " ") + " 是十四个"
        let m = ScriptMatcher(script: script)
        XCTAssertFalse(m.update(transcript: "四四四"))
        XCTAssertEqual(m.position, 0)
    }

    func testNoBackJumpOnGarbageAfterOldSentence() {
        // Seen in the speech test: the recognizer kept an old sentence and added English noise.
        let m = ScriptMatcher(script: "很多人以为最难的是考试其实不是。The hardest part is explaining why. 所以你的文书必须在第一段就抓住他们。")
        m.update(transcript: "很多人以为最难的是考试其实不是 the hardest part is explaining why 所以你的文书必须在第一段")
        let ahead = m.position
        XCTAssertGreaterThan(ahead, 25)
        XCTAssertFalse(m.update(transcript: "很多人以为最难的是考试其实不是 want to percent stay meant"))
        XCTAssertEqual(m.position, ahead)
    }
}
