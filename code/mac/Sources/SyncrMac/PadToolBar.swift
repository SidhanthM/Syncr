import AppKit
import SyncrCore

// The phone's tool bar on the Mac (tablet-tools-v1 B): the open bar turned on its side, in the Mac's raised chrome, with the
// phone's own glyphs and each tool's key in its corner. It reads and writes one `PadTools`; it never takes keyboard focus.

/// An ink as a colour on screen: the named palette or the core's gamut-mapped custom ink, as the Mac draws strokes.
package enum PadInkColour {
    static func nsColor(_ ink: InkChoice, dark: Bool, highlighter: Bool = false) -> NSColor {
        let rgba: SIMD4<Float>
        switch ink {
        case .named(let c): rgba = MeshRenderer.colour(c, dark: dark, highlighter: false)
        case .custom(let o): rgba = MeshRenderer.colour(.ink, custom: o, dark: dark, highlighter: false)
        }
        return NSColor(srgbRed: CGFloat(rgba.x), green: CGFloat(rgba.y), blue: CGFloat(rgba.z), alpha: highlighter ? 0.9 : 1)
    }

    /// The OKLCH ink nearest a colour the colour panel gave: converted, then gamut-mapped by the core.
    package static func oklch(from colour: NSColor) -> Oklch? {
        guard let c = colour.usingColorSpace(.sRGB) else { return nil }
        func lin(_ v: CGFloat) -> Double { let d = Double(v); return d <= 0.04045 ? d / 12.92 : pow((d + 0.055) / 1.055, 2.4) }
        let r = lin(c.redComponent), g = lin(c.greenComponent), b = lin(c.blueComponent)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        let L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        let a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let bb = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        var h = atan2(bb, a) * 180 / .pi
        if h < 0 { h += 360 }
        let chroma = min(hypot(a, bb), 0.37)
        guard L.isFinite, chroma.isFinite, h.isFinite else { return nil }
        return oklchGamutMap(ink: Oklch(l: Float(min(max(L, 0), 1)), c: Float(chroma), h: Float(h)))
    }
}

