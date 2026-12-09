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
}
