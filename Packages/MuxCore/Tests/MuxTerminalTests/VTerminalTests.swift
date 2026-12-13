import XCTest
@testable import MuxTerminal

final class VTerminalTests: XCTestCase {

    private func makeTerminal(cols: Int = 20, rows: Int = 5) throws -> VTerminal {
        try VTerminal(cols: cols, rows: rows)
    }

    func testPlainTextAppearsInFrame() throws {
        let term = try makeTerminal()
        term.feed(Array("hello".utf8))
        let frame = term.frame()
        XCTAssertEqual(frame.cols, 20)
        XCTAssertEqual(frame.rowCount, 5)
        XCTAssertEqual(frame.rows[0].prefix(5).map(\.text).joined(), "hello")
        XCTAssertTrue(frame.changedRows.contains(0))
    }

    func testColorsResolved() throws {
        let term = try makeTerminal()
        term.feed(Array("\u{1b}[31mred\u{1b}[0m".utf8))
        let frame = term.frame()
        let cell = frame.rows[0][0]
        XCTAssertEqual(cell.text, "r")
        XCTAssertEqual(cell.fg, RGB(r: 204, g: 102, b: 102))  // Ghostty default palette red (#cc6666)
    }

    func testTrueColorAndBold() throws {
        let term = try makeTerminal()
        term.feed(Array("\u{1b}[1;38;2;255;128;0mx".utf8))
        let cell = term.frame().rows[0][0]
        XCTAssertEqual(cell.fg, RGB(r: 255, g: 128, b: 0))
        XCTAssertTrue(cell.bold)
    }

    func testWideCharAndSpacer() throws {
        let term = try makeTerminal()
        term.feed(Array("你a".utf8))
        let row = term.frame().rows[0]
        XCTAssertEqual(row[0].text, "你")
        XCTAssertEqual(row[0].width, 2)
        XCTAssertEqual(row[1].width, 0)          // spacer tail
        XCTAssertEqual(row[1].text, "")
        XCTAssertEqual(row[2].text, "a")
        XCTAssertEqual(row[2].width, 1)
    }

    func testCursorVisibleAfterWrite() throws {
        let term = try makeTerminal()
        term.feed(Array("ab".utf8))
        let cursor = term.frame().cursor
        XCTAssertEqual(cursor?.x, 2)
        XCTAssertEqual(cursor?.y, 0)
    }

    func testDirtyRowsIncremental() throws {
        let term = try makeTerminal()
        term.feed(Array("line1\r\nline2".utf8))
        _ = term.frame()
        term.feed(Array("\u{1b}[2;1HXY".utf8))   // overwrite row 2 only
        let frame = term.frame()
        XCTAssertFalse(frame.fullRedraw)
        XCTAssertEqual(frame.changedRows, [1])
        XCTAssertEqual(frame.rows[1].prefix(2).map(\.text).joined(), "XY")
        XCTAssertEqual(frame.rows[0].prefix(5).map(\.text).joined(), "line1")
    }

    func testResize() throws {
        let term = try makeTerminal(cols: 20, rows: 5)
        term.feed(Array("hello".utf8))
        _ = term.frame()
        term.resize(cols: 10, rows: 3, cellWidthPx: 8, cellHeightPx: 16)
        let frame = term.frame()
        XCTAssertEqual(frame.cols, 10)
        XCTAssertEqual(frame.rowCount, 3)
        XCTAssertTrue(frame.fullRedraw)
    }

    func testKeyEncodingNormalMode() throws {
        let term = try makeTerminal()
        XCTAssertEqual(term.encodeKey(.arrowUp), Array("\u{1b}[A".utf8))
        XCTAssertEqual(term.encodeKey(.enter), Array("\r".utf8))
        XCTAssertEqual(term.encodeKey(.backspace), [0x7f])
        XCTAssertEqual(term.encodeKey(.escape), [0x1b])
        XCTAssertEqual(term.encodeKey(.tab), [0x09])
    }

    func testKeyEncodingApplicationMode() throws {
        let term = try makeTerminal()
        term.feed(Array("\u{1b}[?1h".utf8))       // DECCKM: application cursor keys
        XCTAssertEqual(term.encodeKey(.arrowUp), Array("\u{1b}OA".utf8))
    }

    func testCtrlModifier() throws {
        let term = try makeTerminal()
        // Modified keys use the xterm modifyOtherKeys convention: CSI 27;5;13~
        XCTAssertEqual(term.encodeKey(.enter, modifiers: .ctrl), Array("\u{1b}[27;5;13~".utf8))
    }

    func testWritePtyCallback() throws {
        let term = try makeTerminal()
        var replies: [[UInt8]] = []
        term.onWritePty = { bytes in replies.append(bytes) }
        term.feed(Array("\u{1b}[6n".utf8))         // cursor position report
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies[0], Array("\u{1b}[1;1R".utf8))
    }

    func testBellCallback() throws {
        let term = try makeTerminal()
        var bells = 0
        term.onBell = { bells += 1 }
        term.feed([0x07])
        XCTAssertEqual(bells, 1)
    }

    func testScrollbackViewportFollows() throws {
        let term = try makeTerminal(cols: 10, rows: 3)
        term.feed(Array("a\r\nb\r\nc\r\nd\r\ne".utf8))
        let frame = term.frame()
        XCTAssertEqual(frame.rows[0].prefix(1).map(\.text).joined(), "c")
        XCTAssertEqual(frame.rows[2].prefix(1).map(\.text).joined(), "e")
    }
}