/// One cell: a 22 pt glyph, the selected look, and the key that chooses it set under the glyph at the cell's bottom right, small and
/// quiet like Excalidraw's shortcut letters, so a chip of any width never touches the glyph.
@MainActor package final class PadToolCell: HandView {
    package static let size: CGFloat = 40
    static let glyph: CGFloat = 22
    static let chipHeight: CGFloat = 9
    package var art: PenArtData.Art? { didSet { needsDisplay = true } }
    package var key = "" { didSet { needsDisplay = true } }
    var selected = false { didSet { needsDisplay = true } }
    /// Around Pen and Highlighter: the tool's ink. Others use the accent.
    var ring: NSColor? { didSet { needsDisplay = true } }
    var enabled = true { didSet { needsDisplay = true; setAccessibilityEnabled(enabled); window?.invalidateCursorRects(for: self) } }
    package override var clickable: Bool { enabled }
    var onClick: (() -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }
    private var pressing = false { didSet { needsDisplay = true } }

    package init(label: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.size, height: Self.size))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: Self.size).isActive = true
        heightAnchor.constraint(equalToConstant: Self.size).isActive = true
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
    }
    package required init?(coder: NSCoder) { fatalError("not used") }

    package override var isFlipped: Bool { true }
    package override var acceptsFirstResponder: Bool { false }
    package override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    package override func accessibilityPerformPress() -> Bool { guard enabled else { return false }; onClick?(); return true }
    package override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    package override func mouseEntered(with event: NSEvent) { hovering = true }
    package override func mouseExited(with event: NSEvent) { hovering = false; pressing = false }
    package override func mouseDown(with event: NSEvent) { if enabled { pressing = true } }
    package override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let fire = pressing && inside
        pressing = false
        if fire { onClick?() }
    }

    private static var chipFont: NSFont { .systemFont(ofSize: 8.5, weight: .medium) }

    /// Where the glyph and the key's chip go in a cell (flipped): the glyph centred, raised when there is a key so the chip fits under it.
    package static func layout(key: String) -> (glyph: CGRect, chip: CGRect?) {
        guard !key.isEmpty else { return (CGRect(x: (size - glyph) / 2, y: (size - glyph) / 2, width: glyph, height: glyph), nil) }
        let textWidth = ceil(NSAttributedString(string: key, attributes: [.font: chipFont]).size().width)
        let chipWidth = min(size - 6, max(chipHeight, textWidth + 5))
        let chip = CGRect(x: size - 4.5 - chipWidth, y: size - 4.5 - chipHeight, width: chipWidth, height: chipHeight)
        return (CGRect(x: (size - glyph) / 2, y: 3, width: glyph, height: glyph), chip)
    }

    package override func draw(_ dirtyRect: NSRect) {
        NSAppearance.current = effectiveAppearance
        let cell = bounds.insetBy(dx: 1, dy: 1)
        if selected {
            let shape = NSBezierPath(roundedRect: cell, xRadius: 10, yRadius: 10)
            Theme.accentSoft.setFill(); shape.fill()
            let ringShape = NSBezierPath(roundedRect: cell.insetBy(dx: 0.75, dy: 0.75), xRadius: 9.25, yRadius: 9.25)
            ringShape.lineWidth = 1.5
            (ring ?? Theme.accent).setStroke(); ringShape.stroke()
        } else if hovering && enabled {
            Theme.hover.setFill(); NSBezierPath(roundedRect: cell, xRadius: 10, yRadius: 10).fill()
        }
        let place = Self.layout(key: key)
        if let art {
            (enabled ? Theme.ink : Theme.muted.withAlphaComponent(0.5)).setFill()
            PenGlyphView.path(art, in: place.glyph).fill()
        }
        if pressing { Theme.hover.setFill(); NSBezierPath(roundedRect: cell, xRadius: 10, yRadius: 10).fill() }
        if let chip = place.chip { drawChip(chip) }
    }

    private func drawChip(_ chip: CGRect) {
        let colour = enabled ? Theme.muted : Theme.muted.withAlphaComponent(0.5)
        let text = NSAttributedString(string: key, attributes: [.font: Self.chipFont, .foregroundColor: colour])
        let shape = NSBezierPath(roundedRect: chip.insetBy(dx: 0.5, dy: 0.5), xRadius: 2.5, yRadius: 2.5)
        shape.lineWidth = 1
        Theme.hairlineStrong.setStroke(); shape.stroke()
        let size = text.size()
        text.draw(at: NSPoint(x: chip.midX - size.width / 2, y: chip.midY - size.height / 2))
    }
}

/// A hairline between the tools and the actions.
private final class PadBarRule: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) { Theme.hairlineStrong.setFill(); NSRect(x: 0, y: bounds.midY, width: bounds.width, height: 1).fill() }
}

