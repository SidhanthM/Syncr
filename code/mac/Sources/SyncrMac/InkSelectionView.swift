import AppKit
import SyncrCore

/// One glyph button: a feathered glyph in a cell, quiet until hovered.
@MainActor final class InkGlyphButton: HandView {
    var art: PenArtData.Art { didSet { needsDisplay = true } }
    var tint: NSColor { didSet { needsDisplay = true } }
    var selected = false { didSet { needsDisplay = true } }
    var run: (() -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }
    private let glyph: CGFloat
    private let cell: CGFloat

    private let onPaper: Bool
    private let word: NSAttributedString?

    /// `word`: shown after the glyph. `onPaper`: the button lies on the page (a card's), not on a themed surface.
    init(_ art: PenArtData.Art, label: String, word: String? = nil, tint: NSColor? = nil, cell: CGFloat = 34, glyph: CGFloat = 20, onPaper: Bool = false, run: @escaping () -> Void) {
        self.art = art; self.tint = tint ?? (onPaper ? Paper.ink : Theme.ink); self.run = run; self.cell = cell; self.glyph = glyph; self.onPaper = onPaper
        self.word = word.map { NSAttributedString(string: $0, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: onPaper ? Paper.ink : Theme.ink]) }
        super.init(frame: NSRect(x: 0, y: 0, width: cell + (self.word.map { ceil($0.size().width) + 6 } ?? 0), height: cell))
        toolTip = label
        setAccessibilityRole(.button); setAccessibilityLabel(label)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { frame.size }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { run?() } }
    override func accessibilityPerformPress() -> Bool { run?(); return run != nil }
    override func draw(_ dirtyRect: NSRect) {
        if selected || hovering {
            (selected ? (onPaper ? Paper.accentSoft : Theme.accentSoft) : (onPaper ? Paper.hover : Theme.hover)).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
        }
        tint.setFill()
        PenGlyphView.path(art, in: CGRect(x: (cell - glyph) / 2, y: (bounds.height - glyph) / 2, width: glyph, height: glyph)).fill()
        word?.draw(at: NSPoint(x: cell - 3, y: (bounds.height - (word?.size().height ?? 0)) / 2))
    }
}

