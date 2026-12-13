import SwiftTerm
import SwiftUI
import UIKit

/// UIViewRepresentable bridge around SwiftTerm's TerminalView.
@MainActor
struct TerminalViewBridge: UIViewRepresentable {
    let model: SessionModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero)
        view.terminalDelegate = context.coordinator
        view.font = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        view.backgroundColor = .black
        context.coordinator.view = view
        model.terminalFeed = { [weak view] bytes in
            view?.feed(byteArray: bytes[...])
        }
        return view
    }

    func updateUIView(_ uiView: TerminalView, context: Context) {}

    static func dismantleUIView(_ uiView: TerminalView, coordinator: Coordinator) {
        coordinator.model.terminalFeed = nil
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        let model: SessionModel
        weak var view: TerminalView?

        init(model: SessionModel) { self.model = model }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            model.sendInput(Array(data))
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            model.resize(cols: newCols, rows: newRows)
        }

        func scrolled(source: TerminalView, position: Double) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {
            UIPasteboard.general.setData(content, forPasteboardType: "public.utf8-plain-text")
        }
        func clipboardRead(source: TerminalView) -> Data? {
            UIPasteboard.general.data(forPasteboardType: "public.utf8-plain-text")
        }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}