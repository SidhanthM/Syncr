import AppKit

/// The controls of the Settings panel: plain rounded shapes, and the accent only for what has the keys. Every one is
/// reached by Tab (`SettingsWindow.moveFocus`) and draws its own ring.
extension NSView {
    func trackHover(_ active: NSTrackingArea.Options = .activeInKeyWindow) {
        // Only our own: a tooltip is a tracking area too, and removing them all silently drops it.
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, active, .inVisibleRect], owner: self))
    }
}

/// Moves `change` over `duration` for a view on screen; at once with Reduce motion or with no window.
@MainActor func settingsAnimate(_ view: NSView, duration: CFTimeInterval = Motion.quick, _ change: (_ animated: Bool) -> Void) {
    guard view.window != nil, !AppPreferences.shared.reducedMotion else { change(false); return }
    NSAnimationContext.runAnimationGroup { context in
        context.duration = duration; context.timingFunction = Motion.easeOut
        change(true)
    }
}

// MARK: Switch

private final class SettingsKnob: NSView {
    var on = false { didSet { needsDisplay = true } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        (on ? Theme.buttonText : Theme.muted).setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}

/// A pill, filled when on and hollow when off. The knob slides.
@MainActor package final class SettingsSwitch: HandView {
    var onChange: ((Bool) -> Void)?
    package var state: NSControl.StateValue { didSet { if state != oldValue { place() } } }
    package var isEnabled = true { didSet { alphaValue = isEnabled ? 1 : 0.4; window?.invalidateCursorRects(for: self) } }
    package override var clickable: Bool { isEnabled }
    private let knob = SettingsKnob()
    private static let size = NSSize(width: 40, height: 24)

    init(value: Bool, label: String, action: @escaping (Bool) -> Void) {
        state = value ? .on : .off
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        onChange = action
        addSubview(knob)
        knob.frame = knobFrame; knob.on = value
        // A switch and a button beside other things keep their own width.
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityElement(true); setAccessibilityRole(.checkBox); setAccessibilitySubrole(.switch); setAccessibilityLabel(label)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    private var knobFrame: NSRect { NSRect(x: state == .on ? 21 : 5, y: 5, width: 14, height: 14) }
    private func place() {
        knob.on = state == .on
        settingsAnimate(self) { animated in if animated { knob.animator().frame = knobFrame } else { knob.frame = knobFrame } }
        needsDisplay = true
    }
    package override var isFlipped: Bool { true }
    package override var intrinsicContentSize: NSSize { Self.size }
    package override var acceptsFirstResponder: Bool { isEnabled }
    package override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    package override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    package override func draw(_ dirtyRect: NSRect) {
        let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 10, yRadius: 10)
        (state == .on ? Theme.button : Theme.well).setFill(); pill.fill()
        (state == .on ? Theme.button : Theme.hairlineStrong).setStroke(); pill.stroke()
        if window?.firstResponder === self { PenEdge.focusRing(bounds.insetBy(dx: 1, dy: 1), radius: 11) }
    }
    package func performClick(_ sender: Any?) {
        guard isEnabled else { return }
        state = state == .on ? .off : .on
        NSAccessibility.post(element: self, notification: .valueChanged)
        onChange?(state == .on)
    }
    package override func mouseDown(with event: NSEvent) {}
    package override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { performClick(nil) } }
    package override func keyDown(with event: NSEvent) { if event.keyCode == 49 { performClick(nil) } else { super.keyDown(with: event) } }
    package override func accessibilityValue() -> Any? { NSNumber(value: state == .on ? 1 : 0) }
    package override func accessibilityPerformPress() -> Bool { performClick(nil); return isEnabled }
}

// MARK: Segments

/// The raised face under the chosen word.
private final class SettingsThumb: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        Theme.lifted.setFill(); shape.fill()
        Theme.hairlineStrong.setStroke(); shape.stroke()
    }
}

private final class SettingsSegment: HandView {
    let title: String
    var chosen = false { didSet { needsDisplay = true } }
    var run: (() -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }
    init(_ title: String) {
        self.title = title
        let width = ceil((title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width) + 24
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        setAccessibilityElement(true); setAccessibilityRole(.radioButton); setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() { super.updateTrackingAreas(); trackHover() }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { run?() } }
    override func accessibilityValue() -> Any? { NSNumber(value: chosen ? 1 : 0) }
    override func accessibilityPerformPress() -> Bool { run?(); return true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        if hovering, !chosen { Theme.hover.setFill(); NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill() }
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: chosen ? Theme.ink : Theme.soft]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2), withAttributes: attrs)
    }
}

