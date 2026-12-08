import AppKit
import SyncrCore
import SyncrCompanion
import SyncrMacKit
import SyncrCheckKit

// Companion ink v1, slice 3: a sketch from its bytes to the note and back, without a window.

@MainActor let companionSketchSuite: [Check] = [
    Check("sketch.stage", "sketch") { try sketchStageChecks() },
    Check("sketch.store", "sketch") { try sketchStoreChecks() },
    Check("sketch.timeline", "sketch") { try sketchTimelineChecks() },
    Check("sketch.follows-text", "sketch") { try sketchFollowsTextChecks() },
    Check("sketch.reduced-motion", "sketch") { try sketchReducedMotionChecks() },
    Check("sketch.engine", "sketch") { try sketchEngineChecks() },
]

@MainActor private func request(anchor: String = newId(), y: Float = 600) -> SketchRequest {
    SketchRequest(seed: 7, anchorId: anchor, columnX: 100, columnWidth: 2100, anchorY: y, obstacles: [])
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
    guard case .skeletonReady = events.first, case .done(_, let record)? = events.last else { throw CheckFailure(description: "stage: skeleton first, done last") }
    try check(stage.strokes.map(\.markId) == strokes(events).map(\.markId) && !stage.strokes.isEmpty, "stage: every stroke given is staged, in order")
    guard let staged = stage.staged, case .sketch(let anchor, _, _, _, _, let parts, let steps) = record else { throw CheckFailure(description: "stage: a whole item is staged") }
    try check(anchor == stage.request.anchorId && steps.count == 3 && Set(parts.flatMap(\.strokes)) == Set(staged.strokes.map(\.markId)), "stage: the record names the staged strokes")
    // The same item, cut another way, draws the same strokes (the seed is the request's).
    let again = try SketchStage(request: request())
    _ = feed(CannedSketch.item, chunk: 50, into: again)
    try check(again.strokes.map(\.samples) == stage.strokes.map(\.samples), "stage: the cut does not change the drawing")
    // Refused after some of it was drawn: nothing is kept.
    let refused = try SketchStage(request: request())
    let late = feed(CannedSketch.refused, chunk: 7, into: refused)
    try check(late.contains { if case .step = $0 { return true }; return false }, "stage: the refused item drew its steps before it was refused")
    try check(refused.refusal != nil && refused.strokes.isEmpty && refused.staged == nil, "stage: a refusal drops every staged stroke")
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
    let agent = s.companionItems.first { if case .sketch = $0.body { return true }; return false }?.authorId
    try check(s.localSequence == before + 1, "store: one command")
    try check(s.strokes.count == staged.strokes.count && s.strokes.allSatisfy { $0.authorId == agent && !$0.tombstone }, "store: every stroke, by the companion")
    try check(s.companionItems.contains { $0.id == staged.recordID } && s.companionItems.contains { $0.id == staged.anchorID }, "store: the record and its anchor")
    // Undo on the companion's history takes the whole sketch back in one step.
    s = try editAndWait(model, id) { note in
        let a = try note.agentSnapshot()
        _ = try note.submitAgent(command: Command(operationId: newId(), dependencies: a.undoDependencies, body: .undo(targetOperationId: a.undoTarget!)))
    }
    try check(s.strokes.allSatisfy(\.tombstone) && s.companionItems.allSatisfy(\.tombstone), "store: one undo removes strokes and record")
    s = try editAndWait(model, id) { note in
        let a = try note.agentSnapshot()
        _ = try note.submitAgent(command: Command(operationId: newId(), dependencies: a.redoDependencies, body: .redo(targetOperationId: a.redoTarget!)))
    }
    // The owner erases one stroke: an ordinary edit, and the record stays (it names a stroke that is gone, which replay skips).
    let erased = staged.strokes[3].markId
    s = try editAndWait(model, id) { note in
        let v = try note.snapshot().strokes.first { $0.id == erased }!
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [v.head.operationId], body: .marks(mutations: [.deleteStroke(markId: erased, base: .operation(operationId: v.head.operationId))])))
    }
    let record = s.companionItems.first { $0.id == staged.recordID }!
    try check(!record.tombstone, "store: erasing a part keeps the record")
    // Replay: the record's order, the erased stroke skipped, and the core's pauses again.
    let byID = Dictionary(uniqueKeysWithValues: staged.strokes.map { ($0.markId, $0) })
    let live = Set(s.strokes.filter { !$0.tombstone }.map(\.id))
    let replay = SketchReplay.strokes(record.body) { sid in
        guard live.contains(sid), let st = byID[sid] else { return nil }
        return (st.samples, st.brush, InkAffine.identity)
    }
    let playedOrder = staged.strokes.map(\.markId).filter { $0 != erased }
    try check(replay.map(\.id) == playedOrder, "replay: the record's order is the order it was drawn, less what was erased")
    let kept = Array(zip(staged.strokes.filter { $0.markId != erased }, replay).dropFirst().prefix(3))
    try check(kept.allSatisfy { Double($0.0.delayMs) == $0.1.delayMs }, "replay: the pauses are the ones the core gave when drawing")
    // Removing it as the owner: one step, and the owner's undo brings it all back.
    s = try editAndWait(model, id) { note in try CompanionStore.removeSketch(staged.recordID, note: note) }
    try check(s.strokes.allSatisfy(\.tombstone) && s.companionItems.first { $0.id == staged.recordID }?.tombstone == true, "remove: strokes and record go")
    s = try editAndWait(model, id) { note in
        let snap = try note.snapshot()
        _ = try note.submit(command: Command(operationId: newId(), dependencies: snap.undoDependencies, body: .undo(targetOperationId: snap.undoTarget!)))
    }
    try check(s.strokes.filter { !$0.tombstone }.count == staged.strokes.count - 1 && s.companionItems.first { $0.id == staged.recordID }?.tombstone == false, "remove: one undo restores it")
    // And remove works again after that (the anchor's head is a dependency in its own right now).
    s = try editAndWait(model, id) { note in try CompanionStore.removeSketch(staged.recordID, note: note) }
    try check(s.companionItems.first { $0.id == staged.recordID }?.tombstone == true, "remove: again after an undo")
}