@MainActor package final class PadToolBarView: NSView {
    /// The shared model; a stand-in until the window attaches the link's.
    private var tools = PadTools()
    package var bindings: (AppCommand) -> KeyBinding? = { KeyBinding.defaultBinding(for: $0) }
    var onUndo: (() -> Void)?, onRedo: (() -> Void)?
    /// The More cell was clicked: show the pad's switches beside it.
    var onMore: ((NSView) -> Void)?
    var canUndo = false { didSet { refresh() } }
    var canRedo = false { didSet { refresh() } }
    private var cells: [PadTool: PadToolCell] = [:]
    private let undo = PadToolCell(label: "Undo"), redo = PadToolCell(label: "Redo"), more = PadToolCell(label: "More: the pad's modes")
    /// A tool's options, open beside the bar on the window's own raised surface, and the cell they belong to.
    private var options: (panel: RaisedSurface, view: PadToolOptionsView, cell: NSView)?
    private var optionsMonitor: Any?
    /// A drag in the colour panel sends one `tool`, not hundreds.
    private let colourPanel = InkColourPanel(settle: 0.12)

    private static let order: [(PadTool, AppCommand)] = [(.pen, .toolPen), (.highlighter, .toolHighlighter), (.eraser, .toolEraser), (.lasso, .toolLasso), (.typing, .toolTyping)]

    package init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 1
        layer?.shadowOpacity = 0.22; layer?.shadowRadius = 10; layer?.shadowOffset = CGSize(width: 0, height: -3)
        layer?.masksToBounds = false
        var views: [NSView] = []
        for (tool, _) in Self.order {
            let cell = PadToolCell(label: tool.title)
            cell.onClick = { [weak self, weak cell] in self?.clicked(tool, cell) }
            cells[tool] = cell
            views.append(cell)
        }
        let rule = PadBarRule()
        rule.translatesAutoresizingMaskIntoConstraints = false
        rule.heightAnchor.constraint(equalToConstant: 9).isActive = true
        rule.widthAnchor.constraint(equalToConstant: 24).isActive = true
        undo.art = PenArtData.undo; redo.art = PenArtData.redo; more.art = PenArtData.more
        undo.onClick = { [weak self] in self?.onUndo?() }
        redo.onClick = { [weak self] in self?.onRedo?() }
        more.onClick = { [weak self] in guard let self else { return }; self.onMore?(self.more) }
        views += [rule, undo, redo, more]
        let stack = NSStackView(views: views)
        stack.orientation = .vertical; stack.spacing = 2; stack.alignment = .centerX
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor)])
        colourPanel.onPick = { [weak self] ink in self?.tools.set(ink: .custom(ink)) }
        setAccessibilityLabel("Tool bar")
        setAccessibilityRole(.toolbar)
        alphaValue = 0
        isHidden = true
        refresh()
    }
    package required init?(coder: NSCoder) { fatalError("not used") }

    package func attach(_ tools: PadTools) { self.tools = tools; refresh() }

    package override var wantsUpdateLayer: Bool { true }
    package override func updateLayer() {
        layer?.backgroundColor = Theme.lifted.withAlphaComponent(0.96).cgColor
        layer?.borderColor = Theme.hairlineStrong.cgColor
    }
    package override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    package override func hitTest(_ point: NSPoint) -> NSView? { isHidden || alphaValue < 0.05 ? nil : super.hitTest(point) }
    package override var acceptsFirstResponder: Bool { false }

    private var wanted = false

    /// Fades in or out with the window's own fade; instantly with reduced motion.
    package func setShown(_ shown: Bool, reducedMotion: Bool) {
        guard shown != wanted else { return }
        wanted = shown
        if !shown { closeOptions() }
        if shown { isHidden = false }
        if reducedMotion { alphaValue = shown ? 1 : 0; isHidden = !shown; return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Motion.standard; context.timingFunction = Motion.easeOut
            animator().alphaValue = shown ? 1 : 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { if let self, !self.wanted { self.isHidden = true } }
        })
    }

    /// Reads the model and the key bindings again.
    package func refresh() {
        let state = tools.state
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        for (tool, command) in Self.order {
            guard let cell = cells[tool] else { continue }
            cell.art = Self.art(for: tool, pen: state.pen)
            cell.selected = state.tool == tool
            cell.key = bindings(command)?.keycapCompact ?? ""
            cell.toolTip = bindings(command).map { "\(tool.title) (\($0.compact))" } ?? tool.title
            cell.setAccessibilityValue(cell.selected ? "Selected" : nil)
            switch tool {
            case .pen: cell.ring = PadInkColour.nsColor(state.ink(InkTool(rawValue: state.pen.rawValue) ?? .fountain), dark: dark)
            case .highlighter: cell.ring = PadInkColour.nsColor(state.ink(.highlighter), dark: dark, highlighter: true)
            default: cell.ring = nil
            }
        }
        undo.enabled = canUndo; redo.enabled = canRedo
        undo.key = bindings(.undo)?.keycapCompact ?? ""; redo.key = bindings(.redo)?.keycapCompact ?? ""
        undo.toolTip = bindings(.undo).map { "Undo (\($0.compact))" } ?? "Undo"
        redo.toolTip = bindings(.redo).map { "Redo (\($0.compact))" } ?? "Redo"
        more.toolTip = "More"
        // Options for a tool that is no longer the chosen one (the phone changed it) go away.
        if let options, options.view.tool != state.tool { closeOptions() } else { options?.view.reload() }
    }

    static func art(for tool: PadTool, pen: PadPen) -> PenArtData.Art {
        switch tool {
        case .pen: switch pen { case .fountain: PenArtData.fountain; case .ballpoint: PenArtData.ballpoint; case .fineliner: PenArtData.fineliner }
        case .highlighter: PenArtData.highlighter
        case .eraser: PenArtData.eraser
        case .lasso: PenArtData.lasso
        case .typing: PenArtData.caret
        }
    }

    private func clicked(_ tool: PadTool, _ cell: PadToolCell?) {
        if tools.tool == tool {
            // A second click on the chosen Pen, Highlighter or Lasso opens its options beside the bar.
            if [.pen, .highlighter, .lasso].contains(tool), let cell { toggleOptions(for: tool, from: cell) }
            return
        }
        closeOptions()
        tools.choose(tool)
    }

    package var optionsShown: Bool { options != nil }

    /// What a click on the cell named `label` does (the debug control drives the bar with it).
    func press(_ label: String) -> Bool {
        guard let cell = ([undo, redo, more] + cells.values).first(where: { $0.accessibilityLabel() == label }) else { return false }
        return cell.accessibilityPerformPress()
    }

    private func toggleOptions(for tool: PadTool, from cell: NSView) {
        if options != nil { closeOptions(); return }
        guard let host = superview else { return }
        let view = PadToolOptionsView(tools: tools, tool: tool)
        view.onSpectrum = { [weak self] in
            guard let self else { return }
            self.colourPanel.show(starting: self.tools.state.ink(self.tools.state.inkTool))
        }
        view.onResize = { [weak self] in self?.placeOptions() }
        let panel = RaisedSurface(radius: 12)
        panel.addSubview(view)
        panel.setAccessibilityLabel("\(tool.title) options")
        host.addSubview(panel, positioned: .above, relativeTo: self)
        options = (panel, view, cell)
        placeOptions()
        if !AppPreferences.shared.reducedMotion {
            panel.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Motion.standard; context.timingFunction = Motion.easeOut
                panel.animator().alphaValue = 1
            }
        }
        // A click anywhere but the panel or the bar, or Escape, closes it (as a transient popover would).
        optionsMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            let taken = MainActor.assumeIsolated { () -> Bool in
                guard let self, let options = self.options else { return false }
                if event.type == .keyDown {
                    guard event.keyCode == 53 else { return false }
                    self.closeOptions(); return true
                }
                let inPanel = event.window === options.panel.window && options.panel.bounds.contains(options.panel.convert(event.locationInWindow, from: nil))
                let inBar = event.window === self.window && self.bounds.contains(self.convert(event.locationInWindow, from: nil))
                if !inPanel && !inBar { self.closeOptions() }
                return false
            }
            return taken ? nil : event
        }
    }

    /// To the bar's right, centred on the cell it belongs to, kept inside the editor.
    private func placeOptions() {
        guard let options, let host = options.panel.superview else { return }
        let size = options.view.fittingSize
        options.view.frame = CGRect(origin: .zero, size: size)
        let bar = convert(bounds, to: host), cell = options.cell.convert(options.cell.bounds, to: host)
        let y = min(max(host.bounds.minY + 8, cell.midY - size.height / 2), max(host.bounds.minY + 8, host.bounds.maxY - 8 - size.height))
        options.panel.frame = CGRect(x: bar.maxX + 8, y: y, width: size.width, height: size.height)
    }

    func closeOptions() {
        if let monitor = optionsMonitor { NSEvent.removeMonitor(monitor); optionsMonitor = nil }
        options?.panel.removeFromSuperview()
        options = nil
    }
}

