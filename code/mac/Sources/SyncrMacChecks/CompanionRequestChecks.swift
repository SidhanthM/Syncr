import Foundation
import SyncrCore
import SyncrCompanion
import SyncrCheckKit
import SyncrMacKit

@MainActor let companionRequestSuite: [Check] = [
    Check("companion-request.text", "companion-request") { try companionRequestTextChecks() },
    Check("companion-request.inputs", "companion-request") { try companionRequestInputChecks() },
    Check("companion-request.threads", "companion-request") { try companionRequestThreadChecks() },
    Check("companion-request.ink-ask", "companion-request") { try companionInkAskChecks() },
    Check("companion-request.long-reply", "companion-request") { try companionLongReplyChecks() },
    Check("companion-request.page-region", "companion-request") { try companionPageRegionChecks() },
    Check("companion-request.limits", "companion-request") { try companionLimitChecks() },
    Check("companion-request.note-switch-meter", "companion-request") { try companionSwitchMeterChecks() },
]

private func same(_ span: ByteSpan?, _ start: Int, _ end: Int) -> Bool { span?.start == start && span?.end == end }

/// Spans are bytes of UTF-8; selections and the answer's place are UTF-16.
@MainActor private func companionRequestTextChecks() throws {
    // "Café 🦉\n" is 11 bytes and 8 UTF-16 units.
    let text = "Café 🦉\nsecond line\nthird"
    let owl = (text as NSString).range(of: "🦉")
    try check(same(CompanionRequestBuilder.selection(owl, in: text), 6, 10), "a selection becomes its bytes")
    try check(same(CompanionRequestBuilder.selection(NSRange(location: 10, length: 0), in: text), 11, 23), "an empty selection takes its paragraph")
    try check(CompanionRequestBuilder.selection(NSRange(location: 999, length: 0), in: text) == nil, "a selection past the text is none")
    // Return, then ask; or `/ask` on a line of its own.
    try check(same(CompanionRequestBuilder.selection(NSRange(location: 8, length: 0), in: "why?\n\n  \n"), 0, 5), "a caret on a blank line takes the paragraph above it")
    try check(same(CompanionRequestBuilder.selection(NSRange(location: 0, length: 1), in: "\n\nwhy?"), 2, 6), "with none above, the one below")
    try check(CompanionRequestBuilder.selection(NSRange(location: 1, length: 0), in: " \n ") == nil, "a blank note has no passage")
    try check(CompanionRequestBuilder.passage(ByteSpan(start: 6, end: 10), in: text) == "🦉", "the passage is the span's words")
    try check(CompanionRequestBuilder.passage(ByteSpan(start: 23, end: 999), in: text) == "third", "a span past the end stops at it")
    try check(CompanionRequestBuilder.passage(ByteSpan(start: 30, end: 40), in: text) == "", "a span that starts past the text is nothing")
    try check(CompanionRequestBuilder.passageEnd(ByteSpan(start: 6, end: 10), in: text) == 7, "the passage ends at its UTF-16 offset")
    try check(CompanionRequestBuilder.passageEnd(ByteSpan(start: 0, end: 999), in: text) == (text as NSString).length, "never past the text")
    try check(CompanionRequestBuilder.changedSpan(from: text, to: text) == nil, "the same text has no changed span")
    try check(same(CompanionRequestBuilder.changedSpan(from: "Café\n", to: "Café 🦉\n"), 5, 10), "the changed span covers what was put in")
}

