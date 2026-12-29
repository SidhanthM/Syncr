import AppKit
import SyncrCore
import SyncrMacKit
import SyncrCompanion
import SyncrCheckKit

/// Ask and Draw by a selection, the lasso, threads, Challenge and pause-drawing.
@MainActor let companionPageSuite: [Check] = [
    Check("page.threads", "page") { try threadChecks() },
    Check("page.passage", "page") { try passageChecks() },
    Check("page.challenge", "page") { try challengeChecks() },
    Check("page.pause-draws", "page") { try pauseDrawsChecks() },
    Check("page.handwriting", "page") { try handwritingChecks() },
    Check("page.drawings", "page") { try drawingChecks() },
    Check("page.sketch-restart", "page") { try restartChecks() },
    Check("page.sketch-instruction", "page") { try instructionChecks() },
    Check("page.sketch-instruction-busy", "page") { try busyInstructionChecks() },
    Check("page.unanswered", "page") { try unansweredChecks() },
    Check("page.chosen-strokes", "page") { try chosenStrokeChecks() },
    Check("sketch.wait-line", "sketch") { try waitLineChecks() },
    Check("sketch.wait-restart", "sketch") { try waitRestartChecks() },
    Check("sketch.one-answer", "sketch") { try oneAnswerChecks() },
    Check("sketch.wait-ask-stop", "sketch") { try waitAskStopChecks() },
    Check("page.undo-newest", "page") { try undoNewestChecks() },
    Check("sketch.wait-stop", "sketch") { try waitStopChecks() },
    Check("sketch.wait-quiet-read", "sketch") { try waitQuietReadChecks() },
    Check("sketch.wait-words", "sketch") { try waitWordsChecks() },
    Check("page.pause-rule", "page") { try pauseSpendChecks() },
    Check("page.pause-silent", "page") { try pauseSilentChecks() },
    Check("page.pause-handwriting", "page") { try pauseHandwritingChecks() },
    Check("page.pause-noticed", "page") { try noticedChecks() },
    Check("page.refusals", "page") { try refusalChecks() },
    Check("page.failed-answer", "page") { try failedAnswerChecks() },
    Check("page.reply-caret", "page") { try replyCaretChecks() },
    Check("page.reply-drafts", "page") { try replyDraftChecks() },
    Check("page.reply-marked", "page") { try replyMarkedChecks() },
    Check("page.limit-sheet", "page") { try limitSheetChecks() },
    Check("page.escape", "page") { try escapeChecks() },
]

