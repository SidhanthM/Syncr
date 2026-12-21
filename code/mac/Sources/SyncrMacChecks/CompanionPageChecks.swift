import AppKit
import SyncrCore
import SyncrMacKit
import SyncrCompanion
import SyncrCheckKit

/// Companion ink v1, slice 7: the pill, the ring, the AI Lasso, the threads, Challenge, and a pause that draws.
@MainActor let companionPageSuite: [Check] = [
    Check("page.pill-placement", "page") { try pillPlacementChecks() },
    Check("page.threads", "page") { try threadChecks() },
    Check("page.passage", "page") { try passageChecks() },
    Check("page.challenge", "page") { try challengeChecks() },
    Check("page.pause-draws", "page") { try pauseDrawsChecks() },
    Check("page.handwriting", "page") { try handwritingChecks() },
    Check("page.frames", "page") { try frameChecks() },
    Check("page.sketch-restart", "page") { try restartChecks() },
    Check("page.sketch-instruction", "page") { try instructionChecks() },
    Check("page.sketch-instruction-busy", "page") { try busyInstructionChecks() },
    Check("page.unanswered", "page") { try unansweredChecks() },
    Check("page.chosen-strokes", "page") { try chosenStrokeChecks() },
    Check("sketch.wait-strip", "sketch") { try waitStripChecks() },
    Check("sketch.wait-restart", "sketch") { try waitRestartChecks() },
    Check("sketch.wait-ask", "sketch") { try waitAskChecks() },
    Check("sketch.wait-ask-stop", "sketch") { try waitAskStopChecks() },
    Check("sketch.wait-redirect-queue", "sketch") { try waitQueueChecks() },
    Check("sketch.wait-refused", "sketch") { try waitRefusedChecks() },
    Check("sketch.wait-stop", "sketch") { try waitStopChecks() },
    Check("sketch.wait-change", "sketch") { try waitChangeChecks() },
    Check("sketch.wait-quiet-read", "sketch") { try waitQuietReadChecks() },
    Check("sketch.wait-words", "sketch") { try waitWordsChecks() },
]

@MainActor private func pillPlacementChecks() throws {
    let screen = CGRect(x: 0, y: 0, width: 1000, height: 600), size = CGSize(width: 250, height: 48)
    for (box, what) in [(CGRect(x: 300, y: 300, width: 400, height: 40), "above"), (CGRect(x: 300, y: 10, width: 400, height: 40), "below"),
                        (CGRect(x: 300, y: 10, width: 300, height: 580), "beside, on the right"), (CGRect(x: 600, y: 10, width: 390, height: 580), "beside, on the left")] {
        let at = CGRect(origin: CompanionPageOverlay.place(by: box, size: size, in: screen), size: size)
        try check(!at.intersects(box) && screen.contains(at), "pill \(what): by the selection, never over it (\(at))")
    }
    // A selection in a paragraph's first line: above where there is room, even the little between a card and the paragraph;
    // otherwise below the paragraph's last line, not over its words.
    let line = CGRect(x: 100, y: 300, width: 300, height: 20), whole = CGRect(x: 100, y: 300, width: 800, height: 60)
    func spot(_ cards: [CGRect]) -> CGRect { CGRect(origin: CompanionPageOverlay.place(by: line, paragraph: whole, size: size, in: screen, clearOf: cards), size: size) }
    try check(spot([]).maxY <= line.minY, "pill: above the selection when nothing is there")
    try check(spot([CGRect(x: 100, y: 100, width: 800, height: 148)]).maxY <= line.minY, "pill: in the gap under a card, when it fits")
    try check(spot([CGRect(x: 100, y: 100, width: 800, height: 180)]).minY >= whole.maxY, "pill: else below the paragraph, clear of its words")
    // A thread card above the selection: the pill goes below it. One below as well: past a card, still clear of both.
    let box = CGRect(x: 300, y: 300, width: 400, height: 20), above = CGRect(x: 100, y: 180, width: 800, height: 110)
    let under = CGRect(origin: CompanionPageOverlay.place(by: box, size: size, in: screen, clearOf: [above]), size: size)
    try check(under.minY > box.maxY && !under.intersects(above), "pill: below the selection when a card holds the space above (\(under))")
    let below = CGRect(x: 100, y: 330, width: 800, height: 100)
    let past = CGRect(origin: CompanionPageOverlay.place(by: box, size: size, in: screen, clearOf: [above, below]), size: size)
    try check(screen.contains(past) && ![box, above, below].contains { $0.intersects(past) }, "pill: past the cards when both sides hold one (\(past))")
}

private func item(_ id: String, _ body: CompanionBody) -> CompanionItemView {
    CompanionItemView(id: id, authorId: "a", head: EntityHead(operationId: "o", confirmedRevision: nil), tombstone: false, body: body)
}

@MainActor private func threadChecks() throws {
    let text = "First paragraph.\n\nSecond paragraph."
    func ask(_ id: String, first: String, state: MarginState = .open) -> [CompanionItemView] {
        [item(id, .marginNote(anchorId: "a1", kind: .question, text: "Question", reader: CompanionStore.askReader, state: state, sources: [])),
         item(id + "0", .threadMessage(marginId: id, order: 0, who: .you, text: first, sources: [])),
         item(id + "1", .threadMessage(marginId: id, order: 1, who: .companion, text: "An answer.", sources: []))]
    }
    let anchor = item("a1", .anchor(target: .text(blockId: "b", start: 0, end: 16, detached: false)))
    func home(_ items: [CompanionItemView]) -> Bool? { CompanionStore.thread(items[1], in: items)?.inMargin }
    try check(home([anchor] + ask("q", first: "First paragraph.")) == false, "threads: an answer sits under its paragraph")
    try check(home([anchor] + ask("q", first: "First paragraph.", state: .pinned)) == true, "threads: pinned, it sits in the margin")
    try check(home([anchor] + ask("q", first: CompanionStore.challengeQuestion)) == true, "threads: a Challenge starts in the margin")
    try check(home([anchor] + ask("q", first: "First paragraph.", state: .dismissed)) == nil, "threads: a dismissed one is gone")
    let challenge = CompanionStore.thread(ask("q", first: CompanionStore.challengeQuestion)[0], in: ask("q", first: CompanionStore.challengeQuestion))!.content
    try check(challenge.meta == "Challenge" && challenge.messages == [.init(companion: true, text: "An answer.")], "threads: the asked words are not repeated")

    var code = CompanionThreadContent(id: "c")
    code.messages = [.init(companion: true, text: "`fib(4)` repeats work.\nMore.")]
    try check(code.summary == "fib(4) repeats work.", "threads: the folded line has no code marks (\(code.summary))")
    let editor = DocumentEditor()
    editor.show(document: MemoryTextDocument(text), title: "Threads", width: 1600)
    let layer = CompanionCardLayer(editor: editor)
    let actions = RecordingCompanionActions()
    // As the companion does: the cards are laid out again when the thread being written changes.
    layer.onStreamingAskChanged = { [unowned layer] in layer.refresh() }
    // The reply line needs a window to hold the keys.
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView!.addSubview(layer.overlay)
    func card() throws -> ThreadCard {
        guard let card = layer.identified.first(where: { $0.0 == "q" })?.1 as? ThreadCard else { throw CheckFailure(description: "threads: no card") }
        return card
    }
    func press(_ label: String) throws {
        guard let button = try card().subviews.first(where: { $0.accessibilityLabel() == label }) else { throw CheckFailure(description: "threads: no \(label) glyph") }
        try check(button.frame.width >= 132 && button.frame.height >= 132 && button.toolTip == label, "threads: \(label) is a 44 point target with a tooltip")
        _ = button.accessibilityPerformPress()
    }
    layer.show(items: [anchor] + ask("q", first: "First paragraph."), colour: .systemRed, controller: actions)
    try check(try card().buttons == ["Pin to the margin", "Fold", "More", "Dismiss"], "threads: the glyphs of an answer (\(try card().buttons))")
    try check(try card().moreMenu().items.map(\.title) == ["Add to Note", "Read Aloud"], "threads: what has no glyph is under More")
    func place() -> CGRect { layer.identified.first { $0.0 == "q" }.map { CGRect(x: $0.2, y: $0.3, width: $0.4, height: $0.5) } ?? .zero }
    try check(place().minX == editor.columnLeft && place().width == editor.textWidth, "threads: under its paragraph, on the column (\(place()))")
    let open = try card().fittedHeight
    try press("Pin to the margin"); try press("Dismiss")
    try check(actions.calls == ["state q pinned", "state q dismissed"], "threads: pin and dismiss reach the companion (\(actions.calls))")
    try press("Fold")
    try check(try card().content.folded && card().fittedHeight < open / 2 && card().buttons == ["Open", "Dismiss"], "threads: it folds to one line")
    try check(try card().content.summary == "An answer.", "threads: the line is its first words")
    try press("Open")
    try check(try !card().content.folded, "threads: and opens again")

    // The reply line: typed words survive the cards being rebuilt, and Send hands them over.
    func field() throws -> ReplyField {
        guard let field = try card().subviews.compactMap({ $0 as? ReplyField }).first else { throw CheckFailure(description: "threads: no reply line") }
        return field
    }
    let typed = try field()
    window.makeFirstResponder(typed)
    (window.firstResponder as? NSTextView)?.insertText("Why though", replacementRange: NSRange(location: 0, length: 0))
    layer.refresh()
    try check(try field() === typed && typed.currentEditor() != nil && typed.stringValue == "Why though", "threads: a rebuild keeps the words and the keys (\(typed.stringValue))")
    try press("Send")
    try check(actions.calls.last == "reply q Why though" && typed.stringValue.isEmpty, "threads: Send replies in the thread (\(actions.calls))")

    // Add to Note on a margin note with replies puts in the note's own words.
    let note = [anchor, item("q", .marginNote(anchorId: "a1", kind: .flag, text: "Needs a source.", reader: "Editor", state: .open, sources: [])),
                item("q1", .threadMessage(marginId: "q", order: 0, who: .you, text: "Which?", sources: [])),
                item("q2", .threadMessage(marginId: "q", order: 1, who: .companion, text: "Any survey.", sources: []))]
    layer.show(items: note, colour: .systemRed, controller: actions)
    let add = try card().moreMenu().items[0]
    NSApplication.shared.sendAction(add.action!, to: add.target, from: add)
    try check(actions.calls.last == "add Needs a source.", "threads: Add to Note keeps to the note's own words (\(actions.calls.last ?? "-"))")
    // Pinned: in a margin lane, clear of the column; writing: Stop only.
    layer.show(items: [anchor] + ask("q", first: "First paragraph.", state: .pinned), colour: .systemRed, controller: actions)
    let pinned = place()
    try check(pinned.width == ThreadCard.marginWidth && (pinned.maxX <= editor.columnLeft || pinned.minX >= editor.columnRight), "threads: pinned beside the column (\(pinned))")
    layer.showStreamAnswer(passageEnd: 16, text: "Still writ", step: "Writing", thread: "q")
    guard let live = layer.streamOverlay.subviews.compactMap({ $0 as? ThreadCard }).first else { throw CheckFailure(description: "threads: no live card") }
    try check(live.buttons == ["Stop writing"] && live.content.messages.count == 2 && live.frame.width == ThreadCard.marginWidth,
              "threads: while it writes, in its place, with Stop (\(live.buttons))")
    try check(!layer.identified.contains { $0.0 == "q" }, "threads: the stored card waits")
    _ = live.subviews.first { $0.accessibilityLabel() == "Stop writing" }?.accessibilityPerformPress()
    try check(actions.calls.last == "stop", "threads: Stop reaches the companion")
}

