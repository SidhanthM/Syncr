import AppKit

/// The controls of the Settings panel: the pen's two lines (`PenEdge`), and the accent only for what has the keys. Every one is
/// reached by Tab (`SettingsWindow.moveFocus`) and draws its own ring.
extension NSView {
    /// The rose ring of a focused control. `SettingsWindow` redraws a control when the focus comes or goes.
    func drawFocusRing(_ rect: NSRect, radius: CGFloat) {
        guard window?.firstResponder === self else { return }
        let ring = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        Theme.accent.setStroke(); ring.lineWidth = 2; ring.stroke()
    }
    func trackHover() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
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
        let dot = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.7, dy: 0.7))
        if on { Theme.button.setFill(); NSBezierPath(ovalIn: bounds).fill() }
        else { Theme.muted.setStroke(); dot.lineWidth = 1.4; dot.stroke() }
    }
}

/// A small drawn switch, and the word beside it that says which. The knob slides.
@MainActor package final class SettingsSwitch: HandView {
    var onChange: ((Bool) -> Void)?
    package var state: NSControl.StateValue { didSet { if state != oldValue { place() } } }
    package var isEnabled = true { didSet { alphaValue = isEnabled ? 1 : 0.4; window?.invalidateCursorRects(for: self) } }
    package override var clickable: Bool { isEnabled }
    private let knob = SettingsKnob()
    /// The word's 22 points and a gap, then the pill of 38 by 22 with the keyboard's ring outside it.
    private static let size = NSSize(width: 76, height: 28)
    private var pill: NSRect { NSRect(x: 35, y: 3, width: 38, height: 22) }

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
    private var knobFrame: NSRect { NSRect(x: pill.minX + (state == .on ? 21 : 5), y: pill.minY + 5, width: 12, height: 12) }
    private func place() {
        knob.on = state == .on
        settingsAnimate(self) { animated in if animated { knob.animator().frame = knobFrame } else { knob.frame = knobFrame } }
        needsDisplay = true
    }
    package override var isFlipped: Bool { true }
    /// The pill ends where a button's edge does: at the alignment rect, the keyboard's ring outside it.
    package override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 0, bottom: 0, right: PenEdge.ring) }
    package override var intrinsicContentSize: NSSize { NSSize(width: Self.size.width - PenEdge.ring, height: Self.size.height) }
    package override var acceptsFirstResponder: Bool { isEnabled }
    package override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    package override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    package override func draw(_ dirtyRect: NSRect) {
        PenEdge.line(PenEdge.outline(pill.insetBy(dx: 0.8, dy: 0.8)), state == .on ? Theme.button : Theme.muted)
        if window?.firstResponder === self { PenEdge.focusRing(pill.insetBy(dx: -2, dy: -2)) }
        let word = (state == .on ? "On" : "Off") as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: Theme.soft]
        let size = word.size(withAttributes: attrs)
        word.draw(at: NSPoint(x: pill.minX - 10 - size.width, y: pill.midY - size.height / 2), withAttributes: attrs)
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

/// The pen line round the chosen word.
private final class SettingsThumb: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) { PenEdge.line(PenEdge.outline(bounds.insetBy(dx: 0.8, dy: 0.8)), Theme.ink) }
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
        if hovering, !chosen { Theme.hover.setFill(); NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12).fill() }
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: chosen ? Theme.ink : Theme.soft]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2), withAttributes: attrs)
    }
}

