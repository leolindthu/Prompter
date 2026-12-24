import XCTest
#if canImport(Follow)
@testable import Follow
#else
@testable import Prompter
#endif

final class FollowerTests: XCTestCase {
    private let zh = "今天我们聊一聊怎么申请清华。很多人觉得考试最难，其实不是。真正难的是你的个人陈述，因为它要讲清楚你为什么来中国。"
    private let en = "Most people think the hardest part is the exam. It is not. The real challenge is your personal statement, because it has to explain why you came to China."

    override class func setUp() {
        #if canImport(Follow)
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../Prompter/Follow/pinyin.txt")
        #else
        let url = Bundle.main.url(forResource: "pinyin", withExtension: "txt")!
        #endif
        Pinyin.load(try! String(contentsOf: url, encoding: .utf8))
    }

    /// Says `text` word by word, as the recognizer delivers it. Returns the last word said.
    @discardableResult
    private func say(_ text: String, to f: Follower, segment: Int = 1) -> String {
        let words = Splitter().tokens(text)
        for w in words {
            let end = String.Index(utf16Offset: w.range.upperBound, in: text)
            f.hear(String(text[..<end]), segment: segment)
        }
        return f.position > 0 ? word(f, f.position - 1) : ""
    }

    private func word(_ f: Follower, _ i: Int) -> String { f.tokens[i].glyph.map(String.init) ?? f.tokens[i].key }

    func testPinyin() {
        XCTAssertEqual(Pinyin.of("清"), "qing")
        XCTAssertEqual(Pinyin.of("聊"), Pinyin.of("辽"))
    }

    func testMixedScriptSplits() {
        XCTAssertEqual(Splitter().tokens("我们用AI学English!").map(\.key), ["wo", "men", "yong", "a", "i", "xue", "english"])
    }

    func testReadsChineseWithWrongCharacters() {
        let f = Follower(script: zh)
        XCTAssertEqual(say("今天我们辽一辽怎么申请", to: f), "请")
        XCTAssertEqual(f.position, 11)
    }

    func testReadsMixedSentence() {
        let f = Follower(script: "这个 semester 我们学 debate 和 AI，然后申请清华。")
        XCTAssertEqual(say("这个 semester 我们学 debate 和 AI 然后申请", to: f), "请")
    }

    func testOwnWordsHoldTheScript() {
        let f = Follower(script: en)
        say("most people think the hardest part is the exam", to: f)
        let place = f.position
        say("most people think the hardest part is the exam and honestly I was sitting in a small room last winter drinking tea", to: f)
        XCTAssertEqual(f.position, place)
    }

    func testComesBackAfterOwnWords() {
        let f = Follower(script: en)
        say("most people think the hardest part is the exam and honestly I drank some tea the real challenge is your personal", to: f)
        XCTAssertEqual(word(f, f.position - 1), "personal")
    }

    func testSkippedSentence() {
        let f = Follower(script: zh)
        XCTAssertEqual(say("今天我们聊一聊真正难的是你的个人陈述", to: f), "述")
    }

    func testRetakeGoesBack() {
        let f = Follower(script: en)
        say("most people think the hardest part is the exam it is not the real challenge is your", to: f)
        let far = f.position
        say("most people think the hardest part is", to: f, segment: 2)
        XCTAssertLessThan(f.position, far)
        XCTAssertEqual(f.position, 7)
    }

    func testOneStrayWordNeverJumps() {
        let f = Follower(script: en)
        say("most people think the hardest", to: f)
        let place = f.position
        f.hear("most people think the hardest China", segment: 1)
        XCTAssertLessThanOrEqual(abs(f.position - place), 1)
    }

    func testRecognizerChangesItsMind() {
        let f = Follower(script: en)
        f.hear("most people sink", segment: 1)
        f.hear("most people think the hardest part", segment: 1)
        XCTAssertEqual(f.position, 6)
    }

    func testNumbers() {
        let f = Follower(script: "最好在申请之前就考到五级，然后再写文书。")
        XCTAssertEqual(say("最好在申请之前就考到5级", to: f), "级")
    }

    func testPutByHand() {
        let f = Follower(script: en)
        f.jump(to: f.index(atOffset: (en as NSString).range(of: "personal").location))
        XCTAssertEqual(word(f, f.position), "personal")
        XCTAssertEqual(say("personal statement because it", to: f), "it")
    }

    func testEmptyScript() {
        let f = Follower(script: "")
        XCTAssertFalse(f.hear("hello", segment: 1))
        XCTAssertEqual(f.position, 0)
    }

    func testLongScriptIsFastEnough() {
        let f = Follower(script: String(repeating: zh + en, count: 40)) // about 25 minutes of talk
        let t = Date()
        say("今天我们聊一聊怎么申请清华", to: f)
        XCTAssertLessThan(Date().timeIntervalSince(t) / 13, 0.02)
    }
}