/// What each kind of request carries. The instructions are what the model reads, so they are pinned word for word.
@MainActor private func companionRequestInputChecks() throws {
    let readers = Reader.starters
    try check(readers.count > 1, "there are readers to choose between")
    try check(CompanionRequestBuilder.reader(readers, active: readers[1].id).id == readers[1].id, "the note's active reader")
    try check(CompanionRequestBuilder.reader(readers, active: readers[1].id, explicit: readers[0]).id == readers[0].id, "a reader asked by name wins")
    try check(CompanionRequestBuilder.reader([], active: "gone").id == Reader.starters[0].id, "else the first starter")

    func instruction(_ kind: CompanionPassKind, askThread: String? = nil, named: Bool = false) -> String {
        CompanionRequestBuilder.instruction(kind, askThread: askThread, namedReader: named)
    }
    try check(instruction(.reply(thread: "t1")) == "Reply to thread_id t1, using reply.", "reply")
    try check(instruction(.pause) == "Read along quietly. Only speak if it sharpens this thought; at most one margin note.", "pause")
    try check(instruction(.ask, askThread: "t2", named: true) == "Answer the owner's question in the selected passage on thread_id t2, using reply.", "an ask on its thread comes first")
    try check(instruction(.ask, named: true) == "Return one margin note on the selected passage as this reader.", "then a named reader")
    try check(instruction(.ask) == "Respond to the selected passage with one margin note.", "else one margin note")

    let settings = SyncrCore.CompanionSettings(tell: "Be brutal", mode: .whenAsked, web: true, activeReader: readers[1].id, colour: .green)
    let thread = Conversation(id: "t", quote: "q", kind: "question", text: "why", reader: "Editor", state: "open", messages: [])
    let input = CompanionRequestBuilder.pass(.ask, text: "words", selection: ByteSpan(start: 0, end: 5), settings: settings, reader: readers[1],
                                             threads: [thread], askThread: "t")
    try check(input.tell == "Be brutal" && input.web && input.reader.id == readers[1].id && input.markdown == "words", "the pass carries the settings, reader and text")
    try check(same(input.selection, 0, 5) && input.threads.map(\.id) == ["t"] && input.askThreadID == "t", "and the selection, threads and ask thread")
    try check(input.instruction.hasPrefix("Answer the owner's question"), "with its instruction")
    try check(input.changed == nil && input.pagePNG == nil && input.pageRegion == nil && input.images.isEmpty, "what needs the page or the library is added later")

    let ink = CompanionRequestBuilder.handwriting(settings: settings, reader: readers[0])
    try check(ink.tell == "Be brutal" && ink.web && ink.markdown.isEmpty && ink.selection == nil && ink.threads.isEmpty && ink.askThreadID == nil
              && ink.instruction == "Respond to the handwriting with one margin note.", "handwriting asks about the page alone")
    let replied = CompanionRequestBuilder.handwriting(settings: settings, reader: readers[0], threads: [thread], replyThread: "t")
    try check(replied.instruction == "Reply to thread_id t, using reply." && replied.askThreadID == "t" && replied.threads.map(\.id) == ["t"] && replied.markdown.isEmpty,
              "a reply on handwriting carries its thread and is told to answer in it")
    var pictured = ink; pictured.pagePNG = Data([1])
    try check(!CompanionRequestBuilder.hasSubject(ink), "handwriting with no page picture has nothing to ask about, so nothing is sent")
    try check(CompanionRequestBuilder.hasSubject(pictured) && CompanionRequestBuilder.hasSubject(input), "a page picture or typed text does")
    let pause = CompanionRequestBuilder.scriptedPause(text: "words", changed: ByteSpan(start: 1, end: 2))
    try check(pause.markdown == "words" && same(pause.changed, 1, 2) && pause.selection == nil && pause.instruction == "Read along quietly.", "the scripted pause")
}

/// Threads and quotes as read from a stored note.
@MainActor private func companionRequestThreadChecks() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-request-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let text = "Café 🦉 needs a cache.\nWho clears it?\n"
    let model = LibraryModel(folder: dir)
    let id = try model.createNote(notebook: nil)
    let margin = newId()
    let snapshot = try editAndWait(model, id) { note in
        let sheet = try note.snapshot().sheets[0]
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [.addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: text, style: TextStyle(size: .medium, colour: .ink))])))
        try CompanionStore.addAsk(threadID: margin, span: ByteSpan(start: 0, end: 25), ask: "Which cache?", note: note)
        try CompanionStore.userReply(margin, text: "The read cache.", note: note)
    }
    let threads = CompanionRequestBuilder.threads(snapshot, text: text)
    try check(threads.count == 1, "one thread per margin note")
    let thread = threads[0]
    try check(thread.id == margin && thread.quote == "Café 🦉 needs a cache." && thread.kind == "question" && thread.reader == CompanionStore.words.askReader
              && thread.state == "open" && thread.text == "Question", "the thread quotes its passage")
    try check(thread.messages.map(\.text) == ["Which cache?", "The read cache."] && thread.messages.allSatisfy { $0.who == "you" }, "its messages are in order")
    let anchor = snapshot.companionItems.first { if case .anchor = $0.body { return true }; return false }!.id
    try check(CompanionRequestBuilder.quote(of: anchor, in: snapshot, text: text) == thread.quote, "an anchor quotes its passage")
    try check(CompanionRequestBuilder.quote(of: anchor, in: snapshot, text: "short") == "" && CompanionRequestBuilder.quote(of: margin, in: snapshot, text: text) == "",
              "past the text, or not an anchor, quotes nothing")
}

