import MuxTerminal
import SwiftUI
import UIKit

/// UIViewRepresentable bridge around GhosttyTerminalView (libghostty-vt + CoreText).
@MainActor
struct TerminalViewBridge: UIViewRepresentable {
    let model: SessionModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeUIView(context: Context) -> GhosttyTerminalView {
        let view = GhosttyTerminalView()
        view.onInput = { [weak model] bytes in model?.sendInput(bytes) }
        view.onResize = { [weak model] cols, rows in model?.resize(cols: cols, rows: rows) }
        model.terminalFeed = { [weak view] bytes in view?.feed(bytes) }
        return view
    }

    func updateUIView(_ uiView: GhosttyTerminalView, context: Context) {}

    static func dismantleUIView(_ uiView: GhosttyTerminalView, coordinator: Coordinator) {
        coordinator.model.terminalFeed = nil
        uiView.onInput = nil
        uiView.onResize = nil
    }

    @MainActor
    final class Coordinator {
        let model: SessionModel
        init(model: SessionModel) { self.model = model }
    }
}