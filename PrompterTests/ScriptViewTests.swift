import XCTest
@testable import Prompter

/// The text on the screen must go where the follower is.
final class ScriptViewTests: XCTestCase {
    private let one = (1...40).map { "This is line \($0) of the first script." }.joined(separator: "\n")
    private let two = (1...40).map { "Another script has other words in line \($0) and more of them." }.joined(separator: "\n")

    @MainActor
    private func check(_ steps: [(script: String, tokens: [Token])], goTo word: Int) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.isHidden = false
        let view = ScriptScroller(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        window.addSubview(view)
        for s in steps {
            view.show(script: s.script, tokens: s.tokens, fontSize: 32, sideMargin: 22, topInset: 59)
            view.layoutIfNeeded()
        }
        view.follow(word)
        RunLoop.main.run(until: Date().addingTimeInterval(3))
        let offset = steps.last!.tokens[word].range.lowerBound
        XCTAssertTrue(view.readable.contains(offset), "word at \(offset), on the screen: \(view.readable), \(view.state)")
        window.isHidden = true
    }

    /// The app starts: the saved script is there before its words.
    @MainActor func testWordsComeAfterTheText() throws {
        try check([(one, []), (one, Follower(script: one).tokens)], goTo: 120)
    }

    /// Another script: for a moment the new text comes with the words of the old one.
    @MainActor func testAnotherScript() throws {
        let old = Follower(script: one).tokens
        try check([(one, old), (two, old), (two, Follower(script: two).tokens)], goTo: 200)
    }
}

final class TextPlaceTests: XCTestCase {
    func testStaysBetweenTheTopAndTheControls() {
        let start = TextPlace(room: 520, low: 0, height: 234) // iPhone 15
        XCTAssertEqual(start.moved(by: 367).low, 367)
        XCTAssertEqual(start.moved(by: 367).height, 153, "no longer than the room")
        XCTAssertEqual(start.moved(by: 900).low, 400)
        XCTAssertEqual(start.moved(by: 900).height, 120, "always some lines")
        XCTAssertEqual(start.moved(by: -50), start)
        XCTAssertEqual(start.taller(by: 900).height, 520)
        XCTAssertEqual(start.taller(by: -900).height, 120)
    }
}
