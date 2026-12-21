import UIKit
import QuickLook

/// Presents the system Quick Look previewer inside a dark navigation controller
/// with an explicit Done button — QLPreviewController's own chrome does not
/// always appear when presented from SwiftUI/UIKit on iOS 26.
enum QuickLook {
	static func present(url: URL, onDismiss: @escaping () -> Void = {}) {
		let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
		let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
		guard let window = scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first,
			  var top = window.rootViewController else { return }
		while let presented = top.presentedViewController {
			top = presented
		}
		let notifier = DismissNotifier(onDismiss)
		let ql = ImagePreviewController(url: url, notifier: notifier)
		let nav = PreviewNavController(rootViewController: ql)
		nav.setNavigationBarHidden(true, animated: false)
		// Overlay close button (48pt hit target) on top of the preview.
		let close = UIButton(type: .system)
		let glyph = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold))
		if #available(iOS 26.0, *) {
			// Liquid Glass circular button (iOS 26/27 design language).
			var config = UIButton.Configuration.glass()
			config.image = glyph
			config.baseForegroundColor = .white
			config.cornerStyle = .capsule
			close.configuration = config
		} else {
			close.setImage(glyph, for: .normal)
			close.tintColor = .white
			close.backgroundColor = UIColor.black.withAlphaComponent(0.55)
			close.layer.cornerRadius = 24
		}
		close.translatesAutoresizingMaskIntoConstraints = false
		close.accessibilityLabel = "Done"
		close.accessibilityIdentifier = "previewDone"
		close.addAction(UIAction { _ in
			nav.dismiss(animated: true) { notifier.fire() }
		}, for: .touchUpInside)
		nav.view.addSubview(close)
		NSLayoutConstraint.activate([
			// Top-left, vertically centered with QuickLook's 44pt title bar
			// (whose center sits 22pt below the safe-area top).
			close.leadingAnchor.constraint(equalTo: nav.view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
			close.centerYAnchor.constraint(equalTo: nav.view.safeAreaLayoutGuide.topAnchor, constant: 22),
			close.widthAnchor.constraint(equalToConstant: 48),
			close.heightAnchor.constraint(equalToConstant: 48),
		])
		// `.overFullScreen` keeps the presenting chat view in the hierarchy, so
		// presenting/dismissing does not trigger ChatView.onDisappear/onAppear
		// (which would close/reopen the session and lose the scroll position).
		nav.modalPresentationStyle = .overFullScreen
		nav.view.backgroundColor = .black
		top.present(nav, animated: true) {
			// QLPreviewController adds its own content view late — keep the
			// overlay button on top so it receives touches.
			nav.setNavigationBarHidden(true, animated: false)
			nav.view.bringSubviewToFront(close)
		}
	}
}

private final class DismissNotifier {
	private let callback: () -> Void
	private var fired = false
	init(_ callback: @escaping () -> Void) { self.callback = callback }
	func fire() {
		guard !fired else { return }
		fired = true
		callback()
	}
}

private final class PreviewNavController: UINavigationController {
	// QLPreviewController re-shows the host navigation bar (title + actions
	// menu) during appearance; keep it hidden so the preview only shows the
	// image, our top-left close button and QL's bottom toolbar (markup/share).
	override func viewDidLayoutSubviews() {
		super.viewDidLayoutSubviews()
		if !isNavigationBarHidden {
			setNavigationBarHidden(true, animated: false)
		}
	}
}

private final class ImagePreviewController: QLPreviewController, QLPreviewControllerDataSource {
	private let url: URL
	private let notifier: DismissNotifier

	init(url: URL, notifier: DismissNotifier) {
		self.url = url
		self.notifier = notifier
		super.init(nibName: nil, bundle: nil)
		dataSource = self
	}

	required init?(coder: NSCoder) {
		fatalError("init(coder:) has not been implemented")
	}

	override func viewDidDisappear(_ animated: Bool) {
		super.viewDidDisappear(animated)
		notifier.fire()
	}

	func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

	func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
		url as NSURL
	}
}
