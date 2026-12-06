import AppKit

/// The app's own sheets and dialogs (prettify-v1): one look in the window's colours, in place of stock AppKit controls.
/// The action that goes ahead is ink on paper, the rest are hairlines; rose only marks what is chosen or focused, never
/// text or a fill. Everything draws in `draw(_:)`, so `snapshot` pictures a sheet without putting it on screen.
@MainActor package enum SheetKit {
    static let inset: CGFloat = 28
    static let controlHeight: CGFloat = 30
    static let radius: CGFloat = 8
    static let font = NSFont.systemFont(ofSize: 13)
    /// The chosen segment of a strip: paper in light, the raised grey in dark, so it always sits above the well.
    static let chosen = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(argb: dark ? ThemeTokens.raise(true) : ThemeTokens.page(false))
    }

    /// A section's name: small, uppercase and tracked, like the file tree's groups.
    static func section(_ text: String) -> NSTextField { NSTextField(labelWithAttributedString: Theme.groupLabel(text)) }
    /// A sheet's heading.
    static func heading(_ text: String) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: 15, weight: .semibold); l.textColor = Theme.ink
        l.setContentCompressionResistancePriority(.required, for: .vertical)
        return l
    }
    /// Body text, wrapping.
    static func text(_ s: String, size: CGFloat = 12.5, colour: NSColor = Theme.soft) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: s)
        l.font = .systemFont(ofSize: size); l.textColor = colour
        l.setContentCompressionResistancePriority(.required, for: .vertical)
        return l
    }

    /// The sheet's surface: `rows` stacked down a `width`-wide panel with the standard margins.
    static func surface(_ rows: [NSView], width: CGFloat, spacing: CGFloat = 8) -> (view: ThemedView, stack: NSStackView) {
        let surface = ThemedView(); surface.fill = Theme.panel
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(stack)
        NSLayoutConstraint.activate([
            surface.widthAnchor.constraint(equalToConstant: width),
            stack.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: inset),
            stack.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -inset),
            stack.topAnchor.constraint(equalTo: surface.topAnchor, constant: inset - 4),
            stack.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -inset + 6),
        ])
        for row in rows where row is NSStackView || row is ThemedView || row is NSTextField && (row as? NSTextField)?.cell?.wraps == true {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return (surface, stack)
    }
    /// Buttons at the right, the one that goes ahead last.
    static func footer(_ buttons: [NSView]) -> NSStackView {
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [spacer] + buttons)
        row.orientation = .horizontal; row.spacing = 10
        return row
    }
    /// A sheet window around `content`.
    static func panel(_ content: NSView) -> NSPanel {
        content.layoutSubtreeIfNeeded()
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: content.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
        panel.backgroundColor = Theme.panel
        panel.isReleasedWhenClosed = false
        panel.contentView = content
        panel.autorecalculatesKeyViewLoop = true
        panel.setContentSize(content.fittingSize)
        return panel
    }

    /// `view` drawn in light or dark, without a screen (the checks' `--sheet-shots`).
    package static func snapshot(_ view: NSView, dark: Bool) -> NSBitmapImageRep? {
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }
}

// MARK: Buttons

/// A sheet's button. Primary is ink with paper-coloured words; destructive is the disconnected red; secondary is a hairline.
@MainActor final class SheetButton: NSButton {
    enum Role { case primary, secondary, destructive }
    let role: Role
    var run: (() -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }

    init(_ title: String, role: Role = .secondary, key: String = "", run: (() -> Void)? = nil) {
        self.role = role; self.run = run
        super.init(frame: .zero)
        self.title = title
        keyEquivalent = key
        isBordered = false; focusRingType = .none
        target = self; action = #selector(clicked)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    @objc private func clicked() { run?() }

    private var titleFont: NSFont { .systemFont(ofSize: 13, weight: role == .secondary ? .regular : .medium) }
    override var intrinsicContentSize: NSSize {
        let w = (title as NSString).size(withAttributes: [.font: titleFont]).width
        return NSSize(width: max(80, ceil(w) + 34), height: SheetKit.controlHeight)
    }
    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override var isFlipped: Bool { true }
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    override var isHighlighted: Bool { didSet { needsDisplay = true } }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }

    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let alpha: CGFloat = isEnabled ? 1 : 0.35
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: SheetKit.radius, yRadius: SheetKit.radius)
            let words: NSColor
            switch role {
            case .primary, .destructive:
                let base = role == .primary ? Theme.ink : Theme.disconnected
                let press: CGFloat = !isEnabled ? 1 : isHighlighted ? 0.72 : hovering ? 0.88 : 1
                base.withAlphaComponent(alpha * press).setFill(); shape.fill()
                words = Theme.page.withAlphaComponent(isEnabled ? 1 : 0.8)
            case .secondary:
                if isEnabled, isHighlighted || hovering { (isHighlighted ? Theme.wash : Theme.hover).setFill(); shape.fill() }
                (isEnabled ? Theme.hairlineStrong : Theme.hairline).setStroke(); shape.lineWidth = 1; shape.stroke()
                words = isEnabled ? Theme.ink : Theme.muted
            }
            if window?.firstResponder === self {
                let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: SheetKit.radius - 0.5, yRadius: SheetKit.radius - 0.5)
                Theme.accent.setStroke(); ring.lineWidth = 2; ring.stroke()
            }
            let attrs: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: words]
            let size = (title as NSString).size(withAttributes: attrs)
            (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2), withAttributes: attrs)
        }
    }
}

