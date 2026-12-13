import MuxCore
import MuxTerminal
import SwiftUI
import UIKit

/// Positions one GhosttyTerminalView per tmux pane using tmux's layout
/// (in cells × shared cell metrics). Reports window-level size changes.
final class PaneContainerView: UIView {
    struct PaneSpec {
        let id: String
        let layout: PaneLayout
    }

    var paneSpecs: [PaneSpec] = [] { didSet { reconcile() } }
    var focusedPaneID: String? { didSet { updateBorders() } }
    var onWindowResize: ((Int, Int) -> Void)?
    var onPaneTap: ((String) -> Void)?
    var onPaneInput: ((String, [UInt8]) -> Void)?
    var onSwipe: ((Int) -> Void)?
    var terminalProvider: ((String) -> VTerminal?)?
    var registerRedraw: ((String, @escaping () -> Void) -> Void)?
    var unregisterRedraw: ((String) -> Void)?

    private var paneViews: [String: GhosttyTerminalView] = [:]
    private var lastCols = 0
    private var lastRows = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        let left = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
        left.direction = .left
        left.cancelsTouchesInView = false
        let right = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
        right.direction = .right
        right.cancelsTouchesInView = false
        addGestureRecognizer(left)
        addGestureRecognizer(right)
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    @objc private func swiped(_ g: UISwipeGestureRecognizer) {
        onSwipe?(g.direction == .left ? 1 : -1)
    }

    private func reconcile() {
        let ids = Set(paneSpecs.map(\.id))
        for (id, view) in paneViews where !ids.contains(id) {
            unregisterRedraw?(id)
            view.removeFromSuperview()
            paneViews[id] = nil
        }
        for spec in paneSpecs where paneViews[spec.id] == nil {
            guard let term = terminalProvider?(spec.id) else { continue }
            let view = GhosttyTerminalView(terminal: term)
            view.onTap = { [weak self] in self?.onPaneTap?(spec.id) }
            view.onInput = { [weak self] bytes in self?.onPaneInput?(spec.id, bytes) }
            addSubview(view)
            paneViews[spec.id] = view
            view.accessibilityIdentifier = "paneView-\(spec.id)"
            registerRedraw?(spec.id) { [weak view] in view?.redraw() }
        }
        setNeedsLayout()
        updateBorders()
        redrawAll()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let cw = GhosttyTerminalView.cellWidth
        let ch = GhosttyTerminalView.cellHeight
        for spec in paneSpecs {
            guard let view = paneViews[spec.id] else { continue }
            if paneSpecs.count == 1 {
                // Single-pane mode: always fill the container regardless of tmux's
                // (possibly split) layout, so the view is full-screen and hit-testable.
                view.frame = bounds
                view.applyPaneSize(cols: max(1, Int(bounds.width / cw)),
                                   rows: max(1, Int(bounds.height / ch)))
            } else {
                let l = spec.layout
                view.frame = CGRect(x: CGFloat(l.x) * cw, y: CGFloat(l.y) * ch,
                                    width: CGFloat(l.width) * cw, height: CGFloat(l.height) * ch)
                view.applyPaneSize(cols: l.width, rows: l.height)
            }
        }
        let cols = max(1, Int(bounds.width / cw))
        let rows = max(1, Int(bounds.height / ch))
        if cols != lastCols || rows != lastRows {
            lastCols = cols
            lastRows = rows
            onWindowResize?(cols, rows)
        }
    }

    func redrawAll() {
        for view in paneViews.values { view.redraw() }
    }

    private func updateBorders() {
        // Focus border only helps when several panes share the screen; a lone
        // full-screen pane needs no outline.
        let showFocus = paneSpecs.count > 1
        for (id, view) in paneViews {
            view.layer.borderWidth = (showFocus && id == focusedPaneID) ? 2 : 0
            view.layer.borderColor = UIColor.systemBlue.cgColor
        }
    }
}

/// SwiftUI bridge: feeds the current window's pane specs into the container.
/// Pane data is passed by value so SwiftUI diffs it and calls updateUIView;
/// a bare ObservableObject reference would be considered unchanged.
@MainActor
struct PaneContainerBridge: UIViewRepresentable {
    let panes: [TmuxPaneInfo]
    let focusedPaneID: String?
    /// Non-nil in compact single-pane mode: show only this pane (zoomed full-window).
    let singlePaneID: String?
    let model: SessionModel

    func makeUIView(context: Context) -> PaneContainerView {
        let view = PaneContainerView()
        view.onWindowResize = { [weak model] cols, rows in model?.resize(cols: cols, rows: rows) }
        view.onPaneTap = { [weak model] id in model?.focusPane(id) }
        view.onPaneInput = { [weak model] id, bytes in model?.sendInput(bytes, to: id) }
        view.onSwipe = { [weak model] direction in model?.swipe(direction) }
        view.terminalProvider = { [weak model] id in model?.terminal(for: id) }
        view.registerRedraw = { [weak model] id, redraw in model?.registerPaneRedraw(id, redraw: redraw) }
        view.unregisterRedraw = { [weak model] id in model?.unregisterPaneRedraw(id) }
        return view
    }

    func updateUIView(_ view: PaneContainerView, context: Context) {
        let visible = singlePaneID.map { id in panes.filter { $0.id == id } } ?? panes
        view.paneSpecs = visible.compactMap { pane in
            pane.layout.map { PaneContainerView.PaneSpec(id: pane.id, layout: $0) }
        }
        view.focusedPaneID = focusedPaneID
        view.accessibilityIdentifier = "terminalContainer"
        view.accessibilityValue = singlePaneID ?? "map"
        view.redrawAll()
    }
}