@MainActor private func threadChecks() throws {
    let text = "First paragraph.\n\nSecond paragraph."
    func ask(_ id: String, first: String, state: MarginState = .open) -> [CompanionItemView] {
        [companionItem(id, .marginNote(anchorId: "a1", kind: .question, text: "Question", reader: CompanionStore.words.askReader, state: state, sources: [])),
         companionItem(id + "0", .threadMessage(marginId: id, order: 0, who: .you, text: first, sources: [])),
         companionItem(id + "1", .threadMessage(marginId: id, order: 1, who: .companion, text: "An answer.", sources: []))]
    }
    let anchor = companionItem("a1", .anchor(target: .text(blockId: "b", start: 0, end: 16, detached: false)))
    func home(_ items: [CompanionItemView]) -> Bool? { CompanionStore.thread(items[1], in: items)?.inMargin }
    try check(home([anchor] + ask("q", first: "First paragraph.")) == false, "threads: an answer sits under its paragraph")
    try check(home([anchor] + ask("q", first: "First paragraph.", state: .pinned)) == true, "threads: pinned, it sits in the margin")
    try check(home([anchor] + ask("q", first: CompanionStore.words.challengeQuestion)) == true, "threads: a Challenge starts in the margin")
    try check(home([anchor] + ask("q", first: "First paragraph.", state: .dismissed)) == nil, "threads: a dismissed one is gone")
    let challenge = CompanionStore.thread(ask("q", first: CompanionStore.words.challengeQuestion)[0], in: ask("q", first: CompanionStore.words.challengeQuestion))!.content
    try check(challenge.meta == "Challenge" && challenge.messages == [.init(companion: true, text: "An answer.")], "threads: the asked words are not repeated")

    var code = CompanionThreadContent(id: "c")
    code.messages = [.init(companion: true, text: "`fib(4)` repeats work.\nMore.")]
    try check(code.summary == "fib(4) repeats work.", "threads: the folded line has no code marks (\(code.summary))")
    let editor = DocumentEditor()
    editor.show(document: MemoryTextDocument(text), title: "Threads", width: 1600)
    let layer = CompanionCardLayer(editor: editor)
    let actions = RecordingCompanionActions()
    // The reply line needs a window to hold the keys.
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView!.addSubview(layer.overlay)
    func card() throws -> ThreadCard {
        guard let card = layer.identified.first(where: { $0.0 == "q" })?.1 as? ThreadCard else { throw CheckFailure(description: "threads: no card") }
        return card
    }
    func press(_ label: String, on target: ThreadCard? = nil) throws {
        let shown = try target ?? card()
        guard let button = shown.row.subviews.first(where: { $0.accessibilityLabel() == label }) as? NSButton else { throw CheckFailure(description: "threads: no \(label) button") }
        button.performClick(nil)
    }
    layer.show(items: [anchor] + ask("q", first: "First paragraph."), colour: .systemRed, controller: actions)
    try check(try card().buttons == ["Reply", "Fold", "Remove"], "threads: the row of an answer (\(try card().buttons))")
    try check(try card().actionMenu().items.map(\.title) == ["Copy"], "threads: right-click")
    try check(try card().accessibilityCustomActions()?.map(\.name) == ["Reply", "Fold", "Copy", "Remove", "Move to the left side", "Move to the right side"], "threads: every action has a name")
    func place() -> CGRect { layer.identified.first { $0.0 == "q" }.map { CGRect(x: $0.2, y: $0.3, width: $0.4, height: $0.5) } ?? .zero }
    try check(place().minX == editor.columnLeft && place().width == editor.textWidth, "threads: under its paragraph, on the column (\(place()))")
    let open = try card().fittedHeight
    try press("Remove")
    try check(actions.calls == ["remove a1"], "threads: x takes the answer by its anchor (\(actions.calls))")
    // Fold is stored in the note: the card folds once the note comes back with it.
    try press("Fold")
    try check(actions.calls.last == "stand a1 folded", "threads: Fold is asked of the note (\(actions.calls))")
    layer.show(items: [anchor, companionItem("s1", .stand(anchorId: "a1", how: .folded))] + ask("q", first: "First paragraph."), colour: .systemRed, controller: actions)
    try check(try card().content.folded && card().fittedHeight < open - 40 && card().buttons == ["Open"], "threads: it folds to one line")
    try check(try card().content.summary == "An answer.", "threads: the line is its first words")
    try press("Open")
    try check(actions.calls.last == "stand a1 inText", "threads: and Open too (\(actions.calls))")
    layer.show(items: [anchor] + ask("q", first: "First paragraph."), colour: .systemRed, controller: actions)
    try check(try !card().content.folded, "threads: and opens again")

    // The reply line: it opens on Reply, typed words survive the cards being rebuilt, and Return hands them over.
    func field() throws -> ReplyField {
        guard let field = try card().subviews.compactMap({ $0 as? ReplyField }).first else { throw CheckFailure(description: "threads: no reply line") }
        return field
    }
    try check((try? field()) == nil, "threads: no reply line before Reply")
    try press("Reply")
    let typed = try field()
    window.makeFirstResponder(typed)
    (window.firstResponder as? NSTextView)?.insertText("Why though", replacementRange: NSRange(location: 0, length: 0))
    layer.refresh()
    try check(try field() === typed && typed.currentEditor() != nil && typed.stringValue == "Why though", "threads: a rebuild keeps the words and the keys (\(typed.stringValue))")
    typed.submit()
    try check(actions.calls.last == "reply q Why though" && typed.stringValue.isEmpty, "threads: Return replies in the thread (\(actions.calls))")

    // Pinned: in a margin lane, clear of the column. Written to: one card that changes, with Stop.
    let pinnedItems = [anchor] + ask("q", first: "First paragraph.", state: .pinned)
    layer.show(items: pinnedItems, colour: .systemRed, controller: actions)
    let pinned = place()
    try check(pinned.width == ThreadCard.marginWidth && (pinned.maxX <= editor.columnLeft || pinned.minX >= editor.columnRight), "threads: pinned beside the column (\(pinned))")
    var live = LiveAnswer()
    live.thread = "q"; live.end = 16; live.words = "Still writ"; live.typing = true
    layer.live = live
    guard let writing = layer.liveCard else { throw CheckFailure(description: "threads: no live card") }
    try check(writing.buttons == ["Stop", "or press esc"] && writing.content.messages.count == 2 && writing.frame.width == ThreadCard.marginWidth,
              "threads: while it writes, in its place, with Stop (\(writing.buttons))")
    try check(!layer.identified.contains { $0.0 == "q" }, "threads: the stored card waits")
    live.words = "Still writing"; layer.live = live
    try check(layer.liveCard === writing && writing.content.messages.last?.text == "Still writing", "threads: a word more changes the same card")
    try press("Stop", on: writing)
    try check(actions.calls.last == "stop", "threads: Stop reaches the companion")
    live = LiveAnswer(); live.end = 16; live.stopped = true
    layer.live = live
    try check(layer.liveCard?.buttons == ["Stopped", "Ask again"], "threads: stopped (\(layer.liveCard?.buttons ?? []))")
    try press("Ask again", on: layer.liveCard)
    try check(actions.calls.last == "again", "threads: and asked again")
    layer.writtenOn()
    try check(layer.live == nil && layer.liveCard == nil, "threads: Stopped goes when the owner writes on")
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
        // What "when I pause" cannot know in a check: the app is in front, and there is a network.
        companion.inFront = { true }; companion.online = { true }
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
    /// The ordinary lasso round `points` of the overlay.
    func lasso(_ points: [CGPoint]) {
        let unit = overlay.toView(CGRect(x: 0, y: 0, width: 1000, height: 1000))
        let loop = points.map { Pt(Float(($0.x - unit.minX) / unit.width * 1000), Float(($0.y - unit.minY) / unit.height * 1000)) }
        view.debugLasso(loop)
    }
    /// What the lasso's menu shows, in order; empty while it is away.
    func menu() -> [String] {
        func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
        return all(view).first { $0.accessibilityLabel() == "Selection actions" && !$0.isHidden }?.subviews.filter { !$0.isHidden }.compactMap { $0.accessibilityLabel() } ?? []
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
    try check(overlay.pill.isHidden, "passage: nothing is selected, nothing is offered")
    // Selected words: Ask and Draw beside them, once the drag is over.
    let first = ns.range(of: "first paragraph")
    page.view.documentEditor.textView.onSelecting?(true)
    page.editor.setSelectedRange(first)
    try check(overlay.pill.isHidden, "passage: the pill waits for the drag to end")
    page.view.documentEditor.textView.onSelecting?(false)
    let offered = overlay.pill.subviews.compactMap { $0.accessibilityLabel() }
    try check(!overlay.pill.isHidden && offered == ["Ask", "Draw"], "passage: selected words offer Ask and Draw (\(offered))")
    let on = page.point(first.location + 3)
    try check(!overlay.pill.frame.contains(on) && overlay.bounds.contains(overlay.pill.frame), "passage: beside the words, not on them (\(overlay.pill.frame), \(on))")
    page.editor.setSelectedRange(NSRange(location: 4, length: 0))
    try check(overlay.pill.isHidden, "passage: a bare caret puts it away")
    // From the keyboard: the paragraph holding the caret.
    page.view.choosePassage()
    try check(page.editor.selectedRange() == ns.range(of: "The first paragraph is here.") && !overlay.pill.isHidden, "passage: the command chooses the caret's paragraph")
    // The lasso: the typed words inside the loop, let go of by Escape or a new loop.
    let words = ns.range(of: "second one follows")
    let a = page.point(words.location), b = page.point(NSMaxRange(words) - 1)
    page.lasso([CGPoint(x: a.x - 6, y: a.y - 14), CGPoint(x: b.x + 6, y: b.y - 14), CGPoint(x: b.x + 6, y: b.y + 14), CGPoint(x: a.x - 6, y: a.y + 14)])
    try check(page.editor.selectedRange() == words && !overlay.pill.isHidden, "passage: the loop's words are selected (\(ns.substring(with: page.editor.selectedRange())))")
    try check(overlay.letGo() && page.editor.selectedRange().length == 0 && overlay.pill.isHidden && !overlay.letGo(), "passage: Escape lets go of them, once")
    page.lasso([CGPoint(x: 5, y: 700), CGPoint(x: 60, y: 700), CGPoint(x: 60, y: 760)])
    try check(page.editor.selectedRange().length == 0 && overlay.pill.isHidden, "passage: a loop with no words chooses nothing")
    page.rig.model.onChange = nil
}

@MainActor private func challengeChecks() throws {
    let text = "Recursion calls itself on a smaller piece.\n\nAfter."
    let page = try Page(text)
    let reply = #"{"type":"reply","threadID":"{{thread}}","text":"What stops the smaller pieces?"}"#
    page.companion.debugScript(reply, chunk: 40, delayMs: 1, askNow: false)
    settle(0.3)
    page.editor.setSelectedRange(NSRange(location: 0, length: 9))
    page.companion.challenge()
    try spinMainLoop("the Challenge is answered", timeout: 15) { (try? page.items())?.contains { if case .threadMessage(_, _, .companion, _, _) = $0.body { return true }; return false } == true }
    let items = try page.items()
    guard let askID = companionThreads(items: items).first(where: \.isAsk)?.rootId, let thread = items.first(where: { $0.id == askID }), let shown = CompanionStore.thread(thread, in: items) else { throw CheckFailure(description: "challenge: no thread") }
    try check(items.contains { if case .threadMessage(thread.id, 0, .you, CompanionStore.words.challengeQuestion, _) = $0.body { return true }; return false },
              "challenge: its question is the owner's first message")
    try check(items.contains { if case .anchor(.text(_, 0, 9, false), _) = $0.body { return true }; return false }, "challenge: it hangs from the chosen passage")
    try check(shown.inMargin && shown.content.messages.map(\.text) == ["What stops the smaller pieces?"], "challenge: the thread is in the margin")
    let wire = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var sent = ""
    Task { await page.companion.debugRecord(at: wire); sent = (try? String(contentsOf: wire, encoding: .utf8)) ?? "-" }
    try spinMainLoop("the request", timeout: 10) { !sent.isEmpty }
    try check(sent.contains(CompanionStore.words.challengeQuestion + " Ask it on thread_id " + thread.id), "challenge: the request carries the fixed question")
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
    page.companion.debugScript(gate + "\n-----\n" + CannedSketch.diagram, chunk: 400, delayMs: 1, askNow: false)
    page.companion.debugMode(2)
    settle(0.5)
    // The owner adds to the second paragraph, with the caret then left in the first.
    page.editor.setSelectedRange(NSRange(location: page.editor.string.utf16.count, length: 0))
    page.editor.insertText(" Why does each call make two?", replacementRange: page.editor.selectedRange())
    page.editor.setSelectedRange(NSRange(location: 2, length: 0))
    try spinMainLoop("the pause draws and the sketch is stored", timeout: 30) {
        (try? page.items())?.contains { if case .sketch = $0.body { return true }; return false } == true
    }
    let items = try page.items()
    let start = UInt32("The first paragraph.\n\n".utf8.count), end = UInt32(page.editor.string.utf8.count)
    try check(items.contains { if case .anchor(.text(_, start, end, false), _) = $0.body { return true }; return false }, "pause: the drawing hangs under the paragraph that changed")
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
    settle(0.3)
}

@MainActor private func handwritingChecks() throws {
    let page = try Page("Solve it.")
    try write(page)
    let overlay = page.overlay
    func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { overlay.toView(CGRect(x: x, y: y, width: 1, height: 1)).origin }
    // The lasso round the second word only: its menu asks and draws, and still edits.
    page.lasso([at(720, 860), at(880, 860), at(880, 1000), at(720, 1000)])
    try check(overlay.ink.map { $0.box.minX > 700 && $0.text == nil } == true, "handwriting: the loop takes the strokes inside it (\(String(describing: overlay.ink)))")
    try check(page.menu() == ["Ask", "Draw", "Style", "Copy", "Cut", "Duplicate", "Delete"], "handwriting: Ask and Draw lead the lasso's menu (\(page.menu()))")
    try check(overlay.pill.isHidden, "handwriting: and no second pill")
    page.companion.debugMode(0); settle(0.3)
    try check(page.menu() == ["Style", "Copy", "Cut", "Duplicate", "Delete"], "handwriting: with the companion off only the editing is left (\(page.menu()))")
    page.companion.debugMode(1); settle(0.3)
    // Both words, then a canned item of marks: the crop and clusters made ahead, the marks stored pinned to the canvas.
    page.lasso([at(260, 860), at(880, 860), at(880, 1000), at(260, 1000)])
    settle(0.5)
    let owners = Set(page.rig.model.drawing!.strokes.compactMap(\.markId))
    page.companion.sketch(source: CannedSketchSource(CannedSketch.marks, chunk: 200, delayMs: 1))
    try spinMainLoop("the marks are stored", timeout: 30) { (try? page.items())?.contains { if case .sketch = $0.body { return true }; return false } == true }
    settle(1)
    let snapshot = try editAndWait(page.rig.model, page.id) { _ in }, items = snapshot.companionItems.filter { !$0.tombstone }
    guard let sketch = items.first(where: { if case .sketch = $0.body { return true }; return false }), case .sketch(let anchorID, _, _, _, _, let pinned, _) = sketch.body,
          let anchor = items.first(where: { $0.id == anchorID }), case .anchor(.canvas(_, let x, let y, let w, _), _) = anchor.body else { throw CheckFailure(description: "handwriting: no pinned sketch") }
    try check(pinned && page.rig.model.drawing?.sketches[sketch.id]?.pinned == true, "handwriting: the record says it is pinned")
    try check(x < 305 && x + w > 825 && y < 905, "handwriting: it hangs from the chosen place (\(x), \(y), \(w))")
    try check(page.rig.model.drawing?.sketches[sketch.id]?.strokes.isEmpty == false, "handwriting: synthesized marks are cached on the drawing")
    try check(snapshot.strokes.filter { !$0.tombstone }.count == 4 && Set(snapshot.strokes.map(\.id)) == owners, "handwriting: s.strokes stays strictly owner ink")
    try check(page.view.documentEditor.imageGaps.isEmpty, "handwriting: no room is kept under a paragraph")
    page.companion.removeAnswer(anchorID)
    try spinMainLoop("removed", timeout: 10) { (try? page.items())?.contains { if case .sketch = $0.body { return true }; return false } == false }

    // The engine's way: the tagged picture and the cluster line go out, and a stroke erased meanwhile would store nothing.
    settle(1)
    page.companion.debugScript(CannedSketch.marks, chunk: 400, delayMs: 1, askNow: false)
    settle(0.3)
    page.lasso([at(260, 860), at(880, 860), at(880, 1000), at(260, 1000)])
    settle(0.3)
    page.companion.sketch()
    try spinMainLoop("the engine's marks are stored", timeout: 30) { (try? page.items())?.contains { if case .sketch = $0.body { return true }; return false } == true }
    let wire = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var sent = ""
    Task { await page.companion.debugRecord(at: wire); sent = (try? String(contentsOf: wire, encoding: .utf8)) ?? "-" }
    try spinMainLoop("the request", timeout: 10) { !sent.isEmpty }
    try check(sent.contains("Marks (width by height at x,y): 1: ") && sent.contains("; 2: ") && !sent.contains("Solve it."), "handwriting: the marked places go out, the note's text does not")
    page.rig.model.onChange = nil
}

/// Each canned drawing under text plays, stores, replays and removes.
@MainActor private func drawingChecks() throws {
    let page = try Page("A passage to draw.")
    for (name, lines) in [("diagram", CannedSketch.diagram), ("thing", CannedSketch.thing)] {
        func stored() -> CompanionItemView? { (try? page.items())?.first { if case .sketch = $0.body { return true }; return false } }
        page.editor.setSelectedRange(NSRange(location: 0, length: 9))
        page.companion.sketch(source: CannedSketchSource(lines, chunk: 300, delayMs: 1))
        try spinMainLoop("\(name) is stored", timeout: 60) { stored() != nil }
        let sketch = stored()!
        guard case .sketch(_, _, _, _, _, false, _) = sketch.body else { throw CheckFailure(description: "drawings: \(name) follows its paragraph") }
        let replay = SketchReplay.strokes(sketch.body, at: .zero)
        let cached = page.rig.model.drawing?.sketches[sketch.id]
        try check(!replay.isEmpty && replay.count == cached?.strokes.count && cached?.captions.isEmpty == false, "drawings: \(name) replays every synthesized stroke (\(replay.count))")
        try spinMainLoop("\(name) has played", timeout: 60) { !page.view.sketchPen.active }
        guard case .sketch(let anchorID, _, _, _, _, _, _) = sketch.body else { return }
        page.companion.removeAnswer(anchorID)
        try spinMainLoop("\(name) is removed", timeout: 10) { stored() == nil }
        settle(0.5)
    }
    page.rig.model.onChange = nil
}

/// A request that is made again after three strokes: what it gave goes, nothing is stored, and the next attempt stores one sketch.
@MainActor private func restartChecks() throws {
    let page = try Page("A passage to draw.")
    page.editor.setSelectedRange(NSRange(location: 0, length: 9))
    func sketches() -> [CompanionItemView] { (try? page.items())?.filter { if case .sketch = $0.body { return true }; return false } ?? [] }
    final class Watched: SketchSource {
        let canned = CannedSketchSource(CannedSketch.thing, chunk: 200, delayMs: 5, restartAfter: 3)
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
        stored = sketches().count; kept = !page.view.documentEditor.imageGaps.isEmpty
    }
    page.companion.sketch(source: source)
    try spinMainLoop("the second attempt is stored", timeout: 60) { !sketches().isEmpty }
    try check(source.restarts == 1 && source.before >= 3, "restart: it came after three strokes (\(source.before))")
    try check(left == 0 && wet == 0 && stored == 0, "restart: every staged and wet stroke goes and nothing is stored (\(left), \(wet), \(stored))")
    try check(kept, "restart: the room stays reserved")
    let fresh = try SketchStage(request: SketchRequest(seed: 1, anchorId: "a", columnX: 100, columnWidth: 1600, anchorY: 300, obstacles: [], clusters: []))
    _ = fresh.feed(Data(CannedSketch.thing.utf8)); _ = fresh.finish()
    try check(sketches().count == 1 && SketchReplay.strokes(sketches()[0].body, at: .zero).count == fresh.strokes.count, "restart: one sketch, each stroke once")
    page.rig.model.onChange = nil
}

/// The owner's words and the note's title reach the request, and a live sketch leaves one pen line in the trace.
@MainActor private func instructionChecks() throws {
    let page = try Page("A passage to draw.")
    page.editor.setSelectedRange(NSRange(location: 0, length: 9))
    let lines = WorkerBox<[String]>([])
    page.companion.penTrace = TraceSink { line in lines.set(lines.get() + [line]) }
    page.companion.debugScript(CannedSketch.diagram, chunk: 400, delayMs: 1, askNow: false)
    settle(0.3)
    let title = try editAndWait(page.rig.model, page.id) { _ in }.title
    try check(!title.isEmpty, "instruction: the note has a title")
    page.companion.sketch(instructed: "  ", over: nil)
    page.companion.sketch(instructed: nil, over: nil)
    settle(0.3)
    try check(!page.view.sketchPen.active && !page.companion.passInFlight, "instruction: nothing typed, or Cancel, does nothing")
    page.companion.sketch(instructed: " a side view of the ramp ", over: nil)
    try spinMainLoop("the sketch is stored", timeout: 30) { (try? page.items())?.contains { if case .sketch = $0.body { return true }; return false } == true }
    let wire = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var sent = ""
    Task { await page.companion.debugRecord(at: wire); sent = (try? String(contentsOf: wire, encoding: .utf8)) ?? "-" }
    try spinMainLoop("the request", timeout: 10) { !sent.isEmpty }
    try check(sent.contains("a side view of the ramp"), "instruction: the owner's words are in the request (\(sent))")
    try check(sent.contains(title), "instruction: and the note's title (\(title))")
    try check(!sent.contains("Earlier drawing in this note"), "instruction: nothing earlier for a first drawing")
    if !AppPreferences.shared.reducedMotion {
        try spinMainLoop("the pen's line", timeout: 10) { !lines.get().isEmpty }
        try check(lines.get().count == 1 && lines.get()[0].contains("\"pen_done\"") && lines.get()[0].contains("\"ink_done\""), "trace: one line when the pen is done (\(lines.get()))")
    }
    // Asked again under the same passage: the stored drawing's lines go with the words.
    try spinMainLoop("the pen is done", timeout: 30) { !page.view.sketchPen.active && !page.companion.passInFlight }
    page.companion.debugScript(CannedSketch.diagram, chunk: 400, delayMs: 1, askNow: false)
    settle(0.3); page.select()
    page.companion.sketch(instructed: "bigger ears", over: nil)
    try spinMainLoop("the second is stored", timeout: 30) { page.sketched() == 2 }
    var again = ""
    Task { await page.companion.debugRecord(at: wire); again = (try? String(contentsOf: wire, encoding: .utf8)) ?? "-" }
    try spinMainLoop("the second request", timeout: 10) { !again.isEmpty }
    try check(again.contains("Earlier drawing in this note") && again.contains("T 500 40 28 f(3)"), "instruction: the drawing above goes with the words (\(again))")
    // A reply under a finished drawing asks for it again in the owner's words.
    try spinMainLoop("the pen is done again", timeout: 30) { !page.view.sketchPen.active && !page.companion.passInFlight }
    page.companion.debugScript(CannedSketch.thing, chunk: 400, delayMs: 1, askNow: false)
    settle(0.3)
    let first = try page.items().first { if case .sketch = $0.body { return true }; return false }!
    try check(page.companion.reply(first.id, text: "as a kite"), "instruction: a reply under a drawing is taken")
    try spinMainLoop("drawn again", timeout: 30) { page.sketched() == 3 }
    var changed = ""
    Task { await page.companion.debugRecord(at: wire); changed = (try? String(contentsOf: wire, encoding: .utf8)) ?? "-" }
    try spinMainLoop("the reply's request", timeout: 10) { !changed.isEmpty }
    try check(changed.contains("as a kite") && changed.contains("Earlier drawing in this note"), "instruction: with the reply's words and the drawing (\(changed))")
    page.rig.model.onChange = nil
}

/// Typed words are never dropped silently: they cancel a read-along; an ask or sketch finishes, and it is said.
@MainActor private func busyInstructionChecks() throws {
    let page = try Page("The calls form a tree.")
    func stored() -> Int { (try? page.items())?.filter { if case .sketch = $0.body { return true }; return false }.count ?? 0 }
    // A read-along pass, slow enough to be in flight when the sheet is answered.
    page.companion.debugScript(#"{"decision":"quiet","reason":"r","kind":"none"}"# + "\n-----\n" + CannedSketch.diagram, chunk: 400, delayMs: 1500, askNow: false)
    page.companion.debugMode(2)
    settle(0.5)
    page.editor.setSelectedRange(NSRange(location: page.editor.string.utf16.count, length: 0))
    page.editor.insertText(" Why does each call make two?", replacementRange: page.editor.selectedRange())
    try spinMainLoop("the read-along pass starts", timeout: 15) { page.companion.passInFlight }
    // Long enough for its gate to have been asked: the sketch then takes the provider's next answer.
    settle(0.5)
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
    settle(0.3)
    page.editor.setSelectedRange(NSRange(location: 0, length: 9))
    page.companion.ask()
    try spinMainLoop("the ask is being answered", timeout: 10) { page.companion.passInFlight }
    page.companion.sketch(instructed: "a side view", over: nil, source: CannedSketchSource(CannedSketch.diagram, chunk: 400, delayMs: 1))
    try check(page.companion.status == "The companion is still answering" && page.companion.passInFlight && stored() == 1, "busy: an ask is left alone (\(page.companion.status))")
    page.companion.stopWriting()
    try spinMainLoop("the ask is stopped", timeout: 10) { !page.companion.passInFlight && !page.view.sketchPen.active }

    // Another sketch: the same, and the first one finishes.
    page.editor.setSelectedRange(NSRange(location: 0, length: 9))
    page.companion.sketch(source: CannedSketchSource(CannedSketch.thing, chunk: 100, delayMs: 20))
    try spinMainLoop("the first sketch is drawing", timeout: 10) { page.companion.sketchStrokeCount > 0 }
    page.companion.sketch(instructed: "a side view", over: nil, source: CannedSketchSource(CannedSketch.diagram, chunk: 400, delayMs: 1))
    try check(page.companion.status == "The companion is still answering", "busy: another sketch is left alone (\(page.companion.status))")
    try spinMainLoop("the first sketch is stored", timeout: 60) { stored() == 2 && !page.view.sketchPen.active }
    settle(0.5)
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
    settle(1.5)
    try check(!page.companion.passInFlight && left() == 0, "unanswered: a failed Challenge leaves nothing (\(left()))")
    // Stopped while it waits.
    page.companion.debugScript(#"{"type":"reply","threadID":"{{thread}}","text":"Late."}"#, chunk: 4, delayMs: 800, askNow: false)
    settle(0.3)
    challenge()
    try spinMainLoop("the question is stored and being answered", timeout: 10) { page.companion.passInFlight && left() == 3 }
    page.companion.stopWriting()
    try spinMainLoop("a stopped Challenge is taken out", timeout: 10) { left() == 0 }
    page.rig.model.onChange = nil
}

/// Only looped strokes are tagged and sent; the crop waits for no note read.
@MainActor private func chosenStrokeChecks() throws {
    let page = try Page("Solve it.")
    try write(page)
    let overlay = page.overlay
    func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { overlay.toView(CGRect(x: x, y: y, width: 1, height: 1)).origin }
    let strokes = overlay.strokes
    // A loop with a notch round the third stroke: inside the choice's box, outside the loop.
    let third = strokes().first { abs($0.box.minX - 760) < 10 }!
    page.lasso([at(260, 860), at(880, 860), at(880, 1000), at(796, 1000), at(796, 880), at(745, 880), at(745, 1000), at(260, 1000)])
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

/// A refusal is read in the status bar for 8 seconds; progress words are not.
@MainActor private func refusalChecks() throws {
    let library = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-refusals-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: library) }
    let model = LibraryModel(folder: library), workspace = Workspace(model: model)
    let controller = MainWindowController(model: model, workspace: workspace) { _ in NSMenu() }
    defer { controller.quit(); controller.window.close() }
    func labels(_ view: NSView) -> [NSTextField] { [view as? NSTextField].compactMap { $0 } + view.subviews.flatMap(labels) }
    func shown(_ text: String) -> Bool { labels(controller.window.contentView!).contains { $0.stringValue == text && !$0.isHiddenOrHasHiddenAncestor } }
    _ = try workspace.newNote()
    settle(1)
    controller.companionCommands.ask(all: false)
    try spinMainLoop("an ask on an empty note is answered in the status bar", timeout: 10) { shown("There is nothing to ask about yet") }
    controller.companionCommands.toggleCompanionOff()
    settle(1)
    let said = Date()
    controller.companionCommands.ask(all: false)
    try check(shown("Companion is off for this note") && !shown("There is nothing to ask about yet"), "refusals: the next one takes its place")
    try spinMainLoop("the line goes", timeout: 12) { !shown("Companion is off for this note") }
    try check(Date().timeIntervalSince(said) > 7, "refusals: it stands for 8 seconds (\(Date().timeIntervalSince(said)))")

    // While an answer is being written, a second ask or Challenge says so. Progress stays on the page.
    let page = try Page("The calls form a tree.")
    var lines: [String] = []
    page.companion.onSay = { lines.append($0) }
    page.companion.debugScript(#"{"type":"reply","threadID":"{{thread}}","text":"Late."}"#, chunk: 4, delayMs: 500, askNow: false)
    settle(0.3); page.select(); page.companion.ask()
    try spinMainLoop("the ask is being answered", timeout: 10) { page.companion.passInFlight }
    try check(lines.isEmpty, "refusals: progress is not a refusal (\(lines))")
    page.companion.ask(); page.companion.challenge()
    try check(lines == ["Syncr is still writing", "Syncr is still writing"], "refusals: busy is said (\(lines))")
    page.companion.stopWriting()
    try check(lines.count == 2, "refusals: nor is Stopped (\(lines))")
    page.rig.model.onChange = nil
}

/// An answer asked for that fails says why where it would have stood, with Ask again.
@MainActor private func failedAnswerChecks() throws {
    for drawing in [false, true] {
        let page = try Page("The calls form a tree.")
        page.select()
        var lines: [String] = []
        page.companion.onSay = { lines.append($0) }
        if drawing { page.companion.sketch() } else { page.companion.ask() }
        try spinMainLoop("it fails", timeout: 20) { !page.companion.passInFlight && page.view.liveAnswer?.stopped == true }
        settle(0.5)
        let why = page.view.liveAnswer?.why ?? "-"
        let words = page.view.liveCard?.subviews.compactMap { ($0 as? NSTextField)?.stringValue } ?? []
        try check(why.contains("No recorded streaming pass left") && words.contains(why) && page.view.liveCard?.buttons == ["Ask again"] && (try page.items()).isEmpty,
                  "failed \(drawing ? "sketch" : "ask"): the reason and Ask again in its place (\(why), \(words), \(page.view.liveCard?.buttons ?? []))")
        // The next key takes it out of the answer's place, so the status bar has it too.
        try check(lines == [why], "failed: and it is said (\(lines))")
        page.companion.debugScript(drawing ? CannedSketch.thing : #"{"type":"reply","threadID":"{{thread}}","text":"Yes."}"#, chunk: 400, delayMs: 1, askNow: false)
        settle(0.3)
        page.companion.askAgain()
        try spinMainLoop("asked again and answered", timeout: 30) { ((try? page.items())?.isEmpty == false) && !page.companion.passInFlight && !page.view.sketchPen.active }
        settle(0.5)
        try check(page.view.liveAnswer == nil, "failed: and then it is answered")
        page.rig.model.onChange = nil
    }
}

/// After a reply is sent, or Esc on an empty line, the keys are back in the note's text.
@MainActor private func replyCaretChecks() throws {
    let editor = DocumentEditor()
    editor.show(document: MemoryTextDocument("A paragraph."), title: "Caret", width: 1600)
    let layer = CompanionCardLayer(editor: editor), actions = RecordingCompanionActions()
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView!.addSubview(editor); window.contentView!.addSubview(layer.overlay)
    let items = [companionItem("a1", .anchor(target: .text(blockId: "b", start: 0, end: 12, detached: false))),
                 companionItem("q", .marginNote(anchorId: "a1", kind: .question, text: "Question", reader: CompanionStore.words.askReader, state: .open, sources: [])),
                 companionItem("q1", .threadMessage(marginId: "q", order: 1, who: .companion, text: "An answer.", sources: []))]
    layer.show(items: items, colour: .systemRed, controller: actions)
    func card() -> ThreadCard { layer.identified.first { $0.0 == "q" }!.1 as! ThreadCard }
    func open() throws -> ReplyField {
        (card().row.subviews.first { $0.accessibilityLabel() == "Reply" } as! NSButton).performClick(nil)
        guard let field = card().subviews.compactMap({ $0 as? ReplyField }).first, field.currentEditor() != nil else { throw CheckFailure(description: "caret: no reply line with the keys") }
        return field
    }
    func press(_ key: Selector) { (window.firstResponder as? NSTextView)?.doCommand(by: key) }
    _ = try open()
    (window.firstResponder as? NSTextView)?.insertText("Why", replacementRange: NSRange(location: 0, length: 0))
    press(#selector(NSResponder.insertNewline(_:)))
    layer.refresh()
    try check(actions.calls == ["reply q Why"] && window.firstResponder === editor.textView, "caret: sent, the text has the keys (\(actions.calls), \(String(describing: window.firstResponder)))")
    _ = try open()
    press(#selector(NSResponder.cancelOperation(_:)))
    try check(card().subviews.allSatisfy { !($0 is ReplyField) } && window.firstResponder === editor.textView, "caret: Esc on an empty line, the text has the keys (\(String(describing: window.firstResponder)))")
    // The answer goes while its reply is being typed (removed on the phone): the rest of the sentence is not the note's.
    _ = try open()
    (window.firstResponder as? NSTextView)?.insertText("Half a sen", replacementRange: NSRange(location: 0, length: 0))
    layer.show(items: [], colour: .systemRed, controller: actions)
    try check(window.firstResponder !== editor.textView, "caret: the card gone, the keys do not go into the note")
}

/// A half-typed reply is there when the note is shown again; one under a drawing stays until the redraw starts.
@MainActor private func replyDraftChecks() throws {
    let editor = DocumentEditor()
    editor.show(document: MemoryTextDocument("A paragraph."), title: "Drafts", width: 1600)
    let layer = CompanionCardLayer(editor: editor), actions = RecordingCompanionActions()
    let items = [companionItem("a1", .anchor(target: .text(blockId: "b", start: 0, end: 12, detached: false))),
                 companionItem("q", .marginNote(anchorId: "a1", kind: .question, text: "Question", reader: CompanionStore.words.askReader, state: .open, sources: [])),
                 companionItem("q1", .threadMessage(marginId: "q", order: 1, who: .companion, text: "An answer.", sources: []))]
    func card() -> ThreadCard { layer.identified.first { $0.0 == "q" }!.1 as! ThreadCard }
    func line(_ card: ThreadCard) -> ReplyField? { card.subviews.compactMap { $0 as? ReplyField }.first }
    func reply(_ card: ThreadCard) { (card.row.subviews.first { $0.accessibilityLabel() == "Reply" } as! NSButton).performClick(nil) }
    layer.show(items: items, colour: .systemRed, controller: actions)
    reply(card())
    line(card())!.stringValue = "half typ"
    // Another note, and back.
    layer.forgetNote(); layer.show(items: [], colour: .systemRed, controller: actions)
    layer.forgetNote(); layer.show(items: items, colour: .systemRed, controller: actions)
    try check(line(card())?.stringValue == "half typ", "drafts: kept by answer (\(line(card())?.stringValue ?? "no line"))")

    let page = try Page("A passage to draw.")
    page.select()
    page.companion.sketch(source: CannedSketchSource(CannedSketch.thing, chunk: 400, delayMs: 1))
    try spinMainLoop("drawn", timeout: 60) { page.sketched() == 1 && !page.view.sketchPen.active }
    settle(0.5)
    let drawing = try page.items().first { if case .sketch = $0.body { return true }; return false }!.id
    func field() -> ReplyField? { page.view.answerCard(drawing).flatMap(line) }
    reply(page.view.answerCard(drawing)!)
    // No model chosen: the redraw cannot start.
    page.companion.debugProvider = nil
    field()!.stringValue = "as a kite"
    field()!.submit()
    settle(0.5)
    try check(field()?.stringValue == "as a kite", "drafts: not sent, so the words stay (\(field()?.stringValue ?? "no line"), \(page.companion.status))")
    page.companion.debugScript(CannedSketch.thing, chunk: 400, delayMs: 1, askNow: false)
    settle(0.3)
    page.view.window!.makeFirstResponder(field()!)
    field()!.submit()
    try spinMainLoop("drawn again", timeout: 30) { page.sketched() == 2 && !page.view.sketchPen.active }
    settle(0.5)
    try check((field()?.stringValue ?? "") == "" && page.view.window?.firstResponder === page.editor, "drafts: sent, so they go and the text has the keys (\(field()?.stringValue ?? ""), \(String(describing: page.view.window?.firstResponder)))")
    page.rig.model.onChange = nil
}

/// Another answer arriving leaves the line being typed in alone: an input method's unfinished text stays unfinished.
@MainActor private func replyMarkedChecks() throws {
    let text = "First paragraph.\n\nSecond paragraph."
    let items = [companionItem("a1", .anchor(target: .text(blockId: "b", start: 0, end: 16, detached: false))),
                 companionItem("q", .marginNote(anchorId: "a1", kind: .question, text: "Question", reader: CompanionStore.words.askReader, state: .open, sources: [])),
                 companionItem("q0", .threadMessage(marginId: "q", order: 0, who: .you, text: "First paragraph.", sources: [])),
                 companionItem("q1", .threadMessage(marginId: "q", order: 1, who: .companion, text: "An answer.", sources: []))]
    let editor = DocumentEditor()
    editor.show(document: MemoryTextDocument(text), title: "Marked", width: 1600)
    let layer = CompanionCardLayer(editor: editor), actions = RecordingCompanionActions()
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView!.addSubview(layer.overlay)
    layer.show(items: items, colour: .systemRed, controller: actions)
    func card() -> ThreadCard { layer.identified.first { $0.0 == "q" }!.1 as! ThreadCard }
    (card().row.subviews.first { $0.accessibilityLabel() == "Reply" } as! NSButton).performClick(nil)
    guard let field = card().subviews.compactMap({ $0 as? ReplyField }).first, window.makeFirstResponder(field), let typing = field.currentEditor() as? NSTextView
    else { throw CheckFailure(description: "marked: no reply line with the keys") }
    typing.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    var live = LiveAnswer(); live.end = (text as NSString).length; live.words = "Elsewhere"; live.typing = true
    layer.live = live
    live.words = "Elsewhere, more"; layer.live = live
    try check(typing.hasMarkedText() && window.firstResponder === typing && field.window === window, "marked: still being composed (\(typing.string), \(typing.hasMarkedText()))")
    // Its thread removed (on the phone): the line goes, and the keys with it.
    layer.show(items: [], colour: .systemRed, controller: actions)
    try check(field.window == nil && field.currentEditor() == nil, "marked: the line goes with its thread")
}

/// What a pass sent of the note.
private final class SentNote: CompanionProvider, @unchecked Sendable {
    let inputs = WorkerBox<[RequestInput]>([])
    private let quiet = RecordedStreamProvider(passes: [RecordedStreamPass(text: "{\"type\":\"quiet\"}\n")])
    func signInState() async -> String { "" }
    func models() async throws -> [ProviderModel] { [] }
    func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        inputs.set(inputs.get() + [request.input]); return quiet.stream(request)
    }
}

/// At the day's limit the question stands on the note's own window, and Send asks about the same words though the note
/// became shorter meanwhile.
@MainActor private func limitSheetChecks() throws {
    let above = "An earlier paragraph that goes away before the answer is given.\n\n", words = "Why cache?"
    let provider = SentNote()
    let page = try Page(above + words, provider: provider)
    var spent = page.companion.settingsMeter; spent.record(Usage(input: spent.tokenLimit, output: 0), day: spent.day)
    page.companion.debugSpend(spent)
    // An app-modal question would hold this check for ever: it is taken down and counted.
    let modal = WorkerBox(false)
    let watch = Timer(timeInterval: 0.05, repeats: true) { _ in MainActor.assumeIsolated { if NSApp.modalWindow != nil { modal.set(true); NSApp.abortModal() } } }
    RunLoop.main.add(watch, forMode: .common)
    defer { watch.invalidate(); page.rig.model.onChange = nil }
    page.editor.setSelectedRange(NSRange(location: above.utf16.count, length: words.utf16.count))
    page.companion.ask()
    try spinMainLoop("the limit question", timeout: 10) { modal.get() || page.window.attachedSheet != nil }
    try check(!modal.get(), "limit: asked on the note's window, not app-modal")
    page.editor.insertText("", replacementRange: NSRange(location: 0, length: above.utf16.count))
    settle(0.3)
    func button(_ title: String, in view: NSView) -> NSButton? {
        if let b = view as? NSButton, b.title == title { return b }
        return view.subviews.lazy.compactMap { button(title, in: $0) }.first
    }
    guard let content = page.window.attachedSheet?.contentView, let send = button("Send", in: content) else { throw CheckFailure(description: "limit: no Send") }
    send.performClick(nil)
    try spinMainLoop("the question goes out", timeout: 15) { !provider.inputs.get().isEmpty }
    let sent = provider.inputs.get()[0]
    try check(sent.markdown == words && sent.selection == ByteSpan(start: 0, end: words.utf8.count), "limit: about the same words (\(String(describing: sent.selection)) of \(sent.markdown))")
    try spinMainLoop("the pass ends", timeout: 10) { !page.companion.passInFlight }
}

private final class KeyWindow: NSWindow { override var isKeyWindow: Bool { true } }

/// Esc stops the answer whatever has the keys, but a field that has them gets it first.
@MainActor private func escapeChecks() throws {
    let library = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-escape-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: library) }
    let model = LibraryModel(folder: library), workspace = Workspace(model: model)
    let controller = MainWindowController(model: model, workspace: workspace) { _ in NSMenu() }
    defer { controller.quit(); controller.window.close() }
    _ = try workspace.newNote()
    settle(1)
    // A check's app is never in front; `take` only acts for the key window.
    object_setClass(controller.window, KeyWindow.self)
    let view = controller.noteView as! NoteDetailView, text = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40)), field = NSTextField(frame: NSRect(x: 0, y: 50, width: 200, height: 24))
    controller.window.contentView!.addSubview(text); controller.window.contentView!.addSubview(field)
    view.liveAnswer = LiveAnswer()
    let escape = keyPress(53, "\u{1b}", in: controller.window)
    controller.window.makeFirstResponder(text)
    try check(controller.take(key: escape, in: controller.window), "escape: with the text holding the keys it stops the answer")
    controller.window.makeFirstResponder(field)
    try check(field.currentEditor() != nil && !controller.take(key: escape, in: controller.window), "escape: a field that has the keys gets it first")
}

// MARK: Waiting, and one answer

/// A canned source that says when each batch of the drawing has been handed over, and when it started over.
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
    var shown: Bool { view.liveAnswer.map { !$0.stopped } ?? false }
    /// Nothing of an answer being waited for is on screen.
    var bare: Bool { view.liveAnswer == nil && view.liveCard == nil }
    var line: String { view.liveAnswer?.line?.shown ?? "" }
    func sketched() -> Int { (try? items())?.filter { if case .sketch = $0.body { return true }; return false }.count ?? 0 }
    /// Nothing drawn, nothing kept, nothing stored; "Stopped" stands.
    func stoppedClean(_ what: String) throws {
        settle(0.8)
        try check(view.liveAnswer?.stopped == true && view.liveCard?.buttons == ["Stopped", "Ask again"] && !view.waiting && view.sketchPen.wetStrokes.isEmpty
                  && !view.sketchPen.active && !companion.passInFlight && sketched() == 0,
                  "\(what): \(view.liveCard?.buttons ?? []), wet \(view.sketchPen.wetStrokes.count), pen \(view.sketchPen.active), stored \(sketched())")
    }
    func select() { editor.setSelectedRange(NSRange(location: 0, length: 9)) }
}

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