/// Pick one: a strip of words in a well, with a raised face under the chosen one, which slides to the next.
@MainActor package final class SettingsSegments: NSView {
    package private(set) var selected: Int
    var onChange: ((Int) -> Void)?
    private let thumb = SettingsThumb()
    private let segments: [SettingsSegment]
    private static let height: CGFloat = 32

    init(titles: [String], selected: Int, label: String, action: @escaping (Int) -> Void) {
        self.selected = selected
        segments = titles.map(SettingsSegment.init)
        super.init(frame: .zero)
        onChange = action
        addSubview(thumb)
        var x = PenEdge.ring + 5
        for (index, segment) in segments.enumerated() {
            segment.setFrameOrigin(NSPoint(x: x, y: PenEdge.ring + 4)); x = segment.frame.maxX
            segment.chosen = index == selected
            segment.run = { [weak self] in self?.choose(index) }
            addSubview(segment)
        }
        setFrameSize(NSSize(width: x + 5 + PenEdge.ring, height: Self.height + PenEdge.ring * 2))
        thumb.frame = segments[selected].frame
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityElement(true); setAccessibilityRole(.radioGroup); setAccessibilityLabel(label)
        setAccessibilityChildren(segments)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    /// The chosen one, without telling `onChange`.
    func select(_ index: Int) {
        guard segments.indices.contains(index), index != selected else { return }
        selected = index
        for (i, segment) in segments.enumerated() { segment.chosen = i == index }
        let frame = segments[index].frame
        settingsAnimate(self) { animated in if animated { thumb.animator().frame = frame } else { thumb.frame = frame } }
    }
    private func choose(_ index: Int) {
        guard index != selected, segments.indices.contains(index) else { return }
        select(index)
        NSAccessibility.post(element: segments[index], notification: .valueChanged)
        onChange?(index)
    }
    package override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: PenEdge.ring, left: PenEdge.ring, bottom: PenEdge.ring, right: PenEdge.ring) }
    package override var intrinsicContentSize: NSSize { NSSize(width: (segments.last?.frame.maxX ?? 0) + 5 - PenEdge.ring, height: Self.height) }
    package override var acceptsFirstResponder: Bool { true }
    package override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    package override func draw(_ dirtyRect: NSRect) {
        let well = NSBezierPath(roundedRect: bounds.insetBy(dx: PenEdge.ring + 0.5, dy: PenEdge.ring + 0.5), xRadius: SheetKit.radius, yRadius: SheetKit.radius)
        Theme.well.setFill(); well.fill()
        Theme.hairlineStrong.setStroke(); well.stroke()
        if window?.firstResponder === self { PenEdge.focusRing(bounds.insetBy(dx: 1, dy: 1)) }
    }
    package override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123, 126: choose(selected - 1)
        case 124, 125: choose(selected + 1)
        default: super.keyDown(with: event)
        }
    }
}

// MARK: Picker

