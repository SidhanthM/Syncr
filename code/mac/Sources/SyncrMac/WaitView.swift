import AppKit
import SyncrCore

/// What Syncr is doing, where the answer will stand: one line of plain words, and its pen going on in loops beside it. The core
/// draws the pen (`wait_pen`); this view holds the clock and the layers, and nothing of it redraws the page.
@MainActor package final class WaitView: NSView {
    /// Where the wait stands, in this view's points: the boxes round what was asked about, and the words' start on their baseline.
    struct Place: Equatable { var asked: [CGRect]; var handwriting: Bool; var at: CGPoint; var width: CGFloat }
    var place = Place(asked: [], handwriting: false, at: .zero, width: 0) { didSet { if place != oldValue { draw(at: clock) } } }
    /// The clock stands still under the owner's pen.
    var ownerDrawing: () -> Bool = { false }
    package private(set) var words = WaitWords(shown: "", spoken: "")
    private var before = ""
    private var clock = 0.0, since = 0.0, beforeSince = 0.0, ticked: CFTimeInterval?
    private var answerAt: Double?, firstStroke: CGPoint?
    private var timer: Timer?
    private let label = NSTextField(labelWithString: ""), old = NSTextField(labelWithString: "")
    private let pen = CALayer(), pencil = CAShapeLayer(), body = CAShapeLayer()
    private var lines: [CAShapeLayer] = []
    package override var isFlipped: Bool { true }
    package override func hitTest(_ point: NSPoint) -> NSView? { nil }
    static let font = NSFont.systemFont(ofSize: 16)

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        for field in [old, label] { field.font = Self.font; field.lineBreakMode = .byClipping; addSubview(field) }
        old.setAccessibilityElement(false)
        pen.addSublayer(body); pen.addSublayer(pencil)
        pencil.path = Self.pencilPath
        layer?.addSublayer(pen)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The line says this from now on; the pen is at its new place shortly after.
    func say(_ next: WaitWords) {
        guard next != words else { return }
        if !words.shown.isEmpty { before = words.shown; beforeSince = since; since = clock }
        words = next
        label.stringValue = next.shown; label.setAccessibilityLabel(next.spoken); old.stringValue = before
        label.sizeToFit(); old.sizeToFit()
        NSAccessibility.post(element: label, notification: .announcementRequested, userInfo: [.announcement: next.spoken])
        draw(at: clock)
    }
    /// The answer's first letter (`stroke` nil) or stroke is in hand.
    func answer(stroke: CGPoint? = nil) {
        if answerAt == nil { answerAt = clock }
        firstStroke = stroke ?? firstStroke
    }
    /// A canvas point in this view's points.
    func local(_ point: CGPoint) -> CGPoint { CGPoint(x: (point.x - frame.minX) / AnswerRow.unit, y: (point.y - frame.minY) / AnswerRow.unit) }

    package override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window == nil ? stop() : start() }
    private func start() {
        guard timer == nil, !AppPreferences.shared.reducedMotion else { draw(at: clock); return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
    }
    private func stop() { timer?.invalidate(); timer = nil; ticked = nil }
    private func tick() {
        let now = CACurrentMediaTime(), last = ticked ?? now
        ticked = now
        guard window?.occlusionState.contains(.visible) == true, !ownerDrawing() else { return }
        clock += min(now - last, 0.1)
        draw(at: clock)
    }

    /// One moment, as the core has it.
    package func draw(at t: Double) {
        clock = t
        let frame = waitPen(input: WaitPenInput(
            t: Float(t), asked: place.asked.map(SketchRect.init), handwriting: place.handwriting,
            x: Float(place.at.x), y: Float(place.at.y), width: Float(place.width),
            wordsWidth: Float(label.frame.width), wordsSince: Float(since),
            beforeWidth: before.isEmpty ? 0 : Float(old.frame.width), beforeSince: Float(beforeSince),
            answerAt: answerAt.map(Float.init), firstStroke: firstStroke.map { WaitPoint(x: Float($0.x), y: Float($0.y)) },
            still: AppPreferences.shared.reducedMotion))
        let base = place.at.y - Self.font.ascender - 2
        label.setFrameOrigin(CGPoint(x: place.at.x - 2, y: base)); old.setFrameOrigin(label.frame.origin)
        label.alphaValue = CGFloat(frame.wordsAlpha); old.alphaValue = CGFloat(frame.beforeAlpha)
        label.textColor = Paper.ink; old.textColor = Paper.ink
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var accent: CGColor = NSColor.clear.cgColor, paper: CGColor = accent
        effectiveAppearance.performAsCurrentDrawingAppearance { accent = Paper.accent.cgColor; paper = Paper.page.cgColor }
        while lines.count < frame.strokes.count {
            let line = CAShapeLayer(); line.fillColor = nil; line.lineCap = .round; line.lineJoin = .round
            pen.insertSublayer(line, below: body); lines.append(line)
        }
        for (i, line) in lines.enumerated() {
            guard i < frame.strokes.count else { line.path = nil; continue }
            let stroke = frame.strokes[i], path = CGMutablePath()
            for run in stroke.runs where run.count >= 4 {
                path.move(to: CGPoint(x: CGFloat(run[0]), y: CGFloat(run[1])))
                for k in Swift.stride(from: 2, to: run.count - 1, by: 2) { path.addLine(to: CGPoint(x: CGFloat(run[k]), y: CGFloat(run[k + 1]))) }
            }
            line.path = path; line.lineWidth = CGFloat(stroke.width); line.strokeColor = accent; line.opacity = stroke.alpha
        }
        guard let tip = frame.pencil else { body.path = nil; pencil.isHidden = true; return }
        var place = CGAffineTransform(translationX: CGFloat(tip.x), y: CGFloat(tip.y)).rotated(by: CGFloat(tip.lean) * .pi / 180)
        // The page's colour under it, so the line it has drawn does not show through.
        body.path = Self.pencilBody.copy(using: &place); body.fillColor = paper; body.opacity = tip.alpha
        pencil.isHidden = false; pencil.setAffineTransform(place); pencil.fillColor = accent; pencil.opacity = tip.alpha
    }

    /// The pencil of the mark, tip at the origin, 32 points long (`generate-brand.py` `pencil`).
    nonisolated private static let size: CGFloat = 32.0 / 210
    private static let pencilBody: CGPath = {
        let path = CGMutablePath()
        path.addLines(between: [(-15, -208), (15, -208), (15, -40), (0, 3), (-15, -40)].map { CGPoint(x: CGFloat($0.0) * size, y: CGFloat($0.1) * size) })
        path.closeSubpath()
        return path
    }()
    private static let pencilPath: CGPath = {
        let path = CGMutablePath()
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * size, y: y * size) }
        // Each edge as feathered strands: from, to, how far each end stands off and how full the middle is.
        let edges: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [(-13, -205, -13, -40), (13, -205, 13, -40), (-4, -203, -3.5, -44), (5, -203, 5, -44),
                                                             (-14, -40, 14, -41), (-13, -40, 0, 1), (13, -40, 0, 1), (-13, -205, 13, -206)]
        for (i, edge) in edges.enumerated() {
            let from = CGPoint(x: edge.0, y: edge.1), to = CGPoint(x: edge.2, y: edge.3)
            let length = hypot(to.x - from.x, to.y - from.y), ux = (to.x - from.x) / length, uy = (to.y - from.y) / length
            for k in 0..<(i == 2 || i == 3 ? 1 : 2) {
                let off = CGFloat((i * 7 + k * 5) % 5 - 2) * 1.3, over = length * 0.04 * CGFloat(1 + (i + k) % 2), full = 4.6 + CGFloat(k)
                let a = CGPoint(x: from.x - ux * over / 2 - uy * off / 2, y: from.y - uy * over / 2 + ux * off / 2)
                let b = CGPoint(x: to.x + ux * over - uy * off, y: to.y + uy * over + ux * off)
                let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                path.move(to: point(a.x, a.y))
                path.addQuadCurve(to: point(b.x, b.y), control: point(mid.x - uy * full, mid.y + ux * full))
                path.addQuadCurve(to: point(a.x, a.y), control: point(mid.x + uy * full, mid.y - ux * full))
            }
        }
        path.addLines(between: [point(0, 1), point(-4.5, -13), point(4.5, -13)]); path.closeSubpath()
        return path
    }()
}