@MainActor private func waitLineChecks() throws {
    try moving {
        let page = try Page("A passage to draw.\n\nThe paragraph after it.")
        page.select()
        let source = Told(CannedSketch.diagram)
        var first: (line: String, row: [String], pen: Bool, gap: Bool)?, roomWhileDrawing = false
        source.told = {
            if first == nil, page.shown { first = (page.line, page.view.liveCard?.buttons ?? [], page.view.waiting, !page.view.documentEditor.imageGaps.isEmpty) }
            if page.view.sketchPen.active, (page.view.liveAnswer?.drawing ?? 0) > 0 { roomWhileDrawing = true }
        }
        page.companion.sketch(source: source)
        try spinMainLoop("the sketch is stored", timeout: 60) {
            if (page.view.liveAnswer?.drawing ?? 0) > 0 { roomWhileDrawing = true }
            return page.sketched() == 1 && !page.view.sketchPen.active
        }
        settle(0.5)
        try check(first?.line == "Reading your question" && first?.row == ["Stop", "or press esc"] && first?.pen == true && first?.gap == true,
                  "wait: plain words, the pen and Stop, in their own room (\(String(describing: first)))")
        try check(roomWhileDrawing && page.bare, "wait: the drawing gets its room, and the wait goes once it is stored")
        let stored = page.view.liveCard == nil ? try page.items().first { if case .sketch = $0.body { return true }; return false } : nil
        let card = stored.flatMap { sketch in page.view.answerCard(sketch.id) }
        try check(card.map { $0.buttons == ["Reply", "Fold", "Remove"] && $0.content.drawing > 0 && !$0.content.caption.isEmpty } == true,
                  "wait: a drawing alone has its caption and the row (\(card?.buttons ?? []), \(card?.content.caption ?? "-"))")
        page.rig.model.onChange = nil
    }
}

