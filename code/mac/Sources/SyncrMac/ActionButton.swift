import AppKit

/// Shared button styles for document controls and inline settings.
@MainActor final class ActionButton: HandButton {
    var run: (() -> Void)?
    convenience init(_ title: String, action: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        target = self
        self.action = #selector(clicked)
        run = action
        bezelStyle = .rounded
        controlSize = .small
    }
    /// A borderless text action in quiet sans.
    convenience init(link title: String, size: CGFloat, colour: NSColor = Theme.muted, action: @escaping () -> Void) {
        self.init(title, action: action)
        isBordered = false
        attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: colour])
    }
    convenience init(symbol: String, label: String, action: @escaping () -> Void) {
        self.init("", action: action)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        isBordered = false
        contentTintColor = Theme.muted
        toolTip = label
    }
    @objc private func clicked() { run?() }
}

/// A menu row that runs a closure, with an SF Symbol if one is named, at `pointSize` or else at the symbol's own size.
final class MenuAction: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, symbol: String?, pointSize: CGFloat? = nil, enabled: Bool = true, _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        isEnabled = enabled
        var picture = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        if let pointSize { picture = picture?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)) }
        image = picture
    }
    required init(coder: NSCoder) { fatalError("not used") }
    @objc private func fire() { handler() }
}