/// Pick one: one dotted edge round the words, and the pen line round the chosen one, which slides to the next.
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
        PenEdge.dots(PenEdge.outline(bounds.insetBy(dx: PenEdge.ring + 0.8, dy: PenEdge.ring + 0.8)), Theme.muted)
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
        package init(id: String, title: String) { self.id = id; self.title = title }
    }
    package private(set) var items: [Item] = []
    package private(set) var selectedID: String?
    /// Shown while nothing is selected.
    var placeholder = "" { didSet { needsDisplay = true } }
    package var onChange: ((String) -> Void)?
    package var isEnabled = true { didSet { alphaValue = isEnabled ? 1 : 0.6; if !isEnabled { list?.close() }; window?.invalidateCursorRects(for: self) } }
    package override var clickable: Bool { isEnabled }
    private var list: SettingsList?
    /// At the end of a row: plain words and a small arrow, no box.
    fileprivate let plain: Bool

    package init(label: String, plain: Bool = false) {
        self.plain = plain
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
        if plain { return NSSize(width: ceil(((selectedTitle ?? placeholder) as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width) + 18, height: 28) }
        let widest = items.map { ($0.title as NSString).size(withAttributes: [.font: Theme.font]).width }.max() ?? 0
        return NSSize(width: ceil(widest) + 48, height: SheetKit.controlHeight)
    }
    package override var acceptsFirstResponder: Bool { isEnabled }
    package override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    package override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    package override func draw(_ dirtyRect: NSRect) {
        if plain {
            if window?.firstResponder === self { PenEdge.focusRing(bounds.insetBy(dx: 1, dy: 1)) }
            let words: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: Theme.soft]
            let text = (selectedTitle ?? placeholder) as NSString, size = text.size(withAttributes: words)
            let room = min(size.width, bounds.width - 18)
            let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingTail
            text.draw(in: NSRect(x: bounds.maxX - 12 - room, y: bounds.midY - size.height / 2, width: ceil(room), height: size.height),
                      withAttributes: words.merging([.paragraphStyle: paragraph]) { a, _ in a })
            PenEdge.arrow(at: bounds.maxX - 7, midY: bounds.midY, Theme.soft)
            return
        }
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: SheetKit.radius, yRadius: SheetKit.radius)
        Theme.well.setFill(); shape.fill()
        Theme.hairlineStrong.setStroke(); shape.stroke()
        drawFocusRing(bounds.insetBy(dx: 1, dy: 1), radius: SheetKit.radius - 0.5)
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
    let title: String, chosen: Bool
    var lit = false { didSet { if lit != oldValue { needsDisplay = true } } }
    var run: (() -> Void)?
    var hovered: (() -> Void)?
    init(title: String, chosen: Bool) {
        self.title = title; self.chosen = chosen
        super.init(frame: .zero)
        toolTip = title
        setAccessibilityElement(true); setAccessibilityRole(.menuItem); setAccessibilityLabel(title); setAccessibilitySelected(chosen)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() { super.updateTrackingAreas(); trackHover() }
    override func mouseEntered(with event: NSEvent) { hovered?() }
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
        text.draw(in: NSRect(x: 30, y: (bounds.height - height) / 2, width: max(0, bounds.width - 38), height: height))
    }
}

private final class SettingsListSurface: RaisedSurface {
    override func updateLayer() { super.updateLayer(); layer?.backgroundColor = Theme.highest.cgColor }
    override func mouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

private final class SettingsListDocument: NSView { override var isFlipped: Bool { true } }

/// An open picker: a cover that takes the clicks and scrolls that miss the list (and closes it), and the list on it, which
/// holds the keyboard.
@MainActor final class SettingsList: NSView {
    fileprivate(set) weak var picker: SettingsPicker?
    private let keyboard: Bool
    private let surface = SettingsListSurface(radius: 10)
    private var rows: [SettingsListRow] = []
    private var lit = 0
    private var typed = "", typedAt: TimeInterval = 0
    private static let rowHeight: CGFloat = 30, pad: CGFloat = 5, tallest: CGFloat = 280

