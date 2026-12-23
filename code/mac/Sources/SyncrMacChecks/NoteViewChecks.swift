import AppKit
import SyncrCore
import SyncrMacKit
import SyncrCheckKit

// The note view as it behaves with no window and no events: where each way of moving it leaves the viewport, and where it puts the
// companion's cards. The expected lines were recorded from the view before it was taken apart.

@MainActor private final class ViewRig {
    let rig: InkRig
    let view: NoteDetailView
    var model: LibraryModel { rig.model }
    private(set) var lines: [String] = []
    /// 768 high: the canvas the transcripts were recorded at, when a 32-point tab strip sat above it in an 800-point view.
    private let size = NSRect(x: 0, y: 0, width: 1200, height: 768)

    init() throws {
        rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
        view = NoteDetailView(model: rig.model)
        view.frame = size
        view.layoutSubtreeIfNeeded()
    }
    static func round(_ v: Double) -> String { let r = (v * 10).rounded() / 10; return String(format: "%.1f", r == 0 ? 0 : r) }
    func note(_ line: String) { lines.append(line) }
    func mark(_ step: String) {
        let v = view.debug.viewport
        note("\(step): \(Self.round(Double(v.left))),\(Self.round(Double(v.top))) x\(String(format: "%.3f", v.zoom))\(v.unbounded ? " unbounded" : "")")
    }
}

@MainActor private func noteViewportTranscript() throws -> [String] {
    let r = try ViewRig()
    let id = try r.rig.workspace.newNote()
    // A stroke low on the page: the view may scroll down to it.
    _ = try editAndWait(r.model, id) { note in
        let sheet = try note.snapshot().sheets[0]
        let samples = try encodeSamples(channels: SampleChannels(x: (0..<8).map { 400 + Float($0) * 60 }, y: (0..<8).map { 5800 + Float($0) * 30 },
            pressure: [Float](repeating: 0.8, count: 8), elapsedMs: (0..<8).map { UInt32($0 * 4) }, tilt: nil, orientation: nil))
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId],
            body: .marks(mutations: [.addStroke(markId: newId(), sheetId: sheet.id, samples: samples, brush: Brush(family: .pen, size: .large, colour: .blue))])))
    }
    try r.model.open(id: id)
    let view = r.view
    view.resetViewport(); view.noteChanged(); r.mark("opened")
    view.debug.scroll(x: 0, y: 300); r.mark("scrolled down")
    view.debug.scroll(x: 120, y: 0); r.mark("scrolled right")
    view.debug.scroll(x: 0, y: -100_000); r.mark("past the top")
    view.debug.scroll(x: 0, y: 100_000); r.mark("to the bottom")
    view.debug.scroll(x: 0, y: 100); r.mark("pushed past the bottom")
    view.zoomIn(); r.mark("zoom in"); view.zoomIn(); r.mark("zoom in again"); view.zoomOut(); r.mark("zoom out")
    view.fit(); r.mark("fit")
    view.padScroll(dx: 40, dy: 90); r.mark("pad scroll")
    let visible = view.visibleCanvasRect
    r.note("visible: \(ViewRig.round(visible.minX)),\(ViewRig.round(visible.minY)) \(ViewRig.round(visible.width))x\(ViewRig.round(visible.height))")
    view.resetViewport(); r.mark("reset")
    view.debug.viewport = Viewport(left: 321, top: 654, zoom: 2.25); r.mark("set exactly")
    // With the document shown, the column is centred and follows the zoom until the reader pans.
    let text = "# Heading\n\n" + (1...30).map { "Line \($0) of a short passage." }.joined(separator: "\n")
    let document = MemoryTextDocument(text)
    view.showDocument(document, title: "Pinned", opening: true); r.mark("document opened")
    view.zoomIn(); r.mark("document zoom in"); view.zoomOut(); r.mark("document zoom out")
    view.frame = NSRect(x: 0, y: 0, width: 1500, height: 768); view.layoutSubtreeIfNeeded(); r.mark("window wider")
    view.debug.scroll(x: -50, y: 200); r.mark("document scrolled")
    view.frame = NSRect(x: 0, y: 0, width: 1200, height: 768); view.layoutSubtreeIfNeeded(); r.mark("window back, no longer centred")
    view.documentView(); r.mark("document view")
    view.revealText(text.utf16.count - 4); r.mark("revealed the end"); view.revealText(0); r.mark("revealed the start")
    view.debug.scroll(x: -100_000, y: 0); r.mark("document, far left")
    view.showDocument(nil, title: ""); r.mark("document closed")
    // A canvas has a camera instead.
    let board = try r.rig.workspace.newCanvas(title: "Board")
    view.resetViewport(); try r.model.open(id: board); view.noteChanged(); r.mark("canvas opened")
    view.debug.scroll(x: 200, y: 150); r.mark("canvas scrolled"); view.zoomIn(); r.mark("canvas zoom in"); view.zoomOut(); view.zoomOut(); r.mark("canvas zoom out")
    view.padScroll(dx: 100, dy: -60); r.mark("canvas pad scroll")
    view.debug.scroll(x: 0, y: 100_000); settle(0.1); r.mark("canvas has no end")
    view.fit(); settle(); r.mark("canvas fit")
    try r.model.open(id: id); view.resetViewport(); view.noteChanged(); r.mark("back to the note")
    return r.lines
}

