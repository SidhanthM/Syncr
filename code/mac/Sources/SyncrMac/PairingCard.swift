import AppKit

/// The card at the top of the page area with the four digits a phone must type to pair.
@MainActor final class PairingCard: ThemedView {
    private let caption = NSTextField(wrappingLabelWithString: "")
    private let digits = NSTextField(labelWithString: "")
    private let phone = SettingsDrawing(size: 72, label: "Waiting for the code") { SettingsDrawing.phone(connected: false, in: $0, progress: $2) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = Theme.lifted
        radius = 12
        wantsLayer = true
        shadow = NSShadow()
        layer?.shadowOpacity = 0.25
        layer?.shadowRadius = 12
        layer?.shadowOffset = CGSize(width: 0, height: -3)
        isHidden = true
        caption.font = .systemFont(ofSize: 13)
        caption.textColor = Theme.muted
        caption.alignment = .center
        digits.font = .monospacedDigitSystemFont(ofSize: 54, weight: .semibold)
        digits.textColor = Theme.ink
        digits.alignment = .center
        let stack = NSStackView(views: [phone, digits, caption])
        stack.orientation = .vertical
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// nil hides it.
    func show(_ info: (phone: String, code: String)?) {
        isHidden = info == nil
        guard let info else { phone.stop(); return }
        phone.turn()
        digits.stringValue = info.code
        caption.stringValue = "“\(info.phone)” wants to pair.\nType this code on the phone within 2 minutes."
    }
}
