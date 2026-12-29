import AppKit

// How a control looks: system-font words in a plain rounded edge. Filled: the one you probably want.

@MainActor enum PenEdge {
    /// What stands round a button's edge, inside its frame: the keyboard's ring goes there, outside the edge.
    static let ring: CGFloat = 3

    /// The keyboard's place: the accent ring outside the edge.
    static func focusRing(_ rect: NSRect, radius: CGFloat = SheetKit.radius + 2) {
                let ring = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        Theme.accent.setStroke(); ring.lineWidth = 2; ring.stroke()
    }

    /// The small arrow after the words of a row that opens a list or a page, 6 by 10, its left at `x`.
    static func arrow(at x: CGFloat, midY: CGFloat, _ colour: NSColor) {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: x + 1, y: midY - 3.8))
        path.curve(to: NSPoint(x: x + 4.8, y: midY + 0.1), controlPoint1: NSPoint(x: x + 2.5, y: midY - 2.3), controlPoint2: NSPoint(x: x + 3.7, y: midY - 1.1))
        path.curve(to: NSPoint(x: x + 1.1, y: midY + 3.9), controlPoint1: NSPoint(x: x + 3.6, y: midY + 1.3), controlPoint2: NSPoint(x: x + 2.4, y: midY + 2.5))
        path.lineWidth = 1.4; path.lineCapStyle = .round; path.lineJoinStyle = .round
        colour.setStroke(); path.stroke()
    }
}

/// Every worded button. The filled face is for the button Return presses, so the two cannot part.
@MainActor final class SheetButton: HandButton {
    var run: (() -> Void)?
    /// It cannot be undone: red words, or a red face where Return presses it.
    let bad: Bool
    /// Plain words and a small arrow, for a row that opens a list or a page: no edge, and no arrow while it cannot be opened.
    let opens: Bool
    /// Esc presses it as well as its key (the safe answer of a question that keeps Return).
    var escapes = false
    private let small: Bool
    private var hovering = false { didSet { needsDisplay = true } }

    init(_ title: String, bad: Bool = false, opens: Bool = false, small: Bool = false, key: String = "", run: (() -> Void)? = nil) {
        self.bad = bad; self.opens = opens; self.small = small; self.run = run
        super.init(frame: .zero)
        self.title = title
        keyEquivalent = key
        isBordered = false; focusRingType = .none
        target = self; action = #selector(clicked)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    @objc private func clicked() { run?() }

    /// The one you probably want.
    var main: Bool { keyEquivalent == "\r" }
    private var face: NSFont { .systemFont(ofSize: small ? 12 : 13, weight: main ? .medium : .regular) }
    private var words: [NSAttributedString.Key: Any] {
        let colour = !isEnabled ? Theme.muted.withAlphaComponent(0.55) : main ? (bad ? Theme.highest : Theme.buttonText)
            : bad ? Theme.disconnected : opens && !hovering ? Theme.soft : Theme.ink
        return [.font: face, .foregroundColor: colour]
    }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: PenEdge.ring, left: PenEdge.ring, bottom: PenEdge.ring, right: PenEdge.ring) }
    override var intrinsicContentSize: NSSize {
        let width = ceil((title as NSString).size(withAttributes: words).width)
        return NSSize(width: width + (opens ? 18 : small ? 22 : 28), height: small ? 24 : 28)
    }
    override var title: String { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { isEnabled }
    override var isEnabled: Bool { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override var isHighlighted: Bool { didSet { needsDisplay = true } }
    override func updateTrackingAreas() { super.updateTrackingAreas(); trackHover() }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if escapes, isEnabled, event.charactersIgnoringModifiers == "\u{1b}" { performClick(nil); return true }
        return super.performKeyEquivalent(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let inside = bounds.insetBy(dx: PenEdge.ring, dy: PenEdge.ring)
            if !opens {
                let shape = NSBezierPath(roundedRect: inside.insetBy(dx: 0.5, dy: 0.5), xRadius: SheetKit.radius, yRadius: SheetKit.radius)
                if main, isEnabled {
                    (bad ? Theme.disconnected : Theme.button).withAlphaComponent(isHighlighted ? 0.72 : hovering ? 0.88 : 1).setFill(); shape.fill()
                } else {
                    if isEnabled, isHighlighted || hovering { (isHighlighted ? Theme.pressed : Theme.hover).setFill(); shape.fill() }
                    (isEnabled ? Theme.hairlineStrong : Theme.hairline).setStroke(); shape.stroke()
                }
            }
            if window?.firstResponder === self { PenEdge.focusRing(bounds.insetBy(dx: 1, dy: 1)) }
            let size = (title as NSString).size(withAttributes: words)
            let arrow = opens && isEnabled
            let x = opens ? inside.maxX - size.width - (arrow ? 12 : 0) : inside.midX - size.width / 2
            (title as NSString).draw(at: NSPoint(x: x, y: inside.midY - size.height / 2), withAttributes: words)
            if arrow { PenEdge.arrow(at: inside.maxX - 7, midY: inside.midY, words[.foregroundColor] as! NSColor) }
        }
    }
}

extension SheetKit {
    /// Every kind of worded button, at rest and pressed, for the checks' `--sheet-shots`.
    package static func debugButtons() -> NSView {
        func row(_ buttons: [SheetButton]) -> NSStackView { let row = NSStackView(views: buttons); row.spacing = 12; return row }
        let pressed = SheetButton("Pressed"), off = SheetButton("Not now"), offMain = SheetButton("Not yet", key: "\r")
        pressed.isHighlighted = true; off.isEnabled = false; offMain.isEnabled = false
        let rows = NSStackView(views: [
            row([SheetButton("Cancel"), SheetButton("Save", key: "\r"), pressed, off, offMain]),
            row([SheetButton("Remove", bad: true), SheetButton("Delete Notebook", bad: true, key: "\r")]),
            row([SheetButton("All", small: true), SheetButton("With keys", small: true), SheetButton("Who answers", opens: true)]),
        ])
        rows.orientation = .vertical; rows.alignment = .leading; rows.spacing = 14
        rows.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        let surface = ThemedView(); surface.fill = Theme.panel
        rows.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(rows)
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: surface.topAnchor), rows.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
            rows.leadingAnchor.constraint(equalTo: surface.leadingAnchor), rows.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
        ])
        surface.frame = NSRect(origin: .zero, size: rows.fittingSize)
        return surface
    }
}
