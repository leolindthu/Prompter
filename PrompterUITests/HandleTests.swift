import XCTest

/// A finger on the two handles of the text.
final class HandleTests: XCTestCase {
    private func launch(_ arguments: [String]) -> (move: XCUIElement, height: XCUIElement, screen: CGRect) {
        let app = XCUIApplication()
        app.launchArguments = ["-test"] + arguments
        app.launch()
        let move = app.descendants(matching: .any)["Move text"].firstMatch
        XCTAssertTrue(move.waitForExistence(timeout: 90))
        return (move, app.descendants(matching: .any)["Text height"].firstMatch, app.frame)
    }

    private func drag(_ e: XCUIElement, by y: CGFloat) {
        let from = e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.2, thenDragTo: from.withOffset(CGVector(dx: 0, dy: y)), withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    func testTextMovesToTheMiddleAndStaysThere() {
        var (move, height, screen) = launch(["-textlow", "0"])
        XCTAssertLessThan(move.frame.midY, screen.height * 0.12, "starts at the top")
        let lines = height.frame.midY - move.frame.midY
        drag(move, by: screen.midY - move.frame.midY)
        XCTAssertEqual(move.frame.midY, screen.midY, accuracy: 25, "the middle of the screen")

        XCUIApplication().terminate()
        (move, height, screen) = launch([])
        XCTAssertEqual(move.frame.midY, screen.midY, accuracy: 25, "still there after a new start")

        drag(move, by: screen.height)
        XCTAssertLessThan(height.frame.midY, screen.height * 0.75, "never runs into the controls")
        drag(move, by: -screen.height)
        XCTAssertLessThan(move.frame.midY, screen.height * 0.12, "back at the top")
        XCTAssertEqual(height.frame.midY - move.frame.midY, lines, accuracy: 3, "as tall as before")
        drag(height, by: 100)
        XCTAssertEqual(height.frame.midY - move.frame.midY, lines + 100, accuracy: 25, "taller")
    }
}
