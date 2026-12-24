import AppKit
import SyncrCore
import SyncrCompanion

/// One sketch being drawn for the open note: its passage as it read when asked, and what the core has staged.
@MainActor final class SketchRun {
    let noteID: String, text: String, span: ByteSpan, stage: SketchStage
    /// Where the passage ends now; words typed above it move it.
    var passageEnd: Int
    /// Marks on handwriting: the tagged crop, the typed passage caught with it, and what was asked.
    var crop: TaggedCrop?
    var passage: ByteSpan?
    /// The words it was told, and the lines of the drawing it changes.
    var instruction = "", earlier = ""
    var task: Task<Void, Never>?
    /// The canned drawing in the engine's place, kept for a redirect.
    var source: (any SketchSource)?
    /// What a read-along brought before there was a stroke to show.
    var kept: [SketchEvent] = []
    var wait = Waiting()
    /// The ask thread whose words this drawing follows: it is stored on their anchor.
    var thread: String?
    /// How far below its anchor the sketch reaches, once known.
    var height: CGFloat?
    var storing = false
    /// When the engine was asked and when its drawing was whole, for the trace; nil for a canned one.
    var asked: Double?, inkDone: Double?
    /// Why Syncr is drawing it by itself; nil: asked.
    var began: Began?
    /// The pen has been sent to the anchor; and the pass (or the canned feed) is over, so the sketch may be kept.
    var begun = false, finished = false
    init(noteID: String, text: String, span: ByteSpan, passageEnd: Int, stage: SketchStage) {
        self.noteID = noteID; self.text = text; self.span = span; self.passageEnd = passageEnd; self.stage = stage
    }
}

// MARK: Sketches and marks on handwriting

extension CompanionController {
    /// "Sketch This Selection" and `/sketch`: the companion draws under the passage with its pen, and the sketch is kept, as the
    /// companion's strokes, only once it is whole. It goes to the engine's ink pass (a refused drawing is answered in words);
    /// `source` feeds a canned drawing instead (the debug control).
    package func sketch(source: (any SketchSource)? = nil) { sketch("", typed: false, over: detail.companionPage.ink, source: source) }
    /// "Sketch with Instruction…": the same, told in the owner's words what to draw.
    package func sketchWithInstruction() {
        guard let s = snapshot, CompanionStore.settings(s).mode != .off else { setStatus("Companion is off for this note"); return }
        guard let id = noteID else { return }
        // A read-along pass does not stand in the way: it gives way when the sheet is answered.
        guard pass?.reading ?? (sketchRun == nil) else { setStatus(Self.stillAnswering); return }
        // A click in the sheet puts a handwriting choice away: it is kept from here.
        let choice = detail.companionPage.ink
        prepareSketch()
        SheetDialog.prompt(over: detail.window, title: "Sketch with Instruction", initial: "", placeholder: "a sequence diagram, a side view…", ok: "Sketch") { [weak self] answer in
            guard self?.noteID == id else { if answer != nil { self?.setStatus(Self.anotherNote) }; return }
            self?.sketch(instructed: answer, over: choice)
        }
    }
    /// The sheet's answer. Cancel, or nothing typed, does nothing.
    package func sketch(instructed answer: String?, over choice: CompanionInkChoice?, under: String? = nil, source: (any SketchSource)? = nil) {
        let words = answer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !words.isEmpty { sketch(words, typed: true, over: choice, under: under, source: source) }
    }
    private static let stillAnswering = "The companion is still answering", anotherNote = "Another note is shown: nothing was sketched"
    /// Whether a sketch of note `id` may start now. A one-tap Sketch that may not does nothing. Words the owner typed are never dropped
    /// without saying why, and a read-along pass gives way to them; an ask or another sketch does not.
    private func mayStart(_ id: String, typed: Bool) -> Bool {
        if typed, noteID == id {
            if let state = pass, state.reading { end(state, commit: false, cancelEngine: true) }
            if sketchRun == nil { stopReplay() }
        }
        let why: String? = noteID != id ? Self.anotherNote
            : !model.isWritable(id) ? "This note cannot be changed now"
            : pass != nil || sketchRun != nil || detail.sketchPen.active ? Self.stillAnswering : nil
        if typed, let why { setStatus(why) }
        return why == nil
    }
    func sketch(_ instruction: String, typed: Bool, over choice: CompanionInkChoice?, under: String? = nil, source: (any SketchSource)?) {
        guard let s = snapshot, CompanionStore.settings(s).mode != .off else { setStatus("Companion is off for this note"); return }
        if let choice { sketchMarks(choice, instruction: instruction, typed: typed, source: source); return }
        guard let id = noteID, mayStart(id, typed: typed) else { return }
        if source == nil, recordedProvider == nil, !preferences.hasBothModels { setStatus("Choose a model in Settings, under Companion"); showSettings(); return }
        if source == nil { prepareSketch() }
        detail.documentEditor.flush()
        notebook.flushAll { [weak self] ok in
            guard let self, ok, self.mayStart(id, typed: typed) else { return }
            let text = self.detail.documentEditor.textView.string
            guard !text.isEmpty, let span = self.selection(in: text, under: under), let run = self.makeSketchRun(id, text: text, span: span) else { self.setStatus("Select a passage to sketch"); return }
            run.instruction = instruction; run.source = source
            self.start(run)
        }
    }
    private func start(_ run: SketchRun) {
        sketchRun = run
        beginSketchPen(run)
        if let source = run.source { feed(source, into: run); return }
        startPass(.sketch, passage: run.crop == nil ? run.span : run.passage, sketch: run)
        if pass == nil, sketchRun === run { endSketch(run) }
    }
    /// A canned drawing in the engine's place.
    private func feed(_ source: any SketchSource, into run: SketchRun) {
        setStatus("Sketching…")
        run.task = Task { [weak self] in
            await source.run(run.stage, deliver: { self?.sketchEvents($0, run) }, restart: { self?.restartSketch(run) })
            guard let self, self.sketchRun === run else { return }
            run.finished = true; self.storeSketchIfWhole(run)
        }
    }
    /// The request stalled and is being made again: every stroke given so far goes, from the staging and from the screen. The run and
    /// the room kept under its paragraph stay, so the text below does not move until the next layout is known.
    func restartSketch(_ run: SketchRun) {
        guard sketchRun === run, !run.storing else { return }
        do { try run.stage.restart() } catch { endSketch(run); return }
        run.inkDone = nil
        run.wait.again = true; run.wait.answeredAt = nil; run.wait.decision = nil
        guard run.begun else { return }
        beginSketchPen(run)
    }