/// A field that opens a list of its own in place of the system pop-up. Items are told apart by ID: two may share a title.
@MainActor package final class SettingsPicker: HandView {
    package struct Item: Equatable {
        package let id: String, title: String
        /// Quiet words at the right of the list's row.
        let detail: String
        package init(id: String, title: String, detail: String = "") { self.id = id; self.title = title; self.detail = detail }
    }
    package private(set) var items: [Item] = []
    package private(set) var selectedID: String?
    /// Shown while nothing is selected.
    var placeholder = "" { didSet { needsDisplay = true } }
    package var onChange: ((String) -> Void)?
    package var isEnabled = true { didSet { alphaValue = isEnabled ? 1 : 0.6; if !isEnabled { list?.close() }; window?.invalidateCursorRects(for: self) } }
    package override var clickable: Bool { isEnabled }
    private var list: SettingsList?
    /// At the end of a row: as wide as its words.
    fileprivate let plain: Bool
    /// The list opens with a field that filters it by these words; nil for a short list.
    fileprivate let search: String?

    package init(label: String, plain: Bool = false, search: String? = nil) {
        self.plain = plain; self.search = search
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true); setAccessibilityRole(.popUpButton); setAccessibilityLabel(label)
        setContentCompressionResistancePriority(plain ? .defaultHigh : .defaultLow, for: .horizontal)
        if plain { setContentHuggingPriority(.required, for: .horizontal) }
        heightAnchor.constraint(equalToConstant: plain ? 28 : SheetKit.controlHeight).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    package var selectedTitle: String? { items.first { $0.id == selectedID }?.title }
    /// What the list offers and what is chosen in it, without telling `onChange`.
    package func set(_ items: [Item], selected: String?) {
        if items == self.items && selected == self.selectedID { return }
        if items != self.items { list?.close() }
        self.items = items; selectedID = selected
        invalidateIntrinsicContentSize(); needsDisplay = true
    }
    package func select(_ id: String?) { set(items, selected: id) }
    fileprivate func pick(_ id: String) {
        guard id != selectedID else { return }
        selectedID = id; needsDisplay = true
        if plain { invalidateIntrinsicContentSize() }
        NSAccessibility.post(element: self, notification: .valueChanged)
        onChange?(id)
    }
    package override var isFlipped: Bool { true }
    package override var intrinsicContentSize: NSSize {
        if plain { return NSSize(width: ceil(((selectedTitle ?? placeholder) as NSString).size(withAttributes: [.font: Theme.font]).width) + 42, height: 28) }
        let widest = items.map { ($0.title as NSString).size(withAttributes: [.font: Theme.font]).width }.max() ?? 0
        return NSSize(width: ceil(widest) + 48, height: SheetKit.controlHeight)
    }
    package override var acceptsFirstResponder: Bool { isEnabled }
    package override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    package override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    package override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: SheetKit.radius, yRadius: SheetKit.radius)
        Theme.well.setFill(); shape.fill()
        Theme.hairlineStrong.setStroke(); shape.stroke()
        if window?.firstResponder === self { PenEdge.focusRing(bounds.insetBy(dx: 1, dy: 1), radius: SheetKit.radius - 0.5) }
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingTail
        let title = selectedTitle
        let text = NSAttributedString(string: title ?? placeholder, attributes: [.font: Theme.font, .paragraphStyle: paragraph,
                                                                                .foregroundColor: title == nil ? Theme.muted : Theme.ink])
        let height = text.size().height
        text.draw(in: NSRect(x: 10, y: (bounds.height - height) / 2, width: max(0, bounds.width - 36), height: height))
        PenGlyphView.fill(PenArtData.page_open, in: NSRect(x: bounds.width - 24, y: bounds.midY - 7, width: 14, height: 14), Theme.muted)
    }
    /// `keyboard`: closing puts the focus back here.
    package func open(keyboard: Bool) {
        guard isEnabled, !items.isEmpty, list == nil else { return }
        // Over the panel, so the focus stays in Settings; a form outside one holds its own.
        var cover: NSView = self
        while let up = cover.superview, !(cover is SettingsOverlay) { cover = up }
        let list = SettingsList(picker: self, cover: cover, keyboard: keyboard)
        self.list = list
        cover.addSubview(list)
        list.show()
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }
    fileprivate func listClosed() { list = nil }
    package override func mouseDown(with event: NSEvent) { open(keyboard: false) }
    package override func keyDown(with event: NSEvent) {
        if [49, 36, 76, 125].contains(event.keyCode) { open(keyboard: true) } else { super.keyDown(with: event) }
    }
    package override func accessibilityValue() -> Any? { selectedTitle ?? placeholder }
    package override func accessibilityPerformPress() -> Bool { open(keyboard: true); return isEnabled }
}

