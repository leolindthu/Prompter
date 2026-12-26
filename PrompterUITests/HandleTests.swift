import XCTest

/// A finger on the text, its two handles and the picture.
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

    /// The simulator has no camera, so a flip shows a line that says so.
    func testDoubleTapFlipsTheCamera() {
        _ = launch(["-textlow", "0"])
        let app = XCUIApplication()
        let flipped = app.staticTexts["This camera is not available."]
        for (place, y) in [("picture", 0.62), ("text", 0.2)] {
            let point = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y))
            point.tap()
            XCTAssertFalse(flipped.waitForExistence(timeout: 2), "one tap on the \(place) does not flip")
            point.doubleTap()
            XCTAssertTrue(flipped.waitForExistence(timeout: 5), "a double tap on the \(place) flips")
            XCTAssertTrue(flipped.waitForNonExistence(timeout: 15))
        }
    }
}
