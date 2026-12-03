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

// MARK: Choices

/// What the sheets' drawn controls share. Tab reaches them and keys work them; a click leaves the focus where it was, so picking a
/// colour keeps the caret in the name field. Each draws the rose ring while it is focused.
@MainActor class SheetControl: NSView {
    var takesFocus: Bool { true }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { takesFocus && NSApp?.currentEvent?.type != .leftMouseDown }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func keyDown(with event: NSEvent) { if !press(key: event.keyCode) { super.keyDown(with: event) } }
    /// Whether the control used the key: space 49, left 123, right 124, down 125.
    func press(key: UInt16) -> Bool { false }
    func drawFocusRing(_ shape: NSBezierPath) {
        guard window?.firstResponder === self else { return }
        Theme.accent.setStroke(); shape.lineWidth = 2; shape.stroke()
    }
}

/// Two to five choices side by side with one chosen, in place of NSSegmentedControl. The chosen one is lifted out of the
/// well with a hairline; a choice is words or a small drawing.
@MainActor final class ChoiceStrip: SheetControl {
    struct Choice {
        var title: String
        /// A drawing in place of the words, stroked in the words' colour inside the given rect.
        var glyph: ((NSRect) -> NSBezierPath)? = nil
    }
    let choices: [Choice]
    var selected: Int { didSet { selected = max(0, min(selected, choices.count - 1)); needsDisplay = true; setAccessibilityValue(chosenTitle) } }
    /// nil with no choices.
    private var chosenTitle: String? { choices.indices.contains(selected) ? choices[selected].title : nil }
    var onChange: ((Int) -> Void)?
    var isEnabled = true { didSet { needsDisplay = true } }
    private var hover: Int? { didSet { if hover != oldValue { needsDisplay = true } } }
    private let segment: CGFloat
    private static let font = NSFont.systemFont(ofSize: 12.5), chosenFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)

    init(_ choices: [Choice], selected: Int = 0, segmentWidth: CGFloat? = nil, label: String) {
        self.choices = choices; self.selected = max(0, min(selected, choices.count - 1))
        segment = segmentWidth ?? (choices.map { ceil(($0.title as NSString).size(withAttributes: [.font: Self.chosenFont]).width) + 26 }.max() ?? 60)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true); setAccessibilityRole(.radioGroup); setAccessibilityLabel(label)
        setAccessibilityValue(chosenTitle)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var intrinsicContentSize: NSSize { NSSize(width: segment * CGFloat(choices.count) + 4, height: SheetKit.controlHeight) }
    override var takesFocus: Bool { isEnabled }
    override func press(key: UInt16) -> Bool {
        switch key {
        case 49: _ = accessibilityPerformPress()
        case 123, 124: choose(selected + (key == 124 ? 1 : -1))
        default: return false
        }
        return true
    }
    private func choose(_ index: Int) {
        guard isEnabled, choices.indices.contains(index), index != selected else { return }
        selected = index; onChange?(index)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    private func index(at event: NSEvent) -> Int? {
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.contains(p) else { return nil }
        return min(choices.count - 1, max(0, Int((p.x - 2) / segment)))
    }
    override func mouseMoved(with event: NSEvent) { hover = isEnabled ? index(at: event) : nil }
    override func mouseExited(with event: NSEvent) { hover = nil }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if let i = index(at: event) { choose(i) }
    }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, !choices.isEmpty else { return false }
        choose((selected + 1) % choices.count); return true
    }

    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let track = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: SheetKit.radius, yRadius: SheetKit.radius)
            Theme.well.setFill(); track.fill()
            Theme.hairline.setStroke(); track.lineWidth = 1; track.stroke()
            for (i, choice) in choices.enumerated() {
                let r = NSRect(x: 2 + CGFloat(i) * segment, y: 2, width: segment, height: bounds.height - 4)
                let chosen = i == selected
                if chosen || hover == i {
                    let pill = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: SheetKit.radius - 2, yRadius: SheetKit.radius - 2)
                    (chosen ? SheetKit.chosen : Theme.hover).setFill(); pill.fill()
                    if chosen { Theme.hairlineStrong.setStroke(); pill.lineWidth = 1; pill.stroke() }
                }
                let colour = !isEnabled ? Theme.muted.withAlphaComponent(0.6) : chosen ? Theme.ink : Theme.soft
                if let glyph = choice.glyph {
                    let path = glyph(NSRect(x: r.midX - 8, y: r.midY - 8, width: 16, height: 16))
                    colour.setStroke(); path.lineWidth = 1.3; path.stroke()
                } else {
                    let attrs: [NSAttributedString.Key: Any] = [.font: chosen ? Self.chosenFont : Self.font, .foregroundColor: colour]
                    let size = (choice.title as NSString).size(withAttributes: attrs)
                    (choice.title as NSString).draw(at: NSPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2), withAttributes: attrs)
                }
            }
            drawFocusRing(NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: SheetKit.radius, yRadius: SheetKit.radius))
        }
    }

    /// A page outline, portrait or landscape, for an orientation strip.
    static func pageGlyph(landscape: Bool) -> (NSRect) -> NSBezierPath {
        { r in
            let w: CGFloat = landscape ? 14 : 10, h: CGFloat = landscape ? 10 : 14
            return NSBezierPath(roundedRect: NSRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h), xRadius: 1.5, yRadius: 1.5)
        }
    }
}

