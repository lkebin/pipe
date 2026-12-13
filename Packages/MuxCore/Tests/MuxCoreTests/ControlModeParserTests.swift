import XCTest
@testable import MuxCore

final class ControlModeParserTests: XCTestCase {

    private func parse(_ text: String) -> [ControlModeEvent] {
        var parser = ControlModeParser()
        return parser.feed(Array(text.utf8))
    }

    // MARK: - Command response blocks

    func testSimpleResponseBlock() {
        let events = parse("""
            %begin 1363006971 2 1
            0: ksh* (1 panes) [80x24] [layout b25f,80x24,0,0,2] @2 (active)
            %end 1363006971 2 1

            """)
        XCTAssertEqual(events, [
            .response(CommandResponse(
                time: 1363006971, number: 2, flags: 1,
                lines: ["0: ksh* (1 panes) [80x24] [layout b25f,80x24,0,0,2] @2 (active)"],
                isError: false)),
        ])
    }

    func testEmptyResponseBlock() {
        let events = parse("%begin 100 5 1\n%end 100 5 1\n")
        XCTAssertEqual(events, [
            .response(CommandResponse(time: 100, number: 5, flags: 1, lines: [], isError: false)),
        ])
    }

    func testErrorBlock() {
        let events = parse("%begin 100 7 1\nunknown command: frobnicate\n%error 100 7 1\n")
        XCTAssertEqual(events, [
            .response(CommandResponse(time: 100, number: 7, flags: 1,
                                      lines: ["unknown command: frobnicate"], isError: true)),
        ])
    }

    func testPercentLinesInsideBlockAreContent() {
        // Notifications never occur inside a block; any %-line there is plain content.
        let events = parse("%begin 100 1 1\n%output %0 not-a-notification\n%end 100 1 1\n")
        XCTAssertEqual(events, [
            .response(CommandResponse(time: 100, number: 1, flags: 1,
                                      lines: ["%output %0 not-a-notification"], isError: false)),
        ])
    }

    // MARK: - %output unescaping

