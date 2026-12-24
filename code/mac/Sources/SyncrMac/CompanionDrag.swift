import AppKit
import SyncrCore

// An answer dragged out of the text. The core says where it stands, what it hangs from and what its handle looks like; here it is
// only laid there, carried by the mouse and drawn. Nothing here is in the pen's path, and a drag redraws no page.

/// Canvas units to a point.
@MainActor private let pt = AnswerRow.unit

extension AnswerView {
    var isAside: Bool { if case .aside = stand { return true }; return false }
}

private extension CGRect {
    init(_ r: SketchRect) { self.init(x: CGFloat(r.x), y: CGFloat(r.y), width: CGFloat(r.width), height: CGFloat(r.height)) }
}

/// What is aside on the page, and the answer in the hand.
@MainActor package final class AnswerDrag {
    /// An answer as it may be picked up: its card, its drawings' places, and the room in the text that it leaves.
    struct Answer {
        let anchor: String, card: ThreadCard
        var offsets: [String: SIMD2<Float>] = [:]
        var room: (at: Int, height: CGFloat)?
    }
    var answers: [String: Answer] = [:]
    /// The boxes of the answers aside: no card lies on them, and the page scrolls out to them.
    package var boxes: [String: CGRect] = [:]
    var handles: [String: LoopHandle] = [:]
    /// The answers that stand inside the text, for the ink's layout to give room to, and where it moved them to.
    package var inside: [InkInside] = []
    package var insideShifts: () -> [String: SIMD2<Float>] = { [:] }
    package var insideChanged: () -> Void = {}
    /// Ink on the page, in canvas units.
    package var ink: () -> [CGRect] = { [] }
    /// A stored drawing's own box, from its anchor point.
    package var sketchLocal: (String) -> CGRect? = { _ in nil }
    var lines: [DocumentLayoutLine] = []
    var offsets: [String: SIMD2<Float>] = [:]
    var folds: Set<String> = []
    fileprivate struct Held {
        let answer: Answer
        let from: CGPoint, grip: CGPoint
        var lifted = false
        var esc: Any?
    }
    fileprivate var held: Held?
    /// The answer is in the air: the page keeps still under it.
    var lifted: Bool { held?.lifted == true }
    /// Where it is is the hand's business, not the page's.
    var heldCard: NSView? { lifted ? held?.answer.card : nil }
    /// The note's document went away.
    func forget() {
        if let esc = held?.esc { NSEvent.removeMonitor(esc) }
        held = nil; answers = [:]; boxes = [:]; inside = []
        handles.values.forEach { $0.removeFromSuperview() }; handles = [:]
    }
}

/// Words and drawing under the mouse: the drawing's room, the empty rest of the lines and the row. A hand, which picks the answer up.
@MainActor final class GripView: HandView {
    var down: (NSEvent) -> Void = { _ in }, dragged: (NSEvent) -> Void = { _ in }, up: (NSEvent) -> Void = { _ in }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { down(event) }
    override func mouseDragged(with event: NSEvent) { dragged(event) }
    override func mouseUp(with event: NSEvent) { up(event) }
}