// MARK: Text fields

/// The field inside a `SheetField`: tells its box when it gains or loses focus, and gives the shared field editor the theme's
/// caret and a rose selection in place of the system highlight.
@MainActor final class SheetFieldText: NSTextField {
    var onFocus: ((Bool) -> Void)?
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            if let editor = currentEditor() as? NSTextView {
                editor.insertionPointColor = Theme.ink
                editor.selectedTextAttributes = [.backgroundColor: Theme.accent.withAlphaComponent(0.34), .foregroundColor: Theme.ink]
            }
            onFocus?(true)
        }
        return ok
    }
    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocus?(false)
    }
}

/// A text field in the sheets' look: a well with a hairline that turns rose while you type in it, or, for a title, only an
/// underline. An optional unit sits at the right in muted text.
@MainActor final class SheetField: NSView {
    enum Look { case box, title }
    let look: Look
    let field = SheetFieldText()
    /// Shown in the needs-you colour: what was typed cannot be used.
    var invalid = false { didSet { if invalid != oldValue { needsDisplay = true } } }
    private var focused = false { didSet { needsDisplay = true } }
    var stringValue: String { get { field.stringValue } set { field.stringValue = newValue } }

    init(look: Look = .box, text: String = "", placeholder: String? = nil, suffix: String? = nil, alignment: NSTextAlignment = .left) {
        self.look = look
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let font: NSFont = look == .title ? .systemFont(ofSize: 22, weight: .medium) : SheetKit.font
        field.stringValue = text
        field.isBordered = false; field.isBezeled = false; field.drawsBackground = false; field.focusRingType = .none
        field.font = font; field.textColor = Theme.ink; field.alignment = alignment
        field.cell?.usesSingleLineMode = true; field.cell?.isScrollable = true; field.cell?.wraps = false
        field.onFocus = { [weak self] in self?.focused = $0 }
        if let placeholder {
            field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [.font: font, .foregroundColor: Theme.muted])
            field.setAccessibilityPlaceholderValue(placeholder)
        }
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        let side: CGFloat = look == .title ? 0 : 10
        var trailing = field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -side)
        if let suffix {
            let unit = NSTextField(labelWithString: suffix)
            unit.font = .systemFont(ofSize: 11.5); unit.textColor = Theme.muted
            unit.translatesAutoresizingMaskIntoConstraints = false
            addSubview(unit)
            NSLayoutConstraint.activate([unit.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
                                         unit.firstBaselineAnchor.constraint(equalTo: field.firstBaselineAnchor)])
            trailing = field.trailingAnchor.constraint(equalTo: unit.leadingAnchor, constant: -4)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: look == .title ? 42 : SheetKit.controlHeight),
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: side), trailing,
            field.centerYAnchor.constraint(equalTo: centerYAnchor, constant: look == .title ? -2 : 0),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(field) }

    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let marked = focused || invalid
            let edge = invalid ? Theme.needsYou : focused ? Theme.accent : Theme.hairlineStrong
            switch look {
            case .box:
                let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: SheetKit.radius, yRadius: SheetKit.radius)
                Theme.well.setFill(); shape.fill()
                edge.setStroke(); shape.lineWidth = marked ? 1.5 : 1; shape.stroke()
            case .title:
                edge.setFill()
                let h: CGFloat = marked ? 1.5 : 1
                NSRect(x: 0, y: bounds.height - h, width: bounds.width, height: h).fill()
            }
        }
    }
}

// MARK: Dialogs

