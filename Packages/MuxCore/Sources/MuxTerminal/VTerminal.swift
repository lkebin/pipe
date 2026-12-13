import GhosttyVt
import Foundation

/// RGB color resolved by libghostty-vt (palette indices already flattened).
public struct RGB: Equatable, Sendable {
    public let r: UInt8, g: UInt8, b: UInt8
    public init(r: UInt8, g: UInt8, b: UInt8) { self.r = r; self.g = g; self.b = b }
}

/// One grid cell's render data.
public struct TerminalCell: Equatable, Sendable {
    /// Grapheme cluster text; empty for blank cells.
    public let text: String
    public let fg: RGB
    /// nil means "use the terminal default background".
    public let bg: RGB?
    public let bold: Bool
    public let italic: Bool
    public let underline: Bool
    public let inverse: Bool
    /// 1 = narrow, 2 = wide (CJK/emoji), 0 = spacer tail after a wide cell.
    public let width: Int
}

public enum CursorStyle: Sendable { case block, bar, underline, hollow }

public struct TerminalCursor: Equatable, Sendable {
    public let x: Int
    public let y: Int
    public let style: CursorStyle
}

/// A render snapshot. `rows` is the full viewport grid (cached across updates);
/// `changedRows` marks which rows changed since the previous frame.
public struct TerminalFrame: Sendable {
    public let cols: Int
    public let rowCount: Int
    public let background: RGB
    public let foreground: RGB
    public let cursor: TerminalCursor?
    public let rows: [[TerminalCell]]
    public let changedRows: Set<Int>
    public let fullRedraw: Bool
}

/// Special keys understood by the key encoder. Plain text goes through
/// `encodeText` (UTF-8) instead.
public enum TerminalSpecialKey: Sendable {
    case arrowUp, arrowDown, arrowLeft, arrowRight
    case home, end, pageUp, pageDown
    case delete, escape, enter, tab, backspace
}

public struct KeyModifiers: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let shift = KeyModifiers(rawValue: 1 << 0)
    public static let ctrl = KeyModifiers(rawValue: 1 << 1)
    public static let alt = KeyModifiers(rawValue: 1 << 2)
    public static let superKey = KeyModifiers(rawValue: 1 << 3)
}

public enum VTerminalError: Error {
    case creationFailed
    case invalidSize
}

/// Thin Swift wrapper over the official libghostty-vt C ABI (stable since 1.0).
/// One instance per tmux pane. Thread-safe: feed may come from a transport
/// loop while frame() is called on the main thread.
///
/// `onWritePty` fires synchronously during `feed` when the emulated program
/// asks the terminal for a reply (device attributes, cursor position, …);
/// the host must send those bytes back to the pane. It must not call back
/// into this instance.
public final class VTerminal: @unchecked Sendable {
    private var terminal: GhosttyTerminal?
    private var renderState: GhosttyRenderState?
    private var rowIterator: GhosttyRenderStateRowIterator?
    private var rowCells: GhosttyRenderStateRowCells?
    private var encoder: GhosttyKeyEncoder?
    private let lock = NSLock()
    private var cachedRows: [[TerminalCell]]
    private var cols: Int
    private var rowCount: Int

    public var onWritePty: (@Sendable ([UInt8]) -> Void)?
    public var onBell: (@Sendable () -> Void)?

