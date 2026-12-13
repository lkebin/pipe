import Foundation

/// One parsed event from a tmux control mode stream.
public enum ControlModeEvent: Equatable, Sendable {
    case response(CommandResponse)
    case notification(ControlNotification)
}

/// A `%begin … %end/%error` output block: the result of one command.
public struct CommandResponse: Equatable, Sendable {
    public let time: Int
    public let number: Int
    public let flags: Int
    public let lines: [String]
    public let isError: Bool

    public init(time: Int, number: Int, flags: Int, lines: [String], isError: Bool) {
        self.time = time
        self.number = number
        self.flags = flags
        self.lines = lines
        self.isError = isError
    }
}

/// Asynchronous notifications emitted by tmux outside output blocks.
public enum ControlNotification: Equatable, Sendable {
    case output(pane: String, bytes: [UInt8])
    case extendedOutput(pane: String, age: Int, bytes: [UInt8])
    case windowAdd(window: String)
    case windowClose(window: String)
    case windowRenamed(window: String, name: String)
    case windowPaneChanged(window: String, pane: String)
    case layoutChange(window: String, layout: String, visibleLayout: String, flags: String)
    case sessionChanged(session: String, name: String)
    case sessionRenamed(name: String)
    case sessionsChanged
    case sessionWindowChanged(session: String, window: String)
    case clientDetached(client: String)
    case clientSessionChanged(client: String, session: String, name: String)
    case paneModeChanged(pane: String)
    case message(String)
    case configError(String)
    case exit(reason: String?)
    case pause(pane: String)
    case `continue`(pane: String)
    case pasteBufferChanged(name: String)
    case pasteBufferDeleted(name: String)
    case unlinkedWindowAdd(window: String)
    case unlinkedWindowClose(window: String)
    case unlinkedWindowRenamed(window: String, name: String)
    case subscriptionChanged(name: String, value: String)
    case unknown(name: String, rest: String)
}

/// Incremental parser for the tmux control mode protocol (see tmux(1) CONTROL MODE).
///
/// Feed raw bytes from the PTY; complete lines are turned into events. Lines that
/// are not protocol syntax (shell echo before tmux starts, stray noise) are ignored.
/// `\r\n` line endings are tolerated because PTY output processing (ONLCR) adds `\r`.
public struct ControlModeParser {
    private var buffer: [UInt8] = []
    private var block: Block?
    private var dcs: DCSState = .none

    /// tmux 3.4+ wraps the control mode stream in `ESC P 1000 p … ESC \`
    /// (DCS passthrough) so it can traverse an outer tmux. Strip the wrapper.
    private enum DCSState { case none, esc, header, body, bodyEsc }

    private struct Block {
        let time: Int
        let number: Int
        let flags: Int
        var lines: [String] = []
    }

    public init() {}

    public mutating func feed(_ bytes: some Sequence<UInt8>) -> [ControlModeEvent] {
        var events: [ControlModeEvent] = []
        for byte in bytes {
            for byte in stripDCS(byte) {
                if byte == 0x0A {
                    var line = buffer
                    buffer.removeAll(keepingCapacity: true)
                    if line.last == 0x0D { line.removeLast() }
                    if let event = handleLine(String(decoding: line, as: UTF8.self)) {
                        events.append(event)
                    }
                } else {
                    buffer.append(byte)
                }
            }
        }
        return events
    }

    /// Swallow the DCS wrapper; return bytes that belong to the protocol stream.
    /// Raw ESC bytes inside output blocks (e.g. `capture-pane -e` results) must
    /// pass through: only `ESC P` opens the wrapper.
    private mutating func stripDCS(_ byte: UInt8) -> [UInt8] {
        switch dcs {
        case .none:
            if byte == 0x1B { dcs = .esc; return [] }
            return [byte]
        case .esc:
            if byte == 0x50 { dcs = .header; return [] }   // ESC P
            dcs = .none
            return [0x1B, byte]
        case .header:
            // DCS header ends at the first final byte (0x40–0x7E), here 'p'.
            if byte >= 0x40 && byte <= 0x7E { dcs = .body }
            return []
        case .body:
            if byte == 0x1B { dcs = .bodyEsc; return [] }
            if byte == 0x9C { dcs = .none; return [] }     // 8-bit ST
            return [byte]
        case .bodyEsc:
            if byte == 0x5C { dcs = .none; return [] }   // ESC \ = ST ends wrapper
            // Any other ESC inside the wrapper is content (e.g. capture-pane -e
            // SGR sequences); keep it and return to the body.
            dcs = .body
            return [0x1B, byte]
        }
    }

    // MARK: - Line handling

