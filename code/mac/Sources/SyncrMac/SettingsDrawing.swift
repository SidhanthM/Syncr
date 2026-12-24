import AppKit

/// A square picture made of the generated strands (`PenArtData.art_*`) in theme colours: the radio badges and the drawings beside
/// settings. It can draw itself in once, or keep turning; with Reduce motion it stays still.
@MainActor final class SettingsDrawing: NSView {
    /// `progress` runs from 0 towards 1 while it moves and is 1 at rest.
    typealias Paint = (_ rect: NSRect, _ on: Bool, _ progress: CGFloat) -> Void
    private let paint: Paint
    private let size: CGFloat
    private var timer: Timer?
    private(set) var progress: CGFloat = 1
    /// What the picture shows. Turning on draws it in again.
    var on: Bool { didSet { guard on != oldValue else { return }; if on { drawOn() } else { stop() } } }

    init(size: CGFloat, label: String, on: Bool = false, paint: @escaping Paint) {
        self.size = size; self.on = on; self.paint = paint
        super.init(frame: .zero)
        setAccessibilityElement(true); setAccessibilityRole(.image); setAccessibilityLabel(label)
        widthAnchor.constraint(equalToConstant: size).isActive = true
        heightAnchor.constraint(equalToConstant: size).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: size, height: size) }
    override func draw(_ dirtyRect: NSRect) { paint(bounds, on, progress) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { stop() } }

    func drawOn() { run(seconds: 0.7, repeats: false) }
    func turn() { run(seconds: 1.8, repeats: true) }
    func stop() { timer?.invalidate(); timer = nil; progress = 1; needsDisplay = true }

    private func run(seconds: Double, repeats: Bool) {
        stop()
        guard !AppPreferences.shared.reducedMotion else { return }
        let start = ProcessInfo.processInfo.systemUptime
        progress = 0
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard self != nil else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                guard let self else { return }
                let t = (ProcessInfo.processInfo.systemUptime - start) / seconds
                if !repeats, t >= 1 { self.stop(); return }
                self.progress = CGFloat(t.truncatingRemainder(dividingBy: 1)); self.needsDisplay = true
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    // MARK: The pictures

    /// The strands `range` of `art` (all without it), each drawn as far as `progress`.
    static func fill(_ art: PenArtData.Art, in rect: NSRect, _ colour: NSColor, progress: CGFloat = 1, range: Range<Int>? = nil) {
        let k = rect.height / CGFloat(PenArtData.height), widen = PenGlyphView.hairlineWiden(art, scale: k)
        let all = NSBezierPath()
        for var strand in art.strands[range ?? 0..<art.strands.count] {
            if progress < 1 {
                let count = Int(CGFloat(strand.count) * progress)
                guard count > 1 else { continue }
                strand = .init(length: strand.length, xyh: Array(strand.xyh.prefix(count * 3)))
            }
            let points = PenGlyphView.outline(strand, scale: k, widen: widen)
            guard let first = points.first else { continue }
            all.move(to: NSPoint(x: rect.minX + first.x, y: rect.minY + first.y))
            for p in points.dropFirst() { all.line(to: NSPoint(x: rect.minX + p.x, y: rect.minY + p.y)) }
            all.close()
        }
        colour.setFill(); all.fill()
    }

    /// A radio in its dashed ring: coloured while it reaches a phone, grey and struck through while it does not.
    static func radio(_ glyph: PenArtData.Art, connected: Bool, in rect: NSRect, progress: CGFloat) {
        let colour = connected ? Theme.connected : Theme.muted
        fill(PenArtData.art_ring, in: rect, colour, progress: progress)
        if connected { fill(glyph, in: rect, colour, progress: progress); return }
        let k = rect.width / CGFloat(PenArtData.width)
        // The icon stops either side of the slash, so the slash reads on any background.
        NSGraphicsContext.saveGraphicsState()
        let clip = NSBezierPath(rect: rect)
        let band = [(2.3, 20.8), (21.3, 1.3), (22.7, 2.7), (3.7, 22.2)].map { NSPoint(x: rect.minX + $0.0 * k, y: rect.minY + $0.1 * k) }
        clip.move(to: band[0]); for p in band.dropFirst() { clip.line(to: p) }; clip.close()
        clip.windingRule = .evenOdd; clip.addClip()
        fill(glyph, in: rect, colour)
        NSGraphicsContext.restoreGraphicsState()
        fill(PenArtData.art_slash, in: rect, Theme.ink)
    }

    /// A phone: in a whole ring once one is connected, in a dashed ring until then. While turning, a few dashes are lit in turn.
    static func phone(connected: Bool, in rect: NSRect, progress: CGFloat) {
        if connected {
            fill(PenArtData.art_circle, in: rect, Theme.connected, progress: progress)
            fill(PenArtData.art_phone, in: rect, Theme.connected)
            return
        }
        fill(PenArtData.art_ring, in: rect, Theme.muted)
        if progress < 1 {
            // Two strands a dash.
            let count = PenArtData.art_ring.strands.count, first = Int(progress * CGFloat(count / 2)) * 2
            for dash in 0..<3 { let at = (first + dash * 2) % count; fill(PenArtData.art_ring, in: rect, Theme.connected, range: at..<at + 2) }
        }
        fill(PenArtData.art_phone, in: rect, Theme.ink)
    }

    /// The day's limit: the ring's dashes fill with what has been used, and the share is written inside.
    static func meter(_ used: Double, in rect: NSRect) {
        let count = PenArtData.art_ring.strands.count
        let lit = used <= 0 ? 0 : max(1, Int((min(1, used) * Double(count / 2)).rounded())) * 2
        let colour = used >= 1 ? Theme.needsYou : Theme.connected
        fill(PenArtData.art_ring, in: rect, Theme.muted.withAlphaComponent(0.55), range: lit..<count)
        fill(PenArtData.art_ring, in: rect, colour, range: 0..<lit)
        write("\(Int((min(1, used) * 100).rounded()))%", size: rect.height * 0.22, Theme.ink, centredAt: NSPoint(x: rect.midX, y: rect.midY - rect.height * 0.07))
        write("used today", size: rect.height * 0.12, Theme.muted, centredAt: NSPoint(x: rect.midX, y: rect.midY + rect.height * 0.17))
    }

    /// Words as jotted in a note.
    private static func write(_ text: String, size: CGFloat, _ colour: NSColor, centredAt centre: NSPoint) {
        let font = NSFont(name: "Noteworthy-Bold", size: size) ?? .systemFont(ofSize: size, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: colour]
        let box = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(at: NSPoint(x: centre.x - box.width / 2, y: centre.y - box.height / 2), withAttributes: attributes)
    }

    /// A little page and a stroke: it runs off the page only when writing past the edges is on.
    static func edges(on: Bool, in rect: NSRect, progress: CGFloat) {
        fill(PenArtData.art_page, in: rect, Theme.muted)
        let k = rect.width / CGFloat(PenArtData.width)
        NSGraphicsContext.saveGraphicsState()
        if !on { NSBezierPath(rect: NSRect(x: rect.minX + 5 * k, y: rect.minY + 4 * k, width: 11 * k, height: 16 * k)).addClip() }
        fill(PenArtData.art_scrawl, in: rect, on ? Theme.connected : Theme.ink, progress: progress)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A sun and a moon; the one for the colours in use is coloured in.
    static func dayNight(in rect: NSRect) {
        let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        fill(PenArtData.art_sun, in: rect, dark ? Theme.muted : Theme.connected)
        fill(PenArtData.art_moon, in: rect, dark ? Theme.connected : Theme.muted)
    }
}
