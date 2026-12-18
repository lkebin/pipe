import XCTest

final class PipeChatUITests: XCTestCase {
	func testContinueConversation() throws {
		let app = XCUIApplication()
		app.launchEnvironment["PIPE_BRIDGE_TOKEN"] = ProcessInfo.processInfo.environment["PIPE_BRIDGE_TOKEN"] ?? ""
		app.launch()

		// Session list appears (auto-connect via env).
		let firstCell = app.cells.firstMatch
		XCTAssertTrue(firstCell.waitForExistence(timeout: 15), "session list should appear")
		firstCell.tap()

		// Chat view: type a prompt and send.
		let input = app.textFields["chatInput"]
		XCTAssertTrue(input.waitForExistence(timeout: 10))
		input.tap()
		input.typeText("Reply with exactly: UI_OK")
		app.buttons["sendButton"].tap()

		// Assistant response arrives.
		let response = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'UI_OK'")).firstMatch
		XCTAssertTrue(response.waitForExistence(timeout: 30), "assistant should reply UI_OK")

		let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
		a.name = "chat-response"; a.lifetime = .keepAlways
		add(a)
	}
}