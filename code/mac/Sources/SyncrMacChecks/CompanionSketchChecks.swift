import AppKit
import SyncrCore
import SyncrCompanion
import SyncrMacKit
import SyncrCheckKit

// Companion ink v1, slice 3: a sketch from its bytes to the note and back, without a window.

@MainActor let companionSketchSuite: [Check] = [
    Check("sketch.stage", "sketch") { try sketchStageChecks() },
    Check("sketch.store", "sketch") { try sketchStoreChecks() },
    Check("sketch.edit", "sketch") { try sketchEditChecks() },
    Check("sketch.timeline", "sketch") { try sketchTimelineChecks() },
    Check("sketch.pen-captions-and-rings", "sketch") { try sketchPenChecks() },
    Check("sketch.pace", "sketch") { try sketchPaceChecks() },
    Check("sketch.caption-order", "sketch") { try sketchCaptionOrderChecks() },
    Check("sketch.attempts", "sketch") { try sketchAttemptChecks() },
    Check("sketch.follows-text", "sketch") { try sketchFollowsTextChecks() },
    Check("sketch.reduced-motion", "sketch") { try sketchReducedMotionChecks() },
    Check("sketch.engine", "sketch") { try sketchEngineChecks() },
]

@MainActor private func request(anchor: String = newId(), y: Float = 600) -> SketchRequest {
    SketchRequest(seed: 7, anchorId: anchor, columnX: 100, columnWidth: 2100, anchorY: y, obstacles: [], style: .boxed)
}
/// The canned item fed in `chunk`-byte pieces, as a stream cuts it.
@MainActor private func feed(_ item: String, chunk: Int, into stage: SketchStage) -> [SketchEvent] {
    let bytes = Array(item.utf8)
    var events: [SketchEvent] = []
    for start in stride(from: 0, to: bytes.count, by: chunk) where stage.refusal == nil {
        events += stage.feed(Data(bytes[start..<min(bytes.count, start + chunk)]))
    }
    if stage.refusal == nil { events += stage.finish() }
    return events
}
private func strokes(_ events: [SketchEvent]) -> [SketchStroke] {
    events.flatMap { e -> [SketchStroke] in
        switch e { case .step(_, _, let s), .callout(_, let s), .done(let s, _): s; default: [] }
    }
}

@MainActor func sketchStageChecks() throws {
    let stage = try SketchStage(request: request())
    let events = feed(CannedSketch.item, chunk: 7, into: stage)
    // Headers name the sketch before its skeleton is ready.
    let drawn = events.filter { if case .header = $0 { return false }; return true }
    guard drawn.count < events.count, case .skeletonReady = drawn.first, case .done(_, let record)? = events.last else { throw CheckFailure(description: "stage: skeleton first, done last") }
    try check(stage.strokes.map(\.markId) == strokes(events).map(\.markId) && !stage.strokes.isEmpty, "stage: every stroke given is staged, in order")
    guard stage.staged != nil, case .sketch(let anchor, let itemJson, _, _, _, _, _, let captions, _, _, _, _) = record else { throw CheckFailure(description: "stage: a whole item is staged") }
    try check(anchor == stage.request.anchorId && captions.count == 3 && itemJson.contains("\"graph\""), "stage: the parametric record holds the item and captions")
    // The same item, cut another way, draws the same strokes (the seed is the request's).
    let again = try SketchStage(request: request())
    _ = feed(CannedSketch.item, chunk: 50, into: again)
    try check(again.strokes.map(\.samples) == stage.strokes.map(\.samples), "stage: the cut does not change the drawing")
    // Explicit refusal: nothing is kept.
    let refused = try SketchStage(request: request())
    _ = feed(CannedSketch.refused, chunk: 7, into: refused)
    try check(refused.refusal != nil && refused.strokes.isEmpty && refused.staged == nil, "stage: a refusal drops everything")
}