extension KeyBinding {
    /// The key as a chip shows it: a bare key as its letter, a chord with its modifier symbols.
    var keycapCompact: String { modifiers == 0 ? keycap : compact }
}

/// The phone's options, beside the bar: the three pen heads (Pen only), the three sizes, then the ink row; Lasso offers Freeform and Box.
@MainActor final class PadToolOptionsView: NSView {
    private let tools: PadTools
    let tool: PadTool
    var onSpectrum: (() -> Void)?
    /// What it holds changed size (the ink row gained a recent ink, say): the bar places it again.
    var onResize: (() -> Void)?
    private let stack = NSStackView()

    init(tools: PadTools, tool: PadTool) {
        self.tools = tools; self.tool = tool
        super.init(frame: .zero)
        stack.orientation = .vertical; stack.spacing = 8; stack.alignment = .centerX
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor)])
        reload()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private var dark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
    /// The samples and swatches hold colours made for one theme: a theme change makes them again.
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); reload() }

    func reload() {
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
        let state = tools.state
        if tool == .lasso {
            let freeform = Self.choice(PenArtData.lasso, "Freeform lasso", selected: !state.lassoBox) { [tools] in tools.set(lassoBox: false) }
            let box = Self.choice(PenArtData.boxlasso, "Box lasso", selected: state.lassoBox) { [tools] in tools.set(lassoBox: true) }
            stack.addArrangedSubview(Self.row([freeform, box], spacing: 12))
            stack.addArrangedSubview(Self.caption(state.lassoBox ? "Box" : "Freeform"))
            fit(); return
        }
        let inkTool: InkTool = tool == .highlighter ? .highlighter : InkTool(rawValue: state.pen.rawValue) ?? .fountain
        let ink = state.ink(inkTool)
        let colour = PadInkColour.nsColor(ink, dark: dark)
        if tool == .pen {
            let heads = PadPen.allCases.map { pen in
                Self.choice(PadToolBarView.art(for: .pen, pen: pen), pen.title + " pen", selected: state.pen == pen, side: 44, glyph: 28) { [tools] in tools.choose(pen: pen) }
            }
            stack.addArrangedSubview(Self.row(heads, spacing: 6))
        }
        let sizes = [BrushSize.small, .medium, .large].map { size -> NSView in
            let c = Self.choice(nil, PadTools.sizeName(size).capitalized + " size", selected: state.size(inkTool) == size, side: 44) { [tools] in tools.set(size: size) }
            c.sample = (size, colour, tool == .highlighter)
            return c
        }
        stack.addArrangedSubview(Self.row(sizes, spacing: 6))
        stack.addArrangedSubview(inkRow(current: ink, colour: colour))
        fit()
    }

    private func fit() {
        layoutSubtreeIfNeeded()
        onResize?()
    }

    /// The current ink as a ring (the bubble's ring), the recent custom inks, the named presets, and the way into the colour panel.
    private func inkRow(current: InkChoice, colour: NSColor) -> NSView {
        var items: [PadSwatch] = [PadSwatch(kind: .ring, colour: colour, label: "Ink: current")]
        for recent in tools.recentInks.filter({ InkChoice.custom($0) != current }).prefix(2) {
            let ink = InkChoice.custom(recent)
            items.append(PadSwatch(kind: .dot, colour: PadInkColour.nsColor(ink, dark: dark), label: "Ink: recent") { [tools] in tools.set(ink: ink) })
        }
        for named in InkColour.allNamed where InkChoice.named(named) != current {
            let ink = InkChoice.named(named)
            items.append(PadSwatch(kind: .dot, colour: PadInkColour.nsColor(ink, dark: dark), label: "Ink: \(InkChoice.name(named).capitalized)") { [tools] in tools.set(ink: ink) })
        }
        let spectrum = PadSwatch(kind: .spectrum, colour: Theme.ink, label: "Choose any ink") { [weak self] in self?.onSpectrum?() }
        return Self.row(items + [spectrum], spacing: 2)
    }

    static func row(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let r = NSStackView(views: views); r.orientation = .horizontal; r.spacing = spacing; r.alignment = .centerY
        return r
    }
    static func caption(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text); l.font = Theme.smallFont; l.textColor = Theme.muted
        return l
    }
    static func choice(_ art: PenArtData.Art?, _ label: String, selected: Bool, side: CGFloat = 44, glyph: CGFloat = 28, action: @escaping () -> Void) -> PadChoice {
        let c = PadChoice(art: art, label: label, selected: selected, side: side, glyph: glyph)
        c.onClick = action
        return c
    }
}