    /// The run goes. A pass that only draws is cancelled with it; an ask's words are not the drawing's to lose, so its pass runs to
    /// its own end with the engine told to draw nothing.
    func drop(_ run: SketchRun) {
        let state = pass.flatMap { $0.sketch === run ? $0 : nil }
        endSketch(run)
        guard let state else { return }
        state.sketch = nil
        if state.sketchOnly || state.reading { end(state, commit: false, cancelEngine: true); return }
        if let engine = engines[state.noteID] { inOrder { await engine.dropSketch() } }
    }

    // MARK: Marks on handwriting (slice 5, on the page)

    /// The pill opened over handwriting: the crop and the core's clusters are made now, off the main thread, and thrown away if the
    /// pill closes.
    func inkChosen(_ choice: CompanionInkChoice?) {
        if preparedInk?.choice == choice { return }
        preparedInk?.task.cancel(); preparedInk = nil
        guard let choice else { return }
        preparedInk = (choice, Task { [weak self] in await self?.taggedCrop(choice) ?? nil })
        prepareSketch()
    }
    /// The tagged picture of `choice` and its clusters; nil when there is no handwriting of the owner's there.
    func taggedCrop(_ choice: CompanionInkChoice) async -> TaggedCrop? {
        // Nothing here reads the note: a stroke from the pad would queue behind that on the library's worker.
        guard let hand = detail.handwriting(choice) else { return nil }
        let strokes = hand.strokes, chosen = hand.chosen
        let clusters = await Task.detached(priority: .userInitiated) { TaggedCrop.clusters(strokes, chosen: chosen) }.value
        guard !Task.isCancelled, !clusters.isEmpty else { return nil }
        // Room for the tags round what was chosen.
        let region = chosen.insetBy(dx: -48, dy: -48)
        let shown = CanvasRegion(x: Double(region.minX), y: Double(region.minY), width: Double(region.width), height: Double(region.height))
        // Typed text caught in the loop belongs in the picture, which TextKit draws on the main thread. Handwriting alone needs none.
        let png: Data?
        if choice.text != nil, let s = snapshot { png = await CompanionPage.image(snapshot: s, selection: nil, strokes: hand.drawn, region: shown, tags: clusters, gaps: detail.documentEditor.imageGaps) }
        else { png = await CompanionPage.ink(hand.drawn, region: shown, tags: clusters) }
        guard !Task.isCancelled, let png else { return nil }
        let marked = Set(clusters.flatMap(\.strokes))
        return TaggedCrop(chosen: chosen, region: region, sheetID: hand.sheetID, clusters: clusters,
                          obstacles: hand.others + strokes.filter { !marked.contains($0.markId) }.map(\.bounds), heads: hand.heads, png: png)
    }
    /// Sketch (or Ask) over handwriting: marks on the owner's strokes, from the tagged crop. `source` feeds a canned drawing instead.
    func sketchMarks(_ choice: CompanionInkChoice, instruction: String, typed: Bool = false, source: (any SketchSource)? = nil) {
        guard let id = noteID, mayStart(id, typed: typed) else { return }
        if source == nil, recordedProvider == nil, !preferences.hasBothModels { setStatus("Choose a model in Settings, under Companion"); showSettings(); return }
        // The pill is about to close, which throws the preparation away: take it first.
        let ready = preparedInk?.choice == choice ? preparedInk?.task : nil
        preparedInk = nil
        detail.documentEditor.flush()
        notebook.flushAll { [weak self] ok in
            guard ok, let self else { return }
            Task { [weak self] in
                guard let self else { return }
                let crop: TaggedCrop?
                if let ready { crop = await ready.value } else { crop = await self.taggedCrop(choice) }
                guard self.mayStart(id, typed: typed) else { return }
                let text = self.detail.documentEditor.textView.string
                guard let crop, let stage = try? SketchStage(request: self.detail.marksRequest(anchorID: newId(), seed: .random(in: 0 ... .max), crop: crop)) else {
                    self.setStatus("There is no handwriting there to mark"); return
                }
                let passage = choice.text.flatMap { CompanionRequestBuilder.selection($0, in: text) }
                let run = SketchRun(noteID: id, text: text, span: passage ?? ByteSpan(start: 0, end: 0), passageEnd: 0, stage: stage)
                run.crop = crop; run.passage = passage; run.instruction = instruction; run.source = source
                self.start(run)
            }
        }
    }
    /// A Sketch looks likely (a passage was selected, or the command is opening): the engine starts the ink model's process now, at most
    /// once every ten seconds, so the sketch does not pay a cold start.
    package func prepareSketch() {
        guard let id = noteID, let s = snapshot, CompanionStore.settings(s).mode != .off, let engine = engines[id],
              ProcessInfo.processInfo.systemUptime - lastSketchPrepare > 10 else { return }
        lastSketchPrepare = ProcessInfo.processInfo.systemUptime
        inOrder { await engine.prepareSketch() }
    }
    /// Where a sketch of `span` will go, laid out now: the engine's reader runs on its own actor and cannot ask the view.
    func makeSketchRun(_ id: String, text: String, span: ByteSpan) -> SketchRun? {
        let end = CompanionRequestBuilder.passageEnd(span, in: text)
        let request = detail.sketchRequest(anchorID: newId(), passageEnd: end, seed: .random(in: 0 ... .max))
        guard let stage = try? SketchStage(request: request) else { return nil }
        let run = SketchRun(noteID: id, text: text, span: span, passageEnd: end, stage: stage)
        // The drawing above, which the words may ask to change.
        if let s = snapshot, let block = s.textBlocks.first(where: { $0.role == .document && !$0.tombstone }) {
            run.earlier = earlierSketch(items: s.companionItems, blockId: block.id, at: UInt32(span.end))
        }
        return run
    }
    /// The drawing may now be shown: the waiting pen stands where the answer will, until the first stroke.
    func beginSketchPen(_ run: SketchRun) {
        run.begun = true
        detail.liveAnchorY = CGFloat(run.stage.request.anchorY)
        detail.sketchPen.begin()
        detail.sketchPen.held = true
        detail.sketchPen.onCaption = { _ in }
        detail.sketchPen.onCaughtUp = { [weak self] in self?.notePenDone(run); self?.storeSketchIfWhole(run) }
        detail.sketchPen.onHandedOver = { [weak self] in
            guard let self, self.sketchRun === run else { return }
            self.sketchRun = nil
            self.detail.companionPage.refresh()
        }
        showLive()
    }
    /// `wordsFollow`: the pass answers a refusal in words itself (the engine's), so nothing is said here.
    func sketchEvents(_ events: [SketchEvent], _ run: SketchRun, wordsFollow: Bool = false) {
        guard sketchRun === run, !run.storing else { return }
        func pen(_ strokes: [SketchStroke]) -> [PenStroke] { strokes.compactMap { PenStroke($0, transform: InkAffine.identity) } }
        for event in events {
            switch event {
            case .say(let step, let caption):
                if run.wait.decision == nil, !caption.isEmpty { run.wait.decision = caption; showLive() }
                detail.sketchPen.add([], caption: (step, caption))
            case .drawn(_, let strokes):
                answered(run.wait)
                detail.sketchPen.add(pen(strokes))
                showLive()
            case .room(let b):
                // The text below makes room, again each time the drawing needs more.
                run.height = CGFloat(b.y + b.height - run.stage.request.anchorY)
                showLive()
            case .done:
                run.inkDone = ProcessInfo.processInfo.systemUptime
                detail.sketchPen.add([], last: true)
                notePenDone(run)
            case .refused:
                refuse(run, wordsFollow: wordsFollow)
            }
        }
    }
    /// The drawing is refused: nothing of it is left, and the words that answer instead are waited for in its place.
    func refuse(_ run: SketchRun, wordsFollow: Bool) {
        endSketch(run)
        if !wordsFollow { setStatus("Syncr could not sketch that") }
    }
    /// One trace line when a live sketch's last stroke is down, in ms since the ask, beside when its drawing was whole. Only with tracing on.
    private func notePenDone(_ run: SketchRun) {
        guard let asked = run.asked, let inkDone = run.inkDone, detail.sketchPen.caughtUp, !AppPreferences.shared.reducedMotion else { return }
        run.asked = nil
        penTrace?.note(purpose: "pen", ms: ["pen_done": (ProcessInfo.processInfo.systemUptime - asked) * 1000, "ink_done": (inkDone - asked) * 1000])
    }
    /// Stores the sketch once the drawing is whole and the pen has drawn it all; its played strokes stay until the stored ones are read back.
    func storeSketchIfWhole(_ run: SketchRun) {
        guard sketchRun === run, run.finished, !run.storing, let sketch = run.stage.staged, detail.sketchPen.caughtUp else { return }
        run.storing = true
        let span = run.span, text = run.text, note = run.noteID, crop = run.crop, thread = run.thread, began = run.began, stored = WorkerBox(false)
        edit(note, work: { handle in
            // A drawing that follows words is stored on their anchor: one answer.
            let items = try thread == nil ? [] : handle.snapshot().companionItems
            let onto = items.first { $0.id == thread && !$0.tombstone }.flatMap { item -> CompanionItemView? in
                guard case .marginNote(let anchor, _, _, _, _, _) = item.body else { return nil }
                return items.first { $0.id == anchor && !$0.tombstone }
            }
            let sketch = onto.map(sketch.onto) ?? sketch
            stored.set(try crop.map { try CompanionStore.storeMarks(sketch, over: $0, note: handle, began: began) } ?? CompanionStore.storeSketch(sketch, span: span, expectedText: text, note: handle, began: began))
        }) { [weak self] in
            guard let self, self.sketchRun === run else { return }
            guard stored.get() else { self.endSketch(run); return }
            self.setStatus("Ready")
            if self.detail.sketchPen.active { self.detail.sketchPen.handOver(sketch.recordID) } else { self.sketchRun = nil }
            self.model.reloadInPlace(id: note)
        }
    }
    /// Nothing of the sketch is left: not in the note, not on screen.
    func endSketch(_ run: SketchRun) {
        guard sketchRun === run else { return }
        run.task?.cancel(); run.begun = false; sketchRun = nil
        detail.sketchPen.clear()
        detail.companionPage.refresh()
        if status == "Sketching…" { setStatus("Ready") }
    }
    func stopReplay() {
        if let hidden = replayHidden {
            hidden.drawing.setOverlay { $0.hiddenSketches.remove(hidden.sketchID) }
            replayHidden = nil
        }
        if sketchRun == nil, detail.sketchPen.active { detail.sketchPen.clear() }
    }
    /// Typing, another note, or the companion turned off: a sketch not yet being stored is dropped (forced on note switch).
    func discardSketch(force: Bool = false) {
        if let run = sketchRun, force || !run.storing { endSketch(run) }
        stopReplay()
    }

    /// Plays a stored parametric sketch again in-memory (zero SQLite reads), hiding the cached render meanwhile.
    package func replaySketch(_ id: String) {
        guard sketchRun == nil, !detail.sketchPen.active, !AppPreferences.shared.reducedMotion, let s = snapshot,
              let drawing = model.drawing,
              let item = s.companionItems.first(where: { $0.id == id && !$0.tombstone }), case .sketch = item.body else { return }
        let offset = drawing.overlay.sketchOffsets[id] ?? .zero
        let strokes = SketchReplay.strokes(item.body, at: CGPoint(x: CGFloat(offset.x), y: CGFloat(offset.y)))
        guard let first = strokes.first else { return }
        drawing.setOverlay { $0.hiddenSketches.insert(id) }
        replayHidden = (drawing, id)
        let pen = detail.sketchPen
        pen.begin()
        pen.onCaption = { _ in }; pen.onHandedOver = {}
        pen.onCaughtUp = { [weak self] in self?.stopReplay() }
        pen.add(strokes, last: true)
    }
}