private final class SettingsListRow: HandView {
    let title: String, detail: String, chosen: Bool
    var lit = false { didSet { if lit != oldValue { needsDisplay = true } } }
    var run: (() -> Void)?
    init(_ item: SettingsPicker.Item, chosen: Bool) {
        title = item.title; detail = item.detail; self.chosen = chosen
        super.init(frame: .zero)
        toolTip = detail.isEmpty ? title : "\(title), \(detail)"
        setAccessibilityElement(true); setAccessibilityRole(.menuItem); setAccessibilityLabel(title); setAccessibilitySelected(chosen)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { run?() } }
    override func accessibilityPerformPress() -> Bool { run?(); return true }
    override func draw(_ dirtyRect: NSRect) {
        if lit { Theme.hover.setFill(); NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1), xRadius: 6, yRadius: 6).fill() }
        if chosen {
            PenGlyphView.fill(PenArtData.check, in: NSRect(x: 7, y: bounds.midY - 8, width: 16, height: 16), Theme.accent)
        }
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingTail
        let text = NSAttributedString(string: title, attributes: [.font: Theme.font, .foregroundColor: Theme.ink, .paragraphStyle: paragraph])
        let height = text.size().height
        var end = bounds.width - 8
        if !detail.isEmpty {
            let quiet = NSAttributedString(string: detail, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                                                                        .foregroundColor: Theme.muted, .paragraphStyle: paragraph])
            // The name keeps its room; the detail is what is cut.
            let size = quiet.size(), width = min(ceil(size.width), max(0, end - 42 - ceil(text.size().width)))
            quiet.draw(in: NSRect(x: end - width, y: (bounds.height - size.height) / 2, width: width, height: size.height))
            end -= width + 12
        }
        text.draw(in: NSRect(x: 30, y: (bounds.height - height) / 2, width: max(0, end - 30), height: height))
    }
}

private final class SettingsListSurface: RaisedSurface {
    override func updateLayer() { super.updateLayer(); layer?.backgroundColor = Theme.highest.cgColor }
    override func mouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

private final class SettingsListDocument: NSView {
    var rowHeight: CGFloat = 30
    var onHoverRow: ((Int) -> Void)?
    override var isFlipped: Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with event: NSEvent) {
        let y = convert(event.locationInWindow, from: nil).y
        guard y >= 0 else { return }
        onHoverRow?(Int(y / rowHeight))
    }
}

/// An open picker: a cover that takes the clicks and scrolls that miss the list (and closes it), and the list on it, which
/// holds the keyboard. With a search field, the field has the keys and the arrows and Return still work the rows.
@MainActor final class SettingsList: NSView, NSSearchFieldDelegate {
    fileprivate(set) weak var picker: SettingsPicker?
    private let keyboard: Bool
    private let surface = SettingsListSurface(radius: 10)
    private let allRows: [SettingsListRow]
    private let searchText: [String]
    private var rows: [SettingsListRow] = []
    /// Indices into `picker.items` / `allRows` currently shown.
    private var found: [Int]
    private var lit = 0
    private let field: NSSearchField?
    private let document = SettingsListDocument()
    private let nothing = SettingsUI.label("Nothing matches", size: 12, colour: Theme.muted)
    private var typed = "", typedAt: TimeInterval = 0
    private static let rowHeight: CGFloat = 30, pad: CGFloat = 5, tallest: CGFloat = 280

