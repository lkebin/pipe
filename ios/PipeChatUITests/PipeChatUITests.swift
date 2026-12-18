import XCTest

final class PipeChatUITests: XCTestCase {
	private func envToken() -> String {
		ProcessInfo.processInfo.environment["PIPE_BRIDGE_TOKEN"] ?? ""
	}

	private func launchConnected() -> XCUIApplication {
		let app = XCUIApplication()
		app.launchEnvironment["PIPE_BRIDGE_TOKEN"] = envToken()
		app.launch()
		return app
	}

	/// Open the dedicated idle test session if present, else the first idle cell.
	private func openChat(_ app: XCUIApplication) {
		let named = app.cells.containing(NSPredicate(format: "label CONTAINS 'uitest-session' AND label CONTAINS 'idle'")).firstMatch
		if named.waitForExistence(timeout: 15) {
			named.tap()
			return
		}
		let idle = app.cells.containing(NSPredicate(format: "label CONTAINS 'idle'")).firstMatch
		if idle.waitForExistence(timeout: 10) {
			idle.tap()
			return
		}
		let first = app.cells.firstMatch
		XCTAssertTrue(first.waitForExistence(timeout: 15), "session list should appear")
		first.tap()
	}

	/// On the bridge list, tap the saved profile for the env-connected bridge.
	@discardableResult
	private func tapSavedBridge(_ app: XCUIApplication) -> Bool {
		let row = app.cells.containing(NSPredicate(format: "label CONTAINS '127.0.0.1'")).firstMatch
		guard row.waitForExistence(timeout: 8) else { return false }
		row.tap()
		return true
	}

	func testContinueConversation() throws {
		let app = launchConnected()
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
		let app = launchConnected()

		let disconnect = app.buttons["Disconnect"]
		XCTAssertTrue(disconnect.waitForExistence(timeout: 15))
		disconnect.tap()

		// Back on the bridge list: Bonjour discovery section lists the bridge.
		let discovered = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'pipe-bridge on'")).firstMatch
		XCTAssertTrue(discovered.waitForExistence(timeout: 15), "discovered bridge should appear")

		let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
		a.name = "discovery"; a.lifetime = .keepAlways
		add(a)
	}

	func testManualDisconnectStaysDisconnected() throws {
		let app = launchConnected()
		let disconnect = app.buttons["Disconnect"]
		XCTAssertTrue(disconnect.waitForExistence(timeout: 15))
		disconnect.tap()
		XCTAssertTrue(app.navigationBars["Pipe"].waitForExistence(timeout: 5))
		app.terminate()

		// Relaunch WITHOUT env token: a saved bridge exists, but the user
		// manually disconnected — must NOT auto-connect.
		let app2 = XCUIApplication()
		app2.launch()
		XCTAssertTrue(app2.navigationBars["Pipe"].waitForExistence(timeout: 10), "should stay on bridge list")
		sleep(2)
		XCTAssertFalse(app2.buttons["Disconnect"].exists, "must not auto-connect after manual disconnect")

		// Tapping the saved bridge connects.
		XCTAssertTrue(tapSavedBridge(app2), "saved bridge row should exist")
		XCTAssertTrue(app2.buttons["Disconnect"].waitForExistence(timeout: 10), "tapping a bridge should connect")
	}

	func testScrollDismissesKeyboard() throws {
		let app = launchConnected()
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
		let app = launchConnected()
		let disconnect = app.buttons["Disconnect"]
		XCTAssertTrue(disconnect.waitForExistence(timeout: 15))
		disconnect.tap()
		XCTAssertTrue(app.navigationBars["Pipe"].waitForExistence(timeout: 5))
		app.terminate()
		sleep(1)

		let app2 = XCUIApplication()
		app2.launch()
		XCTAssertTrue(app2.navigationBars["Pipe"].waitForExistence(timeout: 10))
		let discovered = app2.staticTexts.containing(NSPredicate(format: "label CONTAINS 'pipe-bridge on'")).firstMatch
		XCTAssertTrue(discovered.waitForExistence(timeout: 15), "discovered bridge should appear after restart")
		let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
		a.name = "restart-discovery"; a.lifetime = .keepAlways
		add(a)
		// Leave connected for subsequent tests.
		XCTAssertTrue(tapSavedBridge(app2))
		XCTAssertTrue(app2.buttons["Disconnect"].waitForExistence(timeout: 10))
	}

	func testAddMultipleBridges() throws {
		let app = launchConnected()
		let disconnect = app.buttons["Disconnect"]
		XCTAssertTrue(disconnect.waitForExistence(timeout: 15))
		disconnect.tap()
		XCTAssertTrue(app.navigationBars["Pipe"].waitForExistence(timeout: 5))

		func addBridge(host: String, token: String) {
			app.buttons["addBridge"].tap()
			let hostField = app.textFields["Host"]
			XCTAssertTrue(hostField.waitForExistence(timeout: 5))
			hostField.tap()
			hostField.typeText(host)
			let tokenField = app.textFields["Token"]
			tokenField.tap()
			tokenField.typeText(token)
			app.buttons["Save"].firstMatch.tap()
		}

		addBridge(host: "10.9.9.1", token: "tok-a")
		XCTAssertTrue(app.staticTexts["10.9.9.1"].waitForExistence(timeout: 5))

		addBridge(host: "10.9.9.2", token: "tok-b")
		let second = app.staticTexts["10.9.9.2"]
		XCTAssertTrue(second.waitForExistence(timeout: 5))
		// Both profiles are listed alongside the saved env bridge.
		XCTAssertTrue(app.staticTexts["10.9.9.1"].exists)

		let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
		a.name = "bridges-list"; a.lifetime = .keepAlways
		add(a)

		// Clean up the two test profiles (swipe to delete).
		for ip in ["10.9.9.1", "10.9.9.2"] {
			let cell = app.cells.containing(NSPredicate(format: "label CONTAINS %@", ip)).firstMatch
			if cell.waitForExistence(timeout: 3) {
				cell.swipeLeft()
				let del = app.buttons["Delete"].firstMatch
				if del.waitForExistence(timeout: 2) { del.tap() }
			}
		}
	}
}
