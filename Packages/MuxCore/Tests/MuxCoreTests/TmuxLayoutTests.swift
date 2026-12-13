import XCTest
@testable import MuxCore

final class TmuxLayoutTests: XCTestCase {

    func testSinglePane() {
        let panes = TmuxLayout.panes("b25f,80x24,0,0,2")
        XCTAssertEqual(panes, [PaneLayout(paneID: "%2", x: 0, y: 0, width: 80, height: 24)])
    }

    func testSinglePaneWithoutChecksum() {
        let panes = TmuxLayout.panes("80x24,0,0,0")
        XCTAssertEqual(panes, [PaneLayout(paneID: "%0", x: 0, y: 0, width: 80, height: 24)])
    }

    func testVerticalSplit() {
        // Real tmux 3.7c capture: split-window (top/bottom).
        let panes = TmuxLayout.panes("c195,80x24,0,0[80x12,0,0,0,80x11,0,13,1]")
        XCTAssertEqual(panes, [
            PaneLayout(paneID: "%0", x: 0, y: 0, width: 80, height: 12),
            PaneLayout(paneID: "%1", x: 0, y: 13, width: 80, height: 11),
        ])
    }

    func testNestedHorizontalThenVertical() {
        // Real tmux 3.7c capture: split -h then split -v in the right pane.
        let layout = "d67e,80x24,0,0{40x24,0,0,0,39x24,41,0[39x12,41,0,1,39x11,41,13,2]}"
        let panes = TmuxLayout.panes(layout)
        XCTAssertEqual(panes, [
            PaneLayout(paneID: "%0", x: 0, y: 0, width: 40, height: 24),
            PaneLayout(paneID: "%1", x: 41, y: 0, width: 39, height: 12),
            PaneLayout(paneID: "%2", x: 41, y: 13, width: 39, height: 11),
        ])
    }

    func testHorizontalSplit() {
        let panes = TmuxLayout.panes("abcd,80x24,0,0{40x24,0,0,0,40x24,40,0,1}")
        XCTAssertEqual(panes, [
            PaneLayout(paneID: "%0", x: 0, y: 0, width: 40, height: 24),
            PaneLayout(paneID: "%1", x: 40, y: 0, width: 40, height: 24),
        ])
    }

    func testThreeWayTiled() {
        let panes = TmuxLayout.panes("eeee,80x24,0,0{40x24,0,0,0,40x24,40,0{40x12,40,0,1,40x12,40,12,2}}")
        XCTAssertEqual(panes.count, 3)
        XCTAssertEqual(panes[1], PaneLayout(paneID: "%1", x: 40, y: 0, width: 40, height: 12))
        XCTAssertEqual(panes[2], PaneLayout(paneID: "%2", x: 40, y: 12, width: 40, height: 12))
    }

    func testMalformedReturnsEmpty() {
        XCTAssertEqual(TmuxLayout.panes(""), [])
        XCTAssertEqual(TmuxLayout.panes("garbage"), [])
        XCTAssertEqual(TmuxLayout.panes("b25f,80x24,0,0"), [])  // leaf missing pane id
    }

    func testLayoutChangeNotificationIntegration() {
        // The %layout-change payload parses the same way as window_layout.
        var parser = ControlModeParser()
        let events = parser.feed(Array("%layout-change @0 d67e,80x24,0,0{40x24,0,0,0,39x24,41,0[39x12,41,0,1,39x11,41,13,2]} d67e,80x24,0,0{40x24,0,0,0,39x24,41,0[39x12,41,0,1,39x11,41,13,2]} *\n".utf8))
        guard case .notification(.layoutChange(_, let layout, _, _)) = events.first else {
            return XCTFail("expected layout-change")
        }
        XCTAssertEqual(TmuxLayout.panes(layout).count, 3)
    }
}