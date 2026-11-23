import AppKit
import SyncrCore

/// Draws a feathered glyph from `PenArtData` in `rect` (a flipped view's coordinates), in one colour. The same strands and widening as the
/// pen head in the status bar (`PenGlyphView`), with a tint of the caller's choosing.
@MainActor func drawInkGlyph(_ art: PenArtData.Art, in rect: CGRect, tint: NSColor) {
    let k = rect.height / CGFloat(PenArtData.height)
    let widen = PenGlyphView.hairlineWiden(art, scale: k)
    let path = NSBezierPath()
    for strand in art.strands {
        let points = PenGlyphView.outline(strand, scale: k, widen: widen)
        guard let first = points.first else { continue }
        path.move(to: NSPoint(x: first.x + rect.minX, y: first.y + rect.minY))
        for p in points.dropFirst() { path.line(to: NSPoint(x: p.x + rect.minX, y: p.y + rect.minY)) }
        path.close()
    }
    path.windingRule = .nonZero
    tint.setFill()
    path.fill()
}

/// The colours the selection's controls use, from the shared tokens: the accent when the ink is mixed and the red of a thing that goes.
@MainActor enum InkUI {
    static let accent = NSColor(name: nil) { a in NSColor(argb: ThemeTokens.accent(a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)) }
    static let destructive = NSColor(name: nil) { a in NSColor(argb: ThemeTokens.disconnected(a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)) }
    static let accentSoft = NSColor(name: nil) { a in NSColor(argb: ThemeTokens.accentSoft(a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)) }

    /// The ink a selection is drawn in, as a colour on this window.
    static func colour(_ ink: InkChoice?, dark: Bool) -> NSColor {
        guard let ink else { return accent }
        let rgba: SIMD4<Float>
        switch ink {
        case .named(let c): rgba = MeshRenderer.colour(c, dark: dark, highlighter: false)
        case .custom(let o): rgba = MeshRenderer.colour(.ink, custom: o, dark: dark, highlighter: false)
        }
        return NSColor(srgbRed: CGFloat(rgba.x), green: CGFloat(rgba.y), blue: CGFloat(rgba.z), alpha: 1)
    }
}

/// One glyph button: a feathered glyph in a cell, quiet until hovered.
@MainActor final class InkGlyphButton: NSView {
    var art: PenArtData.Art { didSet { needsDisplay = true } }
    var tint: NSColor { didSet { needsDisplay = true } }
    var selected = false { didSet { needsDisplay = true } }
    var run: (() -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }
    private let glyph: CGFloat
    private let cell: CGFloat

    init(_ art: PenArtData.Art, label: String, tint: NSColor = Theme.ink, cell: CGFloat = 34, glyph: CGFloat = 20, run: @escaping () -> Void) {
        self.art = art; self.tint = tint; self.run = run; self.cell = cell; self.glyph = glyph
        super.init(frame: NSRect(x: 0, y: 0, width: cell, height: cell))
        toolTip = label
        setAccessibilityRole(.button); setAccessibilityLabel(label)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: cell, height: cell) }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { run?() } }
    override func draw(_ dirtyRect: NSRect) {
        if selected || hovering {
            (selected ? InkUI.accentSoft : Theme.hover).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
        }
        drawInkGlyph(art, in: CGRect(x: (bounds.width - glyph) / 2, y: (bounds.height - glyph) / 2, width: glyph, height: glyph), tint: tint)
    }
}

