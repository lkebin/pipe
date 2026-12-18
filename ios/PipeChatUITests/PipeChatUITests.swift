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

	func testDisconnectShowsDiscovery() throws {
		let app = XCUIApplication()
		app.launchEnvironment["PIPE_BRIDGE_TOKEN"] = ProcessInfo.processInfo.environment["PIPE_BRIDGE_TOKEN"] ?? ""
		app.launch()

		let disconnect = app.buttons["Disconnect"]
		XCTAssertTrue(disconnect.waitForExistence(timeout: 15))
		disconnect.tap()

		// Bonjour discovery section should list the advertised bridge.
		let discovered = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'pipe-bridge on'")).firstMatch
		XCTAssertTrue(discovered.waitForExistence(timeout: 15), "discovered bridge should appear")

		let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
		a.name = "discovery"; a.lifetime = .keepAlways
		add(a)
	}

	func testOpensAtLatest() throws {
		let app = XCUIApplication()
		app.launchEnvironment["PIPE_BRIDGE_TOKEN"] = ProcessInfo.processInfo.environment["PIPE_BRIDGE_TOKEN"] ?? ""
		app.launch()
		let cell = app.cells.containing(NSPredicate(format: "label CONTAINS 'pipe-bridge'")).firstMatch
		XCTAssertTrue(cell.waitForExistence(timeout: 15))
		cell.tap()
		let input = app.textFields["chatInput"]
		XCTAssertTrue(input.waitForExistence(timeout: 10))
		sleep(4)
		let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
		a.name = "opened"; a.lifetime = .keepAlways
		add(a)
	}
}