@MainActor private final class Page {
    let rig: InkRig, view: NoteDetailView, notebook: NotebookController, companion: CompanionController, window: NSWindow
    let id: String
    init(_ text: String, provider: (any CompanionProvider)? = nil, deadlines: InkDeadlines? = nil) throws {
        rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
        view = NoteDetailView(model: rig.model)
        notebook = NotebookController(model: rig.model, workspace: rig.workspace)
        companion = CompanionController(model: rig.model, workspace: rig.workspace, notebook: notebook, detail: view)
        companion.debugProvider = provider ?? RecordedStreamProvider(passes: [])
        companion.debugInkDeadlines = deadlines
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        id = try rig.workspace.newNote()
        _ = try editAndWait(rig.model, id) { note in
            let sheet = try note.snapshot().sheets[0]
            _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [
                .addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: text,
                         style: TextStyle(size: .medium, colour: .ink))])))
        }
        try rig.model.open(id: id)
        let block = rig.model.drawing!.textBlocks.first { $0.role == .document }!
        view.showDocument(notebook.document(note: id, block: block), title: "Page", opening: true)
        view.resetViewport(); view.noteChanged()
        rig.model.onChange = { [unowned self] in view.noteChanged(); companion.observe() }
        view.layoutSubtreeIfNeeded()
        companion.observe()
        try spinMainLoop("the companion is on", timeout: 10) { companion.engineCount == 1 }
        settle(0.3)
    }
    var editor: MarkdownTextView { view.documentEditor.textView }
    var overlay: CompanionPageOverlay { view.companionPage }
    func settle(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
    }
    func items() throws -> [CompanionItemView] {
        try editAndWait(rig.model, id) { _ in }.companionItems.filter { !$0.tombstone }
    }
    /// A point of the overlay over the character at `offset`.
    func point(_ offset: Int) -> CGPoint {
        let layout = editor.layoutManager!, glyph = layout.glyphIndexForCharacter(at: offset)
        let box = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: editor.textContainer!)
        return overlay.convert(CGPoint(x: box.midX, y: box.midY), from: editor)
    }
}

@MainActor private func passageChecks() throws {
    let text = "The first paragraph is here.\n\nA second one follows it, with more words."
    let page = try Page(text), overlay = page.overlay, ns = text as NSString
    try check(overlay.pill.isHidden && overlay.ring.isHidden, "passage: nothing chosen, nothing offered")
    try check(overlay.pill.words.map { $0.accessibilityLabel() ?? "" } == ["Ask", "Sketch", "Challenge"]
              && overlay.pill.words.allSatisfy { $0.frame.height >= 44 && $0.frame.width >= 44 }, "passage: the pill's three words, each a 44 point target")
    // A text selection.
    page.editor.setSelectedRange(ns.range(of: "second one"))
    try check(!overlay.pill.isHidden, "passage: a selection opens the pill")
    page.editor.setSelectedRange(NSRange(location: 0, length: 0))
    try check(overlay.pill.isHidden, "passage: and the pill goes when the selection does")
    // The gutter ring: the paragraph under the pointer, in the gutter or on its words; not between paragraphs.
    let second = ns.range(of: "A second one follows it, with more words.")
    let on = page.point(second.location + 3), gutter = CGPoint(x: page.point(second.location).x - 30, y: on.y)
    try check(overlay.paragraph(at: on) == second && overlay.paragraph(at: gutter) == second, "passage: the paragraph under the pointer (\(String(describing: overlay.paragraph(at: gutter))))")
    try check(overlay.paragraph(at: CGPoint(x: on.x, y: on.y + 200)) == nil && overlay.paragraph(at: CGPoint(x: -400, y: on.y)) == nil, "passage: none beyond the text")
    overlay.choose(paragraph: second)
    try check(page.editor.selectedRange() == second && !overlay.pill.isHidden, "passage: the ring chooses the whole paragraph and opens the pill")
    // From the keyboard: the paragraph holding the caret.
    page.editor.setSelectedRange(NSRange(location: 4, length: 0))
    page.view.choosePassage()
    try check(page.editor.selectedRange() == ns.range(of: "The first paragraph is here.") && !overlay.pill.isHidden, "passage: the command chooses the caret's paragraph")
    // The AI Lasso: the text inside the loop.
    page.editor.setSelectedRange(NSRange(location: 0, length: 0))
    page.view.toggleAILasso()
    try check(overlay.lassoArmed, "passage: the lasso is out")
    let words = ns.range(of: "second one follows")
    let a = page.point(words.location), b = page.point(NSMaxRange(words) - 1)
    overlay.choose(loop: [CGPoint(x: a.x - 6, y: a.y - 14), CGPoint(x: b.x + 6, y: b.y - 14), CGPoint(x: b.x + 6, y: b.y + 14), CGPoint(x: a.x - 6, y: a.y + 14)])
    try check(page.editor.selectedRange() == words && !overlay.pill.isHidden, "passage: the loop's text is the passage (\(ns.substring(with: page.editor.selectedRange())))")
    overlay.choose(loop: [CGPoint(x: 5, y: 700), CGPoint(x: 60, y: 700), CGPoint(x: 60, y: 760)])
    try check(page.editor.selectedRange() == words, "passage: a loop with no text chooses nothing")
    try check(overlay.leaveLasso() && !overlay.lassoArmed && !overlay.leaveLasso(), "passage: Escape leaves the lasso, once")
    // Reading view offers nothing.
    _ = page.rig.workspace.setReading(page.id, true)
    overlay.refresh()
    try check(overlay.pill.isHidden, "passage: no pill in Reading view")
    page.rig.model.onChange = nil
}