    private mutating func handleLine(_ line: String) -> ControlModeEvent? {
        if var current = block {
            // Inside an output block every line is content; notifications never
            // occur inside blocks, even lines that look like notifications.
            if line.hasPrefix("%end ") || line.hasPrefix("%error ") {
                block = nil
                return .response(CommandResponse(
                    time: current.time, number: current.number, flags: current.flags,
                    lines: current.lines, isError: line.hasPrefix("%error ")))
            }
            current.lines.append(line)
            block = current
            return nil
        }

        guard line.hasPrefix("%") else { return nil }  // stray pre-control-mode noise
        let body = line.dropFirst()
        guard let space = body.firstIndex(of: " ") else {
            return .notification(parseNotification(name: String(body), rest: ""))
        }
        let name = String(body[body.startIndex..<space])
        let rest = String(body[body.index(after: space)...])

        if name == "begin" {
            let args = rest.split(separator: " ").compactMap { Int($0) }
            if args.count == 3 {
                block = Block(time: args[0], number: args[1], flags: args[2])
            }
            return nil
        }
        return .notification(parseNotification(name: name, rest: rest))
    }

    // MARK: - Notifications

    private func parseNotification(name: String, rest: String) -> ControlNotification {
        switch name {
        case "output":
            let (pane, value) = splitFirst(rest)
            return .output(pane: pane, bytes: Self.unescape(value))
        case "extended-output":
            // %extended-output pane-id age [future args…] : value
            let tokens = rest.split(separator: " ")
            let pane = tokens.first.map(String.init) ?? ""
            let age = tokens.count > 1 ? Int(tokens[1]) ?? 0 : 0
            let value = rest.range(of: " : ").map { String(rest[$0.upperBound...]) } ?? ""
            return .extendedOutput(pane: pane, age: age, bytes: Self.unescape(value))
        case "window-add":
            return .windowAdd(window: rest)
        case "window-close":
            return .windowClose(window: rest)
        case "window-renamed":
            let (window, name) = splitFirst(rest)
            return .windowRenamed(window: window, name: name)
        case "window-pane-changed":
            let (window, pane) = splitFirst(rest)
            return .windowPaneChanged(window: window, pane: pane)
        case "layout-change":
            let tokens = rest.split(separator: " ", maxSplits: 3).map(String.init)
            return .layoutChange(
                window: tokens.first ?? "",
                layout: tokens.count > 1 ? tokens[1] : "",
                visibleLayout: tokens.count > 2 ? tokens[2] : "",
                flags: tokens.count > 3 ? tokens[3] : "")
        case "session-changed":
            let (session, name) = splitFirst(rest)
            return .sessionChanged(session: session, name: name)
        case "session-renamed":
            return .sessionRenamed(name: rest)
        case "sessions-changed":
            return .sessionsChanged
        case "session-window-changed":
            let (session, window) = splitFirst(rest)
            return .sessionWindowChanged(session: session, window: window)
        case "client-detached":
            return .clientDetached(client: rest)
        case "client-session-changed":
            let tokens = rest.split(separator: " ", maxSplits: 2).map(String.init)
            return .clientSessionChanged(
                client: tokens.first ?? "",
                session: tokens.count > 1 ? tokens[1] : "",
                name: tokens.count > 2 ? tokens[2] : "")
        case "pane-mode-changed":
            return .paneModeChanged(pane: rest)
        case "message":
            return .message(rest)
        case "config-error":
            return .configError(rest)
        case "exit":
            return .exit(reason: rest.isEmpty ? nil : rest)
        case "pause":
            return .pause(pane: rest)
        case "continue":
            return .continue(pane: rest)
        case "paste-buffer-changed":
            return .pasteBufferChanged(name: rest)
        case "paste-buffer-deleted":
            return .pasteBufferDeleted(name: rest)
        case "unlinked-window-add":
            return .unlinkedWindowAdd(window: rest)
        case "unlinked-window-close":
            return .unlinkedWindowClose(window: rest)
        case "unlinked-window-renamed":
            let (window, name) = splitFirst(rest)
            return .unlinkedWindowRenamed(window: window, name: name)
        case "subscription-changed":
            let (name, _) = splitFirst(rest)
            let value = rest.range(of: " : ").map { String(rest[$0.upperBound...]) } ?? ""
            return .subscriptionChanged(name: name, value: value)
        default:
            return .unknown(name: name, rest: rest)
        }
    }

    /// Split "token remainder" preserving spaces in the remainder.
    private func splitFirst(_ s: String) -> (String, String) {
        guard let space = s.firstIndex(of: " ") else { return (s, "") }
        return (String(s[s.startIndex..<space]), String(s[s.index(after: space)...]))
    }

    /// tmux escapes non-printable characters and backslash as octal `\xxx`.
    /// Printable UTF-8 passes through unchanged.
    static func unescape(_ s: String) -> [UInt8] {
        let src = Array(s.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(src.count)
        var i = 0
        while i < src.count {
            if src[i] == 0x5C, i + 3 < src.count,
               isOctal(src[i + 1]), isOctal(src[i + 2]), isOctal(src[i + 3]) {
                let value = (src[i + 1] - 48) * 64 + (src[i + 2] - 48) * 8 + (src[i + 3] - 48)
                out.append(UInt8(value))
                i += 4
            } else {
                out.append(src[i])
                i += 1
            }
        }
        return out
    }

    private static func isOctal(_ b: UInt8) -> Bool { b >= 48 && b <= 55 }
}