import AppKit

/// A quiet, comfortably sized icon target shared by the title-bar controls and Settings.
@MainActor final class ChromeIconButton: HandButton {
    var onClick: (() -> Void)?
    private var hovering = false

    init(symbol: String, label: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 32, height: 28))
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        imagePosition = .imageOnly
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)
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
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override var isEnabled: Bool { didSet { alphaValue = isEnabled ? 1 : 0.35 } }
    override func draw(_ dirtyRect: NSRect) {
        if isEnabled && (hovering || isHighlighted) {
            Theme.hover.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        super.draw(dirtyRect)
        drawFocusRing(bounds.insetBy(dx: 1, dy: 1), radius: 5)
    }
    @objc private func clicked() { onClick?() }
}

/// The controls after the traffic lights: the left sidebar and Search All Notes. Outside the sidebar, so its
/// expand control remains visible when collapsed.
@MainActor final class TitleBarLeading: NSTitlebarAccessoryViewController {
    var onToggleSidebar: (() -> Void)?
    var onSearch: (() -> Void)?
    private let sidebar = ChromeIconButton(symbol: "line.3.horizontal", label: "")
    private let search = ChromeIconButton(symbol: "magnifyingglass", label: "Search All Notes")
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

/// The controls at the right of the title bar: Back, Forward, the Editing/Reading pill, the note's menu and the
/// phone link.
@MainActor final class TitleBarTrailing: NSTitlebarAccessoryViewController {
    var onBack: (() -> Void)?
    var onForward: (() -> Void)?
    var onMore: ((NSView) -> Void)?
    var onPhone: ((NSView) -> Void)?
    let mode = ModeButton()
    private let backButton = ChromeIconButton(symbol: "arrow.left", label: "Go Back")
    private let forwardButton = ChromeIconButton(symbol: "arrow.right", label: "Go Forward")
    private let more = ChromeIconButton(symbol: "ellipsis", label: "More")
    private let phone = ChromeIconButton(symbol: "iphone", label: "Phone link")
    private var steps = (back: false, forward: false)
    /// Greyed and dead while Settings covers the window.
    var inert = false { didSet { mode.inert = inert; more.isEnabled = !inert; phone.isEnabled = !inert; show(canGoBack: steps.back, canGoForward: steps.forward) } }

    init() {
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .right
        backButton.onClick = { [weak self] in self?.onBack?() }
        forwardButton.onClick = { [weak self] in self?.onForward?() }
        more.onClick = { [weak self] in guard let self else { return }; self.onMore?(self.more) }
        phone.onClick = { [weak self] in guard let self else { return }; self.onPhone?(self.phone) }
        // The link's state is the Tablet mark's colour, never a second indicator (tablet-tools-v1 B.7).
        phone.image = PenGlyphView.image(PenArtData.tablet, points: 20)
        view = titleBarRow([backButton, forwardButton, mode, more, phone], width: 250, edge: .trailing)
        show(canGoBack: false, canGoForward: false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func show(canGoBack: Bool, canGoForward: Bool) {
        steps = (canGoBack, canGoForward)
        backButton.isEnabled = canGoBack && !inert
        forwardButton.isEnabled = canGoForward && !inert
    }
    func showPhone(colour: NSColor, tip: String) {
        phone.contentTintColor = colour
        phone.toolTip = tip
        phone.setAccessibilityValue(tip)
    }
    func updateHotkeys(_ store: HotkeyStore) {
        backButton.toolTip = store.hint(.goBack)
        forwardButton.toolTip = store.hint(.goForward)
        mode.shortcut = store.binding(for: .toggleReading)?.compact ?? ""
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

/// "Reading" or "Editing", with a small eye or pencil: the state, and a click switches it. A note that cannot be
/// written says "Read-only" and takes no click.
package final class ModeButton: HandView {
    package var onClick: (() -> Void)?
    var shortcut = "⌘E" { didSet { update() } }
    var inert = false { didSet { alphaValue = inert ? 0.35 : 1; hover = false } }
    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private var hover = false { didSet { needsDisplay = true; update() } }
    private var reading = false
    private var readOnly = false
    package override var clickable: Bool { !readOnly && !inert }
    package override var isFlipped: Bool { true }

    package override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 11)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
        let row = NSStackView(views: [icon, label])
        row.spacing = 4
        row.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 9)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        isHidden = true
    }
    package required init?(coder: NSCoder) { fatalError("not used") }

    /// What the shown note is doing now; nil hides the pill (no note shown).
    package func show(reading: Bool?, readOnly: Bool = false) {
        isHidden = reading == nil
        self.reading = reading ?? false
        self.readOnly = readOnly
        update()
    }
    package var debugTitle: String? { isHidden ? nil : label.stringValue }
    package func debugClick() { click() }

    private func update() {
        label.stringValue = readOnly ? "Read-only" : reading ? "Reading" : "Editing"
        icon.image = NSImage(systemSymbolName: readOnly || reading ? "eye" : "pencil", accessibilityDescription: nil)
        let hint = shortcut.isEmpty ? "" : " (\(shortcut))"
        window?.invalidateCursorRects(for: self)
        toolTip = readOnly ? "From the phone · read-only until sync"
            : (reading ? "Reading view: nothing can be changed. Switch to editing" : "Editing: switch to Reading view") + hint
        setAccessibilityLabel(label.stringValue)
        setAccessibilityEnabled(!readOnly && !inert)
        let colour = readOnly || reading || hover ? Theme.ink : Theme.muted
        label.textColor = colour; icon.contentTintColor = colour
    }
    package override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        if hover && !readOnly { Theme.hover.setFill(); path.fill() }
        Theme.hairline.setStroke(); path.lineWidth = 1; path.stroke()
    }
    package override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); update(); needsDisplay = true }
    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self))
    }
    package override func mouseEntered(with event: NSEvent) { hover = !inert }
    package override func mouseExited(with event: NSEvent) { hover = false }
    // The title bar would otherwise take the press to drag the window.
    package override var mouseDownCanMoveWindow: Bool { false }
    package override func mouseDown(with event: NSEvent) { click() }
    package override func accessibilityPerformPress() -> Bool { click(); return true }
    private func click() { if clickable { onClick?() } }
}
