import AppKit

extension Theme {
    /// A button or row under the pointer, or held down: the same face everywhere.
    static func highlight(_ rect: NSRect, pressed: Bool = false) {
        (pressed ? self.pressed : hover).setFill()
        NSBezierPath(roundedRect: rect, xRadius: SheetKit.radius, yRadius: SheetKit.radius).fill()
    }
}

/// A quiet, comfortably sized icon target shared by the title-bar controls and Settings.
@MainActor final class ChromeIconButton: HandButton {
    var onClick: (() -> Void)?
    private var hovering = false

    init(_ art: PenArtData.Art, label: String, points: CGFloat = 20) {
        super.init(frame: NSRect(x: 0, y: 0, width: 32, height: 28))
        image = PenGlyphView.image(art, points: points)
        imagePosition = .imageOnly
        isBordered = false
        focusRingType = .none
        contentTintColor = Theme.muted
        setButtonType(.momentaryChange)
        (cell as? NSButtonCell)?.highlightsBy = []
        target = self
        action = #selector(clicked)
        toolTip = label
        setAccessibilityLabel(label)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover(.activeAlways)
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override var isEnabled: Bool { didSet { alphaValue = isEnabled ? 1 : 0.35 } }
    override func draw(_ dirtyRect: NSRect) {
        if isEnabled && (hovering || isHighlighted) {
            Theme.highlight(bounds.insetBy(dx: 1, dy: 1), pressed: isHighlighted)
        }
        super.draw(dirtyRect)
        if window?.firstResponder === self { PenEdge.focusRing(bounds.insetBy(dx: 1, dy: 1), radius: SheetKit.radius) }
    }
    @objc private func clicked() { onClick?() }
}

/// The controls after the traffic lights: the left sidebar and Search All Notes. Outside the sidebar, so its
/// expand control remains visible when collapsed.
@MainActor final class TitleBarLeading: NSTitlebarAccessoryViewController {
    var onToggleSidebar: (() -> Void)?
    var onSearch: (() -> Void)?
    private let sidebar = ChromeIconButton(PenArtData.sidebar, label: "")
    private let search = ChromeIconButton(PenArtData.search, label: "Search All Notes")
    private var sidebarShortcut = ""
    private var collapsed = false
    /// Greyed and dead while Settings covers the window.
    var inert = false { didSet { sidebar.isEnabled = !inert; search.isEnabled = !inert } }