@MainActor private func noteCardTranscript() throws -> [String] {
    let r = try ViewRig()
    let id = try r.rig.workspace.newNote()
    try r.model.open(id: id)
    let view = r.view
    view.resetViewport(); view.noteChanged()
    let text = "First paragraph with a claim to check.\n\nSecond paragraph, asked about here.\n\nThird paragraph follows.\n\nFourth."
    view.showDocument(MemoryTextDocument(text), title: "Cards", opening: true)
    func anchor(_ id: String, _ part: String) -> CompanionItemView {
        let range = text.range(of: part)!
        let start = text[..<range.lowerBound].utf8.count
        return companionItem(id, .anchor(target: .text(blockId: "b", start: UInt32(start), end: UInt32(start + part.utf8.count), detached: false)))
    }
    var items = [anchor("a1", "a claim"), companionItem("m1", .marginNote(anchorId: "a1", kind: .flag, text: "This claim needs a source.", reader: "Editor", state: .open, sources: [])),
                 anchor("a2", "asked about"), companionItem("q1", .marginNote(anchorId: "a2", kind: .question, text: "Why?", reader: CompanionStore.words.askReader, state: .open, sources: [])),
                 companionItem("t0", .threadMessage(marginId: "q1", order: 0, who: .you, text: "Why?", sources: [])),
                 companionItem("t1", .threadMessage(marginId: "q1", order: 1, who: .companion, text: "Because the paragraph says so, at some length, over more than one line of the column.", sources: [])),
                 anchor("a3", "Third paragraph"), companionItem("m2", .marginNote(anchorId: "a3", kind: .explanation, text: "A second note, further down the page.", reader: "Editor", state: .pinned, sources: []))]
    let controller = RecordingCompanionActions()
    var layoutNews = 0
    view.onTextLayoutChanged = { layoutNews += 1 }
    func show(_ step: String) {
        view.layoutSubtreeIfNeeded()
        let json = (try? JSONSerialization.jsonObject(with: Data(view.debug.layoutJSON().utf8))) as? [String: Any] ?? [:]
        let cards = (json["cards"] as? [[String: Any]] ?? []).map { c in
            "\(c["id"] as? String ?? "") \(c["kind"] as? String ?? "") " + ["x", "y", "w", "h"].map { ViewRig.round((c[$0] as! NSNumber).doubleValue) }.joined(separator: ",")
        }.sorted()
        let tops = (json["marginLines"] as? [[String: Any]] ?? []).map { ViewRig.round(($0["top"] as! NSNumber).doubleValue) }.joined(separator: " ")
        r.note("\(step): cards [\(cards.joined(separator: "; "))] line tops [\(tops)]")
        let pad = view.padLayout(lines: 200, cards: 32)
        r.note("\(step), for the pad: " + (pad.flatMap { $0.blocks.isEmpty && $0.cards.isEmpty ? nil : $0 }.map { "\($0.blocks.count) blocks, " + $0.cards.map { "\($0.id) \(ViewRig.round($0.x)),\(ViewRig.round($0.y))" }.sorted().joined(separator: "; ") } ?? "nothing"))
    }
    show("no cards")
    view.showCompanion(items: items, colour: .systemRed, controller: controller)
    settle(); show("three cards")
    r.note("layout news after the cards: \(layoutNews > 0)")
    view.debug.scroll(x: 0, y: 120); show("scrolled")
    // An answer being written holds space under its passage; the stored one takes over.
    view.showStreamAnswer(passageEnd: text.range(of: "Third paragraph follows.").map { text[..<$0.upperBound].utf16.count }, text: "", step: "Reading", thread: "q2")
    settle(); show("an answer starts")
    r.note("answering: \(view.streamingAsk ?? "-")")
    view.showStreamAnswer(passageEnd: text.range(of: "Third paragraph follows.").map { text[..<$0.upperBound].utf16.count }, text: "A few words of an answer that is being written now.", step: nil, thread: "q2")
    settle(); show("the answer grows")
    view.showStreamText("A streamed margin note.")
    view.clearStream(keepAnswer: true)
    settle(); show("the stream cleared")
    r.note("answering: \(view.streamingAsk ?? "-")")
    items[1] = companionItem("m1", .marginNote(anchorId: "a1", kind: .flag, text: "This claim needs a source.", reader: "Editor", state: .dismissed, sources: []))
    view.showCompanion(items: items, colour: .systemRed, controller: controller)
    settle(); show("one dismissed")
    view.showCompanion(items: [], colour: .systemRed, controller: controller)
    settle(); show("none left")
    return r.lines
}

