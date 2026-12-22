import AppKit

/// The signature (small cut), drawn from the generated outlines (`BrandWordmarkData`): the line in the theme's ink, the
/// pencil in the accent. Still, and quiet by design; it follows the appearance through its two colours.
@MainActor final class WordmarkView: NSView {
    private static let ink = outlines(BrandWordmarkData.ink), pencil = outlines(BrandWordmarkData.accent)
    private let height: CGFloat
    private let line: NSColor
    private let accent: NSColor

    init(height: CGFloat = 22, ink: NSColor = Theme.ink, accent: NSColor = Theme.accent) {
        self.height = height; line = ink; self.accent = accent
        super.init(frame: .zero)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Syncr")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private var scale: CGFloat { height / CGFloat(BrandWordmarkData.height) }
    override var intrinsicContentSize: NSSize { NSSize(width: scale * CGFloat(BrandWordmarkData.width), height: height) }
    override var isFlipped: Bool { true }

    /// `M x,y x,y ... Z` outlines (the generator's one format) as a bezier path.
    private static func outlines(_ data: String) -> NSBezierPath {
        let path = NSBezierPath()
        for token in data.split(separator: " ") {
            if token == "Z" { path.close(); continue }
            let move = token.hasPrefix("M")
            let xy = token.dropFirst(move ? 1 : 0).split(separator: ",").compactMap { Double($0) }
            guard xy.count == 2 else { continue }
            let p = NSPoint(x: xy[0], y: xy[1])
            if move { path.move(to: p) } else { path.line(to: p) }
        }
        return path
    }

    override func draw(_ dirtyRect: NSRect) {
        NSAppearance.current = effectiveAppearance
        let transform = AffineTransform(scale: scale)
        for (colour, outline) in [(line, Self.ink), (accent, Self.pencil)] {
            let path = outline.copy() as! NSBezierPath
            path.transform(using: transform)
            colour.setFill()
            path.fill()
        }
    }
}
