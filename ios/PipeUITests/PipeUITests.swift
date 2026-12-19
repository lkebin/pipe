import XCTest

final class PipeUITests: XCTestCase {
	private func envToken() -> String {
		ProcessInfo.processInfo.environment["PIPE_BRIDGE_TOKEN"] ?? ""
	}

	/// Launch with env token → app opens the env bridge directly.
	private func launchConnected() -> XCUIApplication {
		let app = XCUIApplication()
		app.launchEnvironment["PIPE_BRIDGE_TOKEN"] = envToken()
		app.launch()
		return app
	}

	private func waitSessions(_ app: XCUIApplication) {
		let cell = app.cells.containing(NSPredicate(format: "label CONTAINS 'uitest-session'")).firstMatch
		XCTAssertTrue(cell.waitForExistence(timeout: 15), "sessions list should appear")
	}

	private func waitBridgeList(_ app: XCUIApplication) {
		XCTAssertTrue(app.navigationBars["Pipe"].waitForExistence(timeout: 10), "bridge list should appear")
	}

	/// Pop from the sessions screen back to the bridge list.
	private func backToBridgeList(_ app: XCUIApplication) {
		let back = app.navigationBars.buttons.element(boundBy: 0)
		XCTAssertTrue(back.waitForExistence(timeout: 10), "back button should exist")
		back.tap()
		waitBridgeList(app)
	}

	/// On the bridge list, tap the saved profile for the env-connected bridge.
	private func tapSavedBridge(_ app: XCUIApplication) {
		let row = app.cells.containing(NSPredicate(format: "label CONTAINS '127.0.0.1'")).firstMatch
		XCTAssertTrue(row.waitForExistence(timeout: 8), "saved bridge row should exist")
		row.tap()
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

	func testRenameUpdatesChatTitle() throws {
		let app = launchConnected()
		openChat(app)
		let input = app.textFields["chatInput"]
		XCTAssertTrue(input.waitForExistence(timeout: 10))

		input.tap()
		input.typeText("/name uitest-renamed")
		app.buttons["sendButton"].tap()
		XCTAssertTrue(app.staticTexts["uitest-renamed"].waitForExistence(timeout: 10),
					  "chat header should update live after /name")

		// Restore the shared fixture name for the remaining tests.
		input.tap()
		input.typeText("/name uitest-session")
		app.buttons["sendButton"].tap()
		XCTAssertTrue(app.staticTexts["uitest-session"].waitForExistence(timeout: 10),
					  "chat header should restore after /name")
	}

	func testBackShowsDiscovery() throws {
		let app = launchConnected()
		waitSessions(app)
		backToBridgeList(app)

		// Back on the bridge list: Bonjour discovery section lists the bridge.
		let discovered = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'pipe-bridge on'")).firstMatch
		XCTAssertTrue(discovered.waitForExistence(timeout: 15), "discovered bridge should appear")

		let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
		a.name = "discovery"; a.lifetime = .keepAlways
		add(a)
	}

	func testLaunchDoesNotAutoConnect() throws {
		// First establish + save a bridge via env, then return to the bridge list.
		let app = launchConnected()
		waitSessions(app)
		backToBridgeList(app)
		app.terminate()

		// Relaunch WITHOUT env: app must land on the bridge list, not auto-connect.
		let app2 = XCUIApplication()
		app2.launch()
		waitBridgeList(app2)
		sleep(2)
		let sessionCell = app2.cells.containing(NSPredicate(format: "label CONTAINS 'uitest-session'")).firstMatch
		XCTAssertFalse(sessionCell.exists, "must not auto-connect on launch")

		// Tapping a bridge opens its sessions and connects.
		tapSavedBridge(app2)
		waitSessions(app2)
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
		waitSessions(app)
		backToBridgeList(app)
		app.terminate()
		sleep(1)

		let app2 = XCUIApplication()
		app2.launch()
		waitBridgeList(app2)
		let discovered = app2.staticTexts.containing(NSPredicate(format: "label CONTAINS 'pipe-bridge on'")).firstMatch
		XCTAssertTrue(discovered.waitForExistence(timeout: 15), "discovered bridge should appear after restart")
		let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
		a.name = "restart-discovery"; a.lifetime = .keepAlways
		add(a)

		// Tapping a bridge connects and shows its sessions.
		tapSavedBridge(app2)
		waitSessions(app2)
	}

	func testAddMultipleBridges() throws {
		let app = launchConnected()
		waitSessions(app)
		backToBridgeList(app)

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

	func testEditBridge() throws {
		let app = launchConnected()
		waitSessions(app)
		backToBridgeList(app)

		// Add a bridge.
		app.buttons["addBridge"].tap()
		let hostField = app.textFields["Host"]
		XCTAssertTrue(hostField.waitForExistence(timeout: 5))
		hostField.tap(); hostField.typeText("10.9.9.5")
		let tokenField = app.textFields["Token"]
		tokenField.tap(); tokenField.typeText("tok-e")
		app.buttons["Save"].firstMatch.tap()
		XCTAssertTrue(app.staticTexts["10.9.9.5"].waitForExistence(timeout: 5))

		// Swipe right on the row → Edit.
		let cell = app.cells.containing(NSPredicate(format: "label CONTAINS '10.9.9.5'")).firstMatch
		XCTAssertTrue(cell.waitForExistence(timeout: 5))
		cell.swipeRight()
		let edit = app.buttons["Edit"].firstMatch
		XCTAssertTrue(edit.waitForExistence(timeout: 3), "Edit swipe action should appear")
		edit.tap()

		// Change host and save.
		let editHost = app.textFields["Host"]
		XCTAssertTrue(editHost.waitForExistence(timeout: 5))
		XCTAssertTrue(app.navigationBars["Edit Bridge"].exists)
		// Tap near the right edge so the cursor lands at the end, then clear.
		editHost.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
		editHost.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 12) + "10.9.9.6")
		app.buttons["Save"].firstMatch.tap()
		XCTAssertTrue(app.staticTexts["10.9.9.6"].waitForExistence(timeout: 5), "edited host should show")
		XCTAssertFalse(app.staticTexts["10.9.9.5"].exists, "old host should be replaced")

		// Clean up.
		let edited = app.cells.containing(NSPredicate(format: "label CONTAINS '10.9.9.6'")).firstMatch
		edited.swipeLeft()
		let del = app.buttons["Delete"].firstMatch
		if del.waitForExistence(timeout: 2) { del.tap() }
	}
}