@MainActor private func waitRestartChecks() throws {
    try moving {
        for after in [3, 0] {
            let page = try Page("A passage to draw.")
            page.select()
            let source = Told(CannedSketch.diagram, chunk: after == 0 ? 8 : 100, delayMs: 5, restartAfter: after)
            var said: (line: String, strokes: Int, wet: Int)?
            source.restarted = { said = (page.line, page.companion.sketchStrokeCount, page.view.sketchPen.wetStrokes.count) }
            page.companion.sketch(source: source)
            try spinMainLoop("the second attempt is stored", timeout: 60) { page.sketched() == 1 && !page.view.sketchPen.active }
            try check(said?.line == "No answer yet, asking again" && said?.strokes == 0 && said?.wet == 0, "restart after \(after): it is said and all of it goes (\(String(describing: said)))")
            try check(page.bare, "restart after \(after): then it draws again")
            page.rig.model.onChange = nil
        }
    }
}

/// A script whose answer is a sketch brief and a reply, then the drawing.
private let briefed = [#"{"type":"sketch","about":"How the calls branch."}"#,
                       #"{"type":"reply","threadID":"{{thread}}","text":"Each call makes two more."}"#,
                       "-----", CannedSketch.diagram].joined(separator: "\n")

/// Words first, then the drawing under them, on one anchor; x takes both, and one Undo brings both back.
@MainActor private func oneAnswerChecks() throws {
    try moving {
        let page = try Page("The calls form a tree.")
        page.companion.debugScript(briefed, chunk: 40, delayMs: 250, askNow: false)
        settle(0.3); page.select(); page.companion.ask()
        try spinMainLoop("the brief", timeout: 20) { page.line == "How the calls branch" }
        var together = false
        try spinMainLoop("the answer and its drawing are stored", timeout: 60) {
            if page.view.liveAnswer?.typing == true, !page.view.sketchPen.wetStrokes.isEmpty { together = true }
            return page.sketched() == 1 && !page.view.sketchPen.active && !page.companion.passInFlight
        }
        settle(1)
        try check(!together, "one: the pen never draws while the words are typed")
        let items = try page.items()
        guard let thread = items.first(where: { if case .marginNote = $0.body { return true }; return false }), case .marginNote(let anchor, _, _, _, _, _) = thread.body,
              let sketch = items.first(where: { if case .sketch = $0.body { return true }; return false }), case .sketch(let under, _, _, _, _, _, _) = sketch.body
        else { throw CheckFailure(description: "one: no answer stored") }
        try check(anchor == under && items.filter { if case .anchor = $0.body { return true }; return false }.count == 1, "one: words and drawing share their anchor")
        let card = page.view.answerCard(thread.id)
        try check(card?.content.messages.map(\.text) == ["Each call makes two more."], "one: the words stand once (\(card?.content.messages.map(\.text) ?? []))")
        try check(page.bare && card.map { $0.content.drawing > 0 && !$0.content.words.isEmpty && $0.drawingTop > 0 } == true, "one: one card, the drawing under the words")
        page.companion.removeAnswer(anchor)
        try spinMainLoop("x", timeout: 10) { (try? page.items())?.isEmpty == true }
        page.notebook.undoStep(note: page.id, redo: false)
        try spinMainLoop("Undo brings both back", timeout: 10) { (try? page.items())?.count == items.count }
        page.rig.model.onChange = nil
    }
}