    fileprivate init(picker: SettingsPicker, cover: NSView, keyboard: Bool) {
        self.picker = picker; self.keyboard = keyboard
        allRows = picker.items.map { SettingsListRow($0, chosen: $0.id == picker.selectedID) }
        searchText = picker.items.map { "\($0.title) \($0.detail) \($0.id)" }
        found = Array(picker.items.indices)
        field = picker.search.map { _ in NSSearchField() }
        super.init(frame: cover.bounds)
        // The first layout of the window it sits in.
        cover.layoutSubtreeIfNeeded()
        frame = cover.bounds
        // This view lies over the cover, so the cover's points are its own; it is not in the window yet to convert by itself.
        // Over the overlay, which is not flipped: y grows upwards.
        let anchor = cover.convert(picker.bounds, from: picker)
        let below = anchor.minY - 12, above = bounds.height - anchor.maxY - 12
        let top: CGFloat = field == nil ? 0 : 38
        let wanted = min(Self.tallest, CGFloat(picker.items.count) * Self.rowHeight + Self.pad * 2) + top
        let down = wanted <= below || below >= above
        let height = min(wanted, max(Self.rowHeight + Self.pad * 2 + top, down ? below : above))
        // At least a readable width, also in a form that has not been sized.
        let width = max(field == nil ? 220 : 340, min(anchor.width, bounds.width - 16))
        // A row's words stand at the right, so their list ends where they do.
        let left = picker.plain ? max(8, anchor.maxX - width) : min(anchor.minX, bounds.width - width - 8)
        surface.frame = NSRect(x: left, y: down ? anchor.minY - 4 - height : anchor.maxY + 4,
                               width: width, height: height)
        addSubview(surface)
        let scroll = NSScrollView(frame: NSRect(x: Self.pad, y: Self.pad + top, width: width - Self.pad * 2, height: height - Self.pad * 2 - top))
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.borderType = .noBorder
        document.rowHeight = Self.rowHeight
        document.onHoverRow = { [weak self] index in self?.light(index, scroll: false) }
        scroll.documentView = document
        surface.addSubview(scroll)
        if let field {
            field.placeholderString = picker.search; field.delegate = self
            field.setAccessibilityLabel(picker.search)
            let box = SettingsFieldBox(field, height: 32)
            surface.addSubview(box); surface.addSubview(nothing)
            nothing.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                box.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 6), box.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -6),
                box.topAnchor.constraint(equalTo: surface.topAnchor, constant: 6),
                nothing.centerXAnchor.constraint(equalTo: surface.centerXAnchor), nothing.topAnchor.constraint(equalTo: box.bottomAnchor, constant: 14)
            ])
        }
        surface.setAccessibilityElement(true); surface.setAccessibilityRole(.menu)
        surface.setAccessibilityLabel(picker.accessibilityLabel()); surface.setAccessibilityChildren((field.map { [$0] } ?? []) + [scroll])
        fill()
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    private func fill() {
        for row in rows { row.lit = false; row.removeFromSuperview() }
        let width = (document.enclosingScrollView?.frame.width ?? 0)
        document.frame = NSRect(x: 0, y: 0, width: width, height: CGFloat(found.count) * Self.rowHeight)
        rows = found.enumerated().map { index, itemIndex in
            let row = allRows[itemIndex]
            row.frame = NSRect(x: 0, y: CGFloat(index) * Self.rowHeight, width: width, height: Self.rowHeight)
            row.run = { [weak self] in self?.pick(index) }
            document.addSubview(row)
            return row
        }
        nothing.isHidden = !rows.isEmpty
        lit = 0
    }
    func controlTextDidChange(_ obj: Notification) {
        guard let field else { return }
        let query = field.stringValue
        found = searchText.indices.filter { SettingsCatalog.matches(query, in: searchText[$0]) }
        fill()
        light(0, scroll: true)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(moveDown(_:)): light(min(lit + 1, rows.count - 1), scroll: true)
        case #selector(moveUp(_:)): light(max(lit - 1, 0), scroll: true)
        case #selector(insertNewline(_:)): pick(lit)
        case #selector(cancelOperation(_:)): close()
        default: return false
        }
        return true
    }
    fileprivate func show() {
        window?.makeFirstResponder(field ?? self)
        light(picker?.items.firstIndex { $0.id == picker?.selectedID } ?? 0, scroll: true)
        Dither.fade(surface, duration: Motion.menu)
    }
    func close() {
        guard superview != nil else { return }
        let held = window?.firstResponder === self || field?.currentEditor() != nil
        removeFromSuperview()
        picker?.listClosed()
        // Back to the picker for the keyboard; a mouse's pick leaves no ring behind.
        if held, let picker, let window = picker.window { window.makeFirstResponder(keyboard ? picker : nil) }
    }
    private func light(_ index: Int, scroll: Bool) {
        guard rows.indices.contains(index) else { return }
        if rows.indices.contains(lit) { rows[lit].lit = false }
        lit = index
        rows[lit].lit = true
        if scroll { rows[lit].scrollToVisible(rows[lit].bounds) }
        NSAccessibility.post(element: rows[lit], notification: .focusedUIElementChanged)
    }
    private func pick(_ index: Int) {
        guard let picker, found.indices.contains(index) else { return }
        let id = picker.items[found[index]].id
        close()
        picker.pick(id)
    }
    /// Typing jumps to the next row whose title begins with what was typed in the last second.
    private func type(_ characters: String, at time: TimeInterval) {
        guard let picker else { return }
        if time - typedAt > 1 { typed = "" }
        typedAt = time; typed += characters
        let count = picker.items.count, start = typed.count == 1 ? lit + 1 : lit
        let found = (0..<count).map { (start + $0) % count }.first {
            picker.items[$0].title.range(of: typed, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil
        }
        if let found { light(found, scroll: true) }
    }
    override var acceptsFirstResponder: Bool { true }
    override var accessibilityFocusedUIElement: Any? { rows.indices.contains(lit) ? rows[lit] : self }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { close() }
    override func rightMouseDown(with event: NSEvent) { close() }
    override func scrollWheel(with event: NSEvent) { close() }
    override func setFrameSize(_ newSize: NSSize) {
        let resized = superview != nil && newSize != frame.size
        super.setFrameSize(newSize)
        // The window changed under the list: it would no longer sit on its field.
        if resized { DispatchQueue.main.async { [weak self] in self?.close() } }
    }
    override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); autoresizingMask = [.width, .height] }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125: light(min(lit + 1, rows.count - 1), scroll: true)
        case 126: light(max(lit - 1, 0), scroll: true)
        case 36, 76: pick(lit)
        case 49 where event.timestamp - typedAt > 1: pick(lit)
        case 53, 48: close()
        default:
            guard let characters = event.characters, !characters.isEmpty, event.modifierFlags.isDisjoint(with: [.command, .control]) else {
                return super.keyDown(with: event)
            }
            type(characters, at: event.timestamp)
        }
    }
}