@MainActor func sketchTimelineChecks() throws {
    var t = SketchTimeline()
    t.append(delay: 100, duration: 200, now: 0)
    t.append(delay: 50, duration: 100, now: 0)
    try check(t.at(0).pen == .lifting(index: 0, fraction: 0) && t.at(50).pen == .lifting(index: 0, fraction: 0.5), "timeline: the pause before a stroke")
    try check(t.at(150).pen == .drawing(index: 0, ms: 50) && t.at(150).done == 0, "timeline: drawing at the stroke's own times")
    try check(t.at(320).pen == .lifting(index: 1, fraction: 0.4) && t.at(320).done == 1, "timeline: the next stroke's pause follows the last stroke's end")
    try check(t.at(460).pen == .waiting(after: 2) && t.at(460).done == 2 && t.end == 450, "timeline: caught up, the pen waits")
    // A stroke that arrives late starts its pause when it arrives, not in the past.
    t.append(delay: 10, duration: 10, now: 1000)
    try check(t.at(999).pen == .waiting(after: 2) && t.at(1005).pen == .lifting(index: 2, fraction: 0.5) && t.end == 1020, "timeline: a late stroke starts on arrival")
    // A sample's time decides how much of a stroke is down.
    let stage = try SketchStage(request: request())
    _ = feed(CannedSketch.item, chunk: 64, into: stage)
    let s = stage.strokes[0], pen = PenStroke(id: s.markId, samples: s.samples, brush: s.brush, transform: InkAffine.identity, delayMs: 0)!
    try check(pen.drawn(at: -1) == 1 && pen.drawn(at: pen.durationMs) == pen.channels.x.count && pen.drawn(at: pen.durationMs / 2) < pen.channels.x.count, "pen: samples down by their time")
}

