import Foundation

/// One pane's rectangle within a tmux window, in character cells.
public struct PaneLayout: Equatable, Sendable {
    public let paneID: String   // "%N"
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(paneID: String, x: Int, y: Int, width: Int, height: Int) {
        self.paneID = paneID
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// Parser for tmux layout strings (tmux(1) window_layout / %layout-change).
///
/// Grammar: `[checksum,] WxH,x,y ( "," pane-id | "{" nodes "}" | "[" nodes "]" )`
/// where `{…}` is a horizontal split (left→right), `[…]` a vertical split
/// (top→bottom), and nodes are comma-separated. Leaf coordinates are absolute
/// within the window, so groups only carry structure.
public enum TmuxLayout {

    public static func panes(_ layout: String) -> [PaneLayout] {
        var chars = Array(layout)
        // Strip the leading 4-hex-digit checksum when present.
        if chars.count > 5, chars[4] == ",",
           chars[0..<4].allSatisfy({ $0.isHexDigit && !$0.isUppercase }) {
            chars.removeFirst(5)
        }
        var scanner = Scanner(chars: chars)
        guard let result = try? parseNode(&scanner), scanner.atEnd else { return [] }
        return result
    }

    private struct Scanner {
        let chars: [Character]
        var i = 0
        var atEnd: Bool { i >= chars.count }
        func peek() -> Character? { atEnd ? nil : chars[i] }

        mutating func expect(_ c: Character) throws {
            guard peek() == c else { throw ParseError.unexpected }
            i += 1
        }

        mutating func readInt() throws -> Int {
            var value = 0
            var digits = 0
            while let c = peek(), c.isNumber, c.isASCII {
                value = value * 10 + Int(String(c))!
                digits += 1
                i += 1
            }
            guard digits > 0 else { throw ParseError.unexpected }
            return value
        }
    }

    private enum ParseError: Error { case unexpected }

    private static func parseNode(_ sc: inout Scanner) throws -> [PaneLayout] {
        let width = try sc.readInt()
        try sc.expect("x")
        let height = try sc.readInt()
        try sc.expect(",")
        let x = try sc.readInt()
        try sc.expect(",")
        let y = try sc.readInt()

        switch sc.peek() {
        case "{", "[":
            let close: Character = sc.peek() == "{" ? "}" : "]"
            sc.i += 1
            var result: [PaneLayout] = []
            while true {
                result += try parseNode(&sc)
                if sc.peek() == close {
                    sc.i += 1
                    break
                }
                try sc.expect(",")
            }
            return result
        case ",":
            sc.i += 1
            let paneNumber = try sc.readInt()
            return [PaneLayout(paneID: "%\(paneNumber)", x: x, y: y, width: width, height: height)]
        default:
            throw ParseError.unexpected
        }
    }
}