@MainActor func sketchStoreChecks() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-sketch-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir)
    let id = try model.createNote(notebook: nil)
    let text = "Recursion calls itself.\n\nAfter.\n"
    let span = ByteSpan(start: 0, end: 23)
    var s = try editAndWait(model, id) { note in
        let sheet = try note.snapshot().sheets[0]
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [
            .addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: text, style: TextStyle(size: .medium, colour: .ink))])))
    }
    let stage = try SketchStage(request: request())
    _ = feed(CannedSketch.item, chunk: 16, into: stage)
    guard let staged = stage.staged else { throw CheckFailure(description: "store: staged") }
    // The passage changed since the ask: nothing is written.
    let before = s.localSequence
    s = try editAndWait(model, id) { note in
        try check(!(try CompanionStore.storeSketch(staged, span: span, expectedText: "other", note: note)), "store: refused when the text moved on")
    }
    try check(s.localSequence == before && s.strokes.isEmpty, "store: a sketch for changed text leaves nothing")
    s = try editAndWait(model, id) { note in
        try check(try CompanionStore.storeSketch(staged, span: span, expectedText: text, note: note), "store: stored")
        let a = try note.agentSnapshot()
        try check(a.undoTarget != nil, "store: on the companion's history")
    }
    try check(s.localSequence == before + 1, "store: one command")
    try check(s.strokes.isEmpty, "store: parametric sketch adds zero raw strokes to s.strokes")
    try check(s.companionItems.contains { $0.id == staged.recordID } && s.companionItems.contains { $0.id == staged.anchorID }, "store: the record and its anchor")
    // Undo on the companion's history takes the whole sketch back in one step.
    s = try editAndWait(model, id) { note in
        let a = try note.agentSnapshot()
        _ = try note.submitAgent(command: Command(operationId: newId(), dependencies: a.undoDependencies, body: .undo(targetOperationId: a.undoTarget!)))
    }
    try check(s.companionItems.allSatisfy(\.tombstone), "store: one undo removes record and anchor")
    s = try editAndWait(model, id) { note in
        let a = try note.agentSnapshot()
        _ = try note.submitAgent(command: Command(operationId: newId(), dependencies: a.redoDependencies, body: .redo(targetOperationId: a.redoTarget!)))
    }
    let record = s.companionItems.first { $0.id == staged.recordID }!
    // Replay: synthesized in-memory in playing order with exact pauses.
    let replay = SketchReplay.strokes(record.body, at: CGPoint(x: 100, y: 600))
    try check(replay.count == staged.strokes.count, "replay: synthesizes every stroke in playing order")
    let kept = Array(zip(staged.strokes, replay).dropFirst().prefix(3))
    try check(kept.allSatisfy { $0.0.delayMs == $0.1.delayMs }, "replay: the pauses match the core")
    // Removing it as the owner: one single-mutation step, and the owner's undo brings it back.
    s = try editAndWait(model, id) { note in try CompanionStore.removeSketch(staged.recordID, note: note) }
    try check(s.companionItems.first { $0.id == staged.recordID }?.tombstone == true, "remove: record goes")
    s = try editAndWait(model, id) { note in
        let snap = try note.snapshot()
        _ = try note.submit(command: Command(operationId: newId(), dependencies: snap.undoDependencies, body: .undo(targetOperationId: snap.undoTarget!)))
    }
    try check(s.companionItems.first { $0.id == staged.recordID }?.tombstone == false, "remove: one undo restores it")
}

