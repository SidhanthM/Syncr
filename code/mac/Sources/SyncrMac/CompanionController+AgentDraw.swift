import AppKit
import SyncrCore
import SyncrCompanion

// `draw`, and `read_note` with `to_draw`: what the page knows is read on the main thread, the note is written on the library's
// worker, and the stored drawing is then played.

extension CompanionController {
    private static let stillOpening = "Syncr is still opening that note. Try again in a moment."
    /// Above the core's guide, which speaks of answering with lines.
    private static let guideHead = "To draw, call draw. The drawing lines the rest of this asks for go into draw's lines, not into your reply.\n\n"
    /// The core's reason; one that does not say what to do is about size.
    nonisolated private static func refusal(_ why: String) -> AgentRefusal { AgentRefusal(why.hasSuffix(".") ? why : why + ". Give fewer or shorter lines.") }

    /// The note is on screen with everything the page knows of it.
    private func shows(_ id: String) -> Bool {
        workspace.active == id && noteID == id && model.shownNote == id && snapshot != nil && model.drawing != nil && !model.loading
    }
    /// Waits up to 5 s for a note that is loading; false if it still is.
    private func settled(_ id: String) async -> Bool {
        for _ in 0..<100 {
            if workspace.active != id || shows(id) || model.refusedNote == id { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
    private func author(_ id: String) async -> String? {
        await withCheckedContinuation { done in model.readNote(id: id, work: { $0.agentAuthorId() }) { done.resume(returning: try? $0.get()) } }
    }

    // MARK: read_note

    func agentReadToDraw(_ id: String) async -> Result<AgentNote, AgentRefusal> {
        guard await settled(id) else { return .failure(AgentRefusal(Self.stillOpening)) }
        let stored: NoteSnapshot
        switch await agentSnapshot(id) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let s): stored = s
        }
        guard let mine = await author(id) else { return .failure(AgentRefusal("Syncr could not read that note.")) }
        let onScreen = shows(id), canvas = stored.kind == .canvas
        let drawings = DrawRead.changeable(stored.companionItems, mine: mine, standsFree: { sketchStandsFree(body: $0) }).map { (id: $0.id, lines: sketchLines(body: $0.body)) }
        var note = AgentNote(note: id, title: stored.title, text: "", canvas: canvas, onScreen: onScreen, guide: Self.guideHead + drawingGuide())
        func words(text: String, boxes: [String], selected: String?, ink: [(number: UInt32, box: CGRect, words: String?)] = []) -> String {
            DrawRead.words(title: stored.title, text: text, canvas: canvas, boxes: boxes, selected: selected, ink: ink, drawings: drawings)
        }
        let document = stored.textBlocks.first { $0.role == .document && !$0.tombstone }?.text ?? ""
        guard onScreen, let drawing = model.drawing, let snapshot else {
            note.words = words(text: document, boxes: stored.textBlocks.filter { $0.role == .free && !$0.tombstone }.map(\.text), selected: nil)
            return .success(note)
        }
        // Everything is read before the picture: another note may be shown by the time it is made.
        let places = detail.shownPlaces(), text = detail.documentEditor.textView.string, homes = drawing.homes
        let strokes = detail.ownerInk().sorted { ($0.markId ?? "") < ($1.markId ?? "") }
        let boxes = places.boxes.map(\.text)
        guard let crop = DrawRead.crop(view: detail.visibleCanvas, ink: strokes.map(CompanionPage.box)) else {
            note.words = words(text: text, boxes: boxes, selected: places.selected)
            return .success(note)
        }
        let region = SketchRect(crop), shown = drawing.inkStrokes, gaps = detail.documentEditor.imageGaps
        let chosen = strokes.filter { CompanionPage.box($0).intersects(crop) }
            .map { ClusterStroke(markId: $0.markId!, authorId: "owner", highlighter: $0.highlighter, bounds: SketchRect(CompanionPage.box($0))) }
        let clusters = await Task.detached(priority: .userInitiated) { strokeClusters(strokes: chosen, companion: "companion", region: region) }.value
        let canvasRegion = CanvasRegion(x: Double(crop.minX), y: Double(crop.minY), width: Double(crop.width), height: Double(crop.height))
        // The typed words stand beside their ink in a note; TextKit draws them, on the main thread.
        if !canvas, !text.isEmpty {
            note.png = await CompanionPage.image(snapshot: snapshot, selection: nil, strokes: shown, region: canvasRegion, tags: clusters, gaps: gaps, longest: DrawRead.mostPixels, thin: true)
        } else {
            note.png = await CompanionPage.ink(shown, region: canvasRegion, tags: clusters, longest: DrawRead.mostPixels, thin: true)
        }
        let anchors = homes.anchors, bytes = Array(text.utf8)
        let numbered = clusters.map { cluster -> (number: UInt32, box: CGRect, words: String?) in
            let of = Set(cluster.strokes)
            var beside: String?
            if !canvas, let tie = homes.ties.first(where: { of.contains($0.stroke) }), let anchor = anchors[tie.anchorId], anchor.start < anchor.end, Int(anchor.end) <= bytes.count {
                beside = String(decoding: bytes[Int(anchor.start)..<Int(anchor.end)], as: UTF8.self).components(separatedBy: "\n").first
            }
            let b = cluster.bounds
            return (cluster.number, CGRect(x: CGFloat(b.x), y: CGFloat(b.y), width: CGFloat(b.width), height: CGFloat(b.height)), beside)
        }
        note.ink = Dictionary(clusters.map { (Int($0.number), Set($0.strokes)) }, uniquingKeysWith: { a, _ in a })
        note.words = words(text: text, boxes: boxes, selected: places.selected, ink: numbered)
        return .success(note)
    }

    // MARK: draw

    /// One draw at a time in the app: the next starts when the one before it is stored and its reload is over.
    func agentDrawInTurn(_ drawing: AgentDrawing) async -> Result<String, AgentRefusal> {
        // The task in turn is not the caller's: that its call was cancelled, or its connection closed, is handed on.
        // The library it was asked in, taken before it waits its turn: a copy has the same note ids.
        let before = agentDraws, dropped = WorkerBox(false), library = model.folder
        let mine = Task { () -> Result<String, AgentRefusal> in await before?.value; return await self.drawNow(drawing, in: library, dropped: dropped) }
        agentDraws = Task { _ = await mine.value }
        return await withTaskCancellationHandler { await mine.value } onCancel: { dropped.set(true) }
    }

    /// What the worker is to write.
    private struct DrawWrite: Sendable {
        var place: DrawPlace, lines: String, text: String
        var ink: Set<String>?, insteadOf: String?
        var column: (x: Float, width: Float, y: Float)
        /// What a free drawing keeps off; what a hung one goes below.
        var taken: [CGRect] = [], stays: [CGRect] = []
        /// What the card under a free drawing takes.
        var card = DrawPlace.cardHeight
        var canvas: Bool
    }
    private struct Drawn: Sendable { var id: String; var height: CGFloat? }

    private func drawNow(_ asked: AgentDrawing, in library: URL, dropped: WorkerBox<Bool>) async -> Result<String, AgentRefusal> {
        let id = asked.note
        // Nobody is left to ask for it once the call or the socket is gone, or another library is chosen.
        func wanted() -> Bool { !dropped.get() && agentEndpoint != nil && model.folder == library }
        let cancelled = AgentRefusal("That draw was cancelled.")
        // Before anything is written, homes included.
        do { try checkDrawingLines(lines: asked.lines) }
        catch CoreError.InvalidInput(let why, _) { return .failure(Self.refusal(why)) }
        catch { return .failure(AgentRefusal("Syncr could not read those lines.")) }
        let loaded = await settled(id)
        // A dropped draw neither saves nor reads anything.
        guard wanted() else { return .failure(cancelled) }
        guard loaded else { return .failure(AgentRefusal(Self.stillOpening)) }
        // Typing not yet saved goes in first, as for Sketch.
        if shows(id) {
            detail.documentEditor.flush()
            let saved = await withCheckedContinuation { done in notebook.flushAll { done.resume(returning: $0) } }
            guard saved else { return .failure(AgentRefusal("Syncr could not save what was typed. Try again in a moment.")) }
        }
        let stored: NoteSnapshot
        switch await agentSnapshot(id) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let s): stored = s
        }
        guard let mine = await author(id) else { return .failure(AgentRefusal("Syncr could not read that note.")) }

