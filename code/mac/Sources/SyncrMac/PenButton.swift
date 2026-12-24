import AppKit

// How a control looks (answers-v1): words in the system font, and an edge drawn with the pen. Dots: press it. A pen line that
// passes its own start: the one you probably want. Every button, switch, choice and slider draws with these two lines.

@MainActor enum PenEdge {
    /// What stands round a button's edge, inside its frame: the keyboard's ring goes there, outside the edge.
    static let ring: CGFloat = 3

    /// The closed capsule in `rect` (a flipped view's), from low on the right as the hand goes, bowed a little, points about 1 apart.
    static func outline(_ rect: NSRect) -> [NSPoint] {
        let r = min(rect.width, rect.height) / 2
        let start = NSPoint(x: rect.maxX - r - min(10, rect.width * 0.12), y: rect.maxY)
        var corners = [start]
        func cap(_ x: CGFloat, from: CGFloat) {
            for i in 0...16 {
                let a = (from + CGFloat(i) / 16) * .pi
                corners.append(NSPoint(x: x + r * cos(a), y: rect.midY + r * sin(a)))
            }
        }
        cap(rect.minX + r, from: 0.5); cap(rect.maxX - r, from: -0.5)
        corners.append(start)
        var points = [start], left: CGFloat = 1
        for (from, to) in zip(corners, corners.dropFirst()) {
            var a = from, d = hypot(to.x - a.x, to.y - a.y)
            while d >= left, d > 0 {
                a = NSPoint(x: a.x + (to.x - a.x) * left / d, y: a.y + (to.y - a.y) * left / d)
                points.append(a)
                d = hypot(to.x - a.x, to.y - a.y); left = 1
            }
            left -= d
        }
        return points.map { p in
            let u = ((p.x - rect.minX) / max(1, rect.width) - 0.5) * 2
            return NSPoint(x: p.x, y: p.y + (p.y < rect.midY ? -0.6 : 0.6) * (1 - u * u))
        }
    }

    /// One dashed path with a whole number of round dots. `closed` runs from 0 to 1 as the dots close into a line.
    static func dots(_ points: [NSPoint], _ colour: NSColor, closed: CGFloat = 0, loop: Bool = true) {
        guard points.count > 1 else { return }
        let path = NSBezierPath()
        path.move(to: points[0]); for p in points.dropFirst() { path.line(to: p) }
        var length = zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        if loop { path.close(); length += hypot(points[0].x - points[points.count - 1].x, points[0].y - points[points.count - 1].y) }
        let gap = length / max(1, (length / 4.4).rounded())
        if closed < 1 {
            let on = max(0.01, closed * gap)
            path.setLineDash([on, gap - on], count: 2, phase: 0)
        }
        path.lineCapStyle = .round; path.lineJoinStyle = .round
        path.lineWidth = 1.7 - 0.4 * closed
        colour.setStroke(); path.stroke()
    }

    /// The pen line round `points` (an `outline`): one filled shape, thin where the pen comes down and lifts, ending just inside
    /// its own start.
    static func line(_ points: [NSPoint], _ colour: NSColor) {
        guard let first = points.first, points.count > 2 else { return }
        var p = points
        p.append(NSPoint(x: first.x - 1, y: first.y))
        let n = p.count
        func smooth(_ x: CGFloat) -> CGFloat { let x = max(0, min(1, x)); return x * x * (3 - 2 * x) }
        for i in 0..<n { p[i].y -= 2.1 * smooth((CGFloat(i) / CGFloat(n - 1) - 0.9) / 0.1) }
        var near: [NSPoint] = [], far: [NSPoint] = []
        for i in 0..<n {
            let a = p[max(0, i - 1)], b = p[min(n - 1, i + 1)]
            let d = max(0.001, hypot(b.x - a.x, b.y - a.y)), f = CGFloat(i) / CGFloat(n - 1)
            let lift = min(smooth(f / 0.07), smooth((1 - f) / 0.1))
            let half = 1.45 * (0.95 + 0.11 * (b.y - a.y)) * (0.25 + 0.75 * lift) / 2
            let nx = -(b.y - a.y) / d * half, ny = (b.x - a.x) / d * half
            near.append(NSPoint(x: p[i].x + nx, y: p[i].y + ny)); far.append(NSPoint(x: p[i].x - nx, y: p[i].y - ny))
        }
        let shape = NSBezierPath()
        shape.move(to: near[0])
        for q in near.dropFirst() + far.reversed() { shape.line(to: q) }
        shape.close()
        colour.setFill(); shape.fill()
    }

    /// The keyboard's place: the accent ring outside the edge.
    static func focusRing(_ rect: NSRect) {
        let ring = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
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

/// Every worded button. The pen line and the heavier words are for the button Return presses, so the two cannot part.
@MainActor final class SheetButton: HandButton {
    var run: (() -> Void)?
    /// It cannot be undone: red words in a red edge.
    let bad: Bool
    /// Plain words and a small arrow, for a row that opens a list or a page: no edge, and no arrow while it cannot be opened.
    let opens: Bool
    /// Esc presses it as well as its key (the safe answer of a question that keeps Return).
    var escapes = false
    /// Drawn as the one you probably want, where no key presses it.
    var marked = false
    private let small: Bool
    private var hovering = false { didSet { needsDisplay = true } }
    /// How far the dots have closed, and the clock that moves it.
    private var closed: CGFloat = 0 { didSet { needsDisplay = true } }
    private var closing: Timer?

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
    var main: Bool { marked || keyEquivalent == "\r" }
    private var face: NSFont { .systemFont(ofSize: small ? 12 : 13, weight: main ? .semibold : .regular) }
    private var words: [NSAttributedString.Key: Any] {
        [.font: face, .foregroundColor: !isEnabled ? Theme.muted.withAlphaComponent(0.55) : bad ? Theme.disconnected : opens && !hovering ? Theme.soft : Theme.ink]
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
    override var isHighlighted: Bool { didSet { if isHighlighted != oldValue { close(to: isHighlighted ? 1 : 0) } } }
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

    private func close(to target: CGFloat) {
        closing?.invalidate(); closing = nil
        guard window != nil, !AppPreferences.shared.reducedMotion else { closed = target; return }
        let from = closed, start = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                let t = CGFloat(min(1, (ProcessInfo.processInfo.systemUptime - start) / 0.09))
                self?.closed = from + (target - from) * t
            }
            if ProcessInfo.processInfo.systemUptime - start >= 0.09 { timer.invalidate() }
        }
        // Common modes: the pointer's tracking loop holds the default one while the button is down.
        RunLoop.main.add(timer, forMode: .common)
        closing = timer
    }

    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let inside = bounds.insetBy(dx: PenEdge.ring, dy: PenEdge.ring)
            let edge = inside.insetBy(dx: 0.8, dy: 0.8)
            if !opens {
                if isEnabled, isHighlighted || hovering {
                    (isHighlighted ? Theme.pressed : Theme.hover).setFill()
                    NSBezierPath(roundedRect: inside, xRadius: inside.height / 2, yRadius: inside.height / 2).fill()
                }
                let colour = !isEnabled ? Theme.muted.withAlphaComponent(0.55) : bad ? Theme.disconnected : main ? Theme.button : Theme.muted
                if main, isEnabled { PenEdge.line(PenEdge.outline(edge), colour) }
                else { PenEdge.dots(PenEdge.outline(edge), colour, closed: closed) }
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