// MARK: Fields

/// A `SheetField`'s box around a field this panel needs as AppKit's own kind (search, secure, number, or a text view's
/// scroller): a well with a hairline that turns rose while you type in it.
@MainActor final class SettingsFieldBox: NSView {
    private weak var field: NSView?
    /// Shown in the needs-you colour: what was typed cannot be used.
    var invalid = false { didSet { if invalid != oldValue { needsDisplay = true } } }
    private var watch: NSKeyValueObservation?

    /// `content` fills the box; `focus` is what holds the keyboard when that is not `content` itself.
    init(_ content: NSView, focus: NSView? = nil, height: CGFloat = SheetKit.controlHeight, side: CGFloat = 10) {
        field = focus ?? content
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        var leading = content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: side)
        if content is NSSearchField { leading = addGlass(before: content, side: side) }
        if let text = content as? NSTextField {
            text.isBezeled = false; text.isBordered = false; text.drawsBackground = false; text.focusRingType = .none
            text.font = Theme.font; text.textColor = Theme.ink
            text.cell?.usesSingleLineMode = true; text.cell?.isScrollable = true; text.cell?.wraps = false
            content.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        } else {
            NSLayoutConstraint.activate([content.topAnchor.constraint(equalTo: topAnchor, constant: 2),
                                         content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)])
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height),
            leading, content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -side)
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    /// The magnifier, beside the field. The field's own is taken out: without a bezel its words begin under it once they are edited.
    private func addGlass(before field: NSView, side: CGFloat) -> NSLayoutConstraint {
        ((field as? NSSearchField)?.cell as? NSSearchFieldCell)?.searchButtonCell = nil
        let glass = NSImageView(image: PenGlyphView.image(PenArtData.search, points: 15))
        glass.contentTintColor = Theme.muted
        glass.setAccessibilityElement(false)
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor, constant: side), glass.centerYAnchor.constraint(equalTo: centerYAnchor),
            glass.widthAnchor.constraint(equalToConstant: 15), glass.heightAnchor.constraint(equalToConstant: 15)
        ])
        return field.leadingAnchor.constraint(equalTo: glass.trailingAnchor, constant: 5)
    }
    private var focused: Bool {
        guard let field, let first = window?.firstResponder else { return false }
        return first === field || (first as? NSTextView)?.delegate === field
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        watch = window?.observe(\.firstResponder) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.needsDisplay = true
                // The field editor is in place only after the change.
                DispatchQueue.main.async { self?.dressEditor() }
            }
        }
    }
    /// The theme's caret and a rose selection in place of the system highlight.
    private func dressEditor() {
        guard focused, let editor = window?.firstResponder as? NSTextView else { return }
        editor.insertionPointColor = Theme.ink
        editor.selectedTextAttributes = [.backgroundColor: Theme.accent.withAlphaComponent(0.34), .foregroundColor: Theme.ink]
        needsDisplay = true
    }
    override var isFlipped: Bool { true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func mouseDown(with event: NSEvent) { if let field { window?.makeFirstResponder(field) } }
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: SheetKit.radius, yRadius: SheetKit.radius)
        Theme.well.setFill(); shape.fill()
        (invalid ? Theme.needsYou : focused ? Theme.accent : Theme.hairlineStrong).setStroke(); shape.lineWidth = focused || invalid ? 1.5 : 1; shape.stroke()
    }
}