/// The raised look of the window's own chrome (the canvas controls): panel fill, hairline, a soft shadow.
@MainActor class InkChrome: NSView {
    init(radius: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius; layer?.borderWidth = 1
        layer?.shadowOpacity = 0.22; layer?.shadowRadius = 8; layer?.shadowOffset = CGSize(width: 0, height: -2)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = Theme.panel.withAlphaComponent(0.97).cgColor
        layer?.borderColor = Theme.muted.withAlphaComponent(0.35).cgColor
        layer?.shadowColor = NSColor.black.cgColor
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The pill above the box: Style, Copy, Cut, Duplicate, Delete.
@MainActor final class InkPill: InkChrome {
    static let cell: CGFloat = 36
    private(set) var style: InkGlyphButton!
    init(session: InkEditSession, openStyle: @escaping () -> Void) {
        super.init(radius: 12)
        style = InkGlyphButton(PenArtData.style, label: "Style", cell: Self.cell) { openStyle() }
        let buttons: [InkGlyphButton] = [
            style,
            InkGlyphButton(PenArtData.copy, label: "Copy", cell: Self.cell) { [weak session] in session?.copySelection() },
            InkGlyphButton(PenArtData.cut, label: "Cut", cell: Self.cell) { [weak session] in session?.cutSelection() },
            InkGlyphButton(PenArtData.duplicate, label: "Duplicate", cell: Self.cell) { [weak session] in session?.duplicateSelection() },
            InkGlyphButton(PenArtData.bin, label: "Delete", tint: InkUI.destructive, cell: Self.cell) { [weak session] in session?.deleteSelection() },
        ]
        for (i, b) in buttons.enumerated() { b.frame.origin = NSPoint(x: 4 + CGFloat(i) * Self.cell, y: 4); addSubview(b) }
        setFrameSize(NSSize(width: 8 + CGFloat(buttons.count) * Self.cell, height: 8 + Self.cell))
        setAccessibilityLabel("Selection actions")
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// The Paste pill a tap with the Lasso tool offers on empty paper.
@MainActor final class InkPastePill: InkChrome {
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
@MainActor final class InkStylePanel: InkChrome {
    private weak var session: InkEditSession?
    private var dots: [(InkColour, NSView)] = []
    private let slider = NSSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let factor = NSTextField(labelWithString: "1×")
    private var colourTimer: Timer?
    private var picked: NSColor?
    static let width: CGFloat = 244, height: CGFloat = 148

    init(session: InkEditSession) {
        self.session = session
        super.init(radius: 12)
        setFrameSize(NSSize(width: Self.width, height: Self.height))
        let ink = InkColour.allCases5
        for (i, colour) in ink.enumerated() {
            let dot = InkColourDot(colour) { [weak self] in self?.session?.style(.ink(.named(colour))) }
            dot.frame = NSRect(x: 14 + CGFloat(i) * 30, y: 14, width: 24, height: 24)
            addSubview(dot); dots.append((colour, dot))
        }
        let wheel = InkColourDot(nil) { [weak self] in self?.openColourPanel() }
        wheel.frame = NSRect(x: 14 + 5 * 30, y: 14, width: 24, height: 24)
        addSubview(wheel)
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

    @objc private func sliderMoved(_ sender: NSSlider) {
        let f = Thickness.factor(sender.floatValue)
        factor.stringValue = f >= 1 ? String(format: "%.1f×", f) : String(format: "%.2f×", f)
        // The thickness is committed once, when the slider is let go: one command, one undo step.
        if NSApp.currentEvent?.type == .leftMouseUp {
            session?.style(.scale(f))
            reset()
        }
    }

    private func openColourPanel() {
        let panel = NSColorPanel.shared
        panel.setTarget(self); panel.setAction(#selector(colourChosen(_:)))
        panel.isContinuous = true
        panel.showsAlpha = false
        panel.orderFront(nil)
    }

    @objc private func colourChosen(_ sender: NSColorPanel) {
        picked = sender.color
        // The panel reports every step of a drag; one command is made once it settles.
        colourTimer?.invalidate()
        colourTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let c = self.picked?.usingColorSpace(.sRGB) else { return }
                self.session?.style(.ink(.custom(OklchFromSrgb.convert(r: Double(c.redComponent), g: Double(c.greenComponent), b: Double(c.blueComponent)))))
            }
        }
    }
}

extension InkColour {
    /// The five named inks, in the order the panels show them.
    static var allCases5: [InkColour] { [.ink, .red, .green, .blue, .orange] }
}

/// A colour dot of the Style panel (nil: the system colour panel, drawn as a ring of the five).
@MainActor final class InkColourDot: NSView {
    private let colour: InkColour?
    private let run: () -> Void
    init(_ colour: InkColour?, run: @escaping () -> Void) {
        self.colour = colour; self.run = run
        super.init(frame: .zero)
        toolTip = colour.map { "\($0)".capitalized } ?? "More colours"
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
            InkUI.colour(.named(colour), dark: dark).setFill()
            NSBezierPath(ovalIn: r).fill()
        } else {
            // A ring of the five inks: the colour panel.
            let all = InkColour.allCases5
            for (i, c) in all.enumerated() {
                let a0 = CGFloat(i) / 5 * 360, a1 = CGFloat(i + 1) / 5 * 360
                let p = NSBezierPath()
                p.appendArc(withCenter: NSPoint(x: r.midX, y: r.midY), radius: r.width / 2 - 1.5, startAngle: a0, endAngle: a1)
                p.lineWidth = 3
                InkUI.colour(.named(c), dark: dark).setStroke(); p.stroke()
            }
        }
        Theme.muted.withAlphaComponent(0.5).setStroke()
        let ring = NSBezierPath(ovalIn: r); ring.lineWidth = 1; ring.stroke()
    }
}

/// OKLCH from sRGB, for a colour picked in the system panel (the core only goes the other way): Ottosson's matrices, then the gamut map.
enum OklchFromSrgb {
    static func convert(r: Double, g: Double, b: Double) -> Oklch {
        func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let (lr, lg, lb) = (lin(r), lin(g), lin(b))
        let l = cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
        let m = cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
        let s = cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)
        let L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        let A = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let B = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        let c = (A * A + B * B).squareRoot()
        var h = c < 1e-6 ? 0 : atan2(B, A) * 180 / .pi
        if h < 0 { h += 360 }
        return Oklch(l: Float(L), c: Float(c), h: Float(h))
    }
}

/// Lays the selection over the note: the lasso as it is drawn, the box with its handles, the pill, the Style panel and the Paste pill.
/// It takes a mouse only where the selection has something to take (the box, a handle, a control); everywhere else a click passes
/// through to the note and ends the selection (the session's own click monitor).
@MainActor final class InkSelectionOverlay: NSView {
    let session: InkEditSession
    /// Canvas to view: left and top of the view in canvas units, and view points per canvas unit.
    var mapping: (left: CGFloat, top: CGFloat, scale: CGFloat) = (0, 0, 1) { didSet { if mapping != oldValue { refresh() } } }
    private var pill: InkPill!
    private let style: InkStylePanel
    private var pastePill: InkPastePill!
    private var styleOpen = false

    init(session: InkEditSession) {
        self.session = session
        style = InkStylePanel(session: session)
        super.init(frame: .zero)
        pill = InkPill(session: session) { [weak self] in self?.toggleStyle() }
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
            pill.style.tint = InkUI.colour(frame.ink, dark: isDark)
            let box = viewRect(frame.resting)
            let screen = InkBounds(left: 0, top: 0, right: Float(bounds.width), bottom: Float(bounds.height))
            // The room the turn handle needs above the box: its offset, its radius and the gap.
            let above = Float(28 + 5 + 8)
            let at = PillPlacement.place(box: box, width: Float(pill.frame.width), height: Float(pill.frame.height), screen: screen, gap: 8, margin: 8, gapAbove: above)
            pill.setFrameOrigin(NSPoint(x: CGFloat(at.x), y: CGFloat(at.y)))
            if styleOpen {
                let below = pill.frame.maxY + 8
                let y = below + InkStylePanel.height + 8 <= bounds.height ? below : max(8, pill.frame.minY - 8 - InkStylePanel.height)
                let x = min(max(8, pill.frame.midX - InkStylePanel.width / 2), max(8, bounds.width - 8 - InkStylePanel.width))
                style.setFrameOrigin(NSPoint(x: x, y: y))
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

    private func viewRect(_ b: InkBounds) -> InkBounds {
        let a = toView(Pt(b.left, b.top)), c = toView(Pt(b.right, b.bottom))
        return InkBounds(left: Float(a.x), top: Float(a.y), right: Float(c.x), bottom: Float(c.y))
    }

    // MARK: Hit testing and the mouse

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        for v in [pill, style, pastePill] as [NSView] where !v.isHidden && v.frame.contains(local) { return v.hitTest(point) ?? v }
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
        let ink = Theme.ink
        // The lasso as it is drawn: dashed, in the ink colour.
        if session.lasso.count > 1 {
            let path = NSBezierPath()
            if session.lassoIsBox, let a = session.lasso.first, let b = session.lasso.last {
                let p = toView(a), q = toView(b)
                path.appendRect(NSRect(x: min(p.x, q.x), y: min(p.y, q.y), width: abs(p.x - q.x), height: abs(p.y - q.y)))
            } else {
                let pts = session.lasso.map(toView)
                path.move(to: pts[0])
                for p in pts.dropFirst() { path.line(to: p) }
                path.line(to: pts[0])
            }
            dash(path, width: 1.6, colour: ink)
        }
        guard let frame = session.frame() else { return }
        for t in frame.texts { dash(polygon(t.map(toView)), width: 1, colour: ink.withAlphaComponent(0.6)) }
        dash(polygon(frame.quad.map(toView)), width: 1.6, colour: ink)
        let affine = frame.affine
        let handleFill = Theme.page
        for handle in BoxHandle.grips {
            let p = toView(InkAffine.apply(affine, SelectionBox.point(frame.resting, handle, rotateOffset: frame.rotateOffset)))
            roundHandle(at: p, radius: 5, fill: handleFill, line: ink)
        }
        // The turn handle on its stem above the top edge; a tick when the turn sits on a snap angle.
        let top = toView(InkAffine.apply(affine, SelectionBox.point(frame.resting, .top, rotateOffset: frame.rotateOffset)))
        let turn = toView(InkAffine.apply(affine, SelectionBox.point(frame.resting, .rotate, rotateOffset: frame.rotateOffset)))
        let stem = NSBezierPath(); stem.move(to: top); stem.line(to: turn)
        ink.withAlphaComponent(0.7).setStroke(); stem.lineWidth = 1; stem.stroke()
        roundHandle(at: turn, radius: 5.5, fill: handleFill, line: ink)
        if frame.snapped {
            let tick = NSBezierPath(); tick.move(to: NSPoint(x: turn.x - 9, y: turn.y)); tick.line(to: NSPoint(x: turn.x + 9, y: turn.y))
            InkUI.accent.setStroke(); tick.lineWidth = 2; tick.stroke()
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
        path.setLineDash([6, 5], count: 2, phase: 0)
        colour.setStroke()
        path.stroke()
    }

    private func roundHandle(at p: CGPoint, radius: CGFloat, fill: NSColor, line: NSColor) {
        let oval = NSBezierPath(ovalIn: NSRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2))
        fill.setFill(); oval.fill()
        line.setStroke(); oval.lineWidth = 1.6; oval.stroke()
    }
}