/// Ink-only note: the ask goes through the engine and its answer lands by the ink.
@MainActor private func companionInkAskChecks() throws {
    let rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    let view = NoteDetailView(model: rig.model)
    let notebook = NotebookController(model: rig.model, workspace: rig.workspace)
    let companion = CompanionController(model: rig.model, workspace: rig.workspace, notebook: notebook, detail: view)
    let line = "{\"type\":\"margin\",\"region\":{\"x\":0.25,\"y\":0.25,\"width\":0.5,\"height\":0.5},\"kind\":\"question\",\"text\":\"What joins these?\"}\n"
    let provider = RecordedStreamProvider(passes: [RecordedStreamPass(text: line), RecordedStreamPass(text: "{\"type\":\"quiet\"}\n")])
    companion.debugProvider = provider
    let id = try rig.workspace.newNote()
    try rig.model.open(id: id)
    try spinMainLoop("the note is shown", timeout: 10) { rig.model.drawing?.sheetId != nil }
    rig.live.syncTarget(); rig.live.viewChanged(rig.viewport); rig.engine.waitIdle()
    let samples = try encodeSamples(channels: SampleChannels(x: [100, 140, 180], y: [400, 405, 410], pressure: [0.5, 0.5, 0.5], elapsedMs: [0, 8, 16], tilt: nil, orientation: nil))
    let commit = StrokeCommit(noteId: id, sheetId: rig.model.drawing!.sheetId!, strokeId: newId(),
                              brush: Brush(family: .pen, size: .medium, colour: .blue), samples: samples)
    for frame in try encodeStrokeCommit(commit: commit) { rig.engine.receive(frame, at: monotonicNs()) }
    rig.engine.waitIdle()
    try spinMainLoop("the stroke is saved", timeout: 10) { rig.model.drawing?.strokes.count == 1 }
    // The stroke is stored before the companion first reads the note.
    companion.observe()
    try spinMainLoop("the companion is on", timeout: 10) { companion.engineCount == 1 }
    companion.ask()
    try spinMainLoop("the ink ask reaches the provider", timeout: 15) { provider.attempts == 1 }
    try spinMainLoop("the pass ends", timeout: 10) { !companion.passInFlight }
    let stored = try editAndWait(rig.model, id) { _ in }
    try check(stored.companionItems.contains { if case .anchor(let target, _) = $0.body, case .canvas = target { return true }; return false }, "the answer is anchored on the canvas")
    let margin = stored.companionItems.first { if case .marginNote(_, _, "What joins these?", _, _, _) = $0.body { return true }; return false }
    try check(margin != nil, "with its margin note")
    // A card reply is answered in its thread despite no text: request names thread and carries reply.
    try check(companion.reply(margin!.id, text: "The arrow."), "the reply is sent")
    try spinMainLoop("the reply reaches the provider", timeout: 15) { provider.attempts == 2 }
    let wire = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var sent = ""
    Task { await companion.debugRecord(at: wire); sent = (try? String(contentsOf: wire, encoding: .utf8)) ?? "-" }
    try spinMainLoop("the request", timeout: 10) { !sent.isEmpty }
    try check(sent.contains("Reply to thread_id \(margin!.id)") && sent.contains("The arrow."), "the model is asked to answer the reply in its thread")
    try spinMainLoop("the reply pass ends", timeout: 10) { !companion.passInFlight }
}