    init() {
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .left
        sidebar.onClick = { [weak self] in self?.onToggleSidebar?() }
        search.onClick = { [weak self] in self?.onSearch?() }
        view = titleBarRow([sidebar, search], width: 76, edge: .leading)
        show(collapsed: false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func show(collapsed: Bool) {
        self.collapsed = collapsed
        let label = "\(collapsed ? "Expand" : "Collapse") left sidebar"
        sidebar.toolTip = sidebarShortcut.isEmpty ? label : "\(label) (\(sidebarShortcut))"
        sidebar.setAccessibilityLabel(label)
        sidebar.setAccessibilityValue(collapsed ? "Collapsed" : "Expanded")
    }
    func updateHotkeys(_ store: HotkeyStore) {
        sidebarShortcut = store.binding(for: .toggleSidebar)?.compact ?? ""
        show(collapsed: collapsed)
        search.toolTip = store.hint(.searchNotes)
    }
}

/// The controls at the right of the title bar: Back, Forward, the
/// window pin, the phone link.
@MainActor final class TitleBarTrailing: NSTitlebarAccessoryViewController {
    var onBack: (() -> Void)?
    var onForward: (() -> Void)?
    var onPin: (() -> Void)?
    var onPhone: ((NSView) -> Void)?
    private let backButton = ChromeIconButton(PenArtData.back, label: "Go Back")
    private let forwardButton = ChromeIconButton(PenArtData.forward, label: "Go Forward")
    private let pin = ChromeIconButton(PenArtData.page_pin, label: "Keep window on top")
    private let phone = ChromeIconButton(PenArtData.tablet, label: "Phone link")
    private var steps = (back: false, forward: false)
    /// Greyed and dead while Settings covers the window.
    var inert = false { didSet { pin.isEnabled = !inert; phone.isEnabled = !inert; show(canGoBack: steps.back, canGoForward: steps.forward) } }

    init() {
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .right
        backButton.onClick = { [weak self] in self?.onBack?() }
        forwardButton.onClick = { [weak self] in self?.onForward?() }
        pin.onClick = { [weak self] in self?.onPin?() }
        phone.onClick = { [weak self] in guard let self else { return }; self.onPhone?(self.phone) }
        // The link's state is the Tablet mark's colour, never a second indicator.
        view = titleBarRow([backButton, forwardButton, pin, phone], width: 250, edge: .trailing)
        show(canGoBack: false, canGoForward: false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func show(canGoBack: Bool, canGoForward: Bool) {
        steps = (canGoBack, canGoForward)
        // Shown only when there is somewhere to go.
        backButton.isHidden = !canGoBack; forwardButton.isHidden = !canGoForward
        backButton.isEnabled = !inert; forwardButton.isEnabled = !inert
    }
    func showPin(_ pinned: Bool) {
        pin.contentTintColor = pinned ? Theme.connected : Theme.muted
        pin.toolTip = pinned ? "Pinned above other windows. Click to unpin." : "Keep window on top"
        pin.setAccessibilityValue(pinned ? "Pinned" : "Not pinned")
    }
    func showPhone(colour: NSColor, tip: String) {
        phone.contentTintColor = colour
        phone.toolTip = tip
        phone.setAccessibilityValue(tip)
    }
    func updateHotkeys(_ store: HotkeyStore) {
        backButton.toolTip = store.hint(.goBack)
        forwardButton.toolTip = store.hint(.goForward)
    }
}

/// A title-bar accessory's view: a fixed width, with the controls against one edge.
@MainActor private func titleBarRow(_ views: [NSView], width: CGFloat, edge: NSLayoutConstraint.Attribute) -> NSView {
    for case let button as ChromeIconButton in views {
        button.widthAnchor.constraint(equalToConstant: 30).isActive = true
        button.heightAnchor.constraint(equalToConstant: 26).isActive = true
    }
    let row = NSStackView(views: views)
    row.spacing = 4
    row.translatesAutoresizingMaskIntoConstraints = false
    let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 30))
    container.addSubview(row)
    NSLayoutConstraint.activate([
        row.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        edge == .leading ? row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6)
            : row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8)
    ])
    return container
}

/// Top-right mode icon: pen (Draw) or caret (Type), click switches. A read-only note shows an eye, no click.
package final class ModeButton: HandView {
    package var onClick: (() -> Void)?
    var shortcut = "⌘E" { didSet { update() } }
    var inert = false { didSet { alphaValue = inert ? 0.35 : 1; hover = false } }
    private let icon = NSImageView()
    private var hover = false { didSet { if hover != oldValue { needsDisplay = true } } }
    private var pressed = false { didSet { needsDisplay = true } }
    private var typing = false
    private var readOnly = false
    package override var clickable: Bool { !readOnly && !inert }

    package override init(frame: NSRect) {
        super.init(frame: frame)
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 30), heightAnchor.constraint(equalToConstant: 28),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor), icon.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        isHidden = true
    }
    package required init?(coder: NSCoder) { fatalError("not used") }

    /// The pen's mode on the shown note; nil hides the button (no note shown).
    package func show(typing: Bool?, readOnly: Bool = false) {
        isHidden = typing == nil
        self.typing = typing ?? false
        self.readOnly = readOnly
        update()
    }
    package var debugTitle: String? { isHidden ? nil : readOnly ? "Read-only" : typing ? "Type" : "Draw" }
    package func debugClick() { click() }
    /// The click lands on the button, so ink editing leaves it alone.
    func owns(_ event: NSEvent) -> Bool { !isHidden && event.window === window && bounds.contains(convert(event.locationInWindow, from: nil)) }

    private func update() {
        icon.image = PenGlyphView.image(readOnly ? PenArtData.eye : typing ? PenArtData.mode_type : PenArtData.mode_draw, points: 26)
        icon.contentTintColor = Theme.muted
        let hint = shortcut.isEmpty ? "" : " (\(shortcut))"
        window?.invalidateCursorRects(for: self)
        let tip = readOnly ? "This note is from your phone and can only be read here" : "\(typing ? "Typing" : "Drawing") Mode" + hint
        if toolTip != tip { toolTip = tip }
        setAccessibilityLabel(debugTitle)
        setAccessibilityEnabled(!readOnly && !inert)
    }
    package override func draw(_ dirtyRect: NSRect) {
        guard hover && !readOnly else { return }
        Theme.highlight(bounds.insetBy(dx: 1, dy: 1), pressed: pressed)
    }
    override package func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover()
    }
    package override func mouseEntered(with event: NSEvent) { hover = !inert }
    package override func mouseExited(with event: NSEvent) { hover = false }
    private func click() {
        guard !readOnly, !inert else { return }
        onClick?()
    }
    package override func mouseDown(with event: NSEvent) { pressed = true }
    package override func mouseUp(with event: NSEvent) { pressed = false; if bounds.contains(convert(event.locationInWindow, from: nil)) { click() } }
    package override func accessibilityPerformPress() -> Bool { click(); return clickable }
}