/// A round colour to pick, or the theme's own paper (split light and dark). The chosen one wears the rose ring.
@MainActor final class ColourSwatch: SheetControl {
    enum Fill { case colour([UInt8]), themePaper }
    let fill: Fill
    var selected = false { didSet { if selected != oldValue { needsDisplay = true; setAccessibilityValue(selected ? "Selected" : nil) } } }
    var onPick: (() -> Void)?
    /// A swatch whose row is asleep still draws but ignores the pointer.
    var isEnabled = true { didSet { setAccessibilityEnabled(isEnabled); if !isEnabled { hovering = false } } }
    private var hovering = false { didSet { needsDisplay = true } }
    static let side: CGFloat = 30

    init(_ fill: Fill, label: String, onPick: (() -> Void)? = nil) {
        self.fill = fill; self.onPick = onPick
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: Self.side).isActive = true
        heightAnchor.constraint(equalToConstant: Self.side).isActive = true
        setAccessibilityElement(true); setAccessibilityRole(.radioButton); setAccessibilityLabel(label)
        toolTip = label
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var takesFocus: Bool { isEnabled }
    override func press(key: UInt16) -> Bool { key == 49 && accessibilityPerformPress() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = isEnabled }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) { onPick?() } }
    override func accessibilityPerformPress() -> Bool { guard isEnabled else { return false }; onPick?(); return true }

    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let c = NSPoint(x: bounds.midX, y: bounds.midY)
            let dot = NSBezierPath(ovalIn: NSRect(x: c.x - 10, y: c.y - 10, width: 20, height: 20))
            switch fill {
            case .colour(let rgb):
                NSColor(srgbRed: CGFloat(rgb[0]) / 255, green: CGFloat(rgb[1]) / 255, blue: CGFloat(rgb[2]) / 255, alpha: 1).setFill(); dot.fill()
            case .themePaper:
                NSGraphicsContext.saveGraphicsState()
                dot.addClip()
                NSColor(argb: ThemeTokens.page(false)).setFill(); dot.bounds.fill()
                let half = NSBezierPath()
                half.move(to: NSPoint(x: dot.bounds.maxX, y: dot.bounds.minY))
                half.line(to: NSPoint(x: dot.bounds.maxX, y: dot.bounds.maxY)); half.line(to: NSPoint(x: dot.bounds.minX, y: dot.bounds.maxY)); half.close()
                NSColor(argb: ThemeTokens.page(true)).setFill(); half.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            Theme.hairlineStrong.setStroke(); dot.lineWidth = 1; dot.stroke()
            if selected || hovering {
                let ring = NSBezierPath(ovalIn: NSRect(x: c.x - 13.5, y: c.y - 13.5, width: 27, height: 27))
                (selected ? Theme.accent : Theme.hairlineStrong).setStroke(); ring.lineWidth = 1.5; ring.stroke()
            }
            drawFocusRing(NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1)))
        }
    }
}