/// Cmd-Z with the caret in the text takes back the newest thing, whatever it was: x first, then the typing before it.
@MainActor private func undoNewestChecks() throws {
    let page = try Page("A passage to draw.")
    page.select()
    page.companion.sketch(source: CannedSketchSource(CannedSketch.thing, chunk: 400, delayMs: 1))
    try spinMainLoop("drawn", timeout: 60) { page.sketched() == 1 && !page.view.sketchPen.active }
    page.editor.setSelectedRange(NSRange(location: page.editor.string.utf16.count, length: 0))
    page.editor.insertText(" Typed.", replacementRange: page.editor.selectedRange())
    settle(1.5)
    let sketch = try page.items().first { if case .sketch = $0.body { return true }; return false }!
    guard case .sketch(let anchor, _, _, _, _, _, _) = sketch.body else { return }
    page.companion.removeAnswer(anchor)
    try spinMainLoop("x", timeout: 10) { page.sketched() == 0 }
    func step(_ name: String, _ what: String, _ done: @escaping () -> Bool) throws {
        settle(0.3)
        page.editor.perform(Selector((name)), with: nil)
        try spinMainLoop("\(name): \(what)", timeout: 10, until: done)
    }
    try step("undo:", "x first") { page.sketched() == 1 && page.editor.string.hasSuffix(" Typed.") }
    try step("undo:", "then the typing") { page.sketched() == 1 && !page.editor.string.contains("Typed") }
    try step("redo:", "the typing first") { page.sketched() == 1 && page.editor.string.hasSuffix(" Typed.") }
    try step("redo:", "then x") { page.sketched() == 0 }
    page.rig.model.onChange = nil
}

