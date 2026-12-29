import AppKit
import SyncrCore

/// A pen head drawn from the generated strands (`PenArtData`): feathered, filled and monochrome in the theme's ink, centred by its
/// visual bounds. Still, small and quiet.
@MainActor package final class PenGlyphView: NSView {
    package private(set) var art: PenArtData.Art?
    private let height: CGFloat
    /// The glyph's colour; the theme's ink when nil.
    var tint: NSColor? { didSet { needsDisplay = true } }

    package init(height: CGFloat = 16) {
        self.height = height
        super.init(frame: .zero)
        setAccessibilityRole(.image)
        isHidden = true
    }
    package required init?(coder: NSCoder) { fatalError("not used") }

    package override var isFlipped: Bool { true }
    package override var intrinsicContentSize: NSSize { NSSize(width: height * CGFloat(PenArtData.width / PenArtData.height), height: height) }

    /// Shows [art], or hides the glyph when there is no head to show.
    package func show(_ art: PenArtData.Art?, spoken: String = "") {
        self.art = art
        isHidden = art == nil
        setAccessibilityLabel(spoken)
        needsDisplay = true
    }

    package override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// The head that stands for a brush: the pen's look, or the highlighter's chisel.
    package static func art(for brush: Brush) -> PenArtData.Art {
        if brush.family == .highlighter { return PenArtData.highlighter }
        switch brush.look {
        case .some(.ballpoint): return PenArtData.ballpoint
        case .some(.fineliner): return PenArtData.fineliner
        default: return PenArtData.fountain
        }
    }

    /// The closed outline of a strand as points: left side going forward, right side coming back (tangent at a point = direction
    /// from the previous to the next point, clamped at the ends). [widen] scales every half-width.
    package nonisolated static func outline(_ strand: PenArtData.Strand, scale k: CGFloat, widen: CGFloat = 1) -> [NSPoint] {
        let v = strand.xyh, n = strand.count
        var left: [NSPoint] = [], right: [NSPoint] = []
        left.reserveCapacity(n); right.reserveCapacity(n)
        for i in 0..<n {
            let a = max(i - 1, 0), c = min(i + 1, n - 1)
            var dx = v[c * 3] - v[a * 3], dy = v[c * 3 + 1] - v[a * 3 + 1]
            let d = hypot(dx, dy)
            if d > 0 { dx /= d; dy /= d }
            let x = v[i * 3], y = v[i * 3 + 1], h = v[i * 3 + 2] * Double(widen)
            left.append(NSPoint(x: (x - dy * h) * k, y: (y + dx * h) * k))
            right.append(NSPoint(x: (x + dy * h) * k, y: (y - dx * h) * k))
        }
        return left + right.reversed()
    }

    /// The factor that makes the widest strand of [art] at least [floor] points across at [k] points per sheet unit: the sheet's
    /// strands are thinner than a pixel at this size, so all half-widths widen together and the look stays the same.
    package nonisolated static func hairlineWiden(_ art: PenArtData.Art, scale k: CGFloat, floor: CGFloat = 0.9) -> CGFloat {
        let widest = art.strands.map { s in stride(from: 2, to: s.xyh.count, by: 3).map { s.xyh[$0] }.max() ?? 0 }.max() ?? 0
        let across = CGFloat(widest) * 2 * k
        return across > 0 && across < floor ? floor / across : 1
    }

    private struct PathKey: Hashable, Sendable { let name: String; let height: UInt64; let floor: UInt64 }
    private struct CachedGlyph: @unchecked Sendable { let outlines: [[NSPoint]]; let cgPath: CGPath }
    private nonisolated static let cacheLock = NSLock()
    private nonisolated(unsafe) static var pathCache: [PathKey: CachedGlyph] = [:]
    private static var imageCache: [PathKey: NSImage] = [:]

    private nonisolated static func cached(_ art: PenArtData.Art, height: CGFloat, floor: CGFloat) -> CachedGlyph {
        let key = PathKey(name: art.name, height: Double(height).bitPattern, floor: Double(floor).bitPattern)
        if let hit = cacheLock.withLock({ pathCache[key] }) { return hit }
        let k = height / CGFloat(PenArtData.height)
        let widen = hairlineWiden(art, scale: k, floor: floor)
        let outlines = art.strands.map { outline($0, scale: k, widen: widen) }
        let cg = CGMutablePath()
        for pts in outlines {
            guard let first = pts.first else { continue }
            cg.move(to: first)
            for p in pts.dropFirst() { cg.addLine(to: p) }
            cg.closeSubpath()
        }
        let made = CachedGlyph(outlines: outlines, cgPath: cg.copy() ?? cg)
        cacheLock.withLock { pathCache[key] = made }
        return made
    }

    private nonisolated static func fillCached(_ art: PenArtData.Art, in rect: NSRect, floor: CGFloat) {
        let glyph = cached(art, height: rect.height, floor: floor)
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.translateBy(x: rect.minX, y: rect.minY)
            ctx.addPath(glyph.cgPath)
            ctx.fillPath(using: .winding)
            ctx.restoreGState()
        } else {
            path(art, in: rect, floor: floor).fill()
        }
    }

    /// The glyph as one filled path, scaled to `rect`'s height with its left edge at `rect`'s (a flipped coordinate system, like the sheet).
    nonisolated static func path(_ art: PenArtData.Art, in rect: NSRect, floor: CGFloat = 0.9) -> NSBezierPath {
        let glyph = cached(art, height: rect.height, floor: floor)
        let all = NSBezierPath()
        for pts in glyph.outlines {
            guard let first = pts.first else { continue }
            all.move(to: NSPoint(x: rect.minX + first.x, y: rect.minY + first.y))
            for p in pts.dropFirst() { all.line(to: NSPoint(x: rect.minX + p.x, y: rect.minY + p.y)) }
            all.close()
        }
        all.windingRule = .nonZero
        return all
    }

    /// The widest line of a glyph beside words or alone in a button. The art comes at two weights (tool heads thin, rows heavier):
    /// widened to this, a list of them is even.
    nonisolated static let iconLine: CGFloat = 1.3
    /// A glyph drawn in place, in `colour`, for the controls that draw themselves.
    static func fill(_ art: PenArtData.Art, in rect: NSRect, _ colour: NSColor) { colour.setFill(); fillCached(art, in: rect, floor: iconLine) }
    /// A template image of a glyph (its tint comes from the control that shows it), `points` square.
    package static func image(_ art: PenArtData.Art, points: CGFloat) -> NSImage {
        let key = PathKey(name: art.name, height: Double(points).bitPattern, floor: Double(iconLine).bitPattern)
        if let hit = imageCache[key] { return hit }
        let image = NSImage(size: NSSize(width: points, height: points), flipped: true) { @Sendable rect in
            NSColor.black.setFill()
            fillCached(art, in: rect, floor: iconLine)
            return true
        }
        image.isTemplate = true
        imageCache[key] = image
        return image
    }

    package override func draw(_ dirtyRect: NSRect) {
        guard let art else { return }
        (tint ?? Theme.ink).setFill()
        Self.fillCached(art, in: bounds, floor: 0.9)
    }
}

extension PenArtData.Art: Equatable { package static func == (a: Self, b: Self) -> Bool { a.name == b.name } }

extension PenArtData {
    /// Decodes the generator's base64 strings (format in `generate-pens.py`). Runs once per glyph, when the glyph is first used.
    static func decode(_ text: String) -> [Strand] {
        guard let data = Data(base64Encoded: text) else { return [] }
        let bytes = [UInt8](data)
        var at = 0
        func u16() -> Int { defer { at += 2 }; return Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func i16() -> Int { let u = u16(); return u >= 0x8000 ? u - 0x10000 : u }
        return (0..<u16()).map { _ in
            let n = u16(), length = Double(u16()) / 256
            return Strand(length: length, xyh: (0..<n * 3).map { _ in Double(i16()) / 1024 })
        }
    }

    /// The sum of every quantised x, y and half-width: what the generator wrote next to the string.
    package static func checksum(of art: Art) -> Int {
        art.strands.reduce(0) { $0 + $1.xyh.reduce(0) { $0 + Int(($1 * 1024).rounded()) } }
    }
}