/// A tiny sheet of paper with a pattern on it (blank, lined, dotted, grid) and its name below. The chosen one wears the rose ring.
@MainActor final class PatternTile: SheetControl {
    let pattern: String, title: String
    var selected = false { didSet { if selected != oldValue { needsDisplay = true; setAccessibilityValue(selected ? "Selected" : nil) } } }
    var onPick: (() -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }
    static let size = NSSize(width: 64, height: 62)
    private static let tile = NSRect(x: 0, y: 0, width: 64, height: 42)

    init(pattern: String, title: String, onPick: (() -> Void)? = nil) {
        self.pattern = pattern; self.title = title; self.onPick = onPick
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: Self.size.width).isActive = true
        heightAnchor.constraint(equalToConstant: Self.size.height).isActive = true
        setAccessibilityElement(true); setAccessibilityRole(.radioButton); setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func press(key: UInt16) -> Bool { key == 49 && accessibilityPerformPress() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { onPick?() } }
    override func accessibilityPerformPress() -> Bool { onPick?(); return true }

    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let r = Self.tile.insetBy(dx: 1.5, dy: 1.5)
            let shape = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
            Theme.page.setFill(); shape.fill()
            NSGraphicsContext.saveGraphicsState(); shape.addClip()
            Theme.muted.withAlphaComponent(0.7).setFill()
            let step: CGFloat = 7
            switch pattern {
            case "lines", "grid":
                var y = r.minY + step; while y < r.maxY - 1 { NSRect(x: r.minX, y: y, width: r.width, height: 0.75).fill(); y += step }
                if pattern == "grid" { var x = r.minX + step; while x < r.maxX - 1 { NSRect(x: x, y: r.minY, width: 0.75, height: r.height).fill(); x += step } }
            case "dots":
                var y = r.minY + step
                while y < r.maxY - 1 {
                    var x = r.minX + step; while x < r.maxX - 1 { NSBezierPath(ovalIn: NSRect(x: x - 0.8, y: y - 0.8, width: 1.6, height: 1.6)).fill(); x += step }
                    y += step
                }
            default: break
            }
            NSGraphicsContext.restoreGraphicsState()
            (selected ? Theme.accent : hovering ? Theme.muted : Theme.hairlineStrong).setStroke()
            shape.lineWidth = selected ? 1.5 : 1; shape.stroke()
            drawFocusRing(NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6))
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5, weight: selected ? .medium : .regular),
                                                        .foregroundColor: selected ? Theme.ink : Theme.soft]
            let size = (title as NSString).size(withAttributes: attrs)
            (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: Self.tile.maxY + 4), withAttributes: attrs)
        }
    }
}

// MARK: Slider and menu

/// A slider with a thin track and an ink knob, in place of the system's blue one.
@MainActor final class ThinSliderCell: NSSliderCell {
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let track = NSRect(x: rect.minX + 2, y: rect.midY - 1.5, width: rect.width - 4, height: 3)
        Theme.hairlineStrong.setFill(); NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5).fill()
        let knob = knobRect(flipped: flipped)
        let filled = NSRect(x: track.minX, y: track.minY, width: max(0, knob.midX - track.minX), height: 3)
        Theme.soft.setFill(); NSBezierPath(roundedRect: filled, xRadius: 1.5, yRadius: 1.5).fill()
    }
    override func drawKnob(_ knobRect: NSRect) {
        let d: CGFloat = 14
        let r = NSRect(x: knobRect.midX - d / 2, y: knobRect.midY - d / 2, width: d, height: d)
        let knob = NSBezierPath(ovalIn: r)
        Theme.ink.setFill(); knob.fill()
        Theme.panel.setStroke(); knob.lineWidth = 2; knob.stroke()
    }

    static func slider(value: Double, min: Double, max: Double, label: String) -> NSSlider {
        let slider = NSSlider()
        slider.cell = ThinSliderCell()
        slider.minValue = min; slider.maxValue = max; slider.doubleValue = value
        slider.isContinuous = true; slider.focusRingType = .none
        slider.setAccessibilityLabel(label)
        slider.translatesAutoresizingMaskIntoConstraints = false
        return slider
    }
}