/// The card layer keeps the sketch's room under its paragraph and works out its shift, which follows the text.
@MainActor func sketchFollowsTextChecks() throws {
    let editor = DocumentEditor()
    var text = "A passage to sketch.\n\nBelow it."
    editor.show(document: MemoryTextDocument(text), title: "Sketch", width: 1600)
    let layer = CompanionCardLayer(editor: editor)
    var shifts: [String: SIMD2<Float>] = [:]
    layer.onSketchShifts = { shifts = $0 }
    let end = UInt32("A passage to sketch.".utf8.count)
    let place = layer.sketchAnchor(passageEnd: "A passage to sketch.".utf16.count)
    let stage = try SketchStage(request: SketchRequest(seed: 1, anchorId: "a1", columnX: Float(place.x), columnWidth: Float(editor.textWidth), anchorY: Float(place.y), obstacles: []))
    _ = feed(CannedSketch.item, chunk: 64, into: stage)
    guard let staged = stage.staged else { throw CheckFailure(description: "follows: staged") }
    func item(_ id: String, _ body: CompanionBody) -> CompanionItemView {
        CompanionItemView(id: id, authorId: "c", head: EntityHead(operationId: "o", confirmedRevision: nil), tombstone: false, body: body)
    }
    let items = [item("a1", .anchor(target: .text(blockId: "b", start: 0, end: end, detached: false))), item(staged.recordID, staged.record)]
    let actions = RecordingCompanionActions()
    layer.show(items: items, colour: .systemRed, controller: actions)
    let first = staged.strokes[0].markId
    try check(shifts.count == staged.strokes.count && shifts[first] == SIMD2(0, 0), "follows: laid out where the cards keep it, no shift")
    try check(!editor.imageGaps.isEmpty && layer.identified.count == 1, "follows: room under its paragraph, with its caption")
    // Text above it: the whole sketch moves down by exactly as much as its paragraph did, and no stroke is rewritten.
    let oldBottom = place.y
    text = "A new first paragraph that wraps onto more than one line, so that it pushes everything below it down the page by a clear amount.\n\n" + text
    editor.show(document: MemoryTextDocument(text), title: "Sketch", width: 1600)
    let added = UInt32(text.utf8.count - "A passage to sketch.\n\nBelow it.".utf8.count)
    let moved = [item("a1", .anchor(target: .text(blockId: "b", start: added, end: added + end, detached: false))), item(staged.recordID, staged.record)]
    layer.show(items: moved, colour: .systemRed, controller: actions)
    let newBottom = layer.sketchAnchor(passageEnd: text.utf16.count - "\n\nBelow it.".utf16.count).y
    // The new anchor point counts the sketch's own room now kept under that paragraph; take it off.
    let kept = editor.imageGaps.values.reduce(0, +)
    let dy = shifts[first]?.y ?? 0
    try check(dy > 50 && abs(CGFloat(dy) - (newBottom - kept - oldBottom)) < 1 && shifts[first]?.x == 0, "follows: the shift is the paragraph's move (\(dy))")
    try check(Set(shifts.values).count == 1, "follows: one translation for every stroke of the sketch")
    // The caption's controls reach the companion.
    let caption = layer.identified.compactMap { $0.1.subviews.compactMap { $0 as? NSStackView }.first }.first
    (caption?.arrangedSubviews.first as? NSButton)?.performClick(nil)
    try check(actions.calls == ["replay \(staged.recordID)"], "follows: the caption's Replay asks for a replay")
    // Removed: no room and no shift.
    layer.show(items: [items[0]], colour: .systemRed, controller: actions)
    try check(shifts.isEmpty && editor.imageGaps.isEmpty, "follows: a removed sketch keeps no room")

    // Two sketches on different offsets of the same paragraph: gaps fold into one sum so a sketch on the paragraph below stays aligned.
    let baseText = "First half. Second half.\n\nSecond paragraph."
    editor.show(document: MemoryTextDocument(baseText), title: "Sketch", width: 1600)
    let p1EndA = UInt32("First half.".utf8.count), p1EndB = UInt32("First half. Second half.".utf8.count)
    let p2Start = UInt32("First half. Second half.\n\n".utf8.count), p2End = UInt32(baseText.utf8.count)
    let stA = try SketchStage(request: SketchRequest(seed: 1, anchorId: "a1", columnX: 100, columnWidth: 1600, anchorY: 300, obstacles: []))
    let stB = try SketchStage(request: SketchRequest(seed: 2, anchorId: "a2", columnX: 100, columnWidth: 1600, anchorY: 300, obstacles: []))
    let stC = try SketchStage(request: SketchRequest(seed: 3, anchorId: "a3", columnX: 100, columnWidth: 1600, anchorY: 300, obstacles: []))
    _ = feed(CannedSketch.item, chunk: 64, into: stA); _ = feed(CannedSketch.item, chunk: 64, into: stB); _ = feed(CannedSketch.item, chunk: 64, into: stC)
    let a = stA.staged!, b = stB.staged!, c = stC.staged!
    let oneGap = [
        item("a1", .anchor(target: .text(blockId: "b", start: 0, end: p1EndA, detached: false))), item(a.recordID, a.record),
        item("a3", .anchor(target: .text(blockId: "b", start: p2Start, end: p2End, detached: false))), item(c.recordID, c.record),
    ]
    layer.show(items: oneGap, colour: .systemRed, controller: actions)
    let cShiftOne = shifts[c.strokes[0].markId]?.y ?? 0
    let twoGaps = oneGap + [
        item("a2", .anchor(target: .text(blockId: "b", start: p1EndA + 1, end: p1EndB, detached: false))), item(b.recordID, b.record),
    ]
    layer.show(items: twoGaps, colour: .systemRed, controller: actions)
    let cShiftTwo = shifts[c.strokes[0].markId]?.y ?? 0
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
    pen.add(stage.strokes.compactMap { PenStroke(id: $0.markId, samples: $0.samples, brush: $0.brush, transform: InkAffine.identity, delayMs: Double($0.delayMs)) })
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
        let ink = CoreInkReader.support(stage.sketcher)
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
    let support = CoreInkReader.support(try! SketchStage(request: request()).sketcher)
    return support.prompt == inkPrompt().bytes && support.schema == inkSchema().bytes && !support.prompt.isEmpty
}
