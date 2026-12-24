import AppKit

/// What the one page of Settings and the pages behind its rows are built from: words, rows, and a column of them.
@MainActor enum SettingsUI {
    static func label(_ text: String, size: CGFloat = 13, colour: NSColor = Theme.ink, weight: NSFont.Weight = .regular) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight); field.textColor = colour
        field.setContentCompressionResistancePriority(.required, for: .vertical)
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
        let low = row.heightAnchor.constraint(equalToConstant: 38); low.priority = .defaultLow
        NSLayoutConstraint.activate([
            low, row.heightAnchor.constraint(greaterThanOrEqualToConstant: 38),
            labels.leadingAnchor.constraint(equalTo: row.leadingAnchor), labels.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            labels.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor, constant: 4), labels.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor, constant: -4),
            labels.trailingAnchor.constraint(equalTo: control.leadingAnchor, constant: -14),
            control.trailingAnchor.constraint(equalTo: row.trailingAnchor), control.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            control.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor), control.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor)
        ] + lines.map { $0.widthAnchor.constraint(equalTo: labels.widthAnchor) })
        return row
    }
}