    public init(cols: Int, rows: Int) throws {
        guard cols > 0, rows > 0, cols <= Int(UInt16.max), rows <= Int(UInt16.max) else {
            throw VTerminalError.invalidSize
        }
        self.cols = cols
        self.rowCount = rows
        self.cachedRows = Array(repeating: [], count: rows)

        var handle: GhosttyTerminal?
        guard ghostty_terminal_new(nil, &handle, UInt16(cols), UInt16(rows)) == GHOSTTY_SUCCESS,
              let handle else { throw VTerminalError.creationFailed }
        terminal = handle

        var state: GhosttyRenderState?
        guard ghostty_render_state_new(nil, &state) == GHOSTTY_SUCCESS, let state else {
            throw VTerminalError.creationFailed
        }
        renderState = state

        var iterator: GhosttyRenderStateRowIterator?
        guard ghostty_render_state_row_iterator_new(nil, &iterator) == GHOSTTY_SUCCESS, let iterator else {
            throw VTerminalError.creationFailed
        }
        rowIterator = iterator

        var cells: GhosttyRenderStateRowCells?
        guard ghostty_render_state_row_cells_new(nil, &cells) == GHOSTTY_SUCCESS, let cells else {
            throw VTerminalError.creationFailed
        }
        rowCells = cells

        var enc: GhosttyKeyEncoder?
        guard ghostty_key_encoder_new(nil, &enc) == GHOSTTY_SUCCESS, let enc else {
            throw VTerminalError.creationFailed
        }
        encoder = enc

        // Effects: route pty replies and bell back to the host.
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_USERDATA,
                             Unmanaged.passUnretained(self).toOpaque())
        let writePty: GhosttyTerminalWritePtyFn = { _, userdata, data, len in
            guard let userdata, let data, len > 0 else { return }
            let me = Unmanaged<VTerminal>.fromOpaque(userdata).takeUnretainedValue()
            me.onWritePty?(Array(UnsafeBufferPointer(start: data, count: len)))
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_WRITE_PTY,
                             unsafeBitCast(writePty, to: UnsafeRawPointer.self))
        let bell: GhosttyTerminalBellFn = { _, userdata in
            guard let userdata else { return }
            let me = Unmanaged<VTerminal>.fromOpaque(userdata).takeUnretainedValue()
            me.onBell?()
        }
        ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_BELL,
                             unsafeBitCast(bell, to: UnsafeRawPointer.self))
    }

    deinit {
        if let encoder { ghostty_key_encoder_free(encoder) }
        if let rowCells { ghostty_render_state_row_cells_free(rowCells) }
        if let rowIterator { ghostty_render_state_row_iterator_free(rowIterator) }
        if let renderState { ghostty_render_state_free(renderState) }
        if let terminal { ghostty_terminal_free(terminal) }
    }

    /// Feed raw pane output bytes.
    public func feed(_ bytes: [UInt8]) {
        lock.lock(); defer { lock.unlock() }
        bytes.withUnsafeBufferPointer { buf in
            ghostty_terminal_vt_write(terminal, buf.baseAddress, buf.count)
        }
    }

    public func resize(cols: Int, rows: Int, cellWidthPx: Int, cellHeightPx: Int) {
        guard cols > 0, rows > 0, cols <= Int(UInt16.max), rows <= Int(UInt16.max) else { return }
        lock.lock(); defer { lock.unlock() }
        ghostty_terminal_resize(terminal, UInt16(cols), UInt16(rows),
                                UInt32(cellWidthPx), UInt32(cellHeightPx))
        self.cols = cols
        self.rowCount = rows
        cachedRows = Array(repeating: [], count: rows)
        // Resize dirties the whole terminal; the next frame() reads every row.
    }

    /// Snapshot the viewport. Only dirty rows are re-read from the C library;
    /// clean rows come from the cache.
    public func frame() -> TerminalFrame {
        lock.lock(); defer { lock.unlock() }
        ghostty_render_state_update(renderState, terminal)

        var dirty = GHOSTTY_RENDER_STATE_DIRTY_FALSE
        ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty)
        let full = dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL

        var colors = GhosttyRenderStateColors()
        colors.size = MemoryLayout<GhosttyRenderStateColors>.size
        ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors)
        let background = RGB(colors.background)
        let foreground = RGB(colors.foreground)

        var cursorRaw = GhosttyRenderStateCursor()
        cursorRaw.size = MemoryLayout<GhosttyRenderStateCursor>.size
        ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursorRaw)
        let cursor: TerminalCursor? = (cursorRaw.visible && cursorRaw.viewport_has_value)
            ? TerminalCursor(x: Int(cursorRaw.viewport_x), y: Int(cursorRaw.viewport_y),
                             style: CursorStyle(cursorRaw.visual_style))
            : nil

        var changed = Set<Int>()
        if dirty != GHOSTTY_RENDER_STATE_DIRTY_FALSE {
            ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &rowIterator)
            var y: UInt16 = 0
            while ghostty_render_state_row_iterator_next_dirty(rowIterator, &y) {
                let row = readRow(foreground: foreground)
                let index = Int(y)
                if index < cachedRows.count {
                    cachedRows[index] = row
                    changed.insert(index)
                }
            }
        }
        ghostty_render_state_clean(renderState)

        return TerminalFrame(cols: cols, rowCount: rowCount,
                             background: background, foreground: foreground,
                             cursor: cursor, rows: cachedRows,
                             changedRows: changed, fullRedraw: full)
    }

    /// Encode a special key (arrows, enter, …) with modifiers, honoring the
    /// terminal's current modes (application cursor keys, kitty protocol, …).
    public func encodeKey(_ key: TerminalSpecialKey, modifiers: KeyModifiers = []) -> [UInt8] {
        lock.lock(); defer { lock.unlock() }
        ghostty_key_encoder_set_from_terminal(encoder, terminal)
        var event: GhosttyKeyEvent?
        guard ghostty_key_event_new(nil, &event) == GHOSTTY_SUCCESS, let event else { return [] }
        defer { ghostty_key_event_free(event) }
        ghostty_key_event_set_action(event, GHOSTTY_KEY_ACTION_PRESS)
        ghostty_key_event_set_key(event, key.ghosttyKey)
        ghostty_key_event_set_mods(event, GhosttyMods(modifiers.rawValue))
        var buf = [UInt8](repeating: 0, count: 64)
        var written = 0
        let result = ghostty_key_encoder_encode(encoder, event, &buf, buf.count, &written)
        guard result == GHOSTTY_SUCCESS else { return [] }
        return Array(buf.prefix(written))
    }

    /// Plain text input (software keyboard, paste): UTF-8 bytes.
    public func encodeText(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    // MARK: - Row extraction

    private func readRow(foreground: RGB) -> [TerminalCell] {
        ghostty_render_state_row_get(rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &rowCells)
        var cells: [TerminalCell] = []
        cells.reserveCapacity(cols)
        var utf8Buf = [UInt8](repeating: 0, count: 64)
        while ghostty_render_state_row_cells_next(rowCells) {
            var raw: GhosttyCell = 0
            ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw)
            var wide = GHOSTTY_CELL_WIDE_NARROW
            ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide)
            let width = wide == GHOSTTY_CELL_WIDE_WIDE ? 2 : (wide == GHOSTTY_CELL_WIDE_NARROW ? 1 : 0)

            var style = GhosttyStyle()
            ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style)
            let flags = style.flags
            // GhosttyStyleFlags bits (style.h): bold 1<<0, italic 1<<1, inverse 1<<4;
            // underline style lives in bits 8...10 (0 = none). The C macros are cast
            // expressions and are not imported by Swift.
            let bold = flags & (1 << 0) != 0
            let italic = flags & (1 << 1) != 0
            let inverse = flags & (1 << 4) != 0
            let underline = (flags & (0x7 << 8)) != 0

            var fgRaw = GhosttyColorRgb()
            let hasFg = ghostty_render_state_row_cells_get(
                rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &fgRaw) == GHOSTTY_SUCCESS
            var bgRaw = GhosttyColorRgb()
            let hasBg = ghostty_render_state_row_cells_get(
                rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &bgRaw) == GHOSTTY_SUCCESS

            var text = ""
            if width > 0 {
                var buffer = GhosttyBuffer()
                utf8Buf.withUnsafeMutableBufferPointer { buf in
                    buffer.ptr = buf.baseAddress
                    buffer.cap = buf.count
                    buffer.len = 0
                    let result = ghostty_render_state_row_cells_get(
                        rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &buffer)
                    if result == GHOSTTY_SUCCESS, buffer.len > 0 {
                        text = String(decoding: buf.prefix(buffer.len), as: UTF8.self)
                    } else if result == GHOSTTY_OUT_OF_SPACE {
                        var big = [UInt8](repeating: 0, count: buffer.len)
                        big.withUnsafeMutableBufferPointer { bigBuf in
                            buffer.ptr = bigBuf.baseAddress
                            buffer.cap = bigBuf.count
                            buffer.len = 0
                            if ghostty_render_state_row_cells_get(
                                rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &buffer) == GHOSTTY_SUCCESS {
                                text = String(decoding: bigBuf.prefix(buffer.len), as: UTF8.self)
                            }
                        }
                    }
                }
            }

            cells.append(TerminalCell(
                text: text,
                fg: hasFg ? RGB(fgRaw) : foreground,
                bg: hasBg ? RGB(bgRaw) : nil,
                bold: bold, italic: italic, underline: underline, inverse: inverse,
                width: width))
        }
        return cells
    }
}

