import XCTest
@testable import MuxCore

/// tmux 3.4+ wraps the whole control mode stream in a DCS passthrough
/// (`ESC P 1000 p … ESC \`) so it can traverse an outer tmux. The parser must
/// strip the wrapper and behave identically to an unwrapped stream.
final class ControlModeDCSTests: XCTestCase {

    private func parse(_ bytes: [UInt8]) -> [ControlModeEvent] {
        var parser = ControlModeParser()
        return parser.feed(bytes)
    }

    private let plain = "%begin 100 1 1\nok\n%end 100 1 1\n%output %0 hi\n"

    func testDCSWrappedStreamMatchesPlain() {
        var wrapped: [UInt8] = [0x1B, 0x50]          // ESC P
        wrapped.append(contentsOf: Array("1000p".utf8))
        wrapped.append(contentsOf: Array(plain.utf8))
        wrapped.append(contentsOf: [0x1B, 0x5C])     // ESC \ (ST)
        XCTAssertEqual(parse(wrapped), parse(Array(plain.utf8)))
    }

    func testDCSStartsAfterShellEcho() {
        var bytes = Array("user@host:~$ tmux -CC attach\r\n".utf8)
        bytes.append(contentsOf: [0x1B, 0x50])
        bytes.append(contentsOf: Array("1000p".utf8))
        bytes.append(contentsOf: Array(plain.utf8))
        bytes.append(contentsOf: [0x1B, 0x5C])
        XCTAssertEqual(parse(bytes), parse(Array(plain.utf8)))
    }

    func testDCSWithCRLFInside() {
        var bytes: [UInt8] = [0x1B, 0x50]
        bytes.append(contentsOf: Array("1000p".utf8))
        bytes.append(contentsOf: Array("%begin 100 1 1\r\nok\r\n%end 100 1 1\r\n".utf8))
        bytes.append(contentsOf: [0x1B, 0x5C])
        XCTAssertEqual(parse(bytes), [
            .response(CommandResponse(time: 100, number: 1, flags: 1, lines: ["ok"], isError: false)),
        ])
    }

    func testEightBitSTTerminator() {
        var bytes: [UInt8] = [0x1B, 0x50]
        bytes.append(contentsOf: Array("1000p".utf8))
        bytes.append(contentsOf: Array("%sessions-changed\n".utf8))
        bytes.append(0x9C)                            // 8-bit ST
        bytes.append(contentsOf: Array("%window-add @0\n".utf8))
        XCTAssertEqual(parse(bytes), [
            .notification(.sessionsChanged),
            .notification(.windowAdd(window: "@0")),
        ])
    }

    func testContentESCInsideDCSBodyPreserved() {
        // capture-pane -e SGR sequences inside the DCS wrapper must keep their ESC.
        var bytes: [UInt8] = [0x1B, 0x50]
        bytes.append(contentsOf: Array("1000p".utf8))
        bytes.append(contentsOf: Array("%begin 100 1 1\n".utf8))
        bytes.append(contentsOf: [0x1B, 0x5B, 0x31, 0x6D])  // ESC [ 1 m
        bytes.append(contentsOf: Array("bold\n".utf8))
        bytes.append(contentsOf: Array("%end 100 1 1\n".utf8))
        bytes.append(contentsOf: [0x1B, 0x5C])
        var parser = ControlModeParser()
        let events = parser.feed(bytes)
        XCTAssertEqual(events, [
            .response(CommandResponse(time: 100, number: 1, flags: 1,
                                      lines: ["\u{1b}[1mbold"], isError: false)),
        ])
    }

    func testIncrementalDCSByteByByte() {
        var wrapped: [UInt8] = [0x1B, 0x50]
        wrapped.append(contentsOf: Array("1000p".utf8))
        wrapped.append(contentsOf: Array(plain.utf8))
        wrapped.append(contentsOf: [0x1B, 0x5C])
        var parser = ControlModeParser()
        var collected: [ControlModeEvent] = []
        for byte in wrapped {
            collected.append(contentsOf: parser.feed([byte]))
        }
        XCTAssertEqual(collected, parse(Array(plain.utf8)))
    }

    // MARK: - Real tmux capture

    func testRealTmuxFixture() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "real-tmux-3.7", withExtension: "log", subdirectory: "Fixtures"))
        let bytes = [UInt8](try Data(contentsOf: url))
        var parser = ControlModeParser()
        let events = parser.feed(bytes)

        // Launch command (new-session) produces the first, empty response block.
        guard case .response(let first) = events.first else {
            return XCTFail("first event should be the launch command response")
        }
        XCTAssertEqual(first.lines, [])
        XCTAssertFalse(first.isError)
        XCTAssertGreaterThan(first.number, 1)  // tmux's internal counter, not 1-based

        XCTAssertTrue(events.contains(.notification(.windowAdd(window: "@0"))))
        XCTAssertTrue(events.contains(.notification(.sessionChanged(session: "$0", name: "t"))))
        XCTAssertTrue(events.contains(.notification(.exit(reason: nil))))

        // Pane %0 output must contain the echoed command result.
        var pane0: [UInt8] = []
        for event in events {
            if case .notification(.output(let pane, let bytes)) = event, pane == "%0" {
                pane0.append(contentsOf: bytes)
            }
        }
        let text = String(decoding: pane0, as: UTF8.self)
        XCTAssertTrue(text.contains("hello-from-pane"), "pane output missing command result")

        // Split produced a layout change covering two panes.
        let layoutChanges = events.compactMap { event -> ControlNotification? in
            if case .notification(let n) = event, case .layoutChange = n { return n }
            return nil
        }
        XCTAssertEqual(layoutChanges.count, 1)
        if case .layoutChange(let window, let layout, _, _) = layoutChanges[0] {
            XCTAssertEqual(window, "@0")
            XCTAssertTrue(layout.contains("80x12"))
            XCTAssertTrue(layout.contains("80x11"))
        }

        // list-panes response lists both panes.
        let responses = events.compactMap { event -> CommandResponse? in
            if case .response(let r) = event { return r }
            return nil
        }
        XCTAssertTrue(responses.contains { $0.lines.contains { $0.contains("%0") && $0.contains("[80x12]") } })
        XCTAssertTrue(responses.contains { $0.lines.contains { $0.contains("%1") && $0.contains("(active)") } })
    }
}