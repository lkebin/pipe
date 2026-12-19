import SwiftUI
import UIKit

/// UIKit-backed growing chat input.
///
/// SwiftUI's `TextField(axis: .vertical)` keeps Chinese-IME marked text visible
/// after the binding is cleared programmatically — the previous workaround
/// recreated the field via `.id()`, which made the keyboard drop and re-appear
/// on every send. `UITextView` can unmark and clear in place, so the keyboard
/// stays up and focus is never lost.
struct ChatInputView: UIViewRepresentable {
	@Binding var text: String

	func makeUIView(context: Context) -> UITextView {
		let tv = UITextView()
		tv.delegate = context.coordinator
		tv.backgroundColor = .clear
		tv.textContainerInset = UIEdgeInsets(top: 11, left: 0, bottom: 11, right: 0)
		tv.textContainer.lineFragmentPadding = 0
		tv.font = .preferredFont(forTextStyle: .body)
		tv.adjustsFontForContentSizeCategory = true
		tv.textColor = .label
		tv.isScrollEnabled = false
		tv.accessibilityIdentifier = "chatInput"
		tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		// Placeholder drawn in the same UIKit coordinate space as the text so
		// it lines up exactly with the caret (a SwiftUI overlay drifted).
		let ph = UILabel()
		ph.text = "Message…"
		ph.font = tv.font
		ph.adjustsFontForContentSizeCategory = true
		ph.textColor = .secondaryLabel
		ph.translatesAutoresizingMaskIntoConstraints = false
		ph.isAccessibilityElement = false
		tv.addSubview(ph)
		NSLayoutConstraint.activate([
			ph.leadingAnchor.constraint(equalTo: tv.leadingAnchor),
			ph.topAnchor.constraint(equalTo: tv.topAnchor, constant: 11),
		])
		context.coordinator.placeholder = ph
		return tv
	}

	func updateUIView(_ tv: UITextView, context: Context) {
		context.coordinator.parent = self
		context.coordinator.placeholder?.isHidden = !tv.text.isEmpty
		guard tv.text != text else { return }
		if tv.markedTextRange != nil { tv.unmarkText() }
		tv.text = text
		let end = tv.endOfDocument
		tv.selectedTextRange = tv.textRange(from: end, to: end)
	}

	func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
		guard let width = proposal.width else { return nil }
		let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
		let maxHeight: CGFloat = 142 // ~6 lines
		let height = min(max(44, fitting.height), maxHeight)
		uiView.isScrollEnabled = fitting.height > maxHeight
		return CGSize(width: width, height: height)
	}

	func makeCoordinator() -> Coordinator { Coordinator(self) }

	final class Coordinator: NSObject, UITextViewDelegate {
		var parent: ChatInputView
		init(_ parent: ChatInputView) { self.parent = parent }

		weak var placeholder: UILabel?

		func textViewDidChange(_ textView: UITextView) {
			placeholder?.isHidden = !textView.text.isEmpty
			if parent.text != textView.text { parent.text = textView.text }
		}
	}
}