/// The raised look of window chrome (panel fill, hairline, soft shadow), used by the selection pill, Style panel and pad bar
/// options.
@MainActor package class RaisedSurface: NSView {
    package init(radius: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius; layer?.borderWidth = 1
        layer?.shadowOpacity = 0.22; layer?.shadowRadius = 8; layer?.shadowOffset = CGSize(width: 0, height: -2)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    package override var isFlipped: Bool { true }
    package override var wantsUpdateLayer: Bool { true }
    package override func updateLayer() {
        layer?.backgroundColor = Theme.lifted.cgColor
        layer?.borderColor = Theme.muted.withAlphaComponent(0.35).cgColor
        layer?.shadowColor = NSColor.black.cgColor
    }
    package override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The menu above the box: Ask and Draw where there is something to ask about, then Style, Copy, Cut, Duplicate, Delete.
@MainActor final class InkPill: RaisedSurface {
    static let cell: CGFloat = 36
    private(set) var style: InkGlyphButton!
    private let asking: [InkGlyphButton]
    private var editing: [InkGlyphButton] = []
    private var shownOffer: (ask: Bool, draw: Bool)?
    init(session: InkEditSession, ask: @escaping () -> Void, draw: @escaping () -> Void, openStyle: @escaping () -> Void) {
        asking = AskPill.buttons(ask: ask, draw: draw)
        super.init(radius: 12)
        style = InkGlyphButton(PenArtData.style, label: "Style", cell: Self.cell) { openStyle() }
        editing = [
            style,
            InkGlyphButton(PenArtData.copy, label: "Copy", cell: Self.cell) { [weak session] in session?.copySelection() },
            InkGlyphButton(PenArtData.cut, label: "Cut", cell: Self.cell) { [weak session] in session?.cutSelection() },
            InkGlyphButton(PenArtData.duplicate, label: "Duplicate", cell: Self.cell) { [weak session] in session?.duplicateSelection() },
            InkGlyphButton(PenArtData.bin, label: "Delete", tint: Theme.disconnected, cell: Self.cell) { [weak session] in session?.deleteSelection() },
        ]
        for button in asking + editing { addSubview(button) }
        offer(ask: false, draw: false)
        setAccessibilityLabel("Selection actions")
    }
    func offer(ask: Bool, draw: Bool) {
        if let shownOffer, shownOffer == (ask, draw) { return }
        shownOffer = (ask, draw)
        asking[0].isHidden = !ask; asking[1].isHidden = !draw
        var x: CGFloat = 4
        for button in asking + editing where !button.isHidden { button.frame.origin = NSPoint(x: x, y: 4); x = button.frame.maxX }
        setFrameSize(NSSize(width: x + 4, height: 8 + Self.cell))
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// The Paste pill a tap with the Lasso tool offers on empty paper.
@MainActor final class InkPastePill: RaisedSurface {
    init(run: @escaping () -> Void) {
        super.init(radius: 12)
        let b = InkGlyphButton(PenArtData.paste, label: "Paste", cell: InkPill.cell, run: run)
        b.frame.origin = NSPoint(x: 4, y: 4)
        addSubview(b)
        let label = NSTextField(labelWithString: "Paste")
        label.font = .systemFont(ofSize: 12.5); label.textColor = Theme.ink
        label.frame = NSRect(x: 4 + InkPill.cell, y: 4 + (InkPill.cell - 16) / 2, width: 40, height: 16)
        addSubview(label)
        setFrameSize(NSSize(width: 8 + InkPill.cell + 44, height: 8 + InkPill.cell))
        setAccessibilityLabel("Paste")
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// The Style panel: five colours and the colour panel, the thickness slider (a quarter to four times), the four pen types.
@MainActor final class InkStylePanel: RaisedSurface {
    private weak var session: InkEditSession?
    private let slider = NSSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let factor = NSTextField(labelWithString: "1×")
    /// The panel reports every step of a drag; one command is made once it settles.
    private let colourPanel = InkColourPanel(settle: 0.45)
    static let width: CGFloat = 244, height: CGFloat = 148

    init(session: InkEditSession) {
        self.session = session
        super.init(radius: 12)
        setFrameSize(NSSize(width: Self.width, height: Self.height))
        for (i, colour) in InkColour.allNamed.enumerated() {
            let dot = InkColourDot(colour) { [weak self] in self?.session?.style(.ink(.named(colour))) }
            dot.frame = NSRect(x: 14 + CGFloat(i) * 30, y: 14, width: 24, height: 24)
            addSubview(dot)
        }
        let wheel = InkColourDot(nil) { [weak self] in self?.colourPanel.show(starting: nil) }
        wheel.frame = NSRect(x: 14 + 5 * 30, y: 14, width: 24, height: 24)
        addSubview(wheel)
        colourPanel.onPick = { [weak self] ink in self?.session?.style(.ink(.custom(ink))) }
        let thin = NSTextField(labelWithString: "–"), thick = NSTextField(labelWithString: "+")
        for l in [thin, thick] { l.font = .systemFont(ofSize: 15, weight: .medium); l.textColor = Theme.muted; l.alignment = .center }
        thin.frame = NSRect(x: 12, y: 54, width: 16, height: 20); thick.frame = NSRect(x: Self.width - 56, y: 54, width: 16, height: 20)
        slider.frame = NSRect(x: 30, y: 54, width: Self.width - 90, height: 20)
        slider.isContinuous = true; slider.target = self; slider.action = #selector(sliderMoved(_:))
        slider.setAccessibilityLabel("Thickness")
        factor.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular); factor.textColor = Theme.muted
        factor.alignment = .right; factor.frame = NSRect(x: Self.width - 40, y: 56, width: 30, height: 16)
        for v in [thin, thick, slider, factor] as [NSView] { addSubview(v) }
        let pens: [(InkTool, PenArtData.Art, String)] = [(.fountain, PenArtData.fountain, "Fountain pen"), (.ballpoint, PenArtData.ballpoint, "Ballpoint pen"),
                                                         (.fineliner, PenArtData.fineliner, "Fineliner pen"), (.highlighter, PenArtData.highlighter, "Highlighter")]
        for (i, (tool, art, label)) in pens.enumerated() {
            let b = InkGlyphButton(art, label: label, cell: 40, glyph: 26) { [weak self] in self?.session?.style(.pen(tool)) }
            b.frame.origin = NSPoint(x: 12 + CGFloat(i) * 54, y: 92)
            addSubview(b)
        }
        setAccessibilityLabel("Style")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func reset() { slider.floatValue = 0.5; factor.stringValue = "1×" }

    /// While dragged the selected strokes show the thickness they would get; letting go commits it once (one command, one undo step).
    @objc private func sliderMoved(_ sender: NSSlider) {
        let f = Thickness.factor(sender.floatValue)
        factor.stringValue = f >= 1 ? String(format: "%.1f×", f) : String(format: "%.2f×", f)
        if NSApp.currentEvent?.type == .leftMouseUp {
            session?.style(.scale(f))
            reset()
        } else {
            session?.previewThickness(f)
        }
    }
}

/// A colour dot of the Style panel (nil: the system colour panel, drawn as a ring of the five).
@MainActor final class InkColourDot: HandView {
    private let colour: InkColour?
    private let run: () -> Void
    init(_ colour: InkColour?, run: @escaping () -> Void) {
        self.colour = colour; self.run = run
        super.init(frame: .zero)
        toolTip = colour.map { InkChoice.name($0).capitalized } ?? "More colours"
        setAccessibilityRole(.button); setAccessibilityLabel(toolTip ?? "")
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { run() } }
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let r = bounds.insetBy(dx: 2, dy: 2)
        if let colour {
            PadInkColour.nsColor(.named(colour), dark: dark).setFill()
            NSBezierPath(ovalIn: r).fill()
        } else {
            // A ring of the five inks: the colour panel.
            let all = InkColour.allNamed
            for (i, c) in all.enumerated() {
                let a0 = CGFloat(i) / 5 * 360, a1 = CGFloat(i + 1) / 5 * 360
                let p = NSBezierPath()
                p.appendArc(withCenter: NSPoint(x: r.midX, y: r.midY), radius: r.width / 2 - 1.5, startAngle: a0, endAngle: a1)
                p.lineWidth = 3
                PadInkColour.nsColor(.named(c), dark: dark).setStroke(); p.stroke()
            }
        }
        Theme.muted.withAlphaComponent(0.5).setStroke()
        let ring = NSBezierPath(ovalIn: r); ring.lineWidth = 1; ring.stroke()
    }
}

/// The overlay as a plain view, for the checks.
@MainActor package func inkSelectionView(_ session: InkEditSession) -> NSView { InkSelectionOverlay(session: session) }

/// Lays the selection and its controls over the note. It takes the mouse only on the box, a handle or a control, and other
/// clicks pass to the note and end the selection.
@MainActor final class InkSelectionOverlay: NSView {
    let session: InkEditSession
    /// Canvas to view: left and top of the view in canvas units, and view points per canvas unit.
    var mapping: (left: CGFloat, top: CGFloat, scale: CGFloat) = (0, 0, 1) { didSet { if mapping != oldValue { refresh() } } }
    private var pill: InkPill!
    private let style: InkStylePanel
    private var pastePill: InkPastePill!
    private var styleOpen = false
    /// What Ask and Draw may do with what is selected now.
    var offers: () -> (ask: Bool, draw: Bool) = { (false, false) }
    var ask: () -> Void = {}, draw: () -> Void = {}

    init(session: InkEditSession) {
        self.session = session
        style = InkStylePanel(session: session)
        super.init(frame: .zero)
        pill = InkPill(session: session, ask: { [weak self] in self?.act { $0.ask() } }, draw: { [weak self] in self?.act { $0.draw() } },
                       openStyle: { [weak self] in self?.toggleStyle() })
        pastePill = InkPastePill { [weak self] in
            guard let self, let at = self.session.pastePrompt else { return }
            self.session.paste(at: at)
        }
        for v in [pill, style, pastePill] as [NSView] { v.isHidden = true; addSubview(v) }
        session.changed = { [weak self] in self?.refresh() }
        session.ownsWindowPoint = { [weak self] event in self?.owns(event) ?? false }
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }

    func toView(_ p: Pt) -> CGPoint { CGPoint(x: (CGFloat(p.x) - mapping.left) * mapping.scale, y: (CGFloat(p.y) - mapping.top) * mapping.scale) }
    func toCanvas(_ p: CGPoint) -> Pt { Pt(Float(p.x / mapping.scale + mapping.left), Float(p.y / mapping.scale + mapping.top)) }

    func debugOpenStyle() { styleOpen = session.selection != nil; refresh() }
    /// The ask reads the selection first; then the box goes, to show the answer.
    private func act(_ action: (InkSelectionOverlay) -> Void) { action(self); session.clearSelection() }
    private func toggleStyle() { styleOpen.toggle(); if styleOpen { style.reset() }; refresh() }

    /// Draws again and puts the controls where the box is.
    func refresh() {
        needsDisplay = true
        let frame = session.frame()
        if frame == nil || frame?.dragging == true { styleOpen = false }
        let showPill = frame != nil && frame?.dragging == false
        pill.isHidden = !showPill
        style.isHidden = !(showPill && styleOpen)
        if let frame, showPill {
            let may = offers()
            pill.offer(ask: may.ask, draw: may.draw)
            pill.style.tint = frame.ink.map { PadInkColour.nsColor($0, dark: isDark) } ?? Theme.accent
            let box = viewRect(frame.resting)
            let screen = InkBounds(left: 0, top: 0, right: Float(bounds.width), bottom: Float(bounds.height))
            // The room the turn handle needs above the box: its offset, its radius and the gap.
            let above = Float(28 + 5 + 8)
            let at = PillPlacement.place(box: box, width: Float(pill.frame.width), height: Float(pill.frame.height), screen: screen, gap: 8, margin: 8, gapAbove: above)
            pill.setFrameOrigin(NSPoint(x: CGFloat(at.x), y: CGFloat(at.y)))
            if styleOpen {
                // Clear of both the pill and the box (as on the phone), so the strokes stay in view while the slider previews them.
                let p = pill.frame
                let both = InkBounds(left: min(Float(p.minX), box.left), top: min(Float(p.minY), box.top), right: max(Float(p.maxX), box.right), bottom: max(Float(p.maxY), box.bottom))
                let at = PillPlacement.place(box: both, width: Float(InkStylePanel.width), height: Float(InkStylePanel.height), screen: screen, gap: 8, margin: 8)
                style.setFrameOrigin(NSPoint(x: CGFloat(at.x), y: CGFloat(at.y)))
            }
        }
        if let at = session.pastePrompt, frame == nil {
            let screen = InkBounds(left: 0, top: 0, right: Float(bounds.width), bottom: Float(bounds.height))
            let p = PillPlacement.pasteAt(Pt(Float(toView(at).x), Float(toView(at).y)), width: Float(pastePill.frame.width), height: Float(pastePill.frame.height), screen: screen, margin: 8)
            pastePill.setFrameOrigin(NSPoint(x: CGFloat(p.x), y: CGFloat(p.y)))
            pastePill.isHidden = false
        } else { pastePill.isHidden = true }
    }

    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
    /// The Style glyph's tint is the selection's ink as this theme shows it.
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }

    private func viewRect(_ b: InkBounds) -> InkBounds {
        let a = toView(Pt(b.left, b.top)), c = toView(Pt(b.right, b.bottom))
        return InkBounds(left: Float(a.x), top: Float(a.y), right: Float(c.x), bottom: Float(c.y))
    }

    // MARK: Hit testing and the mouse

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        for v in [pill, style, pastePill] as [NSView] where !v.isHidden && v.frame.contains(local) { return v.hitTest(local) ?? v }
        guard session.selection != nil, session.hit(toCanvas(local)) != nil else { return nil }
        return self
    }

    /// Whether a click belongs to the selection's own controls (so it must not end the selection).
    private func owns(_ event: NSEvent) -> Bool {
        guard event.window === window else { return true }
        let local = convert(event.locationInWindow, from: nil)
        for v in [pill, style, pastePill] as [NSView] where !v.isHidden && v.frame.contains(local) { return true }
        return session.selection != nil && session.hit(toCanvas(local)) != nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { _ = session.mouseDown(toCanvas(convert(event.locationInWindow, from: nil))) }
    override func mouseDragged(with event: NSEvent) { session.mouseDragged(toCanvas(convert(event.locationInWindow, from: nil))) }
    override func mouseUp(with event: NSEvent) { session.mouseUp() }

    override func resetCursorRects() {
        guard let frame = session.frame() else { return }
        let r = viewRect(frame.resting)
        addCursorRect(CGRect(x: CGFloat(r.left), y: CGFloat(r.top), width: CGFloat(r.width), height: CGFloat(r.height)), cursor: .openHand)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let ink = Paper.ink
        // The thickness slider's preview: each changed stroke's line at the width it would get, in its own ink.
        for preview in session.thicknessPreview.values where preview.points.count > 0 {
            let path = NSBezierPath()
            let pts = preview.points.map(toView)
            path.move(to: pts[0])
            for p in pts.dropFirst() { path.line(to: p) }
            if pts.count == 1 { path.line(to: pts[0]) }
            path.lineWidth = CGFloat(preview.width) * mapping.scale
            path.lineCapStyle = .round; path.lineJoinStyle = .round
            let rgba = MeshRenderer.colour(preview.colour, custom: preview.custom, dark: isDark, highlighter: preview.highlighter)
            NSColor(srgbRed: CGFloat(rgba.x), green: CGFloat(rgba.y), blue: CGFloat(rgba.z), alpha: CGFloat(rgba.w)).setStroke()
            path.stroke()
        }
        // The lasso and the box it leaves, as the phone draws them: dotted, in the theme's accent.
        let accent = Theme.accent
        if session.lasso.count > 1 {
            let path = NSBezierPath()
            if session.lassoIsBox, let a = session.lasso.first, let b = session.lasso.last {
                let p = toView(a), q = toView(b)
                path.appendRect(NSRect(x: min(p.x, q.x), y: min(p.y, q.y), width: abs(p.x - q.x), height: abs(p.y - q.y)))
            } else {
                let pts = session.lasso.map(toView)
                path.move(to: pts[0])
                for p in pts.dropFirst() { path.line(to: p) }
            }
            dash(path, width: 1.5, colour: accent)
        }
        guard let frame = session.frame() else { return }
        for t in frame.texts { dash(polygon(t.map(toView)), width: 1, colour: accent.withAlphaComponent(0.6)) }
        dash(polygon(frame.quad.map(toView)), width: 1.5, colour: accent)
        let affine = frame.affine
        let handleFill = Paper.page
        for handle in BoxHandle.grips {
            let p = toView(InkAffine.apply(affine, SelectionBox.point(frame.resting, handle, rotateOffset: frame.rotateOffset)))
            roundHandle(at: p, radius: 5, fill: handleFill, line: accent)
        }
        // The turn handle on its stem above the top edge; a tick when the turn sits on a snap angle.
        let top = toView(InkAffine.apply(affine, SelectionBox.point(frame.resting, .top, rotateOffset: frame.rotateOffset)))
        let turn = toView(InkAffine.apply(affine, SelectionBox.point(frame.resting, .rotate, rotateOffset: frame.rotateOffset)))
        let stem = NSBezierPath(); stem.move(to: top); stem.line(to: turn)
        accent.withAlphaComponent(0.7).setStroke(); stem.lineWidth = 1; stem.stroke()
        roundHandle(at: turn, radius: 5.5, fill: handleFill, line: accent)
        if frame.snapped {
            let tick = NSBezierPath(); tick.move(to: NSPoint(x: turn.x - 9, y: turn.y)); tick.line(to: NSPoint(x: turn.x + 9, y: turn.y))
            accent.setStroke(); tick.lineWidth = 2; tick.stroke()
        }
    }

    private func polygon(_ pts: [CGPoint]) -> NSBezierPath {
        let path = NSBezierPath()
        guard let first = pts.first else { return path }
        path.move(to: first)
        for p in pts.dropFirst() { path.line(to: p) }
        path.close()
        return path
    }

    private func dash(_ path: NSBezierPath, width: CGFloat, colour: NSColor) {
        path.lineWidth = width
        path.lineCapStyle = .round; path.lineJoinStyle = .round
        path.setLineDash([1.5, 4.5], count: 2, phase: 0)
        colour.setStroke()
        path.stroke()
    }

    private func roundHandle(at p: CGPoint, radius: CGFloat, fill: NSColor, line: NSColor) {
        let oval = NSBezierPath(ovalIn: NSRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2))
        fill.setFill(); oval.fill()
        line.setStroke(); oval.lineWidth = 1.6; oval.stroke()
    }
}