/// The lasso and the eraser on a stored sketch: selecting writes nothing, an edit is written into the sketch's record
/// in one command, and one undo takes it back.
@MainActor func sketchEditChecks() throws {
    let r = try Rig([])
    let text = "Recursion calls itself.\n\nAfter.\n"
    let stage = try SketchStage(request: request())
    _ = feed(CannedSketch.item, chunk: 64, into: stage)
    guard let staged = stage.staged else { throw CheckFailure(description: "edit: staged") }
    _ = try editAndWait(r.model, r.noteId) { note in
        let sheet = try note.snapshot().sheets[0]
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [
            .addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: text, style: TextStyle(size: .medium, colour: .ink))])))
        _ = try CompanionStore.storeSketch(staged, span: ByteSpan(start: 0, end: 23), expectedText: text, note: note)
    }
    // Where the card layer would have it.
    let place = SIMD2<Float>(100, 600)
    func show() throws {
        try r.settle()
        r.model.drawing?.setOverlay { $0.sketchOffsets = [staged.recordID: place] }
        r.session.drawingChanged()
    }
    try r.model.open(id: r.noteId)
    try show()
    func item(_ s: NoteSnapshot) -> CompanionItemView? { s.companionItems.first { $0.id == staged.recordID } }
    func drawn() -> [DrawStroke] { r.model.drawing?.inkStrokes.filter { $0.markId!.hasPrefix(staged.recordID) } ?? [] }
    func isDrawnAs(_ what: String) throws {
        let s = try r.snapshot()
        try check(item(s)?.tombstone == false && item(s)?.body == staged.record && s.strokes.isEmpty, what)
    }
    /// One command since `before`, and the sketch is still one record with no stroke rows.
    func edited(_ before: UInt64, _ what: String) throws {
        let s = try r.snapshot()
        try check(s.localSequence == before + 1 && item(s)?.tombstone == false && item(s)?.body != staged.record && s.strokes.isEmpty && r.errors.isEmpty, "\(what) \(r.errors)")
    }
    func bottom() -> Float { let b = r.model.drawing!.sketches[staged.recordID]!.bounds; return b.y + b.height }
    let shown = drawn()
    try check(shown.count == staged.strokes.count && r.model.drawing?.strokes.isEmpty == true, "edit: the sketch's strokes are hit targets, not stored ink")

    // Erase one place: what it passed over leaves the record's drawing, in one command.
    let start = try decodeSamples(blob: staged.strokes[0].samples)
    func erase(_ gesture: String) {
        let at = [Double(start.x[0]), Double(start.y[0])]
        r.session.pad(PadPath(kind: .erase, id: gesture, note: r.noteId, sheet: "sheet", space: .canvas, pts: at, phase: .begin))
    }
    func lift(_ gesture: String) { r.session.pad(PadPath(kind: .erase, id: gesture, note: r.noteId, sheet: "sheet", space: .canvas, pts: [], phase: .end)) }
    var before = try r.snapshot().localSequence
    erase("e1")
    let gone = r.model.drawing?.overlay.hidden ?? []
    try check(!gone.isEmpty && gone.count < shown.count, "edit: the eraser hits some of the sketch's strokes")
    try isDrawnAs("edit: nothing is written until the eraser lifts")
    lift("e1")
    try show()
    try edited(before, "edit: one command erases, and the sketch stays one record")
    try check(Set(drawn().compactMap(\.markId)) == Set(shown.compactMap(\.markId)).subtracting(gone), "edit: the erased strokes are absent")
    try r.undo(); try show()
    try isDrawnAs("edit: one undo brings the erased strokes back")

    // Lasso the first node and move it below the drawing: selecting writes nothing, the move is in the record.
    let xs = shown[0].samples!.x.map { $0 + place.x }, ys = shown[0].samples!.y.map { $0 + place.y }
    let low = bottom(), drop = r.model.drawing!.sketches[staged.recordID]!.bounds.height
    before = try r.snapshot().localSequence
    r.tool = "lasso"; r.box = true
    r.gesture(.select, [(xs.min()! - 4 - r.o.x, ys.min()! - 4 - r.o.y), (xs.max()! + 4 - r.o.x, ys.max()! + 4 - r.o.y)], id: "s1")
    guard let picked = r.session.selection?.ids, !picked.isEmpty, picked.count < shown.count else { throw CheckFailure(description: "edit: the lasso selects part of the sketch") }
    try check(try r.snapshot().localSequence == before, "edit: selecting stores nothing")
    func drag(_ dx: Float, _ dy: Float) throws {
        let around = r.session.box()!
        let inside = Pt((around.left + around.right) / 2, (around.top + around.bottom) / 2)
        try check(r.session.mouseDown(inside), "edit: the box takes the pointer")
        r.session.mouseDragged(Pt(inside.x + dx, inside.y + dy)); r.session.mouseUp()
    }
    try drag(300, drop)
    try show()
    try edited(before, "edit: one command moves the part")
    try check(r.session.selection?.ids == picked, "edit: the selection stays on the moved strokes")
    let was = shown.first { picked.contains($0.markId!) }!.samples!, now = drawn().first { $0.markId == shown.first { picked.contains($0.markId!) }!.markId }!.samples!
    try check(abs(now.x[0] - was.x[0] - 300) < 0.5 && abs(now.y[0] - was.y[0] - drop) < 0.5, "edit: the move is in the sketch's own strokes")
    try check(bottom() > low && bottom() >= now.y.max()!, "edit: the sketch's reach covers the part moved lower (\(low) -> \(bottom()))")

    // The edited sketch keeps that room under its paragraph, and follows the text above it.
    let editor = DocumentEditor()
    editor.show(document: MemoryTextDocument(text), title: "Sketch", width: 1600)
    let layer = CompanionCardLayer(editor: editor)
    var offsets: [String: SIMD2<Float>] = [:]
    layer.onSketchOffsets = { offsets = $0 }
    layer.sketchExtent = { id in r.model.drawing?.sketches[id].map { CGFloat($0.bounds.y + $0.bounds.height) } }
    let items = try r.snapshot().companionItems
    layer.show(items: items, colour: .systemRed, controller: RecordingCompanionActions())
    let room = editor.imageGaps.values.reduce(0, +), top = offsets[staged.recordID]?.y ?? 0
    try check(room >= CGFloat(bottom()), "edit: the room under the paragraph holds the moved part (\(room) for \(bottom()))")
    let above = "A new first paragraph.\n\n", added = UInt32(above.utf8.count)
    editor.show(document: MemoryTextDocument(above + text), title: "Sketch", width: 1600)
    layer.show(items: items.map { i in
        guard case .anchor(.text(let block, let from, let to, let lost)) = i.body else { return i }
        var next = i; next.body = .anchor(target: .text(blockId: block, start: from + added, end: to + added, detached: lost)); return next
    }, colour: .systemRed, controller: RecordingCompanionActions())
    try check((offsets[staged.recordID]?.y ?? 0) - top > 20 && editor.imageGaps.values.reduce(0, +) == room, "edit: text above moves the edited sketch, room and all")
    try r.undo(); try show()
    try isDrawnAs("edit: one undo puts the moved part back")

    // Recolour, resize, delete and duplicate.
    func pickAll() {
        r.session.clearSelection()
        r.gesture(.select, [(-2000, -2000), (4000, 4000)], id: "s2")
    }
    pickAll()
    try check(r.session.selection?.ids.count == shown.count, "edit: the lasso takes the whole sketch")
    before = try r.snapshot().localSequence
    r.session.style(.ink(.named(.red))); try show()
    try edited(before, "edit: one command recolours it")
    try check(drawn().count == shown.count && drawn().allSatisfy { $0.brush?.colour == .red }, "edit: every stroke is red")
    try r.undo(); try show()
    try isDrawnAs("edit: one undo takes the colour back")
    pickAll()
    before = try r.snapshot().localSequence
    let box = r.session.box()!
    try check(r.session.mouseDown(Pt(box.right, box.bottom)), "edit: a corner takes the pointer")
    r.session.mouseDragged(Pt(box.right + (box.right - box.left) * 2, box.bottom + (box.bottom - box.top) * 2)); r.session.mouseUp(); try show()
    try edited(before, "edit: one command resizes it")
    try check(zip(shown, drawn()).contains { $0.brush!.size != $1.brush!.size }, "edit: a resize steps the pen size")
    try r.undo(); try show()
    pickAll()
    before = try r.snapshot().localSequence
    r.session.deleteSelection(); try show()
    var s = try r.snapshot()
    try check(item(s)?.tombstone == true && s.strokes.isEmpty && s.localSequence == before + 1, "edit: deleting all of it removes the sketch")
    try r.undo(); try show()
    try isDrawnAs("edit: one undo restores a deleted sketch")
    pickAll()
    r.session.duplicateSelection()
    try spinMainLoop("sketch duplicate", timeout: 8) { (try? r.snapshot()).map { !$0.strokes.isEmpty } == true }
    try show()
    s = try r.snapshot()
    try check(item(s)?.body == staged.record && s.strokes.count == shown.count, "edit: a duplicate copies the strokes and leaves the sketch as it was")

    // Ordinary ink and the sketch in one selection: one command carries both.
    pickAll()
    try check(r.session.selection?.ids.count == 2 * shown.count, "edit: the lasso takes the copy and the sketch")
    before = s.localSequence
    r.session.deleteSelection(); try show()
    s = try r.snapshot()
    try check(item(s)?.tombstone == true && s.strokes.allSatisfy(\.tombstone) && s.localSequence == before + 1, "edit: one command deletes ink and sketch together")
    try r.undo(); try show()
    s = try r.snapshot()
    try check(item(s)?.body == staged.record && item(s)?.tombstone == false && s.strokes.filter { !$0.tombstone }.count == shown.count, "edit: one undo restores both")
}