@MainActor private func challengeChecks() throws {
    let text = "Recursion calls itself on a smaller piece.\n\nAfter."
    let page = try Page(text)
    let reply = #"{"type":"reply","threadID":"{{thread}}","text":"What stops the smaller pieces?"}"#
    page.companion.debugScript(reply, chunk: 40, delayMs: 1, askNow: false)
    page.settle(0.3)
    page.editor.setSelectedRange(NSRange(location: 0, length: 9))
    page.companion.challenge()
    try spinMainLoop("the Challenge is answered", timeout: 15) { (try? page.items())?.contains { if case .threadMessage(_, _, .companion, _, _) = $0.body { return true }; return false } == true }
    let items = try page.items()
    guard let thread = items.first(where: CompanionStore.isAsk), let shown = CompanionStore.thread(thread, in: items) else { throw CheckFailure(description: "challenge: no thread") }
    try check(items.contains { if case .threadMessage(thread.id, 0, .you, CompanionStore.challengeQuestion, _) = $0.body { return true }; return false },
              "challenge: its question is the owner's first message")
    try check(items.contains { if case .anchor(.text(_, 0, 9, false)) = $0.body { return true }; return false }, "challenge: it hangs from the chosen passage")
    try check(shown.inMargin && shown.content.messages.map(\.text) == ["What stops the smaller pieces?"], "challenge: the thread is in the margin")
    let wire = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var sent = ""
    Task { await page.companion.debugRecord(at: wire); sent = (try? String(contentsOf: wire, encoding: .utf8)) ?? "-" }
    try spinMainLoop("the request", timeout: 10) { !sent.isEmpty }
    try check(sent.contains(CompanionStore.challengeQuestion + " Ask it on thread_id " + thread.id), "challenge: the request carries the fixed question")
    // The margin lane was out of sight in this window: the view has panned to the card.
    let seen = page.view.visibleCanvasRect, reach = page.view.cardsAcross
    try check(reach != nil && seen.minX <= CGFloat(reach!.lowerBound) && seen.maxX >= CGFloat(reach!.upperBound),
              "challenge: the view pans to the margin card (\(seen.minX)...\(seen.maxX), card \(String(describing: reach)))")
    let input = CompanionRequestBuilder.pass(.challenge, text: text, selection: ByteSpan(start: 0, end: 9), settings: CompanionStore.settings(try editAndWait(page.rig.model, page.id) { _ in }),
                                             reader: Reader.starters[0], threads: [], askThread: "t")
    try check(input.instruction == "Do not explain this. Ask me one short question that tests whether I understand it, using my own words where you can. Ask it on thread_id t, using reply.",
              "challenge: the same words as the phone (\(input.instruction))")
    page.rig.model.onChange = nil
}

@MainActor private func pauseDrawsChecks() throws {
    try check(CompanionRequestBuilder.changedParagraph(from: "One.\n\nTwo.", to: "One.\n\nTwo, more.") == ByteSpan(start: 6, end: 16), "pause: the changed paragraph, whole")
    try check(CompanionRequestBuilder.changedParagraph(from: "One.", to: "One.\n\n") == ByteSpan(start: 0, end: 4), "pause: a new line draws what came before it")
    try check(CompanionRequestBuilder.changedParagraph(from: "One.", to: "One.") == nil, "pause: nothing changed, nothing")

    let page = try Page("The first paragraph.\n\nThe calls form a tree.")
    let gate = #"{"decision":"speak","reason":"a tree","kind":"picture"}"#
    page.companion.debugScript(gate + "\n-----\n" + CannedSketch.item, chunk: 400, delayMs: 1, askNow: false)
    page.companion.debugMode(2)
    page.settle(0.5)
    // The owner adds to the second paragraph, with the caret then left in the first.
    page.editor.setSelectedRange(NSRange(location: page.editor.string.utf16.count, length: 0))
    page.editor.insertText(" Each call makes two.", replacementRange: page.editor.selectedRange())
    page.editor.setSelectedRange(NSRange(location: 2, length: 0))
    try spinMainLoop("the pause draws and the sketch is stored", timeout: 30) {
        (try? page.items())?.contains { if case .sketch = $0.body { return true }; return false } == true
    }
    let items = try page.items()
    let start = UInt32("The first paragraph.\n\n".utf8.count), end = UInt32(page.editor.string.utf8.count)
    try check(items.contains { if case .anchor(.text(_, start, end, false)) = $0.body { return true }; return false }, "pause: the drawing hangs under the paragraph that changed")
    try check(!items.contains { if case .marginNote = $0.body { return true }; return false }, "pause: a drawing, with no words beside it")
    page.rig.model.onChange = nil
}

/// Made-up writing: two "words" on one line, each a couple of short strokes, as the owner's.
@MainActor private func write(_ page: Page) throws {
    let sheet = page.rig.model.drawing!.sheetId!
    _ = try editAndWait(page.rig.model, page.id) { note in
        let created = try note.snapshot().sheets[0].creationOperationId
        let strokes: [MarkMutation] = try [(300, 900), (340, 900), (760, 900), (800, 900)].map { x, y in
            let samples = try encodeSamples(channels: SampleChannels(x: [Float(x), Float(x + 30), Float(x + 30)], y: [Float(y), Float(y), Float(y + 60)],
                                                                     pressure: [0.5, 0.5, 0.5], elapsedMs: [0, 8, 16], tilt: nil, orientation: nil))
            return .addStroke(markId: newId(), sheetId: sheet, samples: samples, brush: Brush(family: .pen, size: .medium, colour: .ink))
        }
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [created], body: .marks(mutations: strokes)))
    }
    page.rig.model.reloadInPlace(id: page.id)
    try spinMainLoop("the writing is on show", timeout: 10) { page.rig.model.drawing?.strokes.count == 4 }
    page.view.noteChanged()
    page.settle(0.3)
}

@MainActor private func handwritingChecks() throws {
    try check(Handwriting.blocks([CGRect(x: 0, y: 0, width: 10, height: 60), CGRect(x: 0, y: 120, width: 10, height: 60), CGRect(x: 0, y: 400, width: 10, height: 60)]).count == 2,
              "handwriting: lines close together are one block")
    let page = try Page("Solve it.")
    try write(page)
    let overlay = page.overlay
    func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { overlay.toView(CGRect(x: x, y: y, width: 1, height: 1)).origin }
    // The ring beside a block of handwriting.
    overlay.pointer(at: at(250, 930))
    try check(!overlay.ring.isHidden && overlay.ring.frame.maxX <= at(300, 930).x, "handwriting: the ring shows beside the writing (\(overlay.ring.frame))")
    _ = overlay.ring.accessibilityPerformPress()
    try check(overlay.ink?.text == nil && overlay.ink!.box.minX < 305 && overlay.ink!.box.maxX > 825, "handwriting: it chooses the whole block")
    try check(!overlay.pill.isHidden && !overlay.pill.offersChallenge && overlay.pill.words[2].isHidden, "handwriting: Ask and Sketch, with no Challenge")
    try check(overlay.leaveLasso() && overlay.ink == nil && overlay.pill.isHidden, "handwriting: Escape puts the choice and the pill away")
    // The AI Lasso round the second word only.
    page.view.toggleAILasso()
    overlay.choose(loop: [at(720, 860), at(880, 860), at(880, 1000), at(720, 1000)])
    try check(overlay.ink.map { $0.box.minX > 700 && $0.text == nil } == true, "handwriting: the loop takes the strokes inside it (\(String(describing: overlay.ink)))")
    // Both words, then a canned item of marks: the crop and clusters made ahead, the marks stored pinned to the canvas.
    overlay.choose(loop: [at(260, 860), at(880, 860), at(880, 1000), at(260, 1000)])
    page.settle(0.5)
    let owners = Set(page.rig.model.drawing!.strokes.compactMap(\.markId))
    page.companion.sketch(source: CannedSketchSource(CannedSketch.marks, chunk: 200, delayMs: 1))
    try spinMainLoop("the marks are stored", timeout: 30) { (try? page.items())?.contains { if case .sketch = $0.body { return true }; return false } == true }
    page.settle(1)
    let snapshot = try editAndWait(page.rig.model, page.id) { _ in }, items = snapshot.companionItems.filter { !$0.tombstone }
    guard let sketch = items.first(where: { if case .sketch = $0.body { return true }; return false }), case .sketch(let anchorID, _, _, _, _, _, let clusters, _, _, _, _, _) = sketch.body,
          let anchor = items.first(where: { $0.id == anchorID }), case .anchor(.canvas(_, let x, let y, let w, _)) = anchor.body else { throw CheckFailure(description: "handwriting: no pinned sketch") }
    try check(sketchPinned(body: sketch.body) && !clusters.isEmpty, "handwriting: the record says it is pinned with its clusters")
    try check(x < 305 && x + w > 825 && y < 905, "handwriting: it hangs from the chosen place (\(x), \(y), \(w))")
    try check(page.rig.model.drawing?.sketches[sketch.id]?.strokes.isEmpty == false, "handwriting: synthesized marks are cached on the drawing")
    try check(snapshot.strokes.filter { !$0.tombstone }.count == 4 && Set(snapshot.strokes.map(\.id)) == owners, "handwriting: s.strokes stays strictly owner ink")
    try check(page.view.documentEditor.imageGaps.isEmpty, "handwriting: no room is kept under a paragraph")
    page.companion.removeSketch(sketch.id)
    try spinMainLoop("removed", timeout: 10) { (try? page.items())?.contains { if case .sketch = $0.body { return true }; return false } == false }

    // The engine's way: the tagged picture and the cluster line go out, and a stroke erased meanwhile would store nothing.
    page.settle(1)
    page.companion.debugScript(CannedSketch.marks, chunk: 400, delayMs: 1, askNow: false)
    page.settle(0.3)
    overlay.choose(loop: [at(260, 860), at(880, 860), at(880, 1000), at(260, 1000)])
    page.settle(0.3)
    page.companion.sketch()
    try spinMainLoop("the engine's marks are stored", timeout: 30) { (try? page.items())?.contains { if case .sketch = $0.body { return true }; return false } == true }
    let wire = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var sent = ""
    Task { await page.companion.debugRecord(at: wire); sent = (try? String(contentsOf: wire, encoding: .utf8)) ?? "-" }
    try spinMainLoop("the request", timeout: 10) { !sent.isEmpty }
    try check(sent.contains("Tagged clusters: m1, m2") && !sent.contains("Solve it."), "handwriting: the cluster line goes out, the note's text does not")
    page.rig.model.onChange = nil
}