@MainActor private func waitAskStopChecks() throws {
    try moving {
        let page = try Page("The calls form a tree.")
        page.companion.debugScript(briefed, chunk: 8, delayMs: 300, askNow: false)
        settle(0.3); page.select(); page.companion.ask()
        try spinMainLoop("waiting", timeout: 20) { page.shown && page.companion.passInFlight }
        page.companion.stopWriting()
        try spinMainLoop("stopped", timeout: 10) { !page.companion.passInFlight }
        settle(0.8)
        try check((try page.items()).isEmpty && page.view.liveAnswer?.stopped == true && !page.view.sketchPen.active, "ask stop: nothing is kept, and it says so")
        page.companion.debugScript(briefed, chunk: 200, delayMs: 5, askNow: false)
        settle(0.3)
        page.companion.askAgain()
        try spinMainLoop("asked again and answered", timeout: 60) { page.sketched() == 1 && !page.view.sketchPen.active && !page.companion.passInFlight }
        page.rig.model.onChange = nil
    }
}

@MainActor private func waitStopChecks() throws {
    try moving {
        let page = try Page("A passage to draw.")
        page.select()
        page.companion.sketch(source: CannedSketchSource(CannedSketch.thing, chunk: 40, delayMs: 100))
        try spinMainLoop("waiting", timeout: 10) { page.shown }
        try check(page.companion.sketchStrokeCount == 0, "stop: mid-wait")
        page.companion.stopWriting()
        try page.stoppedClean("stop mid-wait")
        page.companion.askAgain()
        try spinMainLoop("drawing", timeout: 20) { !page.view.sketchPen.wetStrokes.isEmpty }
        page.companion.stopWriting()
        try page.stoppedClean("stop mid-draw")
        // The engine's pass goes with it.
        page.companion.debugScript(CannedSketch.thing, chunk: 40, delayMs: 200, askNow: false)
        settle(0.3); page.select()
        page.companion.sketch()
        try spinMainLoop("the pass", timeout: 20) { page.companion.passInFlight && page.shown }
        page.companion.stopWriting()
        try page.stoppedClean("stop the engine's")
        page.editor.setSelectedRange(NSRange(location: page.editor.string.utf16.count, length: 0))
        page.editor.insertText(" More.", replacementRange: page.editor.selectedRange())
        settle(0.5)
        try check(page.bare, "stop: Stopped goes when the owner writes on")
        page.rig.model.onChange = nil
    }
}

