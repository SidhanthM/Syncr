import AppKit
import SyncrCore

/// The Mac's cursor as the pen in Draw mode: it covers the text, so a drag draws, erases or lassoes. Erasing and lasso go the
/// pad pen's way (`InkEditSession.pad`); strokes reach the core as the phone's do.
@MainActor package final class MouseInkView: NSView {
    package var tools: PadTools?
    package var noteId: () -> String? = { nil }
    /// The sheet a stroke begun now is written to, and where the page lets a point of it be.
    var page: () -> (sheet: String, keep: (CGPoint) -> CGPoint)? = { nil }
    /// Points per canvas unit, and the canvas point at this view's top left.
    package var scale: () -> CGFloat = { 1 }
    package var origin: () -> CGPoint = { .zero }
    /// Whether something under this view takes the click at `point` (superview coordinates).
    var passes: (NSPoint) -> Bool = { _ in false }
    var onScroll: (NSEvent) -> Void = { _ in }
    package var onPath: (PadPath) -> Void = { _ in }
    package var onStroke: (_ note: String, _ sheet: String?, [CGPoint], [UInt32], Brush, @escaping @MainActor () -> Void) -> Void = { _, _, _, _, _, done in done() }

    private struct Gesture {
        let note: String
        let page: (sheet: String, keep: (CGPoint) -> CGPoint)?
        let id: String
        let tool: PadTool
        let brush: Brush
        let started: TimeInterval
        let down: CGPoint
        var points: [CGPoint] = []
        var times: [UInt32] = []
        var line: CAShapeLayer?
        /// The lasso has moved far enough to be a lasso and not a tap.
        var lassoing = false
    }
    private var gesture: Gesture?

    package override var isFlipped: Bool { true }
    package override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point), !passes(point) else { return nil }
        return hit
    }
    package override func resetCursorRects() {
        ringShown = ringDiameter
        addCursorRect(bounds, cursor: Self.ring(ringShown))
    }
    /// The ring under the cursor is as wide as the mark it makes at this zoom: the brush's width, or the eraser's reach.
    package var ringDiameter: CGFloat {
        guard let state = tools?.state else { return 0 }
        let units: Float = switch state.tool {
        case .pen, .highlighter: InkGeometry.brushWidth(state.brush)
        case .eraser: InkGeometry.eraserRadius * 2
        case .lasso, .typing: 0
        }
        // Small enough to still be seen (the lasso's size), and no bigger than a cursor can usefully be.
        return min(max(CGFloat(units) * scale(), 6), 128)
    }
    private var ringShown: CGFloat = 0
    /// The tool, its size or the zoom may have changed.
    func refreshCursor() { if ringDiameter != ringShown { window?.invalidateCursorRects(for: self) } }
    package static func ring(_ diameter: CGFloat) -> NSCursor {
        let side = ceil(diameter) + 4, page = Paper.page, ink = Paper.ink
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { @Sendable rect in
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: (side - diameter) / 2, dy: (side - diameter) / 2))
            // A halo of the page's colour keeps the ring visible over ink.
            circle.lineWidth = 3; page.setStroke(); circle.stroke()
            circle.lineWidth = 1; ink.setStroke(); circle.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: side / 2, y: side / 2))
    }
    package override func scrollWheel(with event: NSEvent) { onScroll(event) }
    package override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

    private func canvas(_ p: CGPoint) -> CGPoint {
        let o = origin(), k = scale()
        return CGPoint(x: p.x / k + o.x, y: p.y / k + o.y)
    }
    private func send(_ kind: PadPathKind, _ g: Gesture, _ points: [CGPoint], _ phase: PadPathPhase) {
        onPath(PadPath(kind: kind, id: g.id, note: g.note, sheet: "", pts: points.flatMap { [Double($0.x), Double($0.y)] }, phase: phase))
    }

    package override func mouseDown(with event: NSEvent) {
        guard let note = noteId(), let state = tools?.state, state.tool != .typing else { return }
        let p = convert(event.locationInWindow, from: nil)
        var g = Gesture(note: note, page: page(), id: newId(), tool: state.tool, brush: state.brush, started: event.timestamp, down: p)
        switch g.tool {
        case .pen, .highlighter:
            let line = CAShapeLayer()
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            line.strokeColor = PadInkColour.nsColor(state.ink(state.inkTool), dark: dark, highlighter: g.tool == .highlighter).cgColor
            line.opacity = g.tool == .highlighter ? 0.4 : 1
            line.fillColor = nil; line.lineCap = .round; line.lineJoin = .round
            // shortcut: the line under the cursor is plain; the pen's own shape appears on release. Feed `LiveInk` if that shows.
            line.lineWidth = max(1, CGFloat(InkGeometry.brushWidth(g.brush)) * scale())
            wantsLayer = true
            layer?.addSublayer(line)
            g.line = line
        case .eraser: send(.erase, g, [canvas(p)], .begin)
        case .lasso, .typing: break
        }
        gesture = g
        add(p, at: event.timestamp)
    }

    package override func mouseDragged(with event: NSEvent) { add(convert(event.locationInWindow, from: nil), at: event.timestamp) }

    private func add(_ p: CGPoint, at time: TimeInterval) {
        guard var g = gesture else { return }
        // Another note is on show: the pointer is over its page now, so the stroke ends where it was.
        guard g.note == noteId() else { g.line?.removeFromSuperlayer(); return }
        let point = canvas(p)
        g.points.append(point)
        g.times.append(UInt32(max(0, (time - g.started) * 1000)))
        switch g.tool {
        case .pen, .highlighter:
            let path = CGMutablePath()
            let o = origin(), k = scale()
            path.addLines(between: (g.points.count == 1 ? [point, point] : g.points).map { CGPoint(x: ($0.x - o.x) * k, y: ($0.y - o.y) * k) })
            CATransaction.begin(); CATransaction.setDisableActions(true); g.line?.path = path; CATransaction.commit()
        case .eraser: if g.points.count > 1 { send(.erase, g, [point], .move) }
        case .lasso:
            if g.lassoing { send(.select, g, [point], .move) }
            else if hypot(p.x - g.down.x, p.y - g.down.y) > CGFloat(InkEditSession.slop) { g.lassoing = true; send(.select, g, g.points, .begin) }
        case .typing: break
        }
        gesture = g
    }

    package override func mouseUp(with event: NSEvent) {
        guard let g = gesture else { return }
        gesture = nil
        switch g.tool {
        case .pen, .highlighter:
            let line = g.line
            onStroke(g.note, g.page?.sheet, g.page.map { g.points.map($0.keep) } ?? g.points, g.times, g.brush) { line?.removeFromSuperlayer() }
        case .eraser: send(.erase, g, [], .end)
        case .lasso: g.lassoing ? send(.select, g, [], .end) : send(.tap, g, [canvas(g.down)], .end)
        case .typing: break
        }
    }
}