/// A stroke along x from `x`, 200 ms long, after a 10 ms pause.
private func stroke(_ x: Float, lane: UInt32, step: UInt32 = 1) throws -> PenStroke {
    let samples = try encodeSamples(channels: SampleChannels(x: [x, x + 40, x + 80], y: [10, 10, 10], pressure: [0.5, 0.5, 0.5], elapsedMs: [0, 100, 200], tilt: nil, orientation: nil))
    let s = SketchStroke(markId: "s\(x)", samples: samples, brush: Brush(family: .pen, size: .medium, colour: .ink), step: step, part: 0, delayMs: 10, lane: lane, index: 0, piece: nil)
    guard let pen = PenStroke(s, transform: InkAffine.identity) else { throw CheckFailure(description: "pen: stroke") }
    return pen
}

@MainActor func sketchTimelineChecks() throws {
    let three = try (0..<3).map { try stroke(Float($0) * 200, lane: UInt32($0)) }
    /// The most strokes under a hand at any one time.
    func busiest(_ t: SketchTimeline) -> Int {
        (0...Int(t.end)).map { ms in three.indices.filter { i in switch t.at(i, Double(ms)) { case .lifting, .drawing: true; default: false } }.count }.max() ?? 0
    }
    var one = SketchTimeline(pace: SketchPace(pens: 1, byStep: true)), many = SketchTimeline(pace: SketchPace(pens: 3, byStep: true))
    one.append(three, now: 0); many.append(three, now: 0)
    try check(busiest(one) == 1 && one.starts == [0, 210, 420] && one.end == 630, "timeline: one pen draws one after another (\(one.starts))")
    try check(busiest(many) == 3 && many.end < one.end, "timeline: three lanes overlap with three pens (\(many.starts))")
    try check(many.at(0, 5) == .lifting(fraction: 0.5) && many.at(0, 60) == .drawing(ms: 50) && many.at(0, 210) == .done && many.at(2, 0) == .waiting, "timeline: a stroke's states")
    // A stroke that arrives late never starts before it arrived, and moves nothing earlier.
    let before = many.starts
    many.append([try stroke(600, lane: 1)], now: 1000.4)
    try check(many.starts.prefix(3) == before.prefix(3) && many.starts[3] >= 1000.4 && many.at(3, 1000) == .waiting, "timeline: a late stroke starts on arrival (\(many.starts))")
    // A sample's time decides how much of a stroke is down.
    let pen = three[0]
    try check(pen.drawn(at: -1) == 1 && pen.drawn(at: 120) == 2 && pen.drawn(at: pen.durationMs) == 3, "pen: samples down by their time")
}

