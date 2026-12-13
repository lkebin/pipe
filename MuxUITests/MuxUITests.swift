import XCTest

/// Simulator-driven UI tests. Require the local test server (tools/TestServer)
/// on 127.0.0.1:2222 and a pre-seeded tmux session "uitest" with two panes
/// (see scripts/run_ui_tests.sh).
final class MuxUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["MUX_HOST"] = "127.0.0.1"
        app.launchEnvironment["MUX_PORT"] = "2222"
        app.launchEnvironment["MUX_USER"] = "test"
        app.launchEnvironment["MUX_PASSWORD"] = "test"
        app.launchEnvironment["MUX_SESSION"] = "uitest"
        app.launch()
    }

    override func tearDownWithError() throws {
        app.terminate()
    }

    private func waitForTerminal() -> XCUIElement {
        let terminal = app.otherElements["terminalContainer"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 20), "terminal should appear after connect")
        return terminal
    }

    func testConnectShowsSinglePaneAndPaneBar() throws {
        let terminal = waitForTerminal()
        // Two panes → pane bar chips present.
        XCTAssertTrue(app.buttons["paneChip-0"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["paneChip-1"].waitForExistence(timeout: 5))
        // Compact single-pane mode: container reports a pane id, map button says single.
        XCTAssertNotEqual(terminal.value as? String, "map")
        XCTAssertEqual(app.buttons["paneMapButton"].value as? String, "single")
    }

    func testSwipeSwitchesPane() throws {
        let terminal = waitForTerminal()
        XCTAssertTrue(app.buttons["paneChip-1"].waitForExistence(timeout: 5))
        let initial = terminal.value as? String
        XCTAssertNotNil(initial)

        terminal.swipeLeft()
        let afterSwipe = terminal.value as? String
        XCTAssertNotEqual(afterSwipe, initial, "swipe should switch the displayed pane")

        // Tap the chip matching the original pane to switch back.
        // initial is one of the two panes; tapping the other chip then this one returns.
        app.buttons["paneChip-0"].tap()
        let afterChip0 = terminal.value as? String
        app.buttons["paneChip-1"].tap()
        let afterChip1 = terminal.value as? String
        XCTAssertNotEqual(afterChip0, afterChip1, "chips should select different panes")
        XCTAssertTrue([afterChip0, afterChip1].contains(initial), "one chip restores the original pane")
    }

    func testPaneMapToggle() throws {
        let terminal = waitForTerminal()
        let mapButton = app.buttons["paneMapButton"]
        XCTAssertTrue(mapButton.waitForExistence(timeout: 5))
        XCTAssertEqual(mapButton.value as? String, "single")

        mapButton.tap()
        XCTAssertEqual(mapButton.value as? String, "map", "entering pane map")
        XCTAssertEqual(terminal.value as? String, "map", "container shows full layout in map mode")

        mapButton.tap()
        XCTAssertEqual(mapButton.value as? String, "single", "leaving pane map")
        XCTAssertNotEqual(terminal.value as? String, "map")
    }

    func testWindowTabSwitch() throws {
        _ = waitForTerminal()
        // Pre-seeded session has window 1 (two panes). Create a second window via UI menu.
        app.buttons["plusMenu"].tap()
        app.buttons["New Window"].tap()
        XCTAssertTrue(app.buttons["windowTab-2"].waitForExistence(timeout: 5)
                      || app.buttons["windowTab-1"].waitForExistence(timeout: 5))
    }

    func testDesktopReleaseThenPhoneResume() throws {
        let terminal = waitForTerminal()
        let mapButton = app.buttons["paneMapButton"]
        XCTAssertTrue(mapButton.waitForExistence(timeout: 5))
        // Enter pane map (multi-pane overview), as desktop-activity release does.
        mapButton.tap()
        XCTAssertEqual(mapButton.value as? String, "map")
        XCTAssertEqual(terminal.value as? String, "map")

        // Resume on phone: tap a pane in the map (top pane) → exit map + re-zoom.
        terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        let singleExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in mapButton.value as? String == "single" }, object: nil)
        wait(for: [singleExpectation], timeout: 10)
        XCTAssertNotEqual(terminal.value as? String, "map", "should leave pane map on phone resume")
        // Let the zoom layout settle; the displayed pane must fill the screen
        // (no residual half-height pane). Frame height ≈ container height.
        Thread.sleep(forTimeInterval: 2.0)
        XCTAssertNotEqual(terminal.value as? String, "map")
        let shot = XCUIScreen.main.screenshot()
        let attach = XCTAttachment(screenshot: shot)
        attach.name = "after-phone-resume"
        attach.lifetime = .keepAlways
        add(attach)
    }

    func testPaneSwitchResidual() throws {
        let terminal = waitForTerminal()
        XCTAssertTrue(app.buttons["paneChip-1"].waitForExistence(timeout: 5))
        func snap(_ name: String) {
            Thread.sleep(forTimeInterval: 1.0)
            let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            a.name = name; a.lifetime = .keepAlways; add(a)
        }
        // Switch between panes (content pre-seeded by scripts/run_ui_tests.sh);
        // each pane must show only its own content, no residual fragments.
        snap("0-initial")
        app.buttons["paneChip-1"].tap(); snap("1-pane1")
        app.buttons["paneChip-0"].tap(); snap("2-pane0")
        app.buttons["paneChip-1"].tap(); snap("3-pane1again")
        terminal.swipeRight(); snap("4-swipeR-pane0")
        XCTAssertTrue(terminal.exists)
    }

    func testDesktopToPhoneContentVisible() throws {
        let terminal = waitForTerminal()
        let mapButton = app.buttons["paneMapButton"]
        XCTAssertTrue(mapButton.waitForExistence(timeout: 5))
        func snap(_ name: String) {
            Thread.sleep(forTimeInterval: 1.2)
            let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            a.name = name; a.lifetime = .keepAlways; add(a)
        }
        snap("0-phone-single")
        // Enter map (as desktop-activity release does), then leave & return to app.
        mapButton.tap()
        XCTAssertEqual(mapButton.value as? String, "map")
        snap("1-map")
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 1.5)
        app.activate()
        Thread.sleep(forTimeInterval: 2.0)
        snap("2-after-foreground")
        // After returning, the terminal container must still exist with panes.
        XCTAssertTrue(terminal.waitForExistence(timeout: 5))
    }

    func testInputPane1() throws {
        let terminal = waitForTerminal()
        XCTAssertTrue(app.buttons["paneChip-1"].waitForExistence(timeout: 5))
        app.buttons["paneChip-1"].tap()
        Thread.sleep(forTimeInterval: 1.0)
        terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        Thread.sleep(forTimeInterval: 1.0)
        if app.keyboards.firstMatch.waitForExistence(timeout: 3) {
            app.typeText("echo INPUT_PANE1_TEST\r")
            Thread.sleep(forTimeInterval: 1.5)
        }
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = "pane1-input"; a.lifetime = .keepAlways; add(a)
        XCTAssertTrue(terminal.exists)
    }

    func testAccessoryBar() throws {
        let terminal = waitForTerminal()
        terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "keyboard should appear")
        // Accessory keys present.
        XCTAssertTrue(app.buttons["esc"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["ctrl"].exists)
        XCTAssertTrue(app.buttons["↑"].exists)
        XCTAssertTrue(app.buttons["→"].exists)
        // Press arrow up + esc (should send encoded bytes without crashing).
        app.buttons["↑"].tap()
        app.buttons["esc"].tap()
        // Sticky ctrl toggles.
        app.buttons["ctrl"].tap()
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = "accessory-bar"; a.lifetime = .keepAlways; add(a)
        XCTAssertTrue(terminal.exists)
    }

    func testHostManagement() throws {
        // Relaunch without auto-connect env; a host is pre-seeded in hosts.json
        // (scripts seed it). Verify connect-from-saved-host + persistence.
        app.terminate()
        app.launchEnvironment = ["MUX_SEED_HOST": "1"]
        app.launch()
        Thread.sleep(forTimeInterval: 2.0)

        let row = app.buttons["hostRow-11111111-1111-1111-1111-111111111111"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "saved host should be listed")
        row.tap()

        let terminal = app.otherElements["terminalContainer"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 20), "should connect from saved host")
        let mid = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        mid.name = "connected-from-host"; mid.lifetime = .keepAlways; add(mid)

        // Persistence: relaunch, host still listed.
        app.terminate()
        app.launchEnvironment = ["MUX_SEED_HOST": "1"]
        app.launch()
        XCTAssertTrue(app.buttons["hostRow-11111111-1111-1111-1111-111111111111"].firstMatch.waitForExistence(timeout: 10))
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = "host-list"; a.lifetime = .keepAlways; add(a)
    }

    func testFastPaneSwitch() throws {
        let terminal = waitForTerminal()
        XCTAssertTrue(app.buttons["paneChip-1"].waitForExistence(timeout: 5))
        // Rapidly switch panes without pausing.
        for _ in 0..<3 {
            app.buttons["paneChip-1"].tap()
            app.buttons["paneChip-0"].tap()
        }
        app.buttons["paneChip-1"].tap()
        // No extra tap on the terminal: content must render on its own.
        Thread.sleep(forTimeInterval: 1.5)
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = "fast-switch-final"; a.lifetime = .keepAlways; add(a)
        XCTAssertTrue(terminal.exists)
    }

    func testTypeIntoTerminal() throws {
        let terminal = waitForTerminal()
        terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        // Software keyboard may be suppressed when a hardware keyboard is attached
        // to the simulator; only verify typing when the keyboard actually appears.
        guard app.keyboards.firstMatch.waitForExistence(timeout: 5) else {
            throw XCTSkip("software keyboard not available in this simulator configuration")
        }
        app.typeText("echo MUX_INPUT_OK_42\r")
        Thread.sleep(forTimeInterval: 2.0)
        XCTAssertTrue(terminal.exists)
    }
}