/// A long answer, and a long reply of the owner's, are each kept whole as several messages.
@MainActor private func companionLongReplyChecks() throws {
    let hindi = String(repeating: "नमस्ते दुनिया\n", count: 400)  // 3 bytes a letter: well over 8,192 bytes
    let parts = CompanionStore.pieces(hindi)
    try check(parts.count > 1 && parts.allSatisfy { $0.utf8.count <= 8192 } && parts.joined() == hindi, "pieces: none over the core's limit, none lost")
    try check(parts.dropLast().allSatisfy { $0.hasSuffix("\n") }, "pieces: cut after a line, not inside one")
    try check(CompanionStore.pieces("short") == ["short"], "pieces: a short text is one")
    let heavy = "ab" + "e" + String(repeating: "\u{301}", count: 5000) + "c"  // one letter longer than a part
    try check(CompanionStore.pieces(heavy).allSatisfy { $0.utf8.count <= 8192 } && Array(CompanionStore.pieces(heavy).joined().utf8) == Array(heavy.utf8), "pieces: a letter longer than a part is cut, and ends")
    let flat = String(repeating: "é", count: 9000)  // no break to cut at, two bytes a letter
    try check(CompanionStore.pieces(flat).allSatisfy { $0.utf8.count <= 8192 } && CompanionStore.pieces(flat).joined() == flat, "pieces: never inside a character")

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-long-reply-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let text = "Explain this."
    let model = LibraryModel(folder: dir)
    let id = try model.createNote(notebook: nil), thread = newId()
    var snapshot = try editAndWait(model, id) { note in
        let sheet = try note.snapshot().sheets[0]
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [.addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: text, style: TextStyle(size: .medium, colour: .ink))])))
        try CompanionStore.addAsk(threadID: thread, span: ByteSpan(start: 0, end: 13), ask: "Explain this.", note: note)
        try CompanionStore.apply([.reply(threadID: thread, text: hindi)], note: note, reader: "Editor", expectedText: text)
    }
    func messages(_ who: MessageWho) -> [String] {
        var found: [(UInt32, String)] = []
        for v in snapshot.companionItems where !v.tombstone {
            if case .threadMessage(let parent, let order, let author, let words, _) = v.body, parent == thread, author == who { found.append((order, words)) }
        }
        return found.sorted { $0.0 < $1.0 }.map { $0.1 }
    }
    try check(messages(.companion).joined() == hindi && messages(.companion).count == parts.count, "a long answer is stored whole, in order")
    let before = messages(.you).count
    snapshot = try editAndWait(model, id) { try CompanionStore.userReply(thread, text: hindi, note: $0) }
    let said = messages(.you).dropFirst(before)
    try check(said.count == parts.count && said.joined() == hindi, "a long reply of the owner's is stored whole, in order (\(said.map(\.utf8.count)))")
}

/// With no typed text the picture shows what the owner looks at, not the top of the page.
@MainActor private func companionPageRegionChecks() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-region-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir), id = try model.createNote(notebook: nil)
    let snapshot = try editAndWait(model, id) { _ in }
    let channels = SampleChannels(x: [200, 400], y: [350, 350], pressure: [0.5, 0.8], elapsedMs: [0, 8], tilt: nil, orientation: nil)
    let mesh = try tessellateStroke(samples: encodeSamples(channels: channels), style: defaultStrokeStyle(brush: Brush(family: .pen, size: .medium, colour: .red)), transform: Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
    func stroke(at y: Float) -> DrawStroke { DrawStroke(mesh: mesh, originX: 0, originY: y, colour: .red, highlighter: false) }
    func shows(_ region: CanvasRegion, _ y: Double) -> Bool { region.y <= y && y <= region.y + region.height }
    let top = stroke(at: 0), low = stroke(at: 6000)
    try check(shows(CompanionPage.region(snapshot: snapshot, selection: nil, strokes: [low]), 6350), "writing far down the page is in the picture")
    try check(shows(CompanionPage.region(snapshot: snapshot, selection: nil, strokes: [top, low]), 6350), "with none on screen, the newest writing is")
    let looking = CGRect(x: 0, y: 0, width: 3000, height: 1200)
    let seen = CompanionPage.region(snapshot: snapshot, selection: nil, strokes: [top, low], visible: looking)
    try check(shows(seen, 350) && !shows(seen, 6350), "what is on screen is in the picture, though newer writing is further down")
    try check(shows(CompanionPage.region(snapshot: snapshot, selection: nil, strokes: [top, low], visible: CGRect(x: 0, y: 20000, width: 3000, height: 1200)), 6350),
              "a screen with no writing falls back to the newest")
}

