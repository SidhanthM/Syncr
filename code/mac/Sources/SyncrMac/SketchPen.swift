import AppKit
import Metal
import SyncrCore

/// The companion's pen on the note (M2): plays a sketch's strokes on the live-ink layer, in order, at their own sample times with the
/// core's pauses between them, behind a small tip that leads the line. Its strokes are drawn as wet ink beside the owner's; while the
/// owner's pen is down this pen stops where it is (its clock stands still and nothing is tessellated), so the owner's ink wins.
@MainActor package final class SketchPen {
    private let device: MTLDevice?
    /// The owner's own stroke is on the live layer.
    package var ownerDrawing: () -> Bool = { false }
    /// The wet layer changed.
    package var redraw: () -> Void = {}
    /// The caption of the step being drawn.
    package var onCaption: (String) -> Void = { _ in }
    /// Everything handed over so far is down.
    package var onCaughtUp: () -> Void = {}
    /// The stored strokes it waited for are in the drawing, and it let go of its own.
    package var onHandedOver: () -> Void = {}
    /// The ring that leads the line, in canvas units; the note view puts it in its canvas overlay.
    package let tip = CAShapeLayer()

    private var strokes: [PenStroke] = []
    private var timeline = SketchTimeline()
    private var captions: [(from: Int, text: String)] = []
    private var shownCaption = -1
    private var whole: [WetStroke] = []
    private var partial: (index: Int, count: Int, stroke: WetStroke?)?
    private var rest = CGPoint.zero
    private var clock: Double = 0
    private var lastTick: CFTimeInterval?
    private var timer: Timer?
    /// Strokes kept on the wet layer after playing, until the note's own drawing holds them.
    private var waitingFor: Set<String>?
    package private(set) var active = false

    package init(device: MTLDevice?) {
        self.device = device
        tip.fillColor = nil; tip.lineWidth = 3.6; tip.isHidden = true
        tip.actions = ["position": NSNull(), "path": NSNull(), "opacity": NSNull(), "hidden": NSNull()]
    }

    /// The sketch was asked for: the tip arrives at `point` (canvas units) and waits there.
    package func begin(at point: CGPoint) {
        clear()
        active = true; rest = point
        tip.strokeColor = Theme.accent.cgColor
        place(point, drawing: false)
        tip.isHidden = AppPreferences.shared.reducedMotion
    }
    /// More strokes, with the caption of the step they start, if they start one.
    package func add(_ new: [PenStroke], caption: String? = nil) {
        // Reduced motion: nothing plays; the finished sketch appears when it is stored.
        guard active, !AppPreferences.shared.reducedMotion else { return }
        if let caption, !caption.isEmpty { captions.append((strokes.count, caption)) }
        for var stroke in new {
            // The first stroke's pause is the tip's way from where it waits, by the same rule as every other.
            if strokes.isEmpty, stroke.delayMs == 0 {
                stroke = stroke.waiting(Double(inkPauseMs(fromX: Float(rest.x), fromY: Float(rest.y), toX: Float(stroke.start.x), toY: Float(stroke.start.y), sameLabel: false, newStep: false)))
            }
            strokes.append(stroke)
            timeline.append(delay: stroke.delayMs, duration: stroke.durationMs, now: clock)
        }
        if timer == nil, !new.isEmpty {
            lastTick = nil
            let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            RunLoop.main.add(t, forMode: .common); timer = t
        }
    }
    /// Whether every stroke handed over is down.
    package var caughtUp: Bool { timeline.at(clock).done == strokes.count }
    /// The played strokes stay until `drawing` holds them all (the stored sketch was read back), then go.
    package func handOver(_ ids: Set<String>) { stop(); tip.isHidden = true; waitingFor = ids }
    package func drawingChanged(_ drawing: Drawing?) {
        guard let ids = waitingFor else { return }
        let held = Set(drawing?.strokes.compactMap(\.markId) ?? [])
        if ids.isSubset(of: held) { clear(); onHandedOver() }
    }
    /// Drops everything: nothing of the sketch is left on screen.
    package func clear() {
        stop()
        strokes = []; timeline = SketchTimeline(); captions = []; shownCaption = -1
        whole = []; partial = nil; clock = 0; waitingFor = nil; active = false
        tip.isHidden = true
        redraw()
    }
    private func stop() { timer?.invalidate(); timer = nil }

    /// The owner's wet frame with the companion's strokes under it.
    package func overlay(_ wet: WetFrame?) -> WetFrame? {
        guard !whole.isEmpty || partial?.stroke != nil else { return wet }
        var frame = wet ?? WetFrame()
        frame.strokes = whole + [partial?.stroke].compactMap { $0 } + frame.strokes
        return frame
    }

    private func tick() {
        let now = CACurrentMediaTime()
        defer { lastTick = now }
        // A stall (a busy main thread, a sleeping Mac) does not make the pen jump ahead.
        let dt = lastTick.map { min(100, (now - $0) * 1000) } ?? 0
        if ownerDrawing() { return }
        clock += dt
        render()
        if caughtUp { stop(); onCaughtUp() }
    }

    private func render() {
        let (done, pen) = timeline.at(clock)
        while whole.count < done { whole.append(wet(strokes[whole.count], count: strokes[whole.count].channels.x.count)) }
        var at = rest, drawing = false
        switch pen {
        case .waiting(let after):
            partial = nil
            if after > 0 { at = strokes[after - 1].end }
        case .lifting(let i, let f):
            partial = nil
            let from = i > 0 ? strokes[i - 1].end : rest, to = strokes[i].start, m = f * f * (3 - 2 * f)
            at = CGPoint(x: from.x + (to.x - from.x) * m, y: from.y + (to.y - from.y) * m)
        case .drawing(let i, let ms):
            let count = strokes[i].drawn(at: ms)
            if partial?.index != i || partial?.count != count { partial = (i, count, count > 1 ? wet(strokes[i], count: count) : nil) }
            at = strokes[i].point(count - 1); drawing = true
        }
        let current: Int = switch pen { case .waiting(let n): n - 1; case .lifting(let i, _), .drawing(let i, _): i }
        if let caption = captions.last(where: { $0.from <= current }), caption.from != shownCaption { shownCaption = caption.from; onCaption(caption.text) }
        place(at, drawing: drawing)
        redraw()
    }

    /// The first `count` samples of `stroke` as one wet piece, through its transform. Strokes from the core are small: this is well under a
    /// millisecond, and only runs while the owner's pen is up.
    private func wet(_ stroke: PenStroke, count: Int) -> WetStroke {
        let empty = WetStroke(id: stroke.id, colour: stroke.brush.colour, highlighter: stroke.brush.family == .highlighter, pieces: [], custom: stroke.brush.customInk)
        guard let device else { return empty }
        var bytes = stroke.samples
        if count < stroke.channels.x.count {
            var c = stroke.channels
            c.x = Array(c.x.prefix(count)); c.y = Array(c.y.prefix(count)); c.pressure = Array(c.pressure.prefix(count)); c.elapsedMs = Array(c.elapsedMs.prefix(count))
            c.tilt = c.tilt.map { Array($0.prefix(count)) }; c.orientation = c.orientation.map { Array($0.prefix(count)) }
            guard let cut = try? encodeSamples(channels: c) else { return empty }
            bytes = cut
        }
        guard let mesh = try? tessellateStroke(samples: bytes, style: defaultStrokeStyle(brush: stroke.brush), transform: stroke.transform),
              let piece = WetPiece(mesh: mesh, device: device) else { return empty }
        return WetStroke(id: stroke.id, colour: stroke.brush.colour, highlighter: mesh.discardSelfOverlap, pieces: [piece], custom: stroke.brush.customInk)
    }

    /// The prototype's tip: a small firm ring while drawing, a larger faint one in the air.
    private func place(_ point: CGPoint, drawing: Bool) {
        let r: CGFloat = drawing ? 10 : 15
        tip.path = CGPath(ellipseIn: CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r), transform: nil)
        tip.opacity = drawing ? 0.95 : 0.4
    }
}