@MainActor private func waitQuietReadChecks() throws {
    try moving {
        let decision = #"{"decision":"speak","reason":"r","kind":"picture"}"#
        for stalled in [false, true] {
            let what = "quiet read, \(stalled ? "stalled" : "refused")"
            let provider = Scripted(sideBySide: false) { request, _ in
                switch "\(request.purpose)" {
                case "gate": [(0.1, decision)]
                case "ink": stalled ? [(0.05, "SAY A tree.\n"), (30, " ")] : [(0.05, "SAY A tree.\n"), (0.3, "NONE\n")]
                default: [(0.1, #"{"type":"quiet"}"# + "\n")]
                }
            }
            let page = try Page("The calls form a tree.", provider: provider, deadlines: InkDeadlines(hedge: 0.2, firstByte: 0.5, stall: 0.5))
            page.companion.debugMode(2)
            settle(0.5)
            var showed = false, read = false, events: [String] = []
            // Nothing until the gate has said there is something to say.
            @MainActor func sample() {
                if events.contains(where: { $0.contains("gate(") }) { return }
                if page.view.liveAnswer != nil || page.view.sketchPen.active || !page.view.sketchPen.tip.isHidden || !page.view.documentEditor.imageGaps.isEmpty { showed = true }
            }
            // Before each output is handled: the state the one before left.
            page.companion.trace = { events.append($0); sample() }
            // A question: a short sentence with no sign starts no read.
            page.editor.setSelectedRange(NSRange(location: page.editor.string.utf16.count, length: 0))
            page.editor.insertText(" Why does each call make two?", replacementRange: page.editor.selectedRange())
            try spinMainLoop("a read comes and goes", timeout: 40) {
                if page.companion.passInFlight { read = true }
                sample()
                return read && !page.companion.passInFlight
            }
            settle(0.5); sample()
            // A drawing nobody asked for is not asked for again: a stall ends it as a refusal does.
            try check(events.contains { $0.contains("ink(say)") } && events.contains { $0.contains("ink(refused") } && !events.contains { $0.contains("ink(restart)") },
                      "\(what): the caption came, then it failed (\(events))")
            try check(!showed && page.bare && !page.view.sketchPen.active && page.view.documentEditor.imageGaps.isEmpty,
                      "\(what): no line, row or pen while it reads, and nothing left after")
            page.rig.model.onChange = nil
        }
    }
}

/// Handwriting is "writing" and keeps no room; a refused drawing with nothing to follow leaves nothing.
@MainActor private func waitWordsChecks() throws {
    try moving {
        let page = try Page("Solve it.")
        try write(page)
        let overlay = page.overlay
        @MainActor func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { overlay.toView(CGRect(x: x, y: y, width: 1, height: 1)).origin }
        page.lasso([at(260, 860), at(880, 860), at(880, 1000), at(260, 1000)])
        page.companion.sketch(source: CannedSketchSource(CannedSketch.marks, chunk: 8, delayMs: 100))
        try spinMainLoop("the marks are asked for", timeout: 20) { page.shown }
        try check(page.line == "Reading your writing" && page.view.liveAnswer?.box != nil && page.view.documentEditor.imageGaps.isEmpty,
                  "words: handwriting alone, with no room kept (\(page.line))")
        page.companion.stopWriting()

        // A canned refusal has no words to follow.
        let plain = try Page("A passage to draw.")
        plain.select()
        plain.companion.sketch(source: CannedSketchSource(CannedSketch.refused, chunk: 8, delayMs: 5))
        try spinMainLoop("asked", timeout: 10) { plain.shown }
        try spinMainLoop("refused", timeout: 10) { plain.bare && !plain.view.sketchPen.active }

        let words = #"{"type":"margin","quote":"passage","kind":"explanation","text":"It is a passage."}"# + "\n"
        @MainActor func note(_ page: Page) -> Bool { (try? page.items())?.contains { if case .marginNote = $0.body { return true }; return false } == true }
        let refused = try Page("A passage to draw.")
        refused.companion.debugScript(CannedSketch.refused + "\n-----\n" + words, chunk: 24, delayMs: 200, askNow: false)
        settle(0.3); refused.select()
        refused.companion.sketch()
        try spinMainLoop("answered in words", timeout: 30) { note(refused) && !refused.companion.passInFlight }
        settle(1)
        try check(refused.bare && refused.sketched() == 0, "words: the wait goes with the pass")
        page.rig.model.onChange = nil; plain.rig.model.onChange = nil; refused.rig.model.onChange = nil
    }
}

/// A scripted route: per request, what each says and after how long. A silent ink stream counts when its reader ends it.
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

/// Every request a provider was asked, in order: what it was for and the pictures it carried.
private final class Asked: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [(purpose: String, pictures: [String])] = []
    var purposes: [String] { lock.withLock { all.map(\.purpose) } }
    var pictures: [[String]] { lock.withLock { all.map(\.pictures) } }
    func provider(_ say: @escaping @Sendable (String) -> Scripted.Say) -> Scripted {
        Scripted(sideBySide: false) { [self] request, _ in
            let purpose = "\(request.purpose)"
            lock.withLock { all.append((purpose, request.images.map(\.id))) }
            return say(purpose)
        }
    }
}
private let speakPicture = #"{"decision":"speak","reason":"r","kind":"picture"}"#
private let marginAboutCalls = #"{"type":"margin","quote":"calls","kind":"question","text":"Why two?"}"# + "\n"
@MainActor private func add(_ words: String, to page: Page) {
    page.editor.setSelectedRange(NSRange(location: page.editor.string.utf16.count, length: 0))
    page.editor.insertText(words, replacementRange: page.editor.selectedRange())
}
private func noteCount(_ items: [CompanionItemView]) -> Int {
    items.filter { if case .marginNote = $0.body { return !$0.tombstone }; return false }.count
}

/// The most one pause can cost, writing beside a request, and the edited passage.
@MainActor private func pauseSpendChecks() throws {
    let asked = Asked()
    let provider = asked.provider { purpose in
        switch purpose {
        case "gate": [(0.1, speakPicture)]
        case "ink": [(0.1, "NONE\n")]
        default: [(0.1, marginAboutCalls)]
        }
    }
    let page = try Page("The calls form a tree.", provider: provider)
    page.companion.debugMode(2)
    settle(0.5)
    add(" Why does each call make two?", to: page)
    try spinMainLoop("the question is answered", timeout: 30) { ((try? page.items()).map(noteCount) ?? 0) == 1 }
    settle(3)
    try check(asked.purposes == ["gate", "ink", "answer"], "pause: the read, one drawing and the words after it, no more (\(asked.purposes))")
    let answers = companionAnswers(items: try page.items())
    try check(!answers.isEmpty && answers.allSatisfy { $0.began == .question && $0.stand == .inText }, "pause: the note keeps why it spoke (\(answers))")
    try check(page.companion.settingsMeter.selfUnmetered == 3, "pause: each is counted as Syncr's own")

    // A read not yet writing gives way to the next word.
    let dropped = Asked()
    let slow = dropped.provider { _ in [(2, speakPicture)] }
    let reading = try Page("The calls form a tree.", provider: slow)
    reading.companion.debugMode(2)
    settle(0.5)
    add(" Why?", to: reading)
    try spinMainLoop("the read starts", timeout: 10) { reading.companion.passInFlight && dropped.purposes == ["gate"] }
    add(" And", to: reading)
    try check(!reading.companion.passInFlight, "pause: writing on drops the read at once")

    // What was asked for goes on, and lands in the same place though words went in above it.
    let answered = Asked()
    let late = answered.provider { _ in [(1, marginAboutCalls)] }
    let asking = try Page("The calls form a tree.", provider: late)
    asking.editor.setSelectedRange(NSRange(location: 0, length: asking.editor.string.utf16.count))
    asking.companion.ask()
    try spinMainLoop("the ask is out", timeout: 10) { asking.companion.passInFlight }
    asking.editor.setSelectedRange(NSRange(location: 0, length: 0))
    asking.editor.insertText("Note. ", replacementRange: asking.editor.selectedRange())
    try check(asking.companion.passInFlight, "pause: an ask goes on while they write")
    try spinMainLoop("its answer still comes", timeout: 20) { !asking.companion.passInFlight && ((try? asking.items()).map(noteCount) ?? 0) == 1 }
    try check(companionAnswers(items: try asking.items()).allSatisfy { $0.began == nil }, "pause: an asked answer says nobody began it")
    // Asking covers what was written: no read of it afterwards.
    let covered = Asked()
    let once = covered.provider { _ in [(0.1, marginAboutCalls)] }
    let both = try Page("The calls form a tree.", provider: once)
    both.companion.debugMode(2)
    settle(0.5)
    add(" Why?", to: both)
    both.companion.ask()
    try spinMainLoop("the ask is answered", timeout: 20) { !both.companion.passInFlight && ((try? both.items()).map(noteCount) ?? 0) == 1 }
    both.companion.lastRead = -.infinity
    settle(3.5)
    try check(covered.purposes == ["answer"], "pause: asked writing is not read again (\(covered.purposes))")
    for page in [page, reading, asking, both] { page.rig.model.onChange = nil }
}

/// No request at all: "when I ask", off, offline, another app in front, the share used, and a note only looked at.
@MainActor private func pauseSilentChecks() throws {
    let asked = Asked()
    let provider = asked.provider { _ in [(0.1, speakPicture)] }
    var pages: [Page] = []
    func page(_ mode: Int) throws -> Page {
        let page = try Page("The calls form a tree.", provider: provider)
        page.companion.debugMode(mode); settle(0.3); pages.append(page)
        return page
    }
    add(" Why?", to: try page(1))
    add(" Why?", to: try page(0))
    let offline = try page(2); offline.companion.online = { false }; add(" Why?", to: offline)
    let behind = try page(2); behind.companion.inFront = { false }; add(" Why?", to: behind)
    let spent = try page(2)
    var meter = BudgetMeter(day: BudgetMeter.dayKey(), requestLimit: 2)
    meter.record(Usage(reported: false), day: BudgetMeter.dayKey(), byItself: true)
    spent.companion.debugSpend(meter)
    add(" Why?", to: spent)
    _ = try page(2)     // only looked at
    let merged = try page(2)
    try write(merged)   // strokes that did not come from this Mac's pen
    settle(4)
    try check(asked.purposes.isEmpty, "pause: silent in all of these (\(asked.purposes))")
    try check(pages[0].companion.debugKept == 0 && pages[1].companion.debugKept == 0, "pause: nothing written is kept in when I ask, or off")
    try check(spent.view.answers.spent && spent.view.answers.mode == .thinksWithYou, "pause: the used share is said under the title")
    try check(pages[0].view.answers.mode == .whenAsked && !pages[0].view.answers.spent && pages[1].view.answers.mode == nil, "pause: the choice shows beside the title, and not when off")
    for page in pages { page.rig.model.onChange = nil }
}

/// A noticed answer arrives folded, and Syncr stays quiet until the owner has opened it.
@MainActor private func noticedChecks() throws {
    let page = try Page("The calls form a tree.")
    let text = page.editor.string
    _ = try editAndWait(page.rig.model, page.id) { try CompanionStore.apply([.margin(quote: "calls", kind: "explanation", text: "Twice.")], note: $0, reader: "Editor", expectedText: text, readingAlong: true, began: .noticed) }
    let items = try page.items()
    guard let answer = companionAnswers(items: items).first else { throw CheckFailure(description: "noticed: no answer stored") }
    try check(answer.stand == .folded && answer.began == .noticed && CompanionStore.unopenedNoticed(items), "noticed: folded, and not yet opened")
    func put(_ to: StandTo) throws {
        let items = try page.items()
        _ = try editAndWait(page.rig.model, page.id) { _ = try $0.submit(command: standCommand(items: items, anchorId: answer.anchorId, to: to)) }
    }
    try put(.inText)
    try check(!CompanionStore.unopenedNoticed(try page.items()), "noticed: opened")
    try put(.folded)
    try check(!CompanionStore.unopenedNoticed(try page.items()), "noticed: folded again by the owner is still opened")
    page.rig.model.onChange = nil
}

/// A sum written by hand: the first look gets the new writing alone, the answer the page.
@MainActor private func pauseHandwritingChecks() throws {
    let asked = Asked()
    let provider = asked.provider { purpose in
        purpose == "gate" ? [(0.1, #"{"decision":"speak","reason":"r","kind":"explanation"}"#)]
            : [(0.1, #"{"type":"margin","quote":"Sum","kind":"explanation","text":"Twelve."}"# + "\n")]
    }
    let page = try Page("Sum below.", provider: provider)
    page.companion.debugMode(2)
    settle(0.5)
    var saved = 0
    for y in [Float(900), 940] {
        let samples = try encodeSamples(channels: SampleChannels(x: (0...8).map { 300 + Float($0) * 10 }, y: Array(repeating: y, count: 9),
                                                                 pressure: Array(repeating: 0.5, count: 9), elapsedMs: (0...8).map { UInt32($0) * 8 }, tilt: nil, orientation: nil))
        page.rig.model.appendLiveStroke(StrokeCommit(noteId: page.id, sheetId: page.rig.model.drawing!.sheetId!, strokeId: newId(),
                                                     brush: Brush(family: .pen, size: .medium, colour: .ink), samples: samples)) { if case .success = $0 { saved += 1 } }
    }
    try spinMainLoop("the two strokes are saved", timeout: 10) { saved == 2 }
    page.rig.model.reloadInPlace(id: page.id)
    let began = Date()
    try spinMainLoop("the sum is answered", timeout: 30) { ((try? page.items()).map(noteCount) ?? 0) == 1 }
    try check(Date().timeIntervalSince(began) >= 5, "pause: an = waits 6 s")
    try check(asked.purposes == ["gate", "answer"] && asked.pictures[0] == ["new-writing"] && asked.pictures[1].contains("ink-page"), "pause: the new writing, then the page (\(asked.pictures))")
    page.rig.model.onChange = nil
}
