import AppKit
import SyncrCore

/// A small Syncr window drawn in the theme being edited, whatever theme the app itself is in: every one of the ten colours is
/// somewhere in it. The colour that is `lit` stands out where it is used, and a click on a part asks for its colour.
@MainActor package final class ThemePreview: HandView {
    /// Where a colour shows: a place in the picture, and how round it is.
    package struct Part { package let colour: ThemeColour; package let rect: NSRect; let radius: CGFloat }

    package var theme: CoreTheme { didSet { needsDisplay = true } }
    package var lit: ThemeColour? { didSet { if lit != oldValue { needsDisplay = true } } }
    var onPick: ((ThemeColour) -> Void)?

    init(_ theme: CoreTheme) {
        self.theme = theme
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true); setAccessibilityRole(.image)
        setAccessibilityLabel("Preview: a small Syncr window in this theme")
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    package override var isFlipped: Bool { true }
    package override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    package override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); needsDisplay = true }

    // MARK: Places

    /// The picture's places for its present size (flipped: from the top left).
    private struct Places {
        let window, title, bar, sidebar, page: NSRect
        let link, wordmark, group, row, other: NSRect
        let tools, tool: NSRect
        let card, heading, hint, keycap, toggle, delete, done: NSRect
        let words, warning: NSRect

        init(_ bounds: NSRect) {
            window = bounds.insetBy(dx: 1, dy: 1)
            title = NSRect(x: window.minX, y: window.minY, width: window.width, height: 30)
            bar = NSRect(x: window.minX, y: window.maxY - 24, width: window.width, height: 24)
            sidebar = NSRect(x: window.minX, y: title.maxY, width: min(150, window.width * 0.32), height: bar.minY - title.maxY)
            page = NSRect(x: sidebar.maxX, y: title.maxY, width: window.maxX - sidebar.maxX, height: sidebar.height)
            link = NSRect(x: title.maxX - 32, y: title.midY - 7, width: 18, height: 14)
            wordmark = NSRect(x: sidebar.minX + 14, y: sidebar.minY + 14, width: 58, height: 20)
            group = NSRect(x: sidebar.minX + 14, y: wordmark.maxY + 16, width: 50, height: 14)
            row = NSRect(x: sidebar.minX + 8, y: group.maxY + 6, width: sidebar.width - 16, height: 26)
            other = row.offsetBy(dx: 0, dy: 28)
            tools = NSRect(x: page.minX + 14, y: page.minY + 16, width: 34, height: 34 * 3 + 6)
            tool = NSRect(x: tools.minX + 4, y: tools.minY + 4, width: 26, height: 26)
            let cardWidth = min(238, page.width - 76)
            card = NSRect(x: page.maxX - cardWidth - 16, y: page.maxY - 148 - 14, width: cardWidth, height: 148)
            heading = NSRect(x: card.minX + 14, y: card.minY + 12, width: 70, height: 19)
            hint = NSRect(x: card.minX + 14, y: heading.maxY + 2, width: 122, height: 15)
            keycap = NSRect(x: card.minX + 14, y: hint.maxY + 14, width: 40, height: 22)
            toggle = NSRect(x: card.maxX - 14 - 34, y: keycap.midY - 9, width: 34, height: 18)
            done = NSRect(x: card.maxX - 14 - 58, y: card.maxY - 12 - 26, width: 58, height: 26)
            delete = NSRect(x: done.minX - 8 - 58, y: done.minY, width: 58, height: 26)
            words = NSRect(x: bar.minX + 12, y: bar.minY + 5, width: 62, height: 14)
            warning = NSRect(x: bar.maxX - 12 - 54, y: bar.minY + 5, width: 54, height: 14)
        }
    }

    package func parts() -> [Part] {
        let p = Places(bounds)
        func part(_ colour: ThemeColour, _ rect: NSRect, _ radius: CGFloat = 4) -> Part { Part(colour: colour, rect: rect, radius: radius) }
        var all = [part(.sidebar, p.sidebar, 0), part(.panel, p.title, 0), part(.panel, p.bar, 0), part(.panel, p.card, 10), part(.raised, p.keycap, 5),
                   part(.text, p.wordmark), part(.text, p.heading), part(.quiet, p.group), part(.quiet, p.hint), part(.quiet, p.words),
                   part(.accent, p.row, 6), part(.accent, p.tool, 7), part(.button, p.done, 7), part(.button, p.toggle, 9),
                   part(.connected, p.link), part(.needsYou, p.warning), part(.disconnected, p.delete, 7)]
        // On a light theme what floats is blended from the panel, on a dark one it is the raised colour itself.
        all.append(part(theme.dark ? .raised : .panel, p.tools, 9))
        return all
    }
    /// The smallest part at `point`, nil on the page.
    package func part(at point: NSPoint) -> Part? {
        parts().filter { $0.rect.contains(point) }.min { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }
    }

    package override func mouseDown(with event: NSEvent) {}
    package override func mouseUp(with event: NSEvent) {
        if let part = part(at: convert(event.locationInWindow, from: nil)) { onPick?(part.colour) }
    }
    package override func resetCursorRects() { for part in parts() { addHand(part.rect) } }

    // MARK: Drawing

    package override func draw(_ dirtyRect: NSRect) {
        let c = themePalette(theme: theme), dark = theme.dark, p = Places(bounds)
        func colour(_ argb: UInt32) -> NSColor { NSColor(argb: argb) }
        func shape(_ rect: NSRect, _ radius: CGFloat) -> NSBezierPath { NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius) }
        func fill(_ rect: NSRect, _ argb: UInt32, _ radius: CGFloat = 0) { colour(argb).setFill(); shape(rect, radius).fill() }
        func edge(_ rect: NSRect, _ argb: UInt32, _ radius: CGFloat, _ width: CGFloat = 1) {
            let path = shape(rect.insetBy(dx: width / 2, dy: width / 2), radius)
            colour(argb).setStroke(); path.lineWidth = width; path.stroke()
        }
        func words(_ text: String, _ rect: NSRect, _ argb: UInt32, _ size: CGFloat, _ weight: NSFont.Weight = .regular, centred: Bool = false) {
            let style = NSMutableParagraphStyle(); style.alignment = centred ? .center : .left; style.lineBreakMode = .byTruncatingTail
            let s = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: colour(argb), .paragraphStyle: style])
            let height = s.size().height
            s.draw(in: NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height))
        }
        let whole = shape(p.window, 11)
        NSGraphicsContext.saveGraphicsState()
        whole.addClip()

        fill(p.page, PaperColours.page(dark))
        fill(p.title, c.panel); fill(p.bar, c.panel); fill(p.sidebar, c.sidebar)
        fill(NSRect(x: p.window.minX, y: p.title.maxY - 1, width: p.window.width, height: 1), c.hairline)
        fill(NSRect(x: p.window.minX, y: p.bar.minY, width: p.window.width, height: 1), c.hairline)
        fill(NSRect(x: p.sidebar.maxX - 1, y: p.sidebar.minY, width: 1, height: p.sidebar.height), c.hairline)
        for (i, light) in [0xffff5f57, 0xfffebc2e, 0xff28c840].enumerated() {
            fill(NSRect(x: p.title.minX + 12 + CGFloat(i) * 15, y: p.title.midY - 4.5, width: 9, height: 9), UInt32(light), 4.5)
        }
        edge(p.link, c.connected, 3, 1.5)

        words("Syncr", p.wordmark, c.text, 14, .semibold)
        words("INBOX", p.group, c.quiet, 9.5, .medium)
        fill(p.row, c.selected, 6)
        words("Field notes", p.row.insetBy(dx: 10, dy: 0), c.text, 11.5)
        words("Reading list", p.other.insetBy(dx: 10, dy: 0), c.soft, 11.5)

        // The page: paper, whatever the theme.
        let left = p.tools.maxX + 18
        words("Field notes", NSRect(x: left, y: p.page.minY + 16, width: p.page.maxX - left - 12, height: 24), PaperColours.ink(dark), 17, .semibold)
        for (i, share) in [0.92, 0.78, 0.85].enumerated() {
            fill(NSRect(x: left, y: p.page.minY + 52 + CGFloat(i) * 14, width: (p.page.maxX - left - 24) * share, height: 4), PaperColours.muted(dark) & 0x00ffffff | 0x66000000, 2)
        }

        fill(p.tools, c.lifted, 9); edge(p.tools, c.hairlineStrong, 9)
        fill(p.tool, c.accentSoft, 7); edge(p.tool, c.accent, 7, 1.5)
        for i in 0..<3 {
            let cell = p.tool.offsetBy(dx: 0, dy: CGFloat(i) * 35), stroke = NSBezierPath()
            stroke.move(to: NSPoint(x: cell.minX + 8, y: cell.maxY - 8)); stroke.line(to: NSPoint(x: cell.maxX - 8, y: cell.minY + 8))
            stroke.lineWidth = [2, 4, 1.2][i]; stroke.lineCapStyle = .round
            colour(i == 0 ? c.text : c.soft).setStroke(); stroke.stroke()
        }

        fill(p.card, c.panel, 10); edge(p.card, c.hairlineStrong, 10)
        words("Settings", p.heading, c.text, 13.5, .semibold)
        words("A label and a hint", p.hint, c.quiet, 11)
        fill(p.keycap, c.raised, 5); edge(p.keycap, c.hairlineStrong, 5)
        words("⌘ K", p.keycap, c.text, 10.5, .medium, centred: true)
        PenEdge.line(PenEdge.outline(p.toggle), colour(c.button))
        fill(NSRect(x: p.toggle.maxX - 15, y: p.toggle.midY - 5.5, width: 11, height: 11), c.button, 5.5)
        PenEdge.dots(PenEdge.outline(p.delete), colour(c.disconnected)); words("Delete", p.delete, c.disconnected, 11.5, centred: true)
        PenEdge.line(PenEdge.outline(p.done), colour(c.button)); words("Done", p.done, c.text, 11.5, .semibold, centred: true)

        words("128 words", p.words, c.quiet, 10.5)
        words("Not saved", p.warning, c.needsYou, 10.5)

        if let lit {
            // The rest steps back: the lit parts are cut out of a veil and ringed.
            let mine = parts().filter { $0.colour == lit }
            let veil = NSBezierPath(rect: p.window); veil.windingRule = .evenOdd
            for part in mine { veil.append(shape(part.rect, part.radius)) }
            colour(dark ? 0x99000000 : 0x99ffffff).setFill(); veil.fill()
            for part in mine {
                let ring = shape(part.rect.insetBy(dx: -1, dy: -1).intersection(p.window), part.radius + 1)
                colour(dark ? 0xffffffff : 0xff000000).setStroke(); ring.lineWidth = 1.5; ring.stroke()
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        Theme.hairlineStrong.setStroke(); whole.lineWidth = 1; whole.stroke()
    }
}