@MainActor func sketchPenChecks() throws {
    let was = UserDefaults.standard.object(forKey: "companionPens")
    defer { UserDefaults.standard.set(was, forKey: "companionPens") }
    UserDefaults.standard.set(3, forKey: "companionPens")
    let motion = AppPreferences.shared.values.reduceMotion
    try AppPreferences.shared.update { $0.reduceMotion = false }
    defer { try? AppPreferences.shared.update { $0.reduceMotion = motion } }
    guard !AppPreferences.shared.reducedMotion else { return }
    let pen = SketchPen(device: MTLCreateSystemDefaultDevice())
    var captions: [String] = [], caught = 0
    pen.onCaption = { captions.append($0) }
    pen.onCaughtUp = { caught += 1 }
    func ring(_ hand: Int) -> CGPoint? {
        let head = pen.heads[hand]
        return head.isHidden ? nil : head.path.map { CGPoint(x: $0.boundingBox.midX, y: $0.boundingBox.midY) }
    }
    pen.begin(at: CGPoint(x: -500, y: 10))
    try check(ring(0) == CGPoint(x: -500, y: 10) && ring(1) == nil && ring(2) == nil, "rings: one waits at the anchor")
    pen.add([try stroke(0, lane: 0), try stroke(200, lane: 1)], caption: (1, "first"))
    pen.advance(1)
    try check(ring(0).map { $0.x > -500 && $0.x < 0 } == true && ring(1) == nil, "rings: the first travels, the next is not out yet")
    pen.advance(99)
    try check(ring(1).map { $0.x >= 200 } == true && ring(2) == nil, "rings: a hand appears where its first stroke starts")
    try check(captions == ["first"], "caption: the step being drawn (\(captions))")
    pen.advance(1000)
    try check(pen.caughtUp && caught == 1 && ring(0) == CGPoint(x: 80, y: 10) && ring(1) == CGPoint(x: 280, y: 10), "rings: with more to come they rest where they are")
    // Step 2 starts, then a callout of step 1 arrives: the caption stays with the highest step begun.
    pen.add([try stroke(400, lane: 0, step: 2)], caption: (2, "second"))
    pen.add([try stroke(600, lane: 1, step: 1)])
    try check(captions == ["first"], "caption: not before its step starts")
    pen.advance(20)
    try check(captions == ["first", "second"], "caption: it follows the highest step begun (\(captions))")
    pen.add([], last: true)
    pen.advance(20)
    try check(ring(0) != nil && ring(1) != nil, "rings: a hand with a stroke left keeps its ring")
    pen.advance(1000)
    try check(pen.heads.allSatisfy(\.isHidden) && captions.count == 2, "rings: each leaves when its hand has nothing more")
    pen.clear()
}

/// The header's frame sets the pace: a diagram has one pen and its captions, a drawing three pens and none, and the `companionPens`
/// default replaces only the number of pens.
@MainActor func sketchPaceChecks() throws {
    let was = UserDefaults.standard.object(forKey: "companionPens"), motion = AppPreferences.shared.values.reduceMotion
    try AppPreferences.shared.update { $0.reduceMotion = false }
    defer { UserDefaults.standard.set(was, forKey: "companionPens"); try? AppPreferences.shared.update { $0.reduceMotion = motion } }
    for (chosen, frame, pens, captioned) in [(0, "graph", 1, true), (0, "freehand", 3, false), (2, "graph", 2, true), (2, "freehand", 2, false)] as [(Int, String, UInt32, Bool)] {
        UserDefaults.standard.set(chosen, forKey: "companionPens")
        let pen = SketchPen(device: MTLCreateSystemDefaultDevice())
        var captions: [String] = []
        pen.onCaption = { captions.append($0) }
        pen.begin(at: .zero)
        pen.setFrame(frame)
        try check(pen.pace.pens == pens && pen.pace.byStep == captioned, "pace: \(frame) with \(chosen) chosen is \(pen.pace)")
        pen.add([try stroke(0, lane: 0)], caption: (1, "first"))
        pen.advance(500)
        if !AppPreferences.shared.reducedMotion { try check(captions == (captioned ? ["first"] : []), "pace: \(frame) captions \(captions)") }
        pen.clear()
    }
}

