import XCTest

final class PipeChatUITests: XCTestCase {
	/// Open the dedicated idle test session if present, else the first cell.
	private func openChat(_ app: XCUIApplication) {
		let named = app.cells.containing(NSPredicate(format: "label CONTAINS 'uitest-session'")).firstMatch
		if named.waitForExistence(timeout: 15) {
			named.tap()
			return
		}
		let first = app.cells.firstMatch
		XCTAssertTrue(first.waitForExistence(timeout: 15), "session list should appear")
		first.tap()
	}

	func testContinueConversation() throws {
		let app = XCUIApplication()
		app.launchEnvironment["PIPE_BRIDGE_TOKEN"] = ProcessInfo.processInfo.environment["PIPE_BRIDGE_TOKEN"] ?? ""
		app.launch()
		openChat(app)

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

	func testManualDisconnectStaysDisconnected() throws {
		let app = XCUIApplication()
		app.launchEnvironment["PIPE_BRIDGE_TOKEN"] = ProcessInfo.processInfo.environment["PIPE_BRIDGE_TOKEN"] ?? ""
		app.launch()

		let disconnect = app.buttons["Disconnect"]
		XCTAssertTrue(disconnect.waitForExistence(timeout: 15))
		disconnect.tap()
		XCTAssertTrue(app.buttons["Connect"].waitForExistence(timeout: 5))
		app.terminate()

		// Relaunch WITHOUT env token: saved credentials exist (Keychain), but the
		// user manually disconnected — should NOT auto-connect.
		let app2 = XCUIApplication()
		app2.launch()
		XCTAssertTrue(app2.buttons["Connect"].waitForExistence(timeout: 10), "should stay on connect form")
		sleep(2)
		XCTAssertFalse(app2.buttons["Disconnect"].exists, "must not auto-connect after manual disconnect")

		// Tapping Connect clears the flag and connects.
		app2.buttons["Connect"].tap()
		XCTAssertTrue(app2.buttons["Disconnect"].waitForExistence(timeout: 10), "manual Connect should work")
	}

	func testScrollDismissesKeyboard() throws {
		let app = XCUIApplication()
		app.launchEnvironment["PIPE_BRIDGE_TOKEN"] = ProcessInfo.processInfo.environment["PIPE_BRIDGE_TOKEN"] ?? ""
		app.launch()
		openChat(app)
		let input = app.textFields["chatInput"]
		XCTAssertTrue(input.waitForExistence(timeout: 10))
		input.tap()
		XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
		// Swipe the message list down (scroll) → keyboard should dismiss.
		app.swipeDown()
		let gone = NSPredicate(format: "count == 0")
		expectation(for: gone, evaluatedWith: app.keyboards)
		waitForExpectations(timeout: 5)
	}

	func testRestartShowsDiscovery() throws {
		let app = XCUIApplication()
		app.launchEnvironment["PIPE_BRIDGE_TOKEN"] = ProcessInfo.processInfo.environment["PIPE_BRIDGE_TOKEN"] ?? ""
		app.launch()
		let disconnect = app.buttons["Disconnect"]
		XCTAssertTrue(disconnect.waitForExistence(timeout: 15))
		disconnect.tap()
		XCTAssertTrue(app.buttons["Connect"].waitForExistence(timeout: 5))
		app.terminate()
		sleep(1)

		let app2 = XCUIApplication()
		app2.launch()
		XCTAssertTrue(app2.buttons["Connect"].waitForExistence(timeout: 10))
		let discovered = app2.staticTexts.containing(NSPredicate(format: "label CONTAINS 'pipe-bridge on'")).firstMatch
		XCTAssertTrue(discovered.waitForExistence(timeout: 15), "discovered bridge should appear after restart")
		let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
		a.name = "restart-discovery"; a.lifetime = .keepAlways
		add(a)
		// Leave connected for subsequent tests.
		app2.buttons["Connect"].tap()
		XCTAssertTrue(app2.buttons["Disconnect"].waitForExistence(timeout: 10))
	}
}