/// A themed sheet in place of NSAlert: a heading, a line of explanation, an optional text field, and its buttons. Shown on
/// `window` as a sheet, or app-modal when there is none. The sheet keeps it alive until it ends.
@MainActor package final class SheetDialog: NSObject, NSTextFieldDelegate {
    let panel: NSPanel
    private let field: SheetField?
    private let ok: SheetButton
    private var answer: ((String?) -> Void)?
    private var modal = false

    private init(title: String, detail: String?, field: SheetField?, ok: String, role: SheetButton.Role, cancel: String?) {
        self.field = field
        self.ok = SheetButton(ok, role: role, key: "\r")
        var rows: [NSView] = [SheetKit.heading(title)]
        let detailText = detail.map { SheetKit.text($0) }
        if let detailText { rows.append(detailText) }
        if let field { rows.append(field) }
        var buttons: [NSView] = []
        let cancelButton = cancel.map { SheetButton($0, role: .secondary, key: "\u{1b}") }
        if let cancelButton { buttons.append(cancelButton) }
        buttons.append(self.ok)
        let footer = SheetKit.footer(buttons)
        rows.append(footer)
        let (surface, stack) = SheetKit.surface(rows, width: 420)
        if let detailText { stack.setCustomSpacing(18, after: detailText) } else { stack.setCustomSpacing(16, after: rows[0]) }
        if let field { stack.setCustomSpacing(24, after: field); field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        else if let detailText { stack.setCustomSpacing(24, after: detailText) }
        panel = SheetKit.panel(surface)
        super.init()
        self.ok.run = { [weak self] in self?.finish(self?.field?.stringValue ?? "", fromEvent: true) }
        cancelButton?.run = { [weak self] in self?.finish(nil, fromEvent: true) }
        field?.field.delegate = self
        validate()
    }

    /// Asks before going ahead; `done(true)` when the user agreed.
    @discardableResult
    static func confirm(over window: NSWindow?, title: String, detail: String? = nil, ok: String, destructive: Bool = false,
                        cancel: String = "Cancel", done: @escaping (Bool) -> Void) -> SheetDialog {
        let d = SheetDialog(title: title, detail: detail, field: nil, ok: ok, role: destructive ? .destructive : .primary, cancel: cancel)
        d.show(over: window) { done($0 != nil) }
        return d
    }
    /// Asks for a line of text; `done(nil)` when cancelled. The button waits until something is typed.
    @discardableResult
    static func prompt(over window: NSWindow?, title: String, detail: String? = nil, initial: String, placeholder: String? = nil,
                       ok: String, done: @escaping (String?) -> Void) -> SheetDialog {
        let field = SheetField(text: initial, placeholder: placeholder)
        let d = SheetDialog(title: title, detail: detail, field: field, ok: ok, role: .primary, cancel: "Cancel")
        d.show(over: window, answer: done)
        return d
    }
    /// Tells the user something, with one button.
    @discardableResult
    static func notice(over window: NSWindow?, title: String, detail: String? = nil, done: (() -> Void)? = nil) -> SheetDialog {
        let d = SheetDialog(title: title, detail: detail, field: nil, ok: "OK", role: .primary, cancel: nil)
        d.show(over: window) { _ in done?() }
        return d
    }
    /// An error, as a notice: what went wrong, and how to fix it when the error says.
    @discardableResult
    static func error(_ error: Error, over window: NSWindow?) -> SheetDialog {
        let e = error as NSError
        return notice(over: window, title: e.localizedDescription, detail: e.localizedRecoverySuggestion ?? e.localizedFailureReason)
    }

    private func show(over window: NSWindow?, answer: @escaping (String?) -> Void) {
        self.answer = answer
        if let window {
            // AppKit holds this handler, and with it the dialog, for as long as the sheet is up or waiting its turn.
            window.beginSheet(panel) { [self] _ in _ = self }
            focus()
        } else {
            panel.center()
            modal = true
            focus()
            NSApp.runModal(for: panel)
        }
    }
    private func focus() {
        guard let field else { return }
        panel.makeFirstResponder(field.field)
        field.field.currentEditor()?.selectAll(nil)
    }
    package func controlTextDidChange(_ obj: Notification) { validate() }
    private func validate() {
        guard let field else { return }
        ok.isEnabled = !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    /// Takes the dialog down as if cancelled (the phone left before the user answered).
    func dismiss() { finish(nil, fromEvent: false) }

    /// `fromEvent`: a button ended it. An app-modal dialog ended from anywhere else has to abort the modal loop, not stop it.
    private func finish(_ result: String?, fromEvent: Bool) {
        guard let answer else { return }
        self.answer = nil
        if modal { if fromEvent { NSApp.stopModal() } else { NSApp.abortModal() }; panel.orderOut(nil) }
        else { panel.sheetParent?.endSheet(panel) }
        answer(result)
    }

    /// The dialog's surface, for the checks' pictures.
    package static func debugSurface(title: String, detail: String?, field: String?, ok: String, destructive: Bool) -> NSView? {
        let d = SheetDialog(title: title, detail: detail, field: field.map { SheetField(text: $0) }, ok: ok,
                            role: destructive ? .destructive : .primary, cancel: "Cancel")
        return d.panel.contentView
    }
}