        // From here to the write nothing waits: what the page knows is of one moment.
        let onScreen = shows(id), canvas = stored.kind == .canvas, title = AgentEndpoint.quoted(stored.title)
        var changed: CompanionItemView?
        if let old = asked.insteadOf {
            guard let item = DrawRead.changeable(stored.companionItems, mine: mine, standsFree: { sketchStandsFree(body: $0) }).first(where: { $0.id == old }) else { return .failure(AgentRefusal(Self.unchangeable)) }
            changed = item
        }
        var facts = DrawFacts()
        facts.title = title; facts.canvas = canvas; facts.onScreen = onScreen
        facts.lineHeight = DocumentLayout.bodySize * (1 + AppPreferences.shared.values.lineSpacing.multiplier)
        let pinned = Set(stored.companionItems.filter { if case .sketch(_, _, _, _, _, true, _) = $0.body { return !$0.tombstone }; return false }.map(\.id))
        var write = DrawWrite(place: .keep, lines: asked.lines, text: "", ink: asked.ink, insteadOf: asked.insteadOf,
                              column: (Float(DocumentLayout.columnLeft), Float(DocumentLayout.columnWidth()), 260), canvas: canvas)
        var inkBox: CGRect?, inkAt: Int?, standing: CGRect?
        if onScreen, let drawing = model.drawing {
            let places = detail.shownPlaces(), text = detail.documentEditor.textView.string, strokes = detail.ownerInk()
            facts.text = text
            let selected = detail.documentEditor.textView.selectedRange()
            if selected.length > 0 { facts.selected = CompanionRequestBuilder.selection(selected, in: text) }
            facts.boxes = places.boxes
            let boxes = strokes.map(CompanionPage.box)
            facts.ink = boxes.isEmpty ? nil : boxes.reduce(CGRect.null) { $0.union($1) }
            facts.view = detail.visibleCanvas
            facts.bottoms = places.bottoms
            facts.column = detail.documentEditor.columnLeft...detail.documentEditor.columnRight
            facts.pinned = pinned.subtracting([asked.insteadOf ?? ""]).flatMap { id in [places.drawings[id]].compactMap { $0 } + places.cards.filter { $0.id == id }.map(\.rect) }
            if let changed { standing = places.drawings[changed.id] ?? .zero }
            if let ink = asked.ink {
                let named = strokes.filter { $0.markId.map(ink.contains) == true }.map(CompanionPage.box)
                inkBox = named.isEmpty ? nil : named.reduce(CGRect.null) { $0.union($1) }
            }
            // A drawing changed in place does not count itself, nor its card.
            write.taken = boxes + places.lines + places.boxes.map(\.rect)
                + places.drawings.filter { $0.key != asked.insteadOf }.map(\.value)
                + places.cards.filter { asked.insteadOf == nil || $0.id != asked.insteadOf }.map(\.rect)
            write.column = (Float(detail.documentEditor.columnLeft), Float(detail.documentEditor.textWidth), 260)
        } else {
            facts.text = stored.textBlocks.first { $0.role == .document && !$0.tombstone }?.text ?? ""
            let live = Set(stored.strokes.filter { !$0.tombstone }.map(\.id))
            facts.loose = !live.isSubset(of: InkHomes(stored).ties.map(\.stroke))
            facts.pinned = pinned.subtracting([asked.insteadOf ?? ""]).map { _ in .zero }
                + stored.textBlocks.filter { $0.role == .free && !$0.tombstone }.map { _ in .zero }
            if let changed, pinned.contains(changed.id) { standing = .zero }
            if let ink = asked.ink, !live.isDisjoint(with: ink) { inkBox = .zero }
        }
        // Ink with no home yet counts as belonging where it would be given one; working that out is slow, so only then.
        if let ink = asked.ink {
            let named = { (ties: [InkTie]) in ties.first { ink.contains($0.stroke) } }
            let tie = onScreen ? model.drawing.flatMap { named($0.homes.ties) } ?? named(detail.inkPage.tiesOnceHomed()) : named(InkHomes(stored).ties)
            inkAt = tie.map { Int($0.at) }
        }
        write.text = facts.text
        let target: DrawPlace.Target
        if let changed { target = .change(free: pinned.contains(changed.id) ? standing : nil) }
        else if asked.ink != nil { target = .ink(box: inkBox, at: inkAt) }
        else if let under = asked.under { target = .under(under) }
        else { target = .none }
        write.place = DrawPlace.of(target, facts)
        if case .refused(let why) = write.place { return .failure(AgentRefusal(why)) }
        // The last look before anything is written.
        guard wanted() else { return .failure(cancelled) }
        // The end of the paragraph that makes room: the new words', or the one the drawing being changed hangs under.
        var end: Int?
        if case .hang(let span) = write.place { end = span.end }
        else if case .keep = write.place, let changed, case .sketch(let a, _, _, _, _, _, _) = changed.body,
                case .anchor(.text(_, _, let last, _), _) = stored.companionItems.first(where: { $0.id == a })?.body { end = Int(last) }
        if onScreen, let drawing = model.drawing {
            // Room is about to open: loose ink gets its home first, so that it moves with its words. A refusal and a free
            // drawing open none, and store nothing.
            switch write.place { case .hang, .keep: detail.inkPage.homeLoose(); default: break }
            // Where the drawing hangs: under new words, or where the one being changed does.
            if case .hang(let span) = write.place {
                write.column.y = detail.sketchRequest(anchorID: "", passageEnd: CompanionRequestBuilder.passageEnd(span, in: facts.text), seed: 0).anchorY
            } else if let changed, let at = drawing.overlay.sketchOffsets[changed.id] {
                write.column.y = at.y
            } else { end = nil }
            if let end {
                write.stays = DrawPlace.stays(detail.ownerInk().map { ($0.markId, CompanionPage.box($0)) }, ties: drawing.homes.ties, text: facts.text, end: end)
            }
        } else if let end, !DrawPlace.stays(stored.strokes.filter { !$0.tombstone }.map { ($0.id, .zero) }, ties: InkHomes(stored).ties, text: facts.text, end: end).isEmpty {
            // Off screen, where the ink that would stay reaches is not known: refused, as loose ink is.
            return .failure(AgentRefusal("Open \(title) in Syncr first."))
        }