/// A choice from a list that opens as a menu, drawn like a `SheetField`, in place of NSPopUpButton.
@MainActor final class MenuField: SheetControl {
    struct Item { var title: String; var detail: String? = nil }
    let items: [Item]
    var selected: Int { didSet { selected = max(0, min(selected, items.count - 1)); needsDisplay = true; setAccessibilityValue(chosenTitle) } }
    /// nil with no items.
    private var chosenTitle: String? { items.indices.contains(selected) ? items[selected].title : nil }
    var onChange: ((Int) -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }

    init(_ items: [Item], selected: Int = 0, label: String) {
        self.items = items; self.selected = max(0, min(selected, items.count - 1))
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: SheetKit.controlHeight).isActive = true
        setAccessibilityElement(true); setAccessibilityRole(.popUpButton); setAccessibilityLabel(label)
        setAccessibilityValue(chosenTitle)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func press(key: UInt16) -> Bool {
        guard key == 49 || key == 125 else { return false }
        return accessibilityPerformPress()
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { openMenu() }
    override func accessibilityPerformPress() -> Bool { openMenu(); return !items.isEmpty }

    private func openMenu() {
        guard !items.isEmpty else { return }
        let menu = NSMenu()
        menu.font = SheetKit.font
        for (i, item) in items.enumerated() {
            let row = NSMenuItem(title: item.title, action: #selector(pick(_:)), keyEquivalent: "")
            row.target = self; row.tag = i; row.state = i == selected ? .on : .off
            if let detail = item.detail {
                let title = NSMutableAttributedString(string: item.title, attributes: [.font: SheetKit.font])
                title.append(NSAttributedString(string: "   " + detail, attributes: [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.secondaryLabelColor]))
                row.attributedTitle = title
            }
            menu.addItem(row)
        }
        menu.popUp(positioning: menu.item(at: selected), at: NSPoint(x: -10, y: 3), in: self)
    }
    @objc private func pick(_ sender: NSMenuItem) {
        guard sender.tag != selected else { return }
        selected = sender.tag; onChange?(sender.tag)
    }

    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: SheetKit.radius, yRadius: SheetKit.radius)
            (hovering ? SheetKit.chosen : Theme.well).setFill(); shape.fill()
            Theme.hairlineStrong.setStroke(); shape.lineWidth = 1; shape.stroke()
            let attrs: [NSAttributedString.Key: Any] = [.font: SheetKit.font, .foregroundColor: Theme.ink]
            let title = (chosenTitle ?? "") as NSString
            let size = title.size(withAttributes: attrs)
            title.draw(at: NSPoint(x: 10, y: (bounds.height - size.height) / 2), withAttributes: attrs)
            if let chevron = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold).applying(.init(paletteColors: [Theme.muted]))) {
                let s = chevron.size
                chevron.draw(in: NSRect(x: bounds.width - 10 - s.width, y: (bounds.height - s.height) / 2, width: s.width, height: s.height))
            }
            drawFocusRing(NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: SheetKit.radius, yRadius: SheetKit.radius))
        }
    }
}

// MARK: Page preview

