import AppKit
import Metal
import SyncrCore

/// The companion's pen on the note (M2): plays a sketch's strokes on the live-ink layer at their own sample times, with up to a few
/// hands at once, as the core times them, each behind a small tip that leads its line. Its strokes are drawn as wet ink beside the
/// owner's; while the owner's pen is down it stops where it is (its clock stands still and nothing is tessellated), so the owner's ink wins.
@MainActor package final class SketchPen {
    private let device: MTLDevice?
    /// The owner's own stroke is on the live layer.
    package var ownerDrawing: () -> Bool = { false }
    /// The wet layer changed.
    package var redraw: () -> Void = {}
    /// The caption of the latest step being drawn.
    package var onCaption: (String) -> Void = { _ in }
    /// Everything handed over so far is down.
    package var onCaughtUp: () -> Void = {}
    /// The stored strokes it waited for are in the drawing, and it let go of its own.
    package var onHandedOver: () -> Void = {}
    /// Holds the rings, in canvas units; the note view puts it in its canvas overlay.
    package let tip = CALayer()
    /// The ring that leads each hand's line.
    package let heads: [CAShapeLayer]

    private var strokes: [PenStroke] = []
    private var timeline = SketchTimeline(pens: SketchPen.pens())
    /// By step number: they need not arrive in that order.
    private var captions: [UInt32: String] = [:]
    private var shownStep: UInt32 = 0
    private var whole: [WetStroke] = []
    private var down = Set<Int>()
    private var partial: [Int: (count: Int, stroke: WetStroke?)] = [:]
    private var clock: Double = 0
    private var lastTick: CFTimeInterval?
    private var timer: Timer?
    /// No more strokes are coming: a hand with none left takes its ring away.
    private var complete = false
    /// Parametric sketch ID kept on the wet layer after playing, until the note's own drawing holds it.
    private var waitingFor: String?
    package private(set) var active = false

    /// The number of hands: the core's, with the `companionPens` default, 1 to 3, in its place.
    package static func pens(_ defaults: UserDefaults = .standard) -> UInt32 {
        let chosen = defaults.integer(forKey: "companionPens")
        return (1...3).contains(chosen) ? UInt32(chosen) : sketchPens()
    }
    package var pens: UInt32 { timeline.pens }
    /// Words are still being typed, or the waiting pen is on its way to the first stroke: the clock stands still and no ring shows.
    package var held = false { didSet { if held != oldValue { showTip() } } }
    /// How far down the drawing has moved since it was asked for, under the words that came first: canvas units.
    package var shift: CGFloat = 0 {
        didSet {
            guard shift != oldValue else { return }
            whole = []; down = []; partial = [:]
            if active, !strokes.isEmpty { render() }
        }
    }

    package init(device: MTLDevice?) {
        self.device = device
        heads = (0..<max(3, Int(sketchPens()))).map { _ in
            let head = CAShapeLayer()
            head.fillColor = nil; head.lineWidth = 3.6; head.isHidden = true
            head.actions = ["position": NSNull(), "path": NSNull(), "opacity": NSNull(), "hidden": NSNull()]
            return head
        }
        tip.isHidden = true
        tip.actions = ["hidden": NSNull()]
        heads.forEach(tip.addSublayer)
    }

    /// The sketch was asked for. Until its first stroke, the waiting pen is what shows.
    package func begin() {
        clear()
        active = true
        for head in heads { head.strokeColor = Paper.accent.cgColor }
        showTip()
    }
    private func showTip() { tip.isHidden = !active || held || strokes.isEmpty || waitingFor != nil || AppPreferences.shared.reducedMotion }
    /// More strokes, with the caption of a step, if they start one. `last`: the sketch is whole.
    package func add(_ new: [PenStroke], caption: (step: UInt32, text: String)? = nil, last: Bool = false) {
        // Reduced motion: nothing plays; the finished sketch appears when it is stored.
        guard active, !AppPreferences.shared.reducedMotion else { return }
        if last { complete = true }
        if let caption, !caption.text.isEmpty { captions[caption.step] = caption.text }
        strokes += new
        timeline.append(new, now: clock)
        showTip()
        if timer == nil, !new.isEmpty {
            lastTick = nil
            let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            RunLoop.main.add(t, forMode: .common); timer = t
        } else if timer == nil, last || caption != nil {
            render()
        }
    }
    /// Whether every stroke handed over is down.
    package var caughtUp: Bool { clock >= timeline.end }
    /// The played strokes stay until `drawing` holds the stored parametric sketch, then go.
    package func handOver(_ sketchID: String) { stop(); tip.isHidden = true; waitingFor = sketchID }
    package func drawingChanged(_ drawing: Drawing?) {
        guard let id = waitingFor else { return }
        if drawing?.sketches[id] != nil { clear(); onHandedOver() }
    }
    /// Drops everything: nothing of the sketch is left on screen.
    package func clear() {
        stop()
        strokes = []; timeline = SketchTimeline(pens: Self.pens()); captions = [:]; shownStep = 0
        whole = []; down = []; partial = [:]; clock = 0; complete = false; waitingFor = nil; active = false; held = false; shift = 0
        tip.isHidden = true
        for head in heads { head.isHidden = true }
        redraw()
    }
    private func stop() { timer?.invalidate(); timer = nil }

    /// The wet strokes of the companion: the whole ones, then those being drawn.
    package var wetStrokes: [WetStroke] { whole + partial.sorted { $0.key < $1.key }.compactMap(\.value.stroke) }
    /// The owner's wet frame with the companion's strokes under it.
    package func overlay(_ wet: WetFrame?) -> WetFrame? {
        let mine = wetStrokes
        guard !mine.isEmpty else { return wet }
        var frame = wet ?? WetFrame()
        frame.strokes = mine + frame.strokes
        return frame
    }

    private func tick() {
        let now = CACurrentMediaTime()
        defer { lastTick = now }
        // A stall (a busy main thread, a sleeping Mac) does not make the pen jump ahead.
        let dt = lastTick.map { min(100, (now - $0) * 1000) } ?? 0
        if ownerDrawing() || held { return }
        advance(dt)
    }
    /// Moves the pen's clock on by `dt` ms and draws what that reaches.
    package func advance(_ dt: Double) {
        clock += dt
        render()
        if caughtUp { stop(); onCaughtUp() }
    }

    private func render() {
        var step: UInt32 = 0
        // For each hand: where its last whole stroke ended, and, once its first unfinished stroke is seen, where its ring is.
        var ended = [CGPoint?](repeating: nil, count: heads.count)
        var ring = [(at: CGPoint?, drawing: Bool)?](repeating: nil, count: heads.count)
        for (i, stroke) in strokes.enumerated() {
            let hand = timeline.hand(i), state = timeline.at(i, clock)
            if state != .waiting { step = max(step, stroke.step) }
            var at = ended[hand], drawing = false
            switch state {
            case .done:
                if down.insert(i).inserted { partial[i] = nil; whole.append(wet(stroke, count: stroke.channels.x.count)) }
                if ring[hand] == nil { ended[hand] = stroke.end }
                continue
            case .waiting: break
            case .lifting(let f):
                let from = at ?? stroke.start, to = stroke.start, m = f * f * (3 - 2 * f)
                at = CGPoint(x: from.x + (to.x - from.x) * m, y: from.y + (to.y - from.y) * m)
            case .drawing(let ms):
                let count = stroke.drawn(at: ms)
                if partial[i]?.count != count { partial[i] = (count, count > 1 ? wet(stroke, count: count) : nil) }
                at = stroke.point(count - 1); drawing = true
            }
            if ring[hand] == nil { ring[hand] = (at, drawing) }
        }
        for hand in heads.indices {
            // Nothing left to draw: the ring rests where it is while more may come.
            let idle = complete ? nil : ended[hand]
            if let ring = ring[hand] { place(hand, ring.at, drawing: ring.drawing) } else { place(hand, idle, drawing: false) }
        }
        // The highest step begun only rises, so a caption never goes back; one that has not come leaves the last one up.
        if step > shownStep, let caption = captions[step] { shownStep = step; onCaption(caption) }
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
        var place = stroke.transform
        place.ty += Double(shift)
        guard let mesh = try? tessellateStroke(samples: bytes, style: defaultStrokeStyle(brush: stroke.brush), transform: place),
              let piece = WetPiece(mesh: mesh, device: device) else { return empty }
        return WetStroke(id: stroke.id, colour: stroke.brush.colour, highlighter: mesh.discardSelfOverlap, pieces: [piece], custom: stroke.brush.customInk)
    }

    /// The prototype's tip: a small firm ring while drawing, a larger faint one in the air; none for a hand that has no place yet.
    private func place(_ hand: Int, _ point: CGPoint?, drawing: Bool) {
        let head = heads[hand]
        head.isHidden = point == nil
        guard let point else { return }
        let r: CGFloat = drawing ? 10 : 15
        head.path = CGPath(ellipseIn: CGRect(x: point.x - r, y: point.y + shift - r, width: 2 * r, height: 2 * r), transform: nil)
        head.opacity = drawing ? 0.95 : 0.4
    }
}