        // The card keeps the last thing said under the drawing.
        if case .free = write.place { write.card = max(DrawPlace.cardHeight, detail.freeCardHeight(caption: Self.lastSaid(asked.lines))) }

        let box = WorkerBox<Drawn?>(nil), pending = write, over = WorkerBox(false)
        let result: Result<NoteSnapshot, Error> = await withCheckedContinuation { done in
            model.editNote(id: id, work: { note in box.set(try Self.draw(pending, in: note)) }) { [weak self] result in
                // Published in this block: what is saved next is newer, and the reload is queued behind it.
                if case .success(let after) = result, let drawn = box.get() { self?.showDrawn(drawn, in: id, after: after, over: over) }
                done.resume(returning: result)
            }
        }
        let drawn: Drawn
        switch result {
        case .failure(let refusal as AgentRefusal): return .failure(refusal)
        case .failure(CoreError.InvalidInput(let why, _)): return .failure(Self.refusal(why))
        case .failure(let error): return .failure(AgentRefusal("Syncr could not store that drawing: \(error.localizedDescription)"))
        case .success:
            guard let made = box.get() else { return .failure(AgentRefusal("Syncr could not store that drawing.")) }
            drawn = made
        }
        // The next draw waits until the reload is over: swapped in, cancelled or failed, and at most 5 s.
        for _ in 0..<100 {
            if over.get() || !model.reloading || model.shownNote != id { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let visible = workspace.active == id
        if !visible { say("\(asked.by) drew in \(title)") }
        return .success("Drawn in \(title), \(Self.where_(write.place, asked, facts)). Its id is \(drawn.id). It is \(visible ? "" : "not ")on screen.")
    }

    private static func lastSaid(_ lines: String) -> String {
        let request = SketchRequest(seed: 0, anchorId: "", columnX: 0, columnWidth: Float(DocumentLayout.columnWidth()), anchorY: 0, obstacles: [], clusters: [])
        guard let sketcher = try? InkSketcher(request: request) else { return "" }
        return (sketcher.feed(bytes: Data(lines.utf8)) + sketcher.finish()).reduce("") { if case .say(_, let caption) = $1 { caption } else { $0 } }
    }

    nonisolated private static let unchangeable = "That drawing cannot be changed: it is gone, was edited, or was not drawn by this Mac. Call read_note with to_draw again."

    private static func where_(_ place: DrawPlace, _ asked: AgentDrawing, _ facts: DrawFacts) -> String {
        switch place {
        case .keep: return "in place of the old one"
        case .hang:
            if asked.under != nil { return "under the paragraph with those words" }
            if asked.ink != nil { return "under the paragraph of that handwriting" }
            return facts.selected != nil ? "under the selected paragraph" : "under the last paragraph"
        default:
            if asked.insteadOf != nil { return "where the old one was, or as near as there is room" }
            if !facts.canvas, facts.text.contains(where: { !$0.isWhitespace }) { return "on its own below that paragraph, as a drawing or a text box stands below it" }
            if asked.ink != nil { return "in clear space near that handwriting" }
            if asked.under != nil { return "in clear space near that text box" }
            return facts.canvas ? "in clear space near the middle of the view" : "in clear space"
        }
    }

    /// On the worker: checks again what may have changed, and writes the drawing as the companion.
    nonisolated private static func draw(_ write: DrawWrite, in note: Note) throws -> Drawn {
        let s = try note.snapshot()
        guard CompanionStore.settings(s).mode != .off else { throw AgentRefusal("The companion is off for this note.") }
        if let ink = write.ink, !s.strokes.contains(where: { !$0.tombstone && ink.contains($0.id) }) { throw AgentRefusal(DrawPlace.inkGone) }
        var changed: CompanionItemView?
        if let old = write.insteadOf {
            guard let item = DrawRead.changeable(s.companionItems, mine: note.agentAuthorId(), standsFree: { sketchStandsFree(body: $0) }).first(where: { $0.id == old }) else { throw AgentRefusal(unchangeable) }
            changed = item
        }
        let anchor = try changed.map { item -> CompanionItemView in
            guard case .sketch(let a, _, _, _, _, _, _) = item.body, let anchor = s.companionItems.first(where: { $0.id == a && !$0.tombstone }) else { throw AgentRefusal(unchangeable) }
            return anchor
        }
        guard let sheet = s.sheets.first else { throw AgentRefusal("Syncr could not store that drawing.") }
        let anchorID = anchor?.id ?? newId(), seed = UInt32.random(in: 0 ... .max)
        func change(_ item: CompanionItemView, _ body: CompanionBody) -> MarkMutation {
            .setCompanionItem(mutation: CompanionMutation(id: item.id, base: .operation(operationId: item.head.operationId), tombstone: false, body: body))
        }
        func update(_ mutations: [MarkMutation]) throws {
            _ = try note.submitAgent(command: Command(operationId: newId(), dependencies: [changed!.head.operationId, anchor!.head.operationId, sheet.creationOperationId], body: .marks(mutations: mutations)))
        }
        switch write.place {
        case .hang, .keep:
            // No obstacles: the core would move only the writing off them, and the whole drawing is moved below them here.
            let sketcher = try InkSketcher(request: SketchRequest(seed: seed, anchorId: anchorID, columnX: write.column.x, columnWidth: write.column.width,
                                                                   anchorY: write.column.y, obstacles: [], clusters: []))
            var record: CompanionBody?
            for event in sketcher.feed(bytes: Data(write.lines.utf8)) + sketcher.finish() {
                if case .refused(let reason) = event { throw refusal(reason) }
                if case .done(let made) = event { record = made }
            }
            guard var record else { throw AgentRefusal("None of the lines draws anything.") }
            let shown = try synthesizeSketch(body: record, columnX: write.column.x, anchorY: write.column.y).bounds
            let down = try DrawPlace.shift(CGRect(x: CGFloat(shown.x), y: CGFloat(shown.y), width: CGFloat(shown.width), height: CGFloat(shown.height)), past: write.stays)
            // Kept in the record, so that the room under the paragraph grows with it and what follows lands below both.
            if down > 0, case .sketch(let a, let lines, let s, let x, let y, let pinned, let edits) = record {
                record = .sketch(anchorId: a, lines: lines, seed: s, offsetX: x, offsetY: y + Float(down), pinned: pinned, edits: edits)
            }
            let bounds = try synthesizeSketch(body: record, columnX: 0, anchorY: 0).bounds
            let id: String
            if let changed {
                try update([change(changed, record)]); id = changed.id
            } else if case .hang(let span) = write.place {
                let sketch = StagedSketch(anchorID: anchorID, recordID: newId(), strokes: [], record: record)
                guard try CompanionStore.storeSketch(sketch, span: span, expectedText: write.text, note: note) else { throw AgentRefusal("The words it belongs to are gone. Call read_note with to_draw again.") }
                id = sketch.recordID
            } else { throw AgentRefusal(unchangeable) }
            return Drawn(id: id, height: CGFloat(bounds.y + bounds.height))
        case .free(let near, let top):
            // In a note it stays in the phone's column, below the title; on a canvas nothing bounds it.
            let spot = ClearSpotInput(width: 0, height: 0, near: SketchRect(near), taken: write.taken.map { SketchRect($0) }, gap: Float(DrawPlace.gap),
                                      left: write.canvas ? nil : Float(DrawPlace.phone.lowerBound), right: write.canvas ? nil : Float(DrawPlace.phone.upperBound), top: top.map { Float($0) })
            // The card under the drawing, and the room between them, are part of its size.
            let made = try freeSketch(anchorId: anchorID, lines: write.lines, seed: seed, cardWidth: Float(DrawPlace.cardWidth), cardHeight: Float(write.card + 16), spot: spot)
            let b = made.bounds
            let target = AnchorTarget.canvas(sheetId: sheet.id, x: Double(b.x), y: Double(b.y), width: Double(b.width), height: Double(b.height))
            if let changed, let anchor, case .anchor(_, let began) = anchor.body {
                try update([change(anchor, .anchor(target: target, began: began)), change(changed, made.record)])
                return Drawn(id: changed.id)
            }
            let sketch = StagedSketch(anchorID: anchorID, recordID: newId(), strokes: [], record: made.record)
            let mutation = CompanionMutation(id: anchorID, base: .absent, tombstone: false, body: .anchor(target: target, began: nil))
            _ = try note.submitAgent(command: sketch.command(anchor: [mutation], after: [], sheet: sheet))
            return Drawn(id: sketch.recordID)
        case .refused(let why): throw AgentRefusal(why)
        }
    }

    // MARK: Showing it

    /// Publishes the stored drawing as `edit()` does and reloads the page: the drawing is swapped in hidden and played once the
    /// page knows where it is. `over` is set when there is nothing more to wait for.
    private func showDrawn(_ drawn: Drawn, in id: String, after: NoteSnapshot, over: WorkerBox<Bool>) {
        let shown = model.shownNote == id
        // The cards may lay the new record out before its strokes are read back.
        if shown, let height = drawn.height { detail.expect(sketch: drawn.id, height: height) }
        adopt(after)
        model.publishText(after)
        guard shown else { return over.set(true) }
        model.reloadInPlace(id: id) { [weak self] _ in
            over.set(true)
            self?.swappedIn(drawn.id, in: id)
        }
    }
    /// In the block that swaps the drawing, before anything of it is on screen.
    private func swappedIn(_ sketch: String, in note: String) {
        stopReplay()
        // Reduced motion or a busy pen: it just appears.
        if let drawing = model.drawing, sketchRun == nil, !detail.sketchPen.active, !detail.penBusy, !AppPreferences.shared.reducedMotion {
            drawing.setOverlay { $0.hiddenSketches.insert(sketch) }
            replayHidden = (drawing, sketch)
        }
        // After the cards are laid out, so the drawing's place is known.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.noteID == note else { return }
                // Out of sight and nobody writing: the view goes there, once.
                if ProcessInfo.processInfo.systemUptime - self.lastActivity >= 5 { self.detail.bringIntoSight(sketch: sketch) }
                self.playHidden()
            }
        }
    }
}