/// A9: a table, a sequence, a plot and a freehand drawing play, store, replay and remove as a graph does.
@MainActor private func frameChecks() throws {
    let page = try Page("A passage to draw.")
    for (name, item) in [("table", CannedSketch.table), ("sequence", CannedSketch.sequence), ("axes", CannedSketch.axes), ("freehand", CannedSketch.freehand)] {
        func stored() -> CompanionItemView? { (try? page.items())?.first { if case .sketch = $0.body { return true }; return false } }
        page.editor.setSelectedRange(NSRange(location: 0, length: 9))
        page.companion.sketch(source: CannedSketchSource(item, chunk: 300, delayMs: 1))
        try spinMainLoop("\(name) is stored", timeout: 60) { stored() != nil }
        let sketch = stored()!
        try check(!sketchPinned(body: sketch.body), "frames: \(name) follows its paragraph")
        let replay = SketchReplay.strokes(sketch.body, at: .zero)
        let cachedCount = page.rig.model.drawing?.sketches[sketch.id]?.strokes.count ?? 0
        try check(!replay.isEmpty && replay.count == cachedCount, "frames: \(name) replays every synthesized stroke (\(replay.count))")
        try spinMainLoop("\(name) has played", timeout: 60) { !page.view.sketchPen.active }
        page.companion.removeSketch(sketch.id)
        try spinMainLoop("\(name) is removed", timeout: 10) { stored() == nil }
        page.settle(0.5)
    }
    page.rig.model.onChange = nil
}

/// A request that is made again after three strokes: what it gave goes, nothing is stored, and the next attempt stores one sketch.
@MainActor private func restartChecks() throws {
    let page = try Page("A passage to draw.")
    page.editor.setSelectedRange(NSRange(location: 0, length: 9))
    func sketches() -> [CompanionItemView] { (try? page.items())?.filter { if case .sketch = $0.body { return true }; return false } ?? [] }
    final class Watched: SketchSource {
        let canned = CannedSketchSource(CannedSketch.freehand, chunk: 200, delayMs: 5, restartAfter: 3)
        var before = 0, restarts = 0
        var after: () -> Void = {}
        func run(_ stage: SketchStage, deliver: @escaping @MainActor ([SketchEvent]) -> Void, restart: @escaping @MainActor () -> Void) async {
            await canned.run(stage, deliver: deliver) {
                self.before = stage.strokes.count
                restart()
                self.restarts += 1
                self.after()
            }
        }
    }
    let source = Watched()
    var left = -1, wet = -1, stored = -1, kept = false
    source.after = {
        left = page.companion.sketchStrokeCount; wet = page.view.sketchPen.wetStrokes.count
        stored = sketches().count; kept = page.view.pendingSketch != nil && page.view.pendingSketch?.caption == ""
    }
    page.companion.sketch(source: source)
    try spinMainLoop("the second attempt is stored", timeout: 60) { !sketches().isEmpty }
    try check(source.restarts == 1 && source.before >= 3, "restart: it came after three strokes (\(source.before))")
    try check(left == 0 && wet == 0 && stored == 0, "restart: every staged and wet stroke goes and nothing is stored (\(left), \(wet), \(stored))")
    try check(kept, "restart: the room stays reserved, without a caption")
    let fresh = try SketchStage(request: SketchRequest(seed: 1, anchorId: "a", columnX: 100, columnWidth: 1600, anchorY: 300, obstacles: [], style: .boxed))
    _ = fresh.feed(Data(CannedSketch.freehand.utf8)); _ = fresh.finish()
    try check(sketches().count == 1 && SketchReplay.strokes(sketches()[0].body, at: .zero).count == fresh.strokes.count, "restart: one sketch, each stroke once")
    page.rig.model.onChange = nil
}

/// The owner's words and the note's title reach the request, and a live sketch leaves one pen line in the trace.
@MainActor private func instructionChecks() throws {
    let page = try Page("A passage to draw.")
    page.editor.setSelectedRange(NSRange(location: 0, length: 9))
    let lines = WorkerBox<[String]>([])
    page.companion.penTrace = TraceSink { line in lines.set(lines.get() + [line]) }
    page.companion.debugScript(CannedSketch.item, chunk: 400, delayMs: 1, askNow: false)
    page.settle(0.3)
    let title = try editAndWait(page.rig.model, page.id) { _ in }.title
    try check(!title.isEmpty, "instruction: the note has a title")
    page.companion.sketch(instructed: "  ", over: nil)
    page.companion.sketch(instructed: nil, over: nil)
    page.settle(0.3)
    try check(!page.view.sketchPen.active && !page.companion.passInFlight, "instruction: nothing typed, or Cancel, does nothing")
    page.companion.sketch(instructed: " a side view of the ramp ", over: nil)
    try spinMainLoop("the sketch is stored", timeout: 30) { (try? page.items())?.contains { if case .sketch = $0.body { return true }; return false } == true }
    let wire = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var sent = ""
    Task { await page.companion.debugRecord(at: wire); sent = (try? String(contentsOf: wire, encoding: .utf8)) ?? "-" }
    try spinMainLoop("the request", timeout: 10) { !sent.isEmpty }
    try check(sent.contains("a side view of the ramp"), "instruction: the owner's words are in the request (\(sent))")
    try check(sent.contains(title), "instruction: and the note's title (\(title))")
    if !AppPreferences.shared.reducedMotion {
        try spinMainLoop("the pen's line", timeout: 10) { !lines.get().isEmpty }
        try check(lines.get().count == 1 && lines.get()[0].contains("\"pen_done\"") && lines.get()[0].contains("\"ink_done\""), "trace: one line when the pen is done (\(lines.get()))")
    }
    page.rig.model.onChange = nil
}