/// A round option cell of the options: a glyph or a sample line, the selected one in the soft fill with an accent ring.
@MainActor final class PadChoice: HandView {
    let art: PenArtData.Art?
    let side: CGFloat, glyph: CGFloat
    let selected: Bool
    var sample: (BrushSize, NSColor, Bool)?
    var onClick: (() -> Void)?
    init(art: PenArtData.Art?, label: String, selected: Bool, side: CGFloat, glyph: CGFloat) {
        self.art = art; self.selected = selected; self.side = side; self.glyph = glyph
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: side).isActive = true
        heightAnchor.constraint(equalToConstant: side).isActive = true
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(label)
        setAccessibilityValue(selected ? "Selected" : nil)
        toolTip = label
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() } }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        NSAppearance.current = effectiveAppearance
        if selected {
            let disc = NSBezierPath(ovalIn: bounds.insetBy(dx: 3, dy: 3))
            Theme.accentSoft.setFill(); disc.fill()
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 3.75, dy: 3.75)); ring.lineWidth = 1.5
            Theme.accent.setStroke(); ring.stroke()
        }
        if let art {
            Theme.ink.setFill()
            PenGlyphView.path(art, in: NSRect(x: (bounds.width - glyph) / 2, y: (bounds.height - glyph) / 2, width: glyph, height: glyph)).fill()
        }
        if let (size, colour, highlighter) = sample {
            // A short line in the pen's ink, as thick as the size makes it (the highlighter's is broader).
            let widths: [BrushSize: CGFloat] = highlighter ? [.small: 5, .medium: 9, .large: 14] : [.small: 1.5, .medium: 3, .large: 5.5]
            let line = NSBezierPath()
            line.move(to: NSPoint(x: 10, y: bounds.midY + 3)); line.curve(to: NSPoint(x: bounds.width - 10, y: bounds.midY - 3),
                                                                         controlPoint1: NSPoint(x: 18, y: bounds.midY - 5), controlPoint2: NSPoint(x: 26, y: bounds.midY + 5))
            line.lineWidth = widths[size] ?? 3; line.lineCapStyle = .round
            (highlighter ? colour.withAlphaComponent(0.55) : colour).setStroke(); line.stroke()
        }
    }
}

