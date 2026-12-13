import CoreText
import MuxTerminal
import UIKit

/// CoreText renderer + UIKit input for one VTerminal (one tmux pane).
/// M1.5 scope: viewport rendering, software/hardware keyboard input, resize.
/// Scrollback scrolling, selection and accessory key bar arrive later.
final class GhosttyTerminalView: UIView, UIKeyInput {
    let terminal: VTerminal

    /// User input and terminal pty replies; both go back to the pane.
    var onInput: (([UInt8]) -> Void)?
    /// Viewport size changed (cols, rows); host reports it to tmux.
    /// nil for panes inside a window container (window-level resize is separate).
    var onResize: ((Int, Int) -> Void)?
    /// Tap to focus this pane.
    var onTap: (() -> Void)?

    /// Shared cell metrics so window containers can position panes consistently.
    static let cellWidth: CGFloat = {
        let ct = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular) as CTFont
        var glyph = CTFontGetGlyphWithName(ct, "M" as CFString)
        var advance = CGSize.zero
        CTFontGetAdvancesForGlyphs(ct, .horizontal, &glyph, &advance, 1)
        return advance.width > 0 ? advance.width : 8
    }()
    static let cellHeight: CGFloat = {
        let ct = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular) as CTFont
        return ceil(CTFontGetAscent(ct) + CTFontGetDescent(ct) + CTFontGetLeading(ct))
    }()

    private let font = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    private lazy var boldFont = UIFont.monospacedSystemFont(ofSize: 14, weight: .bold)
    private lazy var italicFont = UIFont(descriptor: font.fontDescriptor.withSymbolicTraits(.traitItalic) ?? font.fontDescriptor, size: 14)
    private lazy var boldItalicFont = UIFont(descriptor: boldFont.fontDescriptor.withSymbolicTraits(.traitItalic) ?? boldFont.fontDescriptor, size: 14)

    private var cellWidth: CGFloat = 8
    private var cellHeight: CGFloat = 16
    private var ascent: CGFloat = 12
    private var lastCols = 0
    private var lastRows = 0

    init(terminal: VTerminal) {
        self.terminal = terminal
        super.init(frame: .zero)
        backgroundColor = .black
        isOpaque = true
        contentMode = .redraw
        computeMetrics()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        becomeFirstResponder()
        onTap?()
    }

    override var canBecomeFirstResponder: Bool { true }

    /// Redraw from the (model-owned, continuously fed) terminal.
    func redraw() {
        setNeedsDisplay()
    }

    // MARK: - Metrics & layout

    private func computeMetrics() {
        cellWidth = Self.cellWidth
        cellHeight = Self.cellHeight
        let ct = font as CTFont
        ascent = ceil(CTFontGetAscent(ct))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        setNeedsDisplay()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        setNeedsDisplay()
        if window != nil {
            startRedrawTimer()
        } else {
            stopRedrawTimer()
        }
    }

    /// Periodic redraw while visible: guarantees fed content appears promptly
    /// regardless of redraw-trigger races during fast pane switching.
    private var redrawTimer: Timer?
    private func startRedrawTimer() {
        guard redrawTimer == nil else { return }
        redrawTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            self?.setNeedsDisplay()
        }
    }
    private func stopRedrawTimer() {
        redrawTimer?.invalidate()
        redrawTimer = nil
    }

    /// Size the terminal to the pane's EXACT tmux cell dimensions (from the
    /// layout), so cursor positioning matches tmux and content never offsets.
    func applyPaneSize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        if cols != lastCols || rows != lastRows {
            lastCols = cols
            lastRows = rows
            terminal.resize(cols: cols, rows: rows,
                            cellWidthPx: Int(cellWidth), cellHeightPx: Int(cellHeight))
        }
        setNeedsDisplay()
    }

    // MARK: - Drawing

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let frame = terminal.frame()

        ctx.setFillColor(color(frame.background).cgColor)
        ctx.fill(bounds)

        // Pass 1: cell backgrounds (top-left origin).
        for (y, row) in frame.rows.enumerated() {
            var x = 0
            while x < row.count {
                let cell = row[x]
                if let bg = cell.bg, cell.width > 0 {
                    let effective = cell.inverse ? cell.fg : bg
                    ctx.setFillColor(color(effective).cgColor)
                    ctx.fill(CGRect(x: CGFloat(x) * cellWidth, y: CGFloat(y) * cellHeight,
                                    width: CGFloat(cell.width) * cellWidth, height: cellHeight))
                }
                x += max(1, cell.width)
            }
        }

        // Pass 2: text runs (CoreText wants bottom-left origin).
        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        for (y, row) in frame.rows.enumerated() {
            drawRow(row, y: y, frame: frame, ctx: ctx)
        }
        ctx.restoreGState()

        // Cursor: translucent block over the cell.
        if let cursor = frame.cursor {
            let rect = CGRect(x: CGFloat(cursor.x) * cellWidth, y: CGFloat(cursor.y) * cellHeight,
                              width: cellWidth, height: cellHeight)
            ctx.setFillColor(color(frame.foreground).withAlphaComponent(0.6).cgColor)
            ctx.fill(rect)
        }
    }

    private func drawRow(_ row: [TerminalCell], y: Int, frame: TerminalFrame, ctx: CGContext) {
        var runStart = 0
        var x = 0
        while x < row.count {
            // Group consecutive cells with identical rendering attributes.
            var runEnd = x
            var text = ""
            let first = row[x]
            while runEnd < row.count {
                let cell = row[runEnd]
                if cell.width == 0 { runEnd += 1; continue }  // spacer tail
                if runEnd > x && !sameStyle(cell, first) { break }
                text += cell.text.isEmpty ? " " : cell.text
                runEnd += 1
            }
            if !text.isEmpty {
                let fg = first.inverse ? (first.bg ?? frame.background) : first.fg
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: fontFor(first),
                    .foregroundColor: color(fg),
                ]
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
                ctx.textPosition = CGPoint(x: CGFloat(runStart) * cellWidth,
                                           y: bounds.height - CGFloat(y) * cellHeight - ascent)
                CTLineDraw(line, ctx)
            }
            x = runEnd
            runStart = runEnd
        }
    }

    private func sameStyle(_ a: TerminalCell, _ b: TerminalCell) -> Bool {
        a.fg == b.fg && a.bg == b.bg && a.bold == b.bold && a.italic == b.italic
            && a.underline == b.underline && a.inverse == b.inverse
    }

    private func fontFor(_ cell: TerminalCell) -> UIFont {
        switch (cell.bold, cell.italic) {
        case (true, true): return boldItalicFont
        case (true, false): return boldFont
        case (false, true): return italicFont
        default: return font
        }
    }

    private func color(_ rgb: RGB) -> UIColor {
        UIColor(red: CGFloat(rgb.r) / 255, green: CGFloat(rgb.g) / 255, blue: CGFloat(rgb.b) / 255, alpha: 1)
    }

    // MARK: - Software keyboard (UIKeyInput)

    private lazy var accessory: KeyAccessoryView = {
        let bar = KeyAccessoryView(frame: CGRect(x: 0, y: 0, width: bounds.width, height: 44))
        bar.terminalEncoder = { [weak self] key, mods in self?.terminal.encodeKey(key, modifiers: mods) ?? [] }
        bar.onKey = { [weak self] bytes in self?.onInput?(bytes) }
        bar.onModifiersChanged = { [weak self] mods in self?.accessoryModifiers = mods }
        return bar
    }()
    private var accessoryModifiers: KeyModifiers = []

    override var inputAccessoryView: UIView? { accessory }

    var hasText: Bool { true }

    func insertText(_ text: String) {
        var mapped = text.replacingOccurrences(of: "\n", with: "\r")
        // Apply sticky Ctrl/Alt from the accessory bar.
        if accessoryModifiers.contains(.ctrl), let scalar = mapped.unicodeScalars.first,
           mapped.count == 1, scalar.value >= 0x40, scalar.value <= 0x7e {
            onInput?([UInt8(scalar.value & 0x1f)])
            accessory.clearSticky()
            return
        }
        if accessoryModifiers.contains(.alt) {
            mapped = "\u{1b}" + mapped
            accessory.clearSticky()
        }
        onInput?(terminal.encodeText(mapped))
    }

    func deleteBackward() {
        onInput?([0x7f])
    }

    // MARK: - Hardware keyboard

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            let mods = key.modifierFlags
            if let special = specialKey(key.keyCode) {
                var modifiers: KeyModifiers = []
                if mods.contains(.control) { modifiers.insert(.ctrl) }
                if mods.contains(.alternate) { modifiers.insert(.alt) }
                if mods.contains(.shift) { modifiers.insert(.shift) }
                if mods.contains(.command) { modifiers.insert(.superKey) }
                onInput?(terminal.encodeKey(special, modifiers: modifiers))
                handled = true
            } else if mods.contains(.control),
                      let letter = key.charactersIgnoringModifiers.uppercased().first,
                      letter.isASCII, letter >= "A", letter <= "Z" {
                // Traditional control-byte mapping for Ctrl+letter.
                let byte = UInt8(letter.asciiValue! & 0x1f)
                onInput?([byte])
                handled = true
            } else if !key.charactersIgnoringModifiers.isEmpty,
                      !mods.contains(.control), !mods.contains(.command) {
                onInput?(terminal.encodeText(key.charactersIgnoringModifiers))
                handled = true
            }
        }
        if !handled { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesEnded(presses, with: event)
    }

    private func specialKey(_ code: UIKeyboardHIDUsage) -> TerminalSpecialKey? {
        switch code {
        case .keyboardUpArrow: return .arrowUp
        case .keyboardDownArrow: return .arrowDown
        case .keyboardLeftArrow: return .arrowLeft
        case .keyboardRightArrow: return .arrowRight
        case .keyboardHome: return .home
        case .keyboardEnd: return .end
        case .keyboardPageUp: return .pageUp
        case .keyboardPageDown: return .pageDown
        case .keyboardDeleteForward: return .delete
        case .keyboardEscape: return .escape
        case .keyboardReturnOrEnter: return .enter
        case .keyboardTab: return .tab
        case .keyboardDeleteOrBackspace: return .backspace
        default: return nil
        }
    }
}