    fileprivate init(picker: SettingsPicker, cover: NSView, keyboard: Bool) {
        self.picker = picker; self.keyboard = keyboard
        super.init(frame: cover.bounds)
        // The first layout of the window it sits in.
        cover.layoutSubtreeIfNeeded()
        frame = cover.bounds
        // This view lies over the cover, so the cover's points are its own; it is not in the window yet to convert by itself.
        // Over the overlay, which is not flipped: y grows upwards.
        let anchor = cover.convert(picker.bounds, from: picker)
        let below = anchor.minY - 12, above = bounds.height - anchor.maxY - 12
        let wanted = min(Self.tallest, CGFloat(picker.items.count) * Self.rowHeight + Self.pad * 2)
        let down = wanted <= below || below >= above
        let height = min(wanted, max(Self.rowHeight + Self.pad * 2, down ? below : above))
        // At least a readable width, also in a form that has not been sized.
        let width = max(220, min(anchor.width, bounds.width - 16))
        // A row's words stand at the right, so their list ends where they do.
        let left = picker.plain ? max(8, anchor.maxX - width) : min(anchor.minX, bounds.width - width - 8)
        surface.frame = NSRect(x: left, y: down ? anchor.minY - 4 - height : anchor.maxY + 4,
                               width: width, height: height)
        addSubview(surface)
        let scroll = NSScrollView(frame: NSRect(x: Self.pad, y: Self.pad, width: width - Self.pad * 2, height: height - Self.pad * 2))
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.borderType = .noBorder
        let document = SettingsListDocument(frame: NSRect(x: 0, y: 0, width: scroll.frame.width, height: CGFloat(picker.items.count) * Self.rowHeight))
        for (index, item) in picker.items.enumerated() {
            let row = SettingsListRow(title: item.title, chosen: item.id == picker.selectedID)
            row.frame = NSRect(x: 0, y: CGFloat(index) * Self.rowHeight, width: document.frame.width, height: Self.rowHeight)
            row.hovered = { [weak self] in self?.light(index, scroll: false) }
            row.run = { [weak self] in self?.pick(index) }
            rows.append(row); document.addSubview(row)
        }
        scroll.documentView = document
        surface.addSubview(scroll)
        surface.setAccessibilityElement(true); surface.setAccessibilityRole(.menu)
        surface.setAccessibilityLabel(picker.accessibilityLabel()); surface.setAccessibilityChildren(rows)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    fileprivate func show() {
        window?.makeFirstResponder(self)
        light(picker?.items.firstIndex { $0.id == picker?.selectedID } ?? 0, scroll: true)
        Dither.fade(surface, duration: Motion.menu)
    }
    func close() {
        guard superview != nil else { return }
        let held = window?.firstResponder === self
        removeFromSuperview()
        picker?.listClosed()
        // Back to the picker for the keyboard; a mouse's pick leaves no ring behind.
        if held, let picker, let window = picker.window { window.makeFirstResponder(keyboard ? picker : nil) }
    }
    private func light(_ index: Int, scroll: Bool) {
        guard rows.indices.contains(index) else { return }
        rows[lit].lit = false
        lit = index
        rows[lit].lit = true
        if scroll { rows[lit].scrollToVisible(rows[lit].bounds) }
        NSAccessibility.post(element: rows[lit], notification: .focusedUIElementChanged)
    }
    private func pick(_ index: Int) {
        guard let picker, picker.items.indices.contains(index) else { return }
        let id = picker.items[index].id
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

/// A slider: the part behind the knob drawn, the part ahead in dots, the same two lines as every button.
final class SettingsSliderCell: NSSliderCell {
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let x = knobRect(flipped: flipped).midX, y = rect.midY
        let drawn = NSBezierPath()
        drawn.move(to: NSPoint(x: rect.minX + 1, y: y + 0.4))
        drawn.curve(to: NSPoint(x: max(rect.minX + 1, x - 6), y: y), controlPoint1: NSPoint(x: rect.minX + (x - rect.minX) * 0.35, y: y - 0.7),
                    controlPoint2: NSPoint(x: rect.minX + (x - rect.minX) * 0.65, y: y - 0.7))
        drawn.lineWidth = 1.7; drawn.lineCapStyle = .round
        Theme.ink.setStroke(); drawn.stroke()
        if x + 11 < rect.maxX - 1 { PenEdge.dots([NSPoint(x: x + 11, y: y), NSPoint(x: rect.maxX - 1, y: y)], Theme.muted, loop: false) }
    }
    override func drawKnob(_ knobRect: NSRect) {
        let circle = NSRect(x: knobRect.midX - 6, y: knobRect.midY - 6, width: 12, height: 12)
        Theme.ink.setFill(); NSBezierPath(ovalIn: circle).fill()
        guard let view = controlView, view.window?.firstResponder === view else { return }
        let ring = NSBezierPath(ovalIn: circle.insetBy(dx: -3, dy: -3))
        Theme.accent.setStroke(); ring.lineWidth = 2; ring.stroke()
    }
}