/// An ink swatch of the options: the current ink's ring, a dot, or the ring of colours that opens the colour panel.
@MainActor final class PadSwatch: HandView {
    enum Kind { case ring, dot, spectrum }
    let kind: Kind
    let colour: NSColor
    var onClick: (() -> Void)?
    override var clickable: Bool { onClick != nil }
    init(kind: Kind, colour: NSColor, label: String, action: (() -> Void)? = nil) {
        self.kind = kind; self.colour = colour; onClick = action
        super.init(frame: NSRect(x: 0, y: 0, width: 34, height: 34))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 34).isActive = true
        heightAnchor.constraint(equalToConstant: 34).isActive = true
        setAccessibilityRole(kind == .ring ? .image : .button)
        setAccessibilityLabel(label)
        toolTip = label
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() } }
    override func accessibilityPerformPress() -> Bool { onClick?(); return onClick != nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        NSAppearance.current = effectiveAppearance
        let c = NSPoint(x: bounds.midX, y: bounds.midY)
        switch kind {
        case .ring:
            let ring = NSBezierPath(ovalIn: NSRect(x: c.x - 10.5, y: c.y - 10.5, width: 21, height: 21)); ring.lineWidth = 3
            colour.setStroke(); ring.stroke()
        case .dot:
            colour.setFill(); NSBezierPath(ovalIn: NSRect(x: c.x - 9, y: c.y - 9, width: 18, height: 18)).fill()
        case .spectrum:
            for i in 0..<12 {
                let arc = NSBezierPath()
                arc.appendArc(withCenter: c, radius: 8.5, startAngle: CGFloat(i * 30) - 1, endAngle: CGFloat(i * 30 + 31))
                arc.lineWidth = 4
                NSColor(hue: CGFloat(i) / 12, saturation: 0.45, brightness: 0.85, alpha: 1).setStroke(); arc.stroke()
            }
        }
    }
}

/// The system colour panel as the way to a custom ink (the pad bar's options, the selection's Style panel): each change becomes the
/// nearest OKLCH ink once the panel has been still for `settle` seconds, so a drag makes one change, not hundreds.
@MainActor final class InkColourPanel: NSObject {
    var onPick: ((Oklch) -> Void)?
    private let settle: TimeInterval
    private var pending: DispatchWorkItem?

    init(settle: TimeInterval) { self.settle = settle }

    func show(starting ink: InkChoice?) {
        let panel = NSColorPanel.shared
        panel.setTarget(self); panel.setAction(#selector(changed(_:)))
        panel.isContinuous = true
        panel.showsAlpha = false
        if let ink { panel.color = PadInkColour.nsColor(ink, dark: NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua) }
        panel.orderFront(nil)
    }

    @objc private func changed(_ sender: NSColorPanel) {
        pending?.cancel()
        guard let ink = PadInkColour.oklch(from: sender.color) else { return }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.onPick?(ink) } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + settle, execute: work)
    }
}