/// A small sheet of the chosen paper lying on the desk, drawn to the chosen shape, with what it is written underneath.
@MainActor final class PagePreview: NSView {
    var options = NewNoteOptions() { didSet { needsDisplay = true } }
    /// The ruling and paper colour (the New note sheet), or only the shape (Page size).
    var showsPaper = true { didSet { needsDisplay = true } }
    /// The line under the page; nil writes the size.
    var caption: String? { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    /// "A4 · Portrait · 210 × 297 mm", or what is wrong with a custom size.
    static func describe(_ options: NewNoteOptions) -> (text: String, wrong: Bool) {
        guard let e = options.extent else { return ("Each side between 10 and 2000 mm", true) }
        let w = Double(e.width / NewNoteOptions.unitsPerMM), h = Double(e.height / NewNoteOptions.unitsPerMM)
        let name = options.size == "Custom" ? "Custom" : options.size
        return ("\(name) · \(w > h ? "Landscape" : "Portrait") · \(mm(w)) × \(mm(h)) mm", false)
    }
    static func mm(_ v: Double) -> String { abs(v - v.rounded()) < 0.05 ? String(Int(v.rounded())) : String(format: "%.1f", v) }

    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let desk = NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12)
            Theme.well.setFill(); desk.fill()
            let said = Self.describe(options)
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: said.wrong ? Theme.needsYou : Theme.muted]
            let line = (caption ?? said.text) as NSString
            let lineSize = line.size(withAttributes: attrs)
            line.draw(at: NSPoint(x: (bounds.width - lineSize.width) / 2, y: bounds.height - 16 - lineSize.height), withAttributes: attrs)
            guard let e = options.extent else { return }
            let area = NSRect(x: 24, y: 24, width: bounds.width - 48, height: bounds.height - 48 - 28)
            let scale = min(area.width / CGFloat(e.width), area.height / CGFloat(e.height))
            let size = NSSize(width: (CGFloat(e.width) * scale).rounded(), height: (CGFloat(e.height) * scale).rounded())
            let r = NSRect(x: (area.midX - size.width / 2).rounded(), y: (area.midY - size.height / 2).rounded(), width: size.width, height: size.height)
            let paper = NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.28); shadow.shadowBlurRadius = 12; shadow.shadowOffset = NSSize(width: 0, height: -3)
            shadow.set()
            if showsPaper, let p = options.paper { NSColor(srgbRed: CGFloat(p[0]) / 255, green: CGFloat(p[1]) / 255, blue: CGFloat(p[2]) / 255, alpha: 1).setFill() }
            else { Theme.page.setFill() }
            paper.fill()
            NSGraphicsContext.restoreGraphicsState()
            if showsPaper, options.template != "none" {
                NSGraphicsContext.saveGraphicsState(); paper.addClip()
                let c = options.patternColour
                NSColor(srgbRed: CGFloat(c[0]) / 255, green: CGFloat(c[1]) / 255, blue: CGFloat(c[2]) / 255, alpha: CGFloat(options.patternOpacity)).setFill()
                let step = CGFloat(82.6) * scale
                let rule = max(0.6, CGFloat(PagePaper.ruling) * scale), dot = max(0.7, CGFloat(PagePaper.dotRadius) * scale)
                if step > 2 {
                    var y = r.minY + step
                    while y < r.maxY {
                        if options.template == "dots" {
                            var x = r.minX + step
                            while x < r.maxX { NSBezierPath(ovalIn: NSRect(x: x - dot, y: y - dot, width: dot * 2, height: dot * 2)).fill(); x += step }
                        } else { NSRect(x: r.minX, y: y - rule / 2, width: r.width, height: rule).fill() }
                        y += step
                    }
                    if options.template == "grid" { var x = r.minX + step; while x < r.maxX { NSRect(x: x - rule / 2, y: r.minY, width: rule, height: r.height).fill(); x += step } }
                }
                NSGraphicsContext.restoreGraphicsState()
            }
            Theme.hairlineStrong.setStroke(); paper.lineWidth = 1; paper.stroke()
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
