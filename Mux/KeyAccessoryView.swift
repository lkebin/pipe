import MuxTerminal
import UIKit

/// Keyboard accessory bar with terminal essentials: Esc, Tab, sticky Ctrl/Alt,
/// arrows, Home/End. Sits above the software keyboard (inputAccessoryView).
final class KeyAccessoryView: UIView {
    /// Send encoded bytes to the pane.
    var onKey: (([UInt8]) -> Void)?
    /// Sticky Ctrl/Alt state changed (so insertText can apply modifiers).
    var onModifiersChanged: ((KeyModifiers) -> Void)?

    private(set) var modifiers: KeyModifiers = []
    private let stack = UIStackView()
    private var ctrlButton: UIButton!
    private var altButton: UIButton!

    override init(frame: CGRect) {
        super.init(frame: frame)
        autoresizingMask = .flexibleWidth
        backgroundColor = UIColor(white: 0.12, alpha: 1)

        stack.axis = .horizontal
        stack.spacing = 6
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.heightAnchor.constraint(equalToConstant: 34),
        ])

        addButton("esc") { [weak self] in self?.onKey?(self?.encode(.escape) ?? []) }
        addButton("tab") { [weak self] in self?.onKey?(self?.encode(.tab) ?? []) }
        ctrlButton = addButton("ctrl") { [weak self] in self?.toggle(.ctrl) }
        altButton = addButton("alt") { [weak self] in self?.toggle(.alt) }
        addButton("←") { [weak self] in self?.onKey?(self?.encode(.arrowLeft) ?? []) }
        addButton("↓") { [weak self] in self?.onKey?(self?.encode(.arrowDown) ?? []) }
        addButton("↑") { [weak self] in self?.onKey?(self?.encode(.arrowUp) ?? []) }
        addButton("→") { [weak self] in self?.onKey?(self?.encode(.arrowRight) ?? []) }
        addButton("home") { [weak self] in self?.onKey?(self?.encode(.home) ?? []) }
        addButton("end") { [weak self] in self?.onKey?(self?.encode(.end) ?? []) }
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 44) }

    private func encode(_ key: TerminalSpecialKey) -> [UInt8] {
        // Modifier keys are consumed by the next keypress; arrows etc. use current mods.
        return terminalEncoder?(key, modifiers) ?? []
    }

    /// Injected encoder (the pane's VTerminal.encodeKey).
    var terminalEncoder: ((TerminalSpecialKey, KeyModifiers) -> [UInt8])?

    @discardableResult
    private func addButton(_ title: String, action: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = .monospacedSystemFont(ofSize: 14, weight: .medium)
        button.setTitleColor(.white, for: .normal)
        button.backgroundColor = UIColor(white: 0.25, alpha: 1)
        button.layer.cornerRadius = 6
        button.contentEdgeInsets = UIEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        stack.addArrangedSubview(button)
        return button
    }

    private func toggle(_ mod: KeyModifiers) {
        if modifiers.contains(mod) { modifiers.remove(mod) } else { modifiers.insert(mod) }
        ctrlButton.backgroundColor = modifiers.contains(.ctrl) ? .systemBlue : UIColor(white: 0.25, alpha: 1)
        altButton.backgroundColor = modifiers.contains(.alt) ? .systemBlue : UIColor(white: 0.25, alpha: 1)
        onModifiersChanged?(modifiers)
    }

    /// Clear sticky modifiers after a modified keypress.
    func clearSticky() {
        modifiers = []
        ctrlButton.backgroundColor = UIColor(white: 0.25, alpha: 1)
        altButton.backgroundColor = UIColor(white: 0.25, alpha: 1)
        onModifiersChanged?(modifiers)
    }
}