/// Typed words are never dropped silently: a read-along pass is cancelled for them; an ask or a sketch is left to finish, and it is said.
@MainActor private func busyInstructionChecks() throws {
    let page = try Page("The calls form a tree.")
    func stored() -> Int { (try? page.items())?.filter { if case .sketch = $0.body { return true }; return false }.count ?? 0 }
    // A read-along pass, slow enough to be in flight when the sheet is answered.
    page.companion.debugScript(#"{"decision":"quiet","reason":"r","kind":"none"}"# + "\n-----\n" + CannedSketch.item, chunk: 400, delayMs: 1500, askNow: false)
    page.companion.debugMode(2)
    page.settle(0.5)
    page.editor.setSelectedRange(NSRange(location: page.editor.string.utf16.count, length: 0))
    page.editor.insertText(" Each call makes two.", replacementRange: page.editor.selectedRange())
    try spinMainLoop("the read-along pass starts", timeout: 15) { page.companion.passInFlight }
    // Long enough for its gate to have been asked: the sketch then takes the provider's next answer.
    page.settle(0.5)
    try check(page.companion.passInFlight, "busy: the read-along pass is still going")
    page.editor.setSelectedRange(NSRange(location: 0, length: 9))
    page.companion.sketch(instructed: "a side view of the ramp", over: nil)
    try spinMainLoop("the typed sketch replaces the read-along pass", timeout: 30) { stored() == 1 }
    let wire = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var sent = ""
    Task { await page.companion.debugRecord(at: wire); sent = (try? String(contentsOf: wire, encoding: .utf8)) ?? "-" }
    try spinMainLoop("the request", timeout: 10) { !sent.isEmpty }
    try check(sent.contains("a side view of the ramp"), "busy: the words are in the request that drew")
    try spinMainLoop("the pen is done", timeout: 30) { !page.view.sketchPen.active && !page.companion.passInFlight }

    // An ask in flight: it goes on, and the status says why nothing was sketched.
    page.companion.debugMode(1)
    page.companion.debugScript(#"{"type":"reply","threadID":"{{thread}}","text":"Late."}"#, chunk: 4, delayMs: 800, askNow: false)
    page.settle(0.3)
    page.editor.setSelectedRange(NSRange(location: 0, length: 9))
    page.companion.ask()
    try spinMainLoop("the ask is being answered", timeout: 10) { page.companion.passInFlight }
    page.companion.sketch(instructed: "a side view", over: nil, source: CannedSketchSource(CannedSketch.item, chunk: 400, delayMs: 1))
    try check(page.companion.status == "The companion is still answering" && page.companion.passInFlight && stored() == 1, "busy: an ask is left alone (\(page.companion.status))")
    page.companion.stopWriting()
    try spinMainLoop("the ask is stopped", timeout: 10) { !page.companion.passInFlight && !page.view.sketchPen.active }

    // Another sketch: the same, and the first one finishes.
    page.editor.setSelectedRange(NSRange(location: 0, length: 9))
    page.companion.sketch(source: CannedSketchSource(CannedSketch.freehand, chunk: 100, delayMs: 20))
    try spinMainLoop("the first sketch is drawing", timeout: 10) { page.companion.sketchStrokeCount > 0 }
    page.companion.sketch(instructed: "a side view", over: nil, source: CannedSketchSource(CannedSketch.item, chunk: 400, delayMs: 1))
    try check(page.companion.status == "The companion is still answering", "busy: another sketch is left alone (\(page.companion.status))")
    try spinMainLoop("the first sketch is stored", timeout: 60) { stored() == 2 && !page.view.sketchPen.active }
    page.settle(0.5)
    try check(stored() == 2, "busy: and only it was drawn")
    page.rig.model.onChange = nil
}

/// An ask or Challenge that fails or is stopped before an answer leaves nothing in the note.
@MainActor private func unansweredChecks() throws {
    let page = try Page("Recursion calls itself on a smaller piece.")
    func challenge() { page.editor.setSelectedRange(NSRange(location: 0, length: 9)); page.companion.challenge() }
    func left() -> Int { (try? page.items())?.count ?? -1 }
    // Failing: the provider has nothing to give.
    challenge()
    page.settle(1.5)
    try check(!page.companion.passInFlight && left() == 0, "unanswered: a failed Challenge leaves nothing (\(left()))")
    // Stopped while it waits.
    page.companion.debugScript(#"{"type":"reply","threadID":"{{thread}}","text":"Late."}"#, chunk: 4, delayMs: 800, askNow: false)
    page.settle(0.3)
    challenge()
    try spinMainLoop("the question is stored and being answered", timeout: 10) { page.companion.passInFlight && left() == 3 }
    page.companion.stopWriting()
    try spinMainLoop("a stopped Challenge is taken out", timeout: 10) { left() == 0 }
    page.rig.model.onChange = nil
}

/// Only the strokes a loop took are tagged and sent; a mouse move only looks the blocks up; the crop waits for no note read.
@MainActor private func chosenStrokeChecks() throws {
    let page = try Page("Solve it.")
    try write(page)
    let overlay = page.overlay
    func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { overlay.toView(CGRect(x: x, y: y, width: 1, height: 1)).origin }
    let strokes = overlay.strokes
    var walks = 0
    overlay.strokes = { walks += 1; return strokes() }
    overlay.pointer(at: at(2000, 1500)); overlay.pointer(at: at(2000, 1600)); overlay.pointer(at: at(250, 930))
    try check(walks == 1, "chosen: the blocks are worked out once, not at each move (\(walks))")
    page.view.noteChanged()
    overlay.pointer(at: at(2000, 1500))
    try check(walks == 2, "chosen: and again after the strokes change (\(walks))")
    // A loop with a notch round the third stroke: inside the choice's box, outside the loop.
    let third = strokes().first { abs($0.box.minX - 760) < 10 }!
    overlay.choose(loop: [at(260, 860), at(880, 860), at(880, 1000), at(796, 1000), at(796, 880), at(745, 880), at(745, 1000), at(260, 1000)])
    guard let choice = overlay.ink else { throw CheckFailure(description: "chosen: nothing chosen") }
    try check(choice.strokes.count == 3 && !choice.strokes.contains(third.id) && choice.box.contains(third.box), "chosen: the loop's strokes, not its box's")
    // With the library's worker held, as by a pad stroke's commit ahead of it, the crop is still made.
    let gate = DispatchSemaphore(value: 0)
    page.rig.model.worker.async { gate.wait() }
    defer { gate.signal() }
    var crop: TaggedCrop?, made = false
    Task { crop = await page.companion.debugCrop(choice); made = true }
    try spinMainLoop("the crop is made with the worker busy", timeout: 10) { made }
    try check(crop.map { !$0.clusters.flatMap(\.strokes).contains(third.id) && Set($0.clusters.flatMap(\.strokes)) == choice.strokes } == true, "chosen: only they are tagged")
    try check(crop?.obstacles.contains { abs(CGFloat($0.x) - third.box.minX) < 1 } == true, "chosen: the other stroke is only something to keep off")
    page.rig.model.onChange = nil
}

// MARK: The plan strip (sketch-wait v1)

/// A canned source that says when each batch of the item has been handed over, and when it started over.
@MainActor private final class Told: SketchSource {
    let canned: CannedSketchSource
    var told: () -> Void = {}, restarted: () -> Void = {}
    init(_ item: String, chunk: Int = 24, delayMs: Int = 10, restartAfter: Int? = nil) {
        canned = CannedSketchSource(item, chunk: chunk, delayMs: delayMs, restartAfter: restartAfter)
    }
    func run(_ stage: SketchStage, deliver: @escaping @MainActor ([SketchEvent]) -> Void, restart: @escaping @MainActor () -> Void) async {
        told()
        await canned.run(stage, deliver: { deliver($0); self.told() }, restart: { restart(); self.restarted() })
    }
}

extension Page {
    var strip: SketchStrip { overlay.strip }
    var shown: Bool { !strip.isHidden }
    /// Nothing of a sketch is on screen.
    var bare: Bool { strip.isHidden && overlay.underline.isHidden && view.sketchWait == nil }
    func sketched() -> Int { (try? items())?.filter { if case .sketch = $0.body { return true }; return false }.count ?? 0 }
    /// Nothing drawn, nothing kept, nothing stored.
    func gone(_ what: String) throws {
        settle(0.8)
        try check(bare && view.sketchPen.wetStrokes.isEmpty && !view.sketchPen.active && view.pendingSketch == nil
                  && view.documentEditor.imageGaps.isEmpty && !companion.passInFlight && sketched() == 0,
                  "\(what): strip \(!bare), wet \(view.sketchPen.wetStrokes.count), pen \(view.sketchPen.active), gaps \(view.documentEditor.imageGaps), stored \(sketched())")
    }
    func select() { editor.setSelectedRange(NSRange(location: 0, length: 9)) }
    func press(_ label: String) throws {
        guard let button = strip.buttons.first(where: { $0.title == label }) else { throw CheckFailure(description: "no \(label) on the strip") }
        button.performClick(nil)
    }
    /// Return or Escape in the redirect's field, with `text` typed.
    func key(_ command: Selector, typing text: String = "") {
        strip.redirectField.stringValue = text
        _ = strip.control(strip.redirectField, textView: NSTextView(), doCommandBy: command)
    }
}

private let still = "Still waiting — trying a backup request…", stalled = "First try stalled — restarting…"

@MainActor private func moving(_ body: () throws -> Void) throws {
    let motion = AppPreferences.shared.values.reduceMotion, system = AppPreferences.shared.systemReducedMotion
    AppPreferences.shared.systemReducedMotion = { false }
    try AppPreferences.shared.update { $0.reduceMotion = false }
    defer {
        AppPreferences.shared.systemReducedMotion = system
        try? AppPreferences.shared.update { $0.reduceMotion = motion }
    }
    try body()
}

@MainActor private func waitStripChecks() throws {
    try moving {
        let page = try Page("A passage to draw.\n\nThe paragraph after it.")
        page.select()
        let source = Told(CannedSketch.item)
        var seen: [(message: String, parts: [String], strokes: Int)] = [], notes: [String] = [], captions = Set<String>()
        var under = CGRect.null, below = false, offered: [String] = []
        source.told = {
            if page.shown {
                seen.append((page.strip.shownMessage, page.strip.shownParts, page.companion.sketchStrokeCount))
                notes += page.strip.shownNote.map { [$0] } ?? []
                if seen.count == 1 {
                    under = page.overlay.underline.lineShown
                    offered = page.strip.buttons.map(\.title)
                    let passage = page.overlay.convert(CGPoint(x: 0, y: page.editor.textContainerOrigin.y), from: page.editor)
                    below = page.strip.frame.minY > passage.y && !page.view.documentEditor.imageGaps.isEmpty
                }
            }
            if let caption = page.view.pendingSketch?.caption, !caption.isEmpty { captions.insert(caption) }
        }
        page.companion.sketch(source: source)
        try spinMainLoop("the sketch is stored", timeout: 60) {
            if let caption = page.view.pendingSketch?.caption, !caption.isEmpty { captions.insert(caption) }
            return page.sketched() == 1 && !page.view.sketchPen.active
        }
        page.settle(0.5)
        try check(seen.first?.message == "Reading passage…" && seen.first?.strokes == 0, "strip: it reads the passage first (\(seen.first?.message ?? "-"))")
        try check(!under.isNull && under.width > 50 && below && offered == ["Stop", "Change…"], "strip: underline, room under the passage, Stop and Change… at once (\(under), \(below), \(offered))")
        let names: [String] = ["f(3)", "f(2)", "f(1)", "f(1)", "f(0)"]
        let counts: [Int] = seen.map { $0.parts.count }
        let prefixes = seen.allSatisfy { $0.parts == Array(names.prefix($0.parts.count)) }
        try check(prefixes, "strip: names only as the model gave them")
        try check(counts == counts.sorted() && Set(counts).count > 2, "strip: the names arrive in order (\(counts))")
        guard let whole = seen.first(where: { $0.parts.count == names.count }) else { throw CheckFailure(description: "strip: not every name came") }
        try check(whole.message == "Tree" && whole.strokes == 0, "strip: label and every name before the first stroke (\(whole.message), \(whole.strokes))")
        try check(notes.isEmpty && !seen.contains { $0.message == still }, "strip: no backup is spoken of without one")
        let diagram: SketchPace = SketchPen.pace("graph")
        try check(diagram.byStep && !captions.isEmpty, "strip: a diagram plays with its captions (\(captions))")
        try check(page.bare, "strip: it goes once the sketch is stored")
        // A drawing of a thing: its own pace and no step captions while it draws.
        page.select()
        captions = []; seen = []
        source.told = {
            if page.shown { seen.append((page.strip.shownMessage, page.strip.shownParts, 0)) }
            if let caption = page.view.pendingSketch?.caption, !caption.isEmpty { captions.insert(caption) }
        }
        let drawing = Told(CannedSketch.freehand, chunk: 100, delayMs: 5)
        drawing.told = source.told
        var pace: SketchPace?
        page.companion.sketch(source: drawing)
        try spinMainLoop("the drawing is stored", timeout: 60) {
            if page.view.sketchPen.active { pace = page.view.sketchPen.pace; source.told() }
            return page.sketched() == 2 && !page.view.sketchPen.active
        }
        try check(seen.contains { $0.message == "Freehand sketch" && $0.parts.first == "head and body" }, "strip: a drawing is named")
        try check(pace?.byStep == false && pace?.pens == SketchPen.pace("freehand").pens && captions.isEmpty, "strip: several pens, no captions (\(String(describing: pace)), \(captions))")
        page.rig.model.onChange = nil
    }
}

@MainActor private func waitRestartChecks() throws {
    try moving {
        for after in [3, 0] {
            let page = try Page("A passage to draw.")
            page.select()
            let source = Told(CannedSketch.freehand, chunk: after == 0 ? 8 : 100, delayMs: 5, restartAfter: after)
            var said: (message: String, parts: [String], strokes: Int, wet: Int)?, again = false
            source.restarted = { said = (page.strip.shownMessage, page.strip.shownParts, page.companion.sketchStrokeCount, page.view.sketchPen.wetStrokes.count) }
            source.told = { if said != nil, page.strip.shownMessage == "Freehand sketch", !page.strip.shownParts.isEmpty { again = true } }
            page.companion.sketch(source: source)
            try spinMainLoop("the second attempt is stored", timeout: 60) { page.sketched() == 1 && !page.view.sketchPen.active }
            try check(said?.message == stalled && said?.parts == [] && said?.strokes == 0 && said?.wet == 0, "restart after \(after): the stall is said and all of it goes (\(String(describing: said)))")
            try check(again && page.bare, "restart after \(after): then the new header")
            page.rig.model.onChange = nil
        }
    }
}

/// A script whose answer is a sketch brief and a reply, then the ink item.
private let briefed = [#"{"type":"sketch","about":"How the calls branch.","frame":"graph"}"#,
                       #"{"type":"reply","threadID":"{{thread}}","text":"Each call makes two more."}"#,
                       "-----", CannedSketch.item].joined(separator: "\n")

@MainActor private func waitAskChecks() throws {
    try moving {
        let page = try Page("The calls form a tree.")
        @MainActor func words() -> Bool { (try? page.items())?.contains { if case .threadMessage(_, _, .companion, "Each call makes two more.", _) = $0.body { return true }; return false } == true }
        @MainActor func ask(delayMs: Int) throws {
            page.companion.debugScript(briefed, chunk: 40, delayMs: delayMs, askNow: false)
            page.settle(0.3)
            page.select()
            page.companion.ask()
        }
        // The brief and the underline are up before any ink event.
        try ask(delayMs: 250)
        try spinMainLoop("the brief", timeout: 20) { page.shown }
        try check(page.strip.shownMessage == "How the calls branch." && !page.overlay.underline.isHidden && page.strip.shownParts.isEmpty
                  && page.companion.sketchStrokeCount == 0 && !page.view.sketchPen.active, "ask: the brief before any ink (\(page.strip.shownMessage))")
        // A backup request is said beside the brief.
        page.companion.debugDeliver(.ink(item: 0, event: InkEvent(.hedging)))
        try check(page.strip.shownMessage == "How the calls branch." && page.strip.shownNote == still, "ask: hedging beside the brief (\(String(describing: page.strip.shownNote)))")
        page.companion.debugDeliver(.ink(item: 0, event: InkEvent(.restart)))
        try check(page.strip.shownMessage == stalled && page.strip.shownNote == nil, "ask: a restart before anything was shown")
        try spinMainLoop("the answer and its drawing are stored", timeout: 60) { words() && page.sketched() == 1 && !page.view.sketchPen.active }
        try check(page.bare, "ask: the strip goes once stored")

        // A brief whose drawing never comes.
        let fourth = try Page("The calls form a tree.")
        fourth.companion.debugScript(#"{"type":"reply","threadID":"{{thread}}","text":"Just words."}"#, chunk: 8, delayMs: 200, askNow: false)
        fourth.settle(0.3); fourth.select(); fourth.companion.ask()
        try spinMainLoop("the ask", timeout: 10) { fourth.companion.passInFlight }
        fourth.companion.debugDeliver(.sketchBrief(about: "A tree.", frame: "graph"))
        try check(fourth.shown && fourth.strip.shownMessage == "A tree.", "brief: it shows")
        try spinMainLoop("the pass ends", timeout: 30) { !fourth.companion.passInFlight }
        fourth.settle(0.5)
        try check(fourth.bare && fourth.sketched() == 0, "brief: and goes when no drawing comes")
        for page in [page, fourth] { page.rig.model.onChange = nil }
    }
}

@MainActor private func waitStopChecks() throws {
    try moving {
        let page = try Page("A passage to draw.")
        page.select()
        page.companion.sketch(source: CannedSketchSource(CannedSketch.freehand, chunk: 40, delayMs: 100))
        try spinMainLoop("waiting", timeout: 10) { page.shown }
        try check(page.companion.sketchStrokeCount == 0, "stop: mid-wait")
        try page.press("Stop")
        try page.gone("stop mid-wait")
        page.select()
        page.companion.sketch(source: CannedSketchSource(CannedSketch.freehand, chunk: 100, delayMs: 20))
        try spinMainLoop("drawing", timeout: 20) { !page.view.sketchPen.wetStrokes.isEmpty }
        try page.press("Stop")
        try page.gone("stop mid-draw")
        // The engine's pass goes with it.
        page.companion.debugScript(CannedSketch.item, chunk: 40, delayMs: 300, askNow: false)
        page.settle(0.3); page.select()
        page.companion.sketch()
        try spinMainLoop("the engine is asked", timeout: 10) { page.shown && page.companion.passInFlight }
        page.companion.debugDeliver(.ink(item: 0, event: InkEvent(.hedging)))
        try check(page.strip.shownMessage == still && page.strip.shownNote == nil, "stop: hedging said alone without a brief (\(page.strip.shownMessage))")
        try page.press("Stop")
        try page.gone("stop on the engine's pass")
        page.rig.model.onChange = nil
    }
}

@MainActor private func waitChangeChecks() throws {
    try moving {
        let page = try Page("A passage to draw.")
        // Mid-wait: the item arrives whole behind the open field; nothing is drawn or stored until Escape.
        page.select()
        page.companion.sketch(source: CannedSketchSource(CannedSketch.item, chunk: 100, delayMs: 20))
        try spinMainLoop("waiting", timeout: 10) { page.shown }
        try page.press("Change…")
        try check(page.strip.redirecting && page.strip.shownMessage == "Held while you type a redirect", "change: the field opens (\(page.strip.shownMessage))")
        page.settle(2)
        try check(page.companion.sketchStrokeCount > 0 && page.view.sketchPen.wetStrokes.isEmpty && page.sketched() == 0 && page.view.pendingSketch == nil,
                  "change: what arrives is held (\(page.companion.sketchStrokeCount), \(page.view.sketchPen.wetStrokes.count), \(page.sketched()))")
        page.key(#selector(NSResponder.cancelOperation(_:)))
        try check(!page.strip.redirecting, "change: Escape closes the field")
        try spinMainLoop("and it completes", timeout: 60) { page.sketched() == 1 && !page.view.sketchPen.active }
        try check(page.bare, "change: strip gone once stored")
        // Return with nothing typed carries on too.
        page.select()
        page.companion.sketch(source: CannedSketchSource(CannedSketch.item, chunk: 300, delayMs: 5))
        try spinMainLoop("waiting", timeout: 10) { page.shown }
        try page.press("Change…")
        page.key(#selector(NSResponder.insertNewline(_:)), typing: "  ")
        try spinMainLoop("it completes", timeout: 60) { page.sketched() == 2 && !page.view.sketchPen.active }
        // Mid-draw: the pen stands still, and the typed words clear every stroke and start again.
        page.select()
        page.companion.sketch(source: CannedSketchSource(CannedSketch.freehand, chunk: 200, delayMs: 20))
        try spinMainLoop("drawing", timeout: 20) { !page.view.sketchPen.wetStrokes.isEmpty }
        try page.press("Change…")
        let wet = page.view.sketchPen.wetStrokes.count
        page.settle(1)
        try check(page.view.sketchPen.wetStrokes.count == wet, "change: no stroke starts while the field is open (\(wet) -> \(page.view.sketchPen.wetStrokes.count))")
        page.key(#selector(NSResponder.insertNewline(_:)), typing: " a side view ")
        try check(page.companion.sketchInstruction == "a side view" && page.companion.sketchStrokeCount == 0 && page.view.sketchPen.wetStrokes.isEmpty
                  && page.strip.shownMessage == "Reading passage…" && !page.strip.redirecting, "change: a new run from nothing (\(page.strip.shownMessage))")
        try spinMainLoop("the new one is stored", timeout: 60) { page.sketched() == 3 && !page.view.sketchPen.active }
        // The engine's way: the words are in the request.
        page.companion.debugScript([CannedSketch.item, CannedSketch.item].joined(separator: "\n-----\n"), chunk: 40, delayMs: 100, askNow: false)
        page.settle(0.3); page.select()
        page.companion.sketch()
        try spinMainLoop("the engine is asked", timeout: 10) { page.shown && page.companion.passInFlight }
        try page.press("Change…")
        // Long enough for the first request to have taken the first answer.
        page.settle(0.3)
        page.key(#selector(NSResponder.insertNewline(_:)), typing: "a sequence diagram")
        try spinMainLoop("the redirected sketch is stored", timeout: 60) { page.sketched() == 4 && !page.view.sketchPen.active }
        let wire = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var sent = ""
        Task { await page.companion.debugRecord(at: wire); sent = (try? String(contentsOf: wire, encoding: .utf8)) ?? "-" }
        try spinMainLoop("the request", timeout: 10) { !sent.isEmpty }
        try check(sent.contains("a sequence diagram"), "change: the typed words are the instruction sent")
        page.rig.model.onChange = nil
    }
}

/// A side-by-side or serial route written per request: what each one says and after how long. An ink stream that is left silent
/// counts when its reader ends it.
private final class Scripted: CompanionProvider, @unchecked Sendable {
    typealias Say = [(after: Double, text: String)]
    let supportsConcurrentStreams: Bool
    private let script: @Sendable (StreamRequest, Int) -> Say
    private let lock = NSLock()
    private var made: [String: Int] = [:], ended = 0
    var inks: Int { lock.withLock { made["ink"] ?? 0 } }
    var cancelledInks: Int { lock.withLock { ended } }
    init(sideBySide: Bool, _ script: @escaping @Sendable (StreamRequest, Int) -> Say) { supportsConcurrentStreams = sideBySide; self.script = script }
    func signInState() async -> String { "" }
    func models() async throws -> [ProviderModel] { [] }
    func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        let kind = "\(request.purpose)", ink = kind == "ink"
        let number = lock.withLock { () -> Int in made[kind, default: 0] += 1; return made[kind]! - 1 }
        let say = script(request, number)
        return AsyncThrowingStream { continuation in
            let task = Task {
                for line in say {
                    try await Task.sleep(nanoseconds: UInt64(line.after * 1e9))
                    continuation.yield(.text(line.text))
                }
                continuation.finish()
            }
            continuation.onTermination = { [weak self] reason in
                task.cancel()
                if ink, case .cancelled = reason { self?.lock.withLock { self?.ended += 1 } }
            }
        }
    }
}

/// The thread an ask's request names.
private func thread(of request: StreamRequest) -> String {
    let all = String(describing: request)
    guard let found = all.range(of: #"(?<=Asked directly in thread )[^:]+"#, options: .regularExpression) else { return "" }
    return String(all[found])
}

/// A brief, three replies and a side note, a second apart; the first drawing asked for never says anything.
private func longAnswer() -> Scripted {
    Scripted(sideBySide: true) { request, number in
        if "\(request.purpose)" == "ink" { return number == 0 ? [(30, " ")] : [(0.05, CannedSketch.item)] }
        let id = thread(of: request)
        let replies = ["One.", "Two.", "Three."].map { (after: 1.0, text: #"{"type":"reply","threadID":"\#(id)","text":"\#($0)"}"# + "\n") }
        return [(0.1, #"{"type":"sketch","about":"How the calls branch.","frame":"graph"}"# + "\n")] + replies
            + [(0.3, #"{"type":"margin","quote":"tree","kind":"explanation","text":"Aside."}"# + "\n")]
    }
}

extension Page {
    /// What an ask left in the note: the question, the companion's replies in order, and the side notes.
    func answer() -> (asked: Int, replies: [String], notes: Int) {
        var asked = 0, replies: [(UInt32, String)] = [], notes = 0
        for item in (try? items()) ?? [] {
            switch item.body {
            case .threadMessage(_, _, .you, _, _): asked += 1
            case .threadMessage(_, let order, .companion, let text, _): replies.append((order, text))
            case .marginNote(_, _, "Aside.", _, _, _): notes += 1
            default: break
            }
        }
        return (asked, replies.sorted { $0.0 < $1.0 }.map(\.1), notes)
    }
}

/// Stop and Change… take only the drawing: an ask's answer is written to its end.
@MainActor private func waitAskStopChecks() throws {
    try moving {
        for (change, afterFirst) in [(false, false), (false, true), (true, false), (true, true)] {
            let what = "ask \(change ? "Change…" : "Stop") \(afterFirst ? "after" : "before") the first reply"
            let provider = longAnswer()
            let page = try Page("The calls form a tree.", provider: provider)
            var replies = 0
            page.companion.trace = { if $0.contains("item(reply") { replies += 1 } }
            page.select()
            page.companion.ask()
            try spinMainLoop("the brief", timeout: 20) { page.shown && provider.inks == 1 }
            if afterFirst { try spinMainLoop("the first reply", timeout: 20) { replies == 1 } }
            try check(replies == (afterFirst ? 1 : 0), "\(what): \(replies) replies in")
            let line = page.overlay.underline.lineID
            if change {
                try page.press("Change…")
                page.key(#selector(NSResponder.insertNewline(_:)), typing: "as a side view")
                try check(page.strip.shownMessage == "Redrawing once the answer is written…" && page.strip.buttons.map(\.title) == ["Stop"]
                          && !page.view.sketchPen.active && page.view.sketchPen.tip.isHidden && line != nil && page.overlay.underline.lineID == line
                          && provider.inks == 1, "\(what): queued (\(page.strip.shownMessage), \(page.strip.buttons.map(\.title)))")
            } else {
                try page.press("Stop")
                try check(page.bare && !page.view.sketchPen.active, "\(what): the strip goes at once")
            }
            try spinMainLoop("the ink request is cancelled", timeout: 5) { provider.cancelledInks == 1 }
            try check(page.companion.passInFlight, "\(what): the answer is still being written")
            try spinMainLoop("the answer is over", timeout: 30) { replies == 3 && (!page.companion.passInFlight || page.companion.sketchInstruction != nil) }
            if change {
                try spinMainLoop("the new drawing is stored", timeout: 60) { page.sketched() == 1 && !page.view.sketchPen.active }
            }
            page.settle(0.8)
            let kept = page.answer()
            try check(kept.asked == 1 && kept.replies == ["One.", "Two.", "Three."] && kept.notes == 1, "\(what): all of it is stored (\(kept))")
            try check(page.sketched() == (change ? 1 : 0) && provider.inks == (change ? 2 : 1) && page.bare, "\(what): sketches \(page.sketched()), asked \(provider.inks)")
            page.rig.model.onChange = nil
        }
        // Stop on a queued redraw forgets it, and only it.
        let provider = longAnswer()
        let page = try Page("The calls form a tree.", provider: provider)
        page.select()
        page.companion.ask()
        try spinMainLoop("the brief", timeout: 20) { page.shown }
        try page.press("Change…")
        page.key(#selector(NSResponder.insertNewline(_:)), typing: "as a side view")
        try page.press("Stop")
        try check(page.bare && page.companion.passInFlight, "queued Stop: the strip goes and the answer goes on")
        try spinMainLoop("the answer is over", timeout: 30) { !page.companion.passInFlight }
        page.settle(0.8)
        try check(page.answer().replies.count == 3 && page.sketched() == 0 && provider.inks == 1 && page.bare, "queued Stop: no redraw (\(provider.inks))")
        page.rig.model.onChange = nil
    }
}

/// A redirect waits only for an answer being written, and is never left behind.
@MainActor private func waitQueueChecks() throws {
    try moving {
        // A read-along is running when Return is pressed: it gives way.
        let reading = Scripted(sideBySide: false) { request, _ in
            "\(request.purpose)" == "ink" ? [(0.3, CannedSketch.item)] : [(30, " ")]
        }
        let page = try Page("The calls form a tree.", provider: reading)
        page.companion.debugMode(2)
        page.settle(0.5)
        page.editor.setSelectedRange(NSRange(location: page.editor.string.utf16.count, length: 0))
        page.editor.insertText(" Each call makes two.", replacementRange: page.editor.selectedRange())
        page.select()
        page.companion.sketch()
        try spinMainLoop("the engine is asked", timeout: 10) { page.shown && reading.inks == 1 }
        try page.press("Change…")
        try spinMainLoop("the sketch's pass is over", timeout: 20) { !page.companion.passInFlight }
        try spinMainLoop("a read begins behind the field", timeout: 20) { page.companion.passInFlight }
        var said: [String] = []
        page.key(#selector(NSResponder.insertNewline(_:)), typing: "as a side view")
        said.append(page.strip.shownMessage)
        try spinMainLoop("the redraw is asked for at once", timeout: 5) { said.append(page.strip.shownMessage); return reading.inks == 2 }
        try check(said.first == "Reading passage…" && !said.contains("Redrawing once the answer is written…"), "read-along: the redraw starts at once (\(said.first ?? "-"))")
        try spinMainLoop("it is stored", timeout: 60) { page.sketched() == 1 && !page.view.sketchPen.active }
        page.rig.model.onChange = nil

        // Reading view while queued: the redraw is dropped with its strip.
        let provider = longAnswer()
        let asked = try Page("The calls form a tree.", provider: provider)
        asked.select()
        asked.companion.ask()
        try spinMainLoop("the brief", timeout: 20) { asked.shown && provider.inks == 1 }
        try asked.press("Change…")
        asked.key(#selector(NSResponder.insertNewline(_:)), typing: "as a side view")
        _ = asked.rig.workspace.setReading(asked.id, true)
        try spinMainLoop("the answer is over", timeout: 30) { !asked.companion.passInFlight }
        asked.settle(0.8)
        try check(asked.bare && asked.sketched() == 0 && provider.inks == 1, "Reading view: no strip is left (\(asked.strip.shownMessage), \(provider.inks))")
        _ = asked.rig.workspace.setReading(asked.id, false)
        asked.select()
        asked.companion.sketch()
        try spinMainLoop("a new Sketch is allowed", timeout: 60) { asked.sketched() == 1 && !asked.view.sketchPen.active }
        asked.rig.model.onChange = nil
    }
}

/// A refused drawing: an Ask's strip just goes, and while the redirect field is open nothing takes it away.
@MainActor private func waitRefusedChecks() throws {
    try moving {
        // An Ask: nothing to stop, and the words are kept.
        let provider = Scripted(sideBySide: true) { request, _ in
            if "\(request.purpose)" == "ink" { return [(0.6, CannedSketch.refused)] }
            let id = thread(of: request)
            return [(0.1, #"{"type":"sketch","about":"A tree."}"# + "\n"), (0.1, #"{"type":"reply","threadID":"\#(id)","text":"One."}"# + "\n"),
                    (1.5, #"{"type":"reply","threadID":"\#(id)","text":"Two."}"# + "\n")]
        }
        let asked = try Page("The calls form a tree.", provider: provider)
        asked.select()
        asked.companion.ask()
        try spinMainLoop("the brief", timeout: 20) { asked.shown }
        var offered = false
        try spinMainLoop("refused", timeout: 10) {
            if asked.strip.shownMessage == "Answering in words…" && asked.shown { offered = true }
            return asked.bare
        }
        try check(!offered && asked.companion.passInFlight, "refused Ask: the strip goes while the words are still coming, with no Stop for them")
        try spinMainLoop("the answer is over", timeout: 30) { !asked.companion.passInFlight }
        asked.settle(0.8)
        try check(asked.answer().replies == ["One.", "Two."] && asked.bare, "refused Ask: the words are kept (\(asked.answer()))")

        // A Sketch, refused while the field is open, and its pass over too.
        let page = try Page("A passage to draw.")
        let words = #"{"type":"margin","quote":"passage","kind":"explanation","text":"It is a passage."}"# + "\n"
        page.companion.debugScript(CannedSketch.refused + "\n-----\n" + words, chunk: 8, delayMs: 100, askNow: false)
        page.settle(0.3); page.select()
        page.companion.sketch()
        try spinMainLoop("the engine is asked", timeout: 10) { page.shown && page.companion.passInFlight }
        try page.press("Change…")
        page.strip.redirectField.stringValue = "as a side view"
        try spinMainLoop("the pass is over", timeout: 30) { !page.companion.passInFlight }
        page.settle(0.5)
        try check(page.shown && page.strip.redirecting && page.strip.redirectField.stringValue == "as a side view",
                  "refused behind the field: it stays with what was typed (\(page.shown), \(page.strip.redirectField.stringValue))")
        page.key(#selector(NSResponder.cancelOperation(_:)))
        try page.gone("refused behind the field: Escape")
        asked.rig.model.onChange = nil; page.rig.model.onChange = nil
    }
}

@MainActor private func waitQuietReadChecks() throws {
    try moving {
        let decision = #"{"decision":"speak","reason":"r","kind":"picture"}"#
        let header = #"{"frame":"graph","skeleton":{"shape":"tree","nodes":"#
        for stalled in [false, true] {
            let what = "quiet read, \(stalled ? "stalled" : "refused")"
            let provider = Scripted(sideBySide: false) { request, _ in
                switch "\(request.purpose)" {
                case "gate": [(0.1, decision)]
                case "ink": stalled ? [(0.05, header + #"["a","#), (30, " ")] : [(0.05, header), (0.3, #"[],"edges":[]},"steps":[],"callouts":[]}"#)]
                default: [(0.1, #"{"type":"quiet"}"# + "\n")]
                }
            }
            let page = try Page("The calls form a tree.", provider: provider, deadlines: InkDeadlines(hedge: 0.2, firstByte: 0.5, stall: 0.5))
            page.companion.debugMode(2)
            page.settle(0.5)
            var showed = false, read = false, events: [String] = []
            @MainActor func sample() {
                if !page.bare || page.view.sketchPen.active || !page.view.sketchPen.tip.isHidden || !page.view.documentEditor.imageGaps.isEmpty { showed = true }
            }
            // Before each output is handled: the state the one before left.
            page.companion.trace = { events.append($0); sample() }
            page.editor.setSelectedRange(NSRange(location: page.editor.string.utf16.count, length: 0))
            page.editor.insertText(" Each call makes two.", replacementRange: page.editor.selectedRange())
            try spinMainLoop("a read comes and goes", timeout: 40) {
                if page.companion.passInFlight { read = true }
                sample()
                return read && !page.companion.passInFlight
            }
            page.settle(0.5); sample()
            try check(events.contains { $0.contains("ink(header)") } && events.contains { $0.contains(stalled ? "ink(restart)" : "ink(refused") },
                      "\(what): the header came, then it failed (\(events))")
            try check(!showed, "\(what): no underline, strip or pen at any point")
            page.rig.model.onChange = nil
        }
    }
}

/// The two other true lines: handwriting alone is "writing", and a refused drawing says words are on their way.
@MainActor private func waitWordsChecks() throws {
    try moving {
        let page = try Page("Solve it.")
        try write(page)
        let overlay = page.overlay
        @MainActor func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { overlay.toView(CGRect(x: x, y: y, width: 1, height: 1)).origin }
        overlay.choose(loop: [at(260, 860), at(880, 860), at(880, 1000), at(260, 1000)])
        page.companion.sketch(source: CannedSketchSource(CannedSketch.marks, chunk: 8, delayMs: 100))
        try spinMainLoop("the marks are asked for", timeout: 20) { page.shown }
        try check(page.strip.shownMessage == "Reading your writing…" && !overlay.underline.isHidden && page.view.documentEditor.imageGaps.isEmpty,
                  "words: handwriting alone, with no room kept (\(page.strip.shownMessage))")
        try page.press("Stop")
        try check(page.bare, "words: stopped")
        // Typed words caught with it: still the writing that is read.
        overlay.choose(loop: [at(0, 0), at(880, 0), at(880, 1000), at(0, 1000)])
        try check(overlay.ink?.text != nil, "words: the loop caught the typed words too")
        page.companion.sketch(source: CannedSketchSource(CannedSketch.marks, chunk: 8, delayMs: 100))
        try spinMainLoop("asked again", timeout: 20) { page.shown }
        try check(page.strip.shownMessage == "Reading your writing…", "words: handwriting with typed words (\(page.strip.shownMessage))")
        try page.press("Stop")

        // A canned refusal has no words to follow.
        let plain = try Page("A passage to draw.")
        plain.select()
        plain.companion.sketch(source: CannedSketchSource(CannedSketch.refused, chunk: 8, delayMs: 5))
        try spinMainLoop("asked", timeout: 10) { plain.shown }
        try spinMainLoop("refused", timeout: 10) { plain.bare }
        try plain.gone("words: a refusal with nothing to follow")

        let words = #"{"type":"margin","quote":"passage","kind":"explanation","text":"It is a passage."}"# + "\n"
        @MainActor func note(_ page: Page) -> Bool { (try? page.items())?.contains { if case .marginNote = $0.body { return true }; return false } == true }
        for stop in [false, true] {
            let page = try Page("A passage to draw.")
            page.companion.debugScript(CannedSketch.refused + "\n-----\n" + words, chunk: 24, delayMs: 200, askNow: false)
            page.settle(0.3); page.select()
            page.companion.sketch()
            try spinMainLoop("answering in words", timeout: 20) { page.strip.shownMessage == "Answering in words…" && page.shown }
            try check(page.strip.buttons.map(\.title) == ["Stop"] && page.overlay.underline.isHidden && !page.view.sketchPen.active, "words: no drawing left")
            if stop { try page.press("Stop") }
            try spinMainLoop("the pass is over", timeout: 30) { !page.companion.passInFlight }
            page.settle(1)
            try check(page.bare && note(page) == !stop && page.sketched() == 0, "words: the strip goes with the pass (stopped \(stop), \(page.bare), \(note(page)))")
            page.rig.model.onChange = nil
        }
        page.rig.model.onChange = nil; plain.rig.model.onChange = nil
    }
}