/// What a pad on Bluetooth only shows of a note: its title and every word, or the places alone while some of them are not on screen.
@MainActor func padWordsChecks() throws {
    let library = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-pad-words-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: library) }
    let model = LibraryModel(folder: library), workspace = Workspace(model: model)
    let controller = MainWindowController(model: model, workspace: workspace) { _ in NSMenu() }
    defer { controller.quit(); controller.window.close() }
    _ = try workspace.newNote()
    let id = try model.createNote(notebook: nil), page = "First line.\nSecond line."
    func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap { all($0) } }
    let content = controller.window.contentView!
    var found: NoteDetailView?
    func layout(lines: Int = 200) -> PadLayout? { content.layoutSubtreeIfNeeded(); return found?.padLayout(lines: lines, cards: 32) }
    try spinMainLoop("the note's page", timeout: 10) { found = all(content).compactMap { $0 as? NoteDetailView }.first; return layout() != nil }
    try check(layout()?.title != nil && layout()?.blocks.isEmpty == true, "a page with nothing typed says so")
    _ = try editAndWait(model, id) { note in
        let sheet = try note.snapshot().sheets[0]
        for (role, x, y, text) in [(TextRole.document, Float(0), Float(0), page), (.free, 2200, 700, "a box")] {
            _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [
                .addText(markId: newId(), sheetId: sheet.id, role: role, originX: x, originY: y, width: 600, text: text, style: TextStyle(size: .medium, colour: .ink))])))
        }
    }
    workspace.open(id)
    // Whatever is there on the way, a title means that every word is.
    var early = true
    try spinMainLoop("the text on screen", timeout: 10) {
        let now = layout(), texts = now?.blocks.compactMap(\.text) ?? []
        if now?.title != nil, model.shownNote == id, texts != [page, "a box"] { early = false }
        return texts == [page, "a box"]
    }
    let whole = layout()
    try check(early && whole?.title == model.drawing?.title && whole?.title != nil && whole?.blocks.map(\.free) == [false, true], "then every word is there, and which is a box (\(String(describing: whole)))")
    let cut = layout(lines: 2)
    try check(cut?.title == nil && cut?.blocks.count == 1, "a box that is over the limit is not passed over in silence (\(String(describing: cut)))")
}

/// The debug driver's pan trace, pan bench and ink count, as the debug control and the latency harness use them.
@MainActor private func noteViewDebugDriverChecks() throws {
    let r = try ViewRig()
    let id = try r.rig.workspace.newNote()
    try r.model.open(id: id)
    let view = r.view
    view.resetViewport(); view.noteChanged()
    try check(view.debug.inkPixels() == 0, "note view: an empty note has no ink pixels")
    _ = try editAndWait(r.model, id) { note in
        let sheet = try note.snapshot().sheets[0]
        let samples = try encodeSamples(channels: SampleChannels(x: (0..<40).map { 400 + Float($0) * 60 }, y: (0..<40).map { 500 + Float($0 % 7) * 40 },
            pressure: [Float](repeating: 0.8, count: 40), elapsedMs: (0..<40).map { UInt32($0 * 4) }, tilt: nil, orientation: nil))
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId],
            body: .marks(mutations: [.addStroke(markId: newId(), sheetId: sheet.id, samples: samples, brush: Brush(family: .pen, size: .large, colour: .blue))])))
    }
    try r.model.open(id: id); view.noteChanged()
    try check((view.debug.inkPixels() ?? 0) > 200, "note view: a stroke is counted in ink pixels")
    try check(view.debug.panReport() == nil, "note view: no pan report before a pan")
    let before = view.debug.viewport
    view.debug.panStart(seconds: 0.4); settle(0.2)
    try check(view.debug.viewport.top > before.top, "note view: the pan test moves the view")
    settle(0.4)
    let trace = view.debug.panReport() ?? ""
    try check(trace.hasPrefix("pan-sync: ") && trace.contains("0 with text and ink at different viewports") && view.debug.panReport() == nil, "note view: one pan report per pan: \(trace)")
    var bench: String?
    view.debug.panBench(seconds: 0.2) { bench = $0 }
    try spinMainLoop("pan bench", timeout: 5) { bench != nil }
    try check(bench!.hasPrefix("pan-bench strokes=1 frames=0 interval p50 -1.00"), "note view: with nothing presented the bench says so: \(bench!)")
}