// MARK: - C bridging helpers

private extension RGB {
    init(_ c: GhosttyColorRgb) { self.init(r: c.r, g: c.g, b: c.b) }
}

private extension CursorStyle {
    init(_ style: GhosttyCursorStyle) {
        switch style {
        case GHOSTTY_CURSOR_STYLE_BAR: self = .bar
        case GHOSTTY_CURSOR_STYLE_UNDERLINE: self = .underline
        case GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW: self = .hollow
        default: self = .block
        }
    }
}

private extension TerminalSpecialKey {
    var ghosttyKey: GhosttyKey {
        switch self {
        case .arrowUp: return GHOSTTY_KEY_ARROW_UP
        case .arrowDown: return GHOSTTY_KEY_ARROW_DOWN
        case .arrowLeft: return GHOSTTY_KEY_ARROW_LEFT
        case .arrowRight: return GHOSTTY_KEY_ARROW_RIGHT
        case .home: return GHOSTTY_KEY_HOME
        case .end: return GHOSTTY_KEY_END
        case .pageUp: return GHOSTTY_KEY_PAGE_UP
        case .pageDown: return GHOSTTY_KEY_PAGE_DOWN
        case .delete: return GHOSTTY_KEY_DELETE
        case .escape: return GHOSTTY_KEY_ESCAPE
        case .enter: return GHOSTTY_KEY_ENTER
        case .tab: return GHOSTTY_KEY_TAB
        case .backspace: return GHOSTTY_KEY_BACKSPACE
        }
    }
}