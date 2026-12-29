import AppKit

/// A section in the sidebar: its drawn icon and its name.
@MainActor final class SettingsNavButton: HandButton {
    let category: SettingsCategory
    var selected = false { didSet { needsDisplay = true; setAccessibilityValue(selected ? "selected" : nil) } }
    var run: (() -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }
    init(_ category: SettingsCategory) {
        self.category = category
        super.init(frame: .zero)
        title = category.title; isBordered = false; focusRingType = .none; target = self; action = #selector(clicked)
        setAccessibilityLabel(category.title)
        heightAnchor.constraint(equalToConstant: 34).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    @objc private func clicked() { run?() }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func updateTrackingAreas() { super.updateTrackingAreas(); trackHover() }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        if selected || hovering || isHighlighted {
            (selected ? Theme.selected : Theme.hover).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        if window?.firstResponder === self { PenEdge.focusRing(bounds.insetBy(dx: 1, dy: 1), radius: 6) }
        let colour = selected ? Theme.ink : Theme.soft
        PenGlyphView.fill(category.art, in: NSRect(x: 10, y: bounds.midY - 10, width: 20, height: 20), colour)
        let words: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: colour]
        let height = (title as NSString).size(withAttributes: words).height
        (title as NSString).draw(at: NSPoint(x: 40, y: bounds.midY - height / 2), withAttributes: words)
    }
}

/// What the sections of Settings and the pages behind their rows are built from: words, rows, and a column of them.
@MainActor enum SettingsUI {
    static func label(_ text: String, size: CGFloat = 13, colour: NSColor = Theme.ink, weight: NSFont.Weight = .regular) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight); field.textColor = colour
        field.setContentCompressionResistancePriority(.required, for: .vertical)
        return field
    }
    /// A heading in spaced capitals; VoiceOver hears the plain words.
    static func heading(_ text: String, in field: NSTextField = NSTextField(labelWithString: ""), size: CGFloat = 11, colour: NSColor = Theme.muted) -> NSTextField {
        field.attributedStringValue = NSAttributedString(string: text.uppercased(), attributes: [.font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: colour, .kern: size * 0.12])
        field.setAccessibilityLabel(text)
        return field
    }
    /// Views one under another, each as wide as the column.
    static func column(_ views: [NSView], spacing: CGFloat = 0) -> NSStackView {
        let stack = NSStackView(views: views); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = spacing
        for view in views { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }
    /// An empty detail leaves the title alone.
    static func row(title: String, detail: String = "", control: NSView, separator: Bool = false) -> NSView {
        row(title: title, hint: detail.isEmpty ? nil : label(detail, size: 12, colour: Theme.muted), control: control, separator: separator)
    }
    /// `hint`: the detail line, for a row that changes it.
    static func row(title: String, hint: NSTextField?, control: NSView, separator: Bool = false) -> NSView {
        let row = ThemedView(); row.bottomLine = separator
        let name = label(title)
        let lines = [name] + (hint.map { [$0] } ?? [])
        let labels = NSStackView(views: lines); labels.orientation = .vertical; labels.alignment = .leading; labels.spacing = 1
        for view in [labels, control] { view.translatesAutoresizingMaskIntoConstraints = false; row.addSubview(view) }
        // A stack of controls hugs by its own rule, or it is stretched over the row.
        (control as? NSStackView)?.setHuggingPriority(.required, for: .horizontal)
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let low = row.heightAnchor.constraint(equalToConstant: 42); low.priority = .defaultLow
        NSLayoutConstraint.activate([
            low, row.heightAnchor.constraint(greaterThanOrEqualToConstant: 42),
            labels.leadingAnchor.constraint(equalTo: row.leadingAnchor), labels.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            labels.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor, constant: 4), labels.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor, constant: -4),
            labels.trailingAnchor.constraint(equalTo: control.leadingAnchor, constant: -14),
            control.trailingAnchor.constraint(equalTo: row.trailingAnchor), control.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            control.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor), control.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor)
        ] + lines.map { $0.widthAnchor.constraint(equalTo: labels.widthAnchor) })
        return row
    }
}