    func testOutputUnescape() {
        // \040 space, \012 newline, \134 backslash, \033 ESC
        let events = parse(#"%output %0 hello\040world\012a\134b\033[31m"# + "\n")
        XCTAssertEqual(events, [
            .notification(.output(pane: "%0", bytes: Array("hello world\na\\b\u{1b}[31m".utf8))),
        ])
    }

    func testOutputUTF8Passthrough() {
        let events = parse("%output %3 你好🌍\n")
        XCTAssertEqual(events, [
            .notification(.output(pane: "%3", bytes: Array("你好🌍".utf8))),
        ])
    }

    func testOutputEmptyValue() {
        let events = parse("%output %0 \n")
        XCTAssertEqual(events, [
            .notification(.output(pane: "%0", bytes: [])),
        ])
    }

    func testExtendedOutput() {
        let events = parse("%extended-output %2 150 future stuff : hi\\040there\n")
        XCTAssertEqual(events, [
            .notification(.extendedOutput(pane: "%2", age: 150, bytes: Array("hi there".utf8))),
        ])
    }

    // MARK: - Notifications

    func testWindowNotifications() {
        let events = parse("""
            %window-add @4
            %window-renamed @4 my window name
            %window-pane-changed @4 %9
            %window-close @4

            """)
        XCTAssertEqual(events, [
            .notification(.windowAdd(window: "@4")),
            .notification(.windowRenamed(window: "@4", name: "my window name")),
            .notification(.windowPaneChanged(window: "@4", pane: "%9")),
            .notification(.windowClose(window: "@4")),
        ])
    }

    func testLayoutChange() {
        let events = parse("%layout-change @1 b25f,80x24,0,0,2 b25f,80x24,0,0,2 ,\n")
        XCTAssertEqual(events, [
            .notification(.layoutChange(window: "@1",
                                        layout: "b25f,80x24,0,0,2",
                                        visibleLayout: "b25f,80x24,0,0,2",
                                        flags: ",")),
        ])
    }

    func testSessionNotifications() {
        let events = parse("""
            %session-changed $0 my session
            %session-renamed renamed session
            %session-window-changed $0 @2
            %sessions-changed

            """)
        XCTAssertEqual(events, [
            .notification(.sessionChanged(session: "$0", name: "my session")),
            .notification(.sessionRenamed(name: "renamed session")),
            .notification(.sessionWindowChanged(session: "$0", window: "@2")),
            .notification(.sessionsChanged),
        ])
    }

    func testExitNotifications() {
        XCTAssertEqual(parse("%exit\n"), [.notification(.exit(reason: nil))])
        XCTAssertEqual(parse("%exit server exited\n"), [.notification(.exit(reason: "server exited"))])
    }

    func testClientDetached() {
        XCTAssertEqual(parse("%client-detached /dev/ttys001\n"),
                       [.notification(.clientDetached(client: "/dev/ttys001"))])
    }

    func testPauseContinue() {
        XCTAssertEqual(parse("%pause %1\n%continue %1\n"),
                       [.notification(.pause(pane: "%1")), .notification(.continue(pane: "%1"))])
    }

    func testUnknownNotificationIsPreserved() {
        XCTAssertEqual(parse("%future-thing a b c\n"),
                       [.notification(.unknown(name: "future-thing", rest: "a b c"))])
    }

    // MARK: - Stream robustness

    func testStrayLinesBeforeControlModeAreIgnored() {
        // Shell echo / prompt noise before `tmux -CC` takes over the PTY.
        let events = parse("""
            user@host:~$ tmux -CC attach
            some random noise

            %begin 100 1 1
            %end 100 1 1

            """)
        XCTAssertEqual(events, [
            .response(CommandResponse(time: 100, number: 1, flags: 1, lines: [], isError: false)),
        ])
    }

    func testCRLFTolerated() {
        // PTY ONLCR turns \n into \r\n on the wire.
        let events = parse("%begin 100 1 1\r\nok\r\n%end 100 1 1\r\n%output %0 hi\r\n")
        XCTAssertEqual(events, [
            .response(CommandResponse(time: 100, number: 1, flags: 1, lines: ["ok"], isError: false)),
            .notification(.output(pane: "%0", bytes: Array("hi".utf8))),
        ])
    }

    func testIncrementalByteByByte() {
        let text = """
            %begin 100 1 1
            line one
            %end 100 1 1
            %output %0 split\\040value
            %window-add @0
            %begin 100 2 1
            %error 100 2 1

            """
        var parser = ControlModeParser()
        var collected: [ControlModeEvent] = []
        for byte in Array(text.utf8) {
            collected.append(contentsOf: parser.feed([byte]))
        }
        XCTAssertEqual(collected, parse(text))
        XCTAssertEqual(collected.count, 4)
    }

    func testInterleavedResponsesAndNotifications() {
        let events = parse("""
            %begin 100 1 1
            %end 100 1 1
            %output %0 a
            %begin 100 2 1
            result line
            %end 100 2 1
            %sessions-changed
            %begin 100 3 1
            %error 100 3 1

            """)
        XCTAssertEqual(events.count, 5)
        XCTAssertEqual(events[1], .notification(.output(pane: "%0", bytes: Array("a".utf8))))
        XCTAssertEqual(events[3], .notification(.sessionsChanged))
    }

    func testUnterminatedLineIsBuffered() {
        var parser = ControlModeParser()
        XCTAssertTrue(parser.feed(Array("%output %0 par".utf8)).isEmpty)
        let events = parser.feed(Array("tial\n".utf8))
        XCTAssertEqual(events, [.notification(.output(pane: "%0", bytes: Array("partial".utf8)))])
    }

    func testRawEscInsideResponseBlockPreserved() {
        // capture-pane -e returns raw ESC bytes inside output blocks; they are
        // content, not DCS wrapper syntax.
        var bytes = Array("%begin 100 1 1\n".utf8)
        bytes.append(contentsOf: [0x1B, 0x5B, 0x31, 0x6D])  // ESC [ 1 m
        bytes.append(contentsOf: Array("bold\n".utf8))
        bytes.append(contentsOf: Array("%end 100 1 1\n".utf8))
        var parser = ControlModeParser()
        let events = parser.feed(bytes)
        XCTAssertEqual(events, [
            .response(CommandResponse(time: 100, number: 1, flags: 1,
                                      lines: ["\u{1b}[1mbold"], isError: false)),
        ])
    }
}