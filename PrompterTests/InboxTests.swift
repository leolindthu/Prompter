import XCTest
@testable import Prompter

final class InboxTests: XCTestCase {
    func testDecodeInboxResponse() throws {
        // Same shape as the live endpoint's GET answer (checked with curl 2026-12-10).
        let json = #"[{"id":2,"title":"Second","text":"大家好 Leo","created_at":"2026-12-10T07:45:46+00:00"},{"id":1,"title":"First","text":"Hello","created_at":"2026-12-10T07:40:00+00:00"}]"#
        let scripts = try ScriptInbox.decode(Data(json.utf8))
        XCTAssertEqual(scripts.map(\.id), [2, 1])
        XCTAssertEqual(scripts[0].text, "大家好 Leo")
    }
}