@MainActor private func compareTranscript(_ got: [String], _ expected: String, _ what: String) throws {
    let want = expected.split(separator: "\n").map(String.init)
    if ProcessInfo.processInfo.environment["SYNCR_CHECKS_PRINT_TRANSCRIPTS"] == "1" { print("--- \(what)"); got.forEach { print($0) }; return }
    for (i, pair) in zip(got, want).enumerated() where pair.0 != pair.1 {
        throw CheckFailure(description: "\(what): line \(i + 1) is\n  \(pair.0)\nand was\n  \(pair.1)")
    }
    try check(got.count == want.count, "\(what): \(got.count) lines, was \(want.count)")
}

/// Structure and latency C2: pen frames at a viewport that does not move place no text and keep the one sticky-title timer; a frame
/// that moved, and any other redraw, place it as before.
@MainActor private func stillFrameChecks() throws {
    let rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    let view = NoteDetailView(model: rig.model)
    view.frame = NSRect(x: 0, y: 0, width: 1200, height: 768)
    view.layoutSubtreeIfNeeded()
    let id = try rig.workspace.newNote()
    try rig.model.open(id: id)
    view.attach(rig.live)
    rig.live.syncTarget()
    view.noteChanged()
    view.showDocument(MemoryTextDocument("Typed text under the pen."), title: "Still", opening: true)
    settle(0.3)
    let plan = try ReplayGenerator.plan(kind: .pen, noteId: id, sheetId: rig.model.drawing!.sheetId!, epoch: rig.engine.epoch,
                                        view: view.debug.viewport)
    let previews = previewSteps(plan)
    func frames() throws -> Int {
        let report = view.debug.panReport() ?? ""
        guard let word = report.components(separatedBy: ": ").dropFirst().first?.split(separator: " ").first, let n = Int(word) else {
            throw CheckFailure(description: "no frame count in \(report)")
        }
        return n
    }
    // The first preview may still find the text dirty from the redraws above.
    try rig.feed(previews.prefix(4)); settle(0.1)
    view.debug.panStart(seconds: 0)
    let placed = view.textPositionings, timers = view.stickyTimersMade
    for step in previews.dropFirst(4).prefix(24) { try rig.feed([step]); settle(0.01) }
    settle(0.1)
    let drawn = try frames()
    try check(drawn >= 6, "pen frames were presented (\(drawn))")
    try check(view.textPositionings == placed, "\(drawn) pen frames at one viewport placed no text (\(view.textPositionings - placed))")
    try check(view.stickyTimersMade - timers <= 1, "pen frames kept the waiting sticky timer (\(view.stickyTimersMade - timers) made)")
    var before = view.textPositionings
    view.requestRedraw(); settle(0.1)
    try check(view.textPositionings > before, "a redraw that is not a pen frame places the text")
    before = view.textPositionings
    view.debug.scroll(x: 0, y: 60); settle(0.1)
    try check(view.textPositionings > before, "a frame at a new viewport places the text")
}

@MainActor let noteViewSuite: [Check] = [
    Check("note-view.still-frames", "note-view") { try stillFrameChecks() },
    Check("note-view.viewport-transcript", "note-view") { try compareTranscript(noteViewportTranscript(), expectedViewport, "note view: viewport") },
    Check("note-view.card-transcript", "note-view") { try compareTranscript(noteCardTranscript(), expectedCards, "note view: cards") },
    Check("note-view.pad-words", "note-view") { try padWordsChecks() },
    Check("note-view.debug-driver", "note-view") { try noteViewDebugDriverChecks() },
    Check("note-view.viewport-controller", "note-view") { try noteViewportControllerChecks() },
    Check("note-view.card-layer", "note-view") { try companionCardLayerChecks() },
    Check("note-view.debug", "note-view") { try noteViewDebugChecks() },
]