/// A limit changed in Settings is kept for the next engine, and does not drop the answer being written.
@MainActor private func companionLimitChecks() throws {
    let rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    let view = NoteDetailView(model: rig.model)
    let notebook = NotebookController(model: rig.model, workspace: rig.workspace)
    let companion = CompanionController(model: rig.model, workspace: rig.workspace, notebook: notebook, detail: view)
    var limits = companion.preferences; limits.tokenLimit = 4321; limits.requestLimit = 7
    companion.savePreferences(limits)
    try check(companion.settingsMeter.tokenLimit == 4321 && companion.settingsMeter.requestLimit == 7, "no note open: a new limit still reaches the meter every engine starts from")

    let answer = "{\"type\":\"margin\",\"quote\":\"A passage to ask about\",\"kind\":\"question\",\"text\":\"Which?\"}\n"
    let provider = RecordedStreamProvider(passes: [RecordedStreamPass(frames: [RecordedStreamFrame(.text(answer), afterNanoseconds: 1_500_000_000), RecordedStreamFrame(.usage(Usage(input: 10, output: 5)))])])
    companion.debugProvider = provider
    try companion.saveReaders([Reader.starters[0]])
    let text = "A passage to ask about."
    let id = try rig.workspace.newNote()
    _ = try editAndWait(rig.model, id) { note in
        let sheet = try note.snapshot().sheets[0]
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [
            .addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: text, style: TextStyle(size: .medium, colour: .ink))])))
    }
    try rig.model.open(id: id)
    view.showDocument(MemoryTextDocument(text), title: "Limits", opening: true)
    companion.observe()
    try spinMainLoop("the companion is on", timeout: 10) { companion.engineCount == 1 }
    settle()
    companion.ask(all: true)
    try spinMainLoop("the request is out", timeout: 15) { provider.attempts == 1 }
    try check(companion.passInFlight, "the pass is in flight")
    var changed = companion.preferences; changed.tokenLimit = 9999
    companion.savePreferences(changed)
    companion.savePreferences(changed)
    try check(companion.passInFlight && companion.settingsMeter.tokenLimit == 9999, "a limit saved meanwhile leaves the pass running")
    try spinMainLoop("the answer is stored", timeout: 15) { (try? editAndWait(rig.model, id) { _ in }.companionItems.contains { if case .marginNote = $0.body { return !$0.tombstone }; return false }) == true }
}

/// What an ask spent is kept when the owner moves to another note while it runs, and the next note's engine starts from it.
@MainActor private func companionSwitchMeterChecks() throws {
    let rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    let view = NoteDetailView(model: rig.model)
    let notebook = NotebookController(model: rig.model, workspace: rig.workspace)
    let companion = CompanionController(model: rig.model, workspace: rig.workspace, notebook: notebook, detail: view)
    let slow = RecordedStreamPass(frames: [RecordedStreamFrame(.text("{\"type\":\"quiet\"}\n"), afterNanoseconds: 20_000_000_000)])
    let provider = RecordedStreamProvider(passes: [slow])
    companion.debugProvider = provider
    try companion.saveReaders([Reader.starters[0]])
    func note(_ text: String) throws -> String {
        let id = try rig.workspace.newNote()
        _ = try editAndWait(rig.model, id) { note in
            let sheet = try note.snapshot().sheets[0]
            _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [
                .addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: text, style: TextStyle(size: .medium, colour: .ink))])))
        }
        return id
    }
    let first = try note("A passage to ask about.")
    try rig.model.open(id: first)
    view.showDocument(MemoryTextDocument("A passage to ask about."), title: "First", opening: true)
    companion.observe()
    try spinMainLoop("the companion is on", timeout: 10) { companion.engineCount == 1 }
    settle()
    companion.ask(all: true)
    try spinMainLoop("the request is out", timeout: 15) { provider.attempts == 1 }
    let second = try note("Another note.")
    try rig.model.open(id: second)
    companion.observe(); settle(); companion.observe()
    try spinMainLoop("the first note's engine is closed", timeout: 10) { companion.engineCount == 1 }
    try spinMainLoop("what the stopped ask spent is counted", timeout: 10) { companion.settingsMeter.requests == 1 }
    settle()
    try check(companion.settingsMeter.requests == 1, "the second note's engine did not start the count over (\(companion.settingsMeter.requests))")
}