/// A freehand item's steps need not arrive in number order, and a step may draw nothing: the caption is that of the highest step
/// begun, and never goes back.
@MainActor func sketchCaptionOrderChecks() throws {
    let motion = AppPreferences.shared.values.reduceMotion
    try AppPreferences.shared.update { $0.reduceMotion = false }
    defer { try? AppPreferences.shared.update { $0.reduceMotion = motion } }
    guard !AppPreferences.shared.reducedMotion else { return }
    let cases: [(parts: [Int], shown: [String])] = [
        ([0, 1, 2], ["ONE", "TWO", "THREE"]),
        ([1, 0, 2], ["TWO", "THREE"]),
        ([2, 0, 1], ["THREE"]),
        ([0, 2], ["ONE", "THREE"]),
        ([1, 2], ["TWO", "THREE"]),
    ]
    for (parts, shown) in cases {
        let strokes = parts.map { #"{"part":\#($0),"pts":[10,\#(10 + 30 * $0),60,\#(10 + 30 * $0)]}"# }.joined(separator: ",")
        let item = #"{"frame":"freehand","skeleton":{"parts":["a","b","c"]},"steps":[{"show":["p0"],"caption":"ONE"},{"show":["p1"],"caption":"TWO"},{"show":["p2"],"caption":"THREE"}],"strokes":[\#(strokes)]}"#
        let pen = SketchPen(device: MTLCreateSystemDefaultDevice())
        var captions: [String] = []
        pen.onCaption = { captions.append($0) }
        pen.begin(at: .zero)
        let stage = try SketchStage(request: request())
        func play(_ events: [SketchEvent]) {
            for event in events {
                switch event {
                case .step(let step, let caption, let s): pen.add(s.compactMap { PenStroke($0, transform: InkAffine.identity) }, caption: (step, caption))
                case .callout(_, let s): pen.add(s.compactMap { PenStroke($0, transform: InkAffine.identity) })
                case .done(let s, _): pen.add(s.compactMap { PenStroke($0, transform: InkAffine.identity) }, last: true)
                default: break
                }
            }
            pen.advance(20)
        }
        let bytes = Array(item.utf8)
        for start in stride(from: 0, to: bytes.count, by: 16) { play(stage.feed(Data(bytes[start..<min(bytes.count, start + 16)]))) }
        play(stage.finish())
        for _ in 0..<500 { pen.advance(20) }
        try check(stage.refusal == nil && captions == shown, "captions: parts \(parts) showed \(captions), not \(shown) \(stage.refusal ?? "")")
        pen.clear()
    }
}

/// Every attempt has a reader of its own, and the stage forgets what an abandoned one gave.
@MainActor func sketchAttemptChecks() throws {
    let stage = try SketchStage(request: request())
    let support = CoreInkReader.support(stage.request), input = RequestInput(markdown: "x")
    let item = Data(CannedSketch.freehand.utf8)
    let first = try support.reader(input)
    _ = first.feed(item.prefix(item.count / 2))
    let second = try support.reader(input)
    let events = second.feed(item) + second.finish()
    try check(events.contains { $0.kind == .done }, "attempts: a second attempt reads the item from its start")
    _ = feed(CannedSketch.freehand, chunk: 64, into: stage)
    let drawn = stage.strokes
    try stage.restart()
    try check(stage.strokes.isEmpty && stage.bounds == nil && stage.record == nil && stage.staged == nil, "attempts: a restart drops the staging")
    _ = feed(CannedSketch.freehand, chunk: 64, into: stage)
    try check(stage.strokes.map(\.samples) == drawn.map(\.samples) && stage.staged != nil, "attempts: and the next draws the same, once")
}

/// The card layer keeps the sketch's room under its paragraph and works out its shift, which follows the text.
@MainActor func sketchFollowsTextChecks() throws {
    let editor = DocumentEditor()
    var text = "A passage to sketch.\n\nBelow it."
    editor.show(document: MemoryTextDocument(text), title: "Sketch", width: 1600)
    let layer = CompanionCardLayer(editor: editor)
    var offsets: [String: SIMD2<Float>] = [:]
    layer.onSketchOffsets = { offsets = $0 }
    let end = UInt32("A passage to sketch.".utf8.count)
    let place = layer.sketchAnchor(passageEnd: "A passage to sketch.".utf16.count)
    let stage = try SketchStage(request: SketchRequest(seed: 1, anchorId: "a1", columnX: Float(place.x), columnWidth: Float(editor.textWidth), anchorY: Float(place.y), obstacles: [], style: .boxed))
    _ = feed(CannedSketch.item, chunk: 64, into: stage)
    guard let staged = stage.staged else { throw CheckFailure(description: "follows: staged") }
    func item(_ id: String, _ body: CompanionBody) -> CompanionItemView {
        CompanionItemView(id: id, authorId: "c", head: EntityHead(operationId: "o", confirmedRevision: nil), tombstone: false, body: body)
    }
    let items = [item("a1", .anchor(target: .text(blockId: "b", start: 0, end: end, detached: false))), item(staged.recordID, staged.record)]
    let actions = RecordingCompanionActions()
    layer.show(items: items, colour: .systemRed, controller: actions)
    try check(offsets.count == 1 && abs((offsets[staged.recordID]?.y ?? 0) - Float(place.y)) < 1, "follows: one offset per sketch at paragraph bottom")
    try check(!editor.imageGaps.isEmpty && layer.identified.count == 1, "follows: room under its paragraph, with its caption")
    // Text above it: the sketch offset moves down by exactly as much as its paragraph did.
    let oldBottom = place.y
    text = "A new first paragraph that wraps onto more than one line, so that it pushes everything below it down the page by a clear amount.\n\n" + text
    editor.show(document: MemoryTextDocument(text), title: "Sketch", width: 1600)
    let added = UInt32(text.utf8.count - "A passage to sketch.\n\nBelow it.".utf8.count)
    let moved = [item("a1", .anchor(target: .text(blockId: "b", start: added, end: added + end, detached: false))), item(staged.recordID, staged.record)]
    layer.show(items: moved, colour: .systemRed, controller: actions)
    let newBottom = layer.sketchAnchor(passageEnd: text.utf16.count - "\n\nBelow it.".utf16.count).y
    let kept = editor.imageGaps.values.reduce(0, +)
    let dy = CGFloat(offsets[staged.recordID]?.y ?? 0) - oldBottom
    try check(dy > 50 && abs(dy - (newBottom - kept - oldBottom)) < 1, "follows: the offset moves by the paragraph's move (\(dy))")
    // The caption's controls reach the companion.
    let replayGlyph = layer.identified.flatMap { $0.1.subviews }.first { $0.accessibilityLabel() == "Replay the drawing" }
    _ = replayGlyph?.accessibilityPerformPress()
    try check(actions.calls == ["replay \(staged.recordID)"], "follows: the caption's Replay asks for a replay")
    // Removed: no room and no offset.
    layer.show(items: [items[0]], colour: .systemRed, controller: actions)
    try check(offsets.isEmpty && editor.imageGaps.isEmpty, "follows: a removed sketch keeps no room")

    // Two sketches on different offsets of the same paragraph: gaps fold into one sum so a sketch on the paragraph below stays aligned.
    let baseText = "First half. Second half.\n\nSecond paragraph."
    editor.show(document: MemoryTextDocument(baseText), title: "Sketch", width: 1600)
    let p1EndA = UInt32("First half.".utf8.count), p1EndB = UInt32("First half. Second half.".utf8.count)
    let p2Start = UInt32("First half. Second half.\n\n".utf8.count), p2End = UInt32(baseText.utf8.count)
    let stA = try SketchStage(request: SketchRequest(seed: 1, anchorId: "a1", columnX: 100, columnWidth: 1600, anchorY: 300, obstacles: [], style: .boxed))
    let stB = try SketchStage(request: SketchRequest(seed: 2, anchorId: "a2", columnX: 100, columnWidth: 1600, anchorY: 300, obstacles: [], style: .boxed))
    let stC = try SketchStage(request: SketchRequest(seed: 3, anchorId: "a3", columnX: 100, columnWidth: 1600, anchorY: 300, obstacles: [], style: .boxed))
    _ = feed(CannedSketch.item, chunk: 64, into: stA); _ = feed(CannedSketch.item, chunk: 64, into: stB); _ = feed(CannedSketch.item, chunk: 64, into: stC)
    let a = stA.staged!, b = stB.staged!, c = stC.staged!
    let oneGap = [
        item("a1", .anchor(target: .text(blockId: "b", start: 0, end: p1EndA, detached: false))), item(a.recordID, a.record),
        item("a3", .anchor(target: .text(blockId: "b", start: p2Start, end: p2End, detached: false))), item(c.recordID, c.record),
    ]
    layer.show(items: oneGap, colour: .systemRed, controller: actions)
    let cShiftOne = offsets[c.recordID]?.y ?? 0
    let twoGaps = oneGap + [
        item("a2", .anchor(target: .text(blockId: "b", start: p1EndA + 1, end: p1EndB, detached: false))), item(b.recordID, b.record),
    ]
    layer.show(items: twoGaps, colour: .systemRed, controller: actions)
    let cShiftTwo = offsets[c.recordID]?.y ?? 0
    try check(cShiftTwo - cShiftOne > 100, "follows: two sketches on different offsets of one paragraph sum their gaps for paragraphs below (\(cShiftOne) -> \(cShiftTwo))")
    // Upgrading preferences with saved reading/asking models still populates an empty inkModel.
    var prefs = CompanionPreferences(); prefs.readingModel = "fast-mini"; prefs.askingModel = "big-sol"; prefs.inkModel = ""
    let offered = [ProviderModel(id: "fast-mini", name: "Mini", inputCost: 0.1, outputCost: 0.2), ProviderModel(id: "big-sol", name: "Sol", inputCost: 2.0, outputCost: 6.0)]
    try check(prefs.chooseDefaults(from: offered) && prefs.inkModel == "fast-mini", "settings: upgrading fills empty inkModel")
}

@MainActor func sketchReducedMotionChecks() throws {
    let was = AppPreferences.shared.values.reduceMotion
    try AppPreferences.shared.update { $0.reduceMotion = true }
    defer { try? AppPreferences.shared.update { $0.reduceMotion = was } }
    let pen = SketchPen(device: MTLCreateSystemDefaultDevice())
    var redraws = 0
    pen.redraw = { redraws += 1 }
    pen.begin(at: .zero)
    let stage = try SketchStage(request: request())
    _ = feed(CannedSketch.item, chunk: 64, into: stage)
    pen.add(stage.strokes.compactMap { PenStroke($0, transform: InkAffine.identity) }, last: true)
    try check(pen.caughtUp && pen.overlay(nil) == nil && pen.tip.isHidden, "reduced motion: nothing plays; the sketch appears once stored")
    pen.clear()
    try check(!pen.active && redraws > 0 && pen.overlay(nil) == nil, "reduced motion: clearing leaves nothing")
}

/// The engine's ink pass with the core's reader behind it (phase 2), against a recorded provider: the strokes arrive as the core's own
/// events and stage whole; a refused item is answered in words by the same pass.
@MainActor func sketchEngineChecks() throws {
    let note = "The calls form a tree.\n\nAfter."
    let input = RequestInput(markdown: note, selection: ByteSpan(start: 0, end: 22), instruction: "")
    func run(_ passes: [String]) throws -> (SketchStage, [EngineOutput]) {
        let stage = try SketchStage(request: request())
        let provider = RecordedStreamProvider(passes: passes.map { RecordedStreamPass(frames: $0.map { RecordedStreamFrame(.text(String($0))) }) })
        let engine = CompanionEngine(provider: provider, models: ModelSettings(gate: "g", answer: "a", ink: "i"), trace: nil)
        let ink = CoreInkReader.support(stage.request)
        var out: [EngineOutput]?
        Task { var all: [EngineOutput] = []; if let stream = try? await engine.events(for: .sketch(input), at: 3, ink: ink) { for await o in stream { all.append(o) } }; out = all }
        try spinMainLoop("sketch pass", timeout: 15) { out != nil }
        for case .ink(_, let e) in out! { if let event = e.payload as? SketchEvent { _ = stage.take([event]) } }
        return (stage, out!)
    }
    let (stage, out) = try run([CannedSketch.item])
    try check(stage.staged != nil && stage.strokes.count > 20, "engine: the core's events stage the whole sketch")
    try check(out.contains { if case .finished = $0 { return true }; return false }, "engine: the pass finishes")
    try check(ink_prompt_sent(), "engine: the frozen prompt and schema are the core's bytes")
    let words = "{\"type\":\"margin\",\"quote\":\"tree\",\"kind\":\"explanation\",\"text\":\"Each call makes two more.\"}\n"
    let (refused, said) = try run([CannedSketch.refused, words])
    try check(refused.staged == nil && refused.strokes.isEmpty, "engine: a refused item stages nothing")
    try check(said.contains { if case .item(.margin) = $0 { return true }; return false }, "engine: and the same pass answers in words")
}
/// The support hands the engine the core's frozen bytes, unchanged.
@MainActor private func ink_prompt_sent() -> Bool {
    let support = CoreInkReader.support(request())
    return support.prompt == inkPrompt().bytes && support.schema == inkSchema().bytes && !support.prompt.isEmpty
}