/// A dragged answer's handle: the shelf, the line and the loop. Only the 28 pt square round the loop takes the mouse.
@MainActor final class LoopHandle: HandView {
    private var ring: [CGPoint] = [], line: [CGPoint] = []
    private var loop = CGRect.zero
    var down: (NSEvent) -> Void = { _ in }, dragged: (NSEvent) -> Void = { _ in }, up: (NSEvent) -> Void = { _ in }
    var moveLeft: () -> Void = {}, moveRight: () -> Void = {}, putBack: () -> Void = {}
    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel("Move answer")
        setAccessibilityCustomActions([("Move to the left side", { [weak self] in self?.moveLeft() }),
                                       ("Move to the right side", { [weak self] in self?.moveRight() }),
                                       ("Put back in the text", { [weak self] in self?.putBack() })].map { name, run in
            NSAccessibilityCustomAction(name: name) { run(); return true }
        })
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func set(_ shape: HandleShape, at place: HandlePlace) {
        ring = shape.ring.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) }
        line = shape.line.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) }
        let hand = CGRect(x: CGFloat(place.x), y: CGFloat(place.y), width: 0, height: 0).insetBy(dx: -14 * pt, dy: -14 * pt)
        let box = (ring + line).reduce(hand) { $0.union(CGRect(origin: $1, size: .zero)) }.insetBy(dx: -4 * pt, dy: -4 * pt)
        frame = box; bounds = box
        loop = hand
        needsDisplay = true
    }
    override func resetCursorRects() { addHand(loop) }
    override func hitTest(_ point: NSPoint) -> NSView? { loop.contains(convert(point, from: superview)) ? self : nil }
    override func mouseDown(with event: NSEvent) { down(event) }
    override func mouseDragged(with event: NSEvent) { dragged(event) }
    override func mouseUp(with event: NSEvent) { up(event) }
    override func draw(_ dirtyRect: NSRect) {
        for points in [line, ring] where points.count > 1 {
            let path = NSBezierPath()
            path.move(to: points[0])
            for p in points.dropFirst() { path.line(to: p) }
            path.lineWidth = 1.6 * pt; path.lineCapStyle = .round; path.lineJoinStyle = .round
            Paper.accent.setStroke(); path.stroke()
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

extension CompanionCardLayer {
    /// The offset in UTF-16 of a byte offset in `text`.
    private static func utf16(_ byte: UInt32, _ text: String) -> Int {
        let bytes = Array(text.utf8)
        return Int(byte) <= bytes.count ? String(decoding: bytes[..<Int(byte)], as: UTF8.self).utf16.count : 0
    }

    /// A dragged answer is as wide as its drawing, and at least 208 pt.
    func asideWidth(_ sketches: [String]) -> CGFloat {
        let ink = sketches.compactMap(drag.sketchLocal).reduce(CGRect.null) { $0.union($1) }
        return max(208 * pt, ink.isNull ? 0 : ink.width)
    }

    /// Lays one answer that stands aside: its card at the core's box, and its drawings in it.
    func layAside(_ answer: AnswerView, card: ThreadCard, sketches: [String], text: String, lines: [DocumentLayoutLine], height: (String) -> CGFloat) -> CGRect {
        guard case .aside(_, let side, let x, let y) = answer.stand else { return .zero }
        var byTop: CGFloat = 0, at: UInt32 = 0, above: CGFloat = 0
        if case .text(_, _, let end, _) = answer.by {
            let offset = max(0, Self.utf16(end, text) - 1)
            byTop = lines.last { $0.range.location <= offset }?.rect.minY ?? 0
            at = end
            // For a thing inside the text the core asks for the page without ink room.
            if side == .inside { above = inkGaps.filter { $0.key < paragraphStart(offset) }.values.reduce(0, +) }
        }
        let size = CGSize(width: card.frame.width, height: card.fittedHeight)
        var box = CGRect(asideBox(input: AsideBoxInput(side: side, x: x, y: y, columnLeft: Float(documentEditor.columnLeft),
            columnRight: Float(documentEditor.columnLeft + documentEditor.textWidth), byTop: Float(byTop - above), width: Float(size.width), height: Float(size.height))))
        if side == .inside {
            drag.inside.append(InkInside(id: answer.anchorId, at: at, rect: SketchRect(box)))
            let shift = drag.insideShifts()[answer.anchorId] ?? SIMD2(0, Float(above))
            box = box.offsetBy(dx: CGFloat(shift.x), dy: CGFloat(shift.y))
        }
        card.setFrameOrigin(box.origin)
        let left = sketches.compactMap(drag.sketchLocal).map(\.minX).min() ?? 0
        var drawn = box.minY + card.drawingTop, offsets: [String: SIMD2<Float>] = [:]
        for id in sketches {
            offsets[id] = SIMD2(Float(box.minX - left), Float(drawn))
            drawn += height(id)
        }
        drag.boxes[answer.anchorId] = box
        // Inside the text it has ink's room, which closes up when it is dragged again.
        drag.answers[answer.anchorId] = .init(anchor: answer.anchorId, card: card, offsets: offsets,
            room: side == .inside ? (Self.utf16(at, text), box.height) : nil)
        return box
    }

    /// The handles of the answers aside, clear of the words, the ink and the other things aside.
    func layHandles(_ others: [CGRect], controller: any CompanionCardActions) {
        var next: [String: LoopHandle] = [:]
        for (anchor, box) in drag.boxes {
            guard let answer = drag.answers[anchor] else { continue }
            let view = drag.handles[anchor] ?? LoopHandle()
            shape(view, round: box, clearOf: drag.lines.map(\.rect) + drag.ink() + others + drag.boxes.filter { $0.key != anchor }.map(\.value))
            view.down = { [weak self] in self?.grab(anchor, $0) }
            view.dragged = { [weak self] in self?.carry($0) }
            view.up = { [weak self, weak controller] in self?.letGo($0, controller) }
            view.menu = answer.card.menu
            view.moveLeft = { [weak self, weak controller] in self?.moveAside(anchor, left: true, controller) }
            view.moveRight = { [weak self, weak controller] in self?.moveAside(anchor, left: false, controller) }
            view.putBack = { [weak controller] in controller?.stand(anchor, .inText) }
            overlay.addSubview(view); next[anchor] = view
        }
        drag.handles.filter { next[$0.key] == nil }.values.forEach { $0.removeFromSuperview() }
        drag.handles = next
    }
    private func shape(_ view: LoopHandle, round box: CGRect, clearOf writing: [CGRect]) {
        let answer = SketchRect(box)
        let place = answerHandle(input: HandleInput(answer: answer, columnLeft: Float(documentEditor.columnLeft),
            columnRight: Float(documentEditor.columnLeft + documentEditor.textWidth), writing: writing.map { SketchRect($0) }, view: nil))
        view.set(handleShape(answer: answer, right: place.right, x: place.x, y: place.y, level: place.level), at: place)
    }

    /// The mouse on an answer's empty places: the grips that hand it to the drag.
    func grips(on card: ThreadCard, anchor: String, controller: any CompanionCardActions) {
        card.addGrips { grip in
            grip.down = { [weak self] in self?.grab(anchor, $0) }
            grip.dragged = { [weak self] in self?.carry($0) }
            grip.up = { [weak self, weak controller] in self?.letGo($0, controller) }
        }
    }

    private func grab(_ anchor: String, _ event: NSEvent) {
        guard drag.held == nil, let answer = drag.answers[anchor] else { return }
        drag.held = .init(answer: answer, from: event.locationInWindow, grip: answer.card.frame.origin)
    }
    private func carry(_ event: NSEvent) {
        guard var held = drag.held else { return }
        let card = held.answer.card, at = event.locationInWindow
        if !held.lifted {
            guard hypot(at.x - held.from.x, at.y - held.from.y) >= 5 else { return }
            // Known before the page hears of it, so that nothing lays the cards again under the hand.
            held.lifted = true
            drag.held = held
            // The drawing goes with the words, drawn by the card: the page under it is not redrawn as it moves.
            let path = NSBezierPath()
            for (id, offset) in held.answer.offsets {
                guard let item = storedItem(id) else { continue }
                for stroke in SketchReplay.strokes(item.body, at: CGPoint(x: CGFloat(offset.x), y: CGFloat(offset.y))) {
                    path.move(to: CGPoint(x: stroke.start.x - card.frame.minX, y: stroke.start.y - card.frame.minY))
                    for i in stride(from: 1, to: stroke.channels.x.count, by: 1) {
                        path.line(to: CGPoint(x: stroke.point(i).x - card.frame.minX, y: stroke.point(i).y - card.frame.minY))
                    }
                }
            }
            card.carried = path
            onSketchOffsets(drag.offsets, drag.folds.union(held.answer.offsets.keys))
            held.esc = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53 else { return event }
                MainActor.assumeIsolated { self?.endDrag() }
                return nil
            }
            let handle = drag.handles[held.answer.anchor] ?? LoopHandle()
            // Neither view is taken out and put back: that would lose the mouse that is down on it.
            if drag.handles[held.answer.anchor] == nil { shape(handle, round: card.frame, clearOf: []); overlay.addSubview(handle) }
            drag.handles[held.answer.anchor] = handle
        }
        drag.held = held
        let now = overlay.convert(at, from: nil), was = overlay.convert(held.from, from: nil)
        let origin = CGPoint(x: held.grip.x + now.x - was.x, y: held.grip.y + now.y - was.y)
        if let handle = drag.handles[held.answer.anchor] {
            handle.setFrameOrigin(CGPoint(x: handle.frame.minX + origin.x - card.frame.minX, y: handle.frame.minY + origin.y - card.frame.minY))
        }
        card.setFrameOrigin(origin)
    }
    private func letGo(_ event: NSEvent, _ controller: (any CompanionCardActions)?) {
        guard let held = drag.held else { return }
        let box = held.answer.card.frame
        // Less than 30 pt from where it was: it goes back.
        guard held.lifted, hypot(box.minX - held.grip.x, box.minY - held.grip.y) >= 30 * pt else { endDrag(); return }
        endDrag(redraw: false)
        drop(held.answer, box: box, controller)
    }
    /// The hand is empty again; with `redraw` the page shows what is stored.
    private func endDrag(redraw: Bool = true) {
        guard let held = drag.held else { return }
        if let esc = held.esc { NSEvent.removeMonitor(esc) }
        drag.held = nil
        if redraw, held.lifted { refresh() }
    }

    /// Move to the left side and Move to the right side, at the height it stands at.
    func moveAside(_ anchor: String, left: Bool, _ controller: (any CompanionCardActions)?) {
        guard let answer = drag.answers[anchor] else { return }
        var box = answer.card.frame
        box.origin.x = left ? documentEditor.columnLeft - 40 * pt - box.width : documentEditor.columnLeft + documentEditor.textWidth + 40 * pt
        drop(answer, box: box, controller)
    }
    /// A whole drawing moved by the lasso is its answer dragged: one record, and the text closes up. False: not a whole answer's drawing.
    package func moveDrawing(_ strokes: Set<String>, by move: CGVector) -> Bool {
        guard let answer = drag.answers.values.first(where: { answer in
            let all = answer.offsets.keys.flatMap { id in
                storedItem(id).flatMap { try? synthesizeSketch(body: $0.body, columnX: 0, anchorY: 0) }?.strokes.map { SketchInk.id(id, $0) } ?? []
            }
            return !all.isEmpty && Set(all) == strokes
        }) else { return false }
        drop(answer, box: answer.card.frame.offsetBy(dx: move.dx, dy: move.dy), controller)
        return true
    }

    private func drop(_ answer: AnswerDrag.Answer, box: CGRect, _ controller: (any CompanionCardActions)?) {
        guard let controller else { refresh(); return }
        let text = documentEditor.textView.string
        // The paragraphs as they lie once the answer has left the text.
        var gaps = documentEditor.imageGaps
        if let room = answer.room { let start = paragraphStart(room.at); gaps[start] = max(0, (gaps[start] ?? 0) - room.height) }
        var page = DocumentPage(title: "", text: text); page.imageGaps = gaps
        let lines = DocumentLayout.lines(note: page, width: documentEditor.textWidth)
        var paragraphs: [InkParagraph] = [], at16 = 0, at8 = 0, bottom: CGFloat = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let length16 = line.utf16.count, length8 = line.utf8.count
            let own = lines.filter { $0.range.location >= at16 && $0.range.location <= at16 + length16 }
            let top = own.first?.rect.minY ?? bottom
            bottom = own.last?.rect.maxY ?? bottom
            let blank = line.allSatisfy(\.isWhitespace)
            paragraphs.append(InkParagraph(start: UInt32(at8), end: UInt32(at8 + length8), top: Float(top), bottom: Float(bottom),
                words: blank ? [] : own.map { InkWord(start: UInt32(at8), end: UInt32(at8 + length8), rect: SketchRect($0.rect)) }))
            at16 += length16 + 1; at8 += length8 + 1
        }
        let obstacles = drag.ink() + drag.boxes.filter { $0.key != answer.anchor }.map(\.value)
        let dropped = asideDrop(input: AsideDropInput(policy: .desktop, columnLeft: Float(documentEditor.columnLeft),
            columnRight: Float(documentEditor.columnLeft + documentEditor.textWidth), paragraphs: paragraphs, dropped: SketchRect(box), obstacles: obstacles.map { SketchRect($0) }))
        controller.stand(answer.anchor, by: { block in
            let words = block.flatMap { block in dropped.start.flatMap { start in dropped.end.map { StandWords(blockId: block.id, blockHead: block.head.operationId, start: start, end: $0) } } }
            return .aside(words: words, side: dropped.side, x: dropped.x, y: dropped.y)
        })
    }
}
