import AppKit
import SyncrCore
import SyncrCompanion

/// One engine pass for the open note: what streamed in, what is staged to be written, and its timings.
@MainActor final class CompanionPass {
    let noteID: String; let reader: Reader; let text: String; let generation: Int; let reading: Bool
    var staged: [StreamItem] = []
    var preview: StreamTextPreview?
    /// The part of the canvas the page image showed: where a note on handwriting is placed within.
    var pageRegion: CanvasRegion?
    var imageIDs: [String] = []
    var start = 0.0
    var firstText: Double?
    var ended = false
    /// A direct ask: the thread the answer goes to, the UTF-16 offset where the asked passage ends, and the named step.
    var askThread: String?; var passageEnd = 0; var step: String?
    /// Where this pass's drawing goes: a Sketch, or an ask that may draw after its words.
    var sketch: SketchRun?
    var done: (() -> Void)?
    init(noteID: String, reader: Reader, text: String, generation: Int, reading: Bool) { self.noteID = noteID; self.reader = reader; self.text = text; self.generation = generation; self.reading = reading }
}
@MainActor package final class CompanionController: CompanionSettingsSource {
    let model: LibraryModel; let workspace: Workspace; let notebook: NotebookController
    let detail: NoteDetailView
    private(set) var snapshot: NoteSnapshot?
    package private(set) var readers = Reader.starters
    package private(set) var preferences = CompanionPreferences()
    let voice = CompanionVoice()
    let images = NoteImageStore()
    private(set) var voiceNotes: Set<String> = []
    package private(set) var voicePreferences = VoicePreferences()
    private var spoken = Set<String>()
    private var threads: [String: CompanionThread] = [:]
    /// One engine per shown note whose companion is on: created when the note is first used, shut down when another is shown or the
    /// note's companion is turned off.
    private var engines: [String: CompanionEngine] = [:]
    private var pass: CompanionPass?
    /// The sketch being drawn for the shown note (companion ink v1, slice 3).
    private var sketchRun: SketchRun?
    /// Stored strokes hidden while a replay is playing over them, so note switch or cancel restores them.
    private var replayHidden: (drawing: Drawing, ids: Set<String>)?
    private var lastSketchPrepare: TimeInterval = -.infinity
    /// The last of the calls that change an engine, which run one at a time (`inOrder`).
    private var engineCalls: Task<Void, Never>?
    private var revision = ""; private var noteID: String?; private var requestGeneration = 0
    /// Reading along looks every half second, while the shown note's companion is on.
    private var timer: Timer?
    /// Checks only: what exists now, and how many snapshots `observe` has asked for.
    package var engineCount: Int { engines.count }
    package var readingAlong: Bool { timer != nil }
    package var passInFlight: Bool { pass != nil }
    package private(set) var snapshotReads = 0
    private weak var settingsView: CompanionSettingsView?
    var onShowSettings: (() -> Void)?
    private let catalog = CompanionModelCatalog()
    package var settingsProviderState: String { catalog.state }
    package var settingsModels: [ProviderModel] { catalog.models }
    package var settingsMeter: BudgetMeter {
        var meter = shownMeter; meter.rollover(day: BudgetMeter.dayKey()); return meter
    }
    private var previousPassText = ""
    private var lastActivity = -TimeInterval.infinity; private var pendingChange = false
    private var changedSincePause = false; private var lastPause = -TimeInterval.infinity
    private var folder: URL
    private var renderItems: [CompanionItemView] = []; private var renderText = ""; private var renderImages: [ImageMarkView] = []
    private var renderColour: InkColour?
    private var savedBudget: Data?
    private var shownMeter = BudgetMeter(day: BudgetMeter.dayKey())
    private let streamRefresh = Coalescer()
    private(set) var status = "Ready"; private var lastWireWindow: NSWindow?
    private(set) var lastTiming = "none"
    #if SYNCR_DEBUG_CONTROL
    /// A recorded provider in place of the settings' one: the debug control and the checks.
    package var debugProvider: (any CompanionProvider)?
    private var recordedProvider: (any CompanionProvider)? { debugProvider }
    private var debugScriptSource: (script: String, chunk: Int, delayMs: Int)?
    /// Debug control only: one line per engine output with its time since the pass began.
    var trace: ((String) -> Void)?
    #else
    private var recordedProvider: (any CompanionProvider)? { nil }
    #endif
    private var stateFolder: URL { model.folder.appendingPathComponent(".mac", isDirectory: true) }
    private var decisions: LocalDecisionLog { LocalDecisionLog(stateFolder: stateFolder) }

    package init(model:LibraryModel,workspace:Workspace,notebook:NotebookController,detail:NoteDetailView) {
        self.model = model
        self.workspace = workspace
        self.notebook = notebook
        self.detail = detail
        folder = model.folder
        let state = CompanionLibraryFiles.state(model)
        preferences = state.preferences
        readers = state.readers
        shownMeter = state.meter
        loadVoice()
        voice.target = { [weak self, weak detail] in
            if let thread = self?.threads.values.first(where: { $0.window.firstResponder === $0.composer && $0.window.isKeyWindow }) { return thread.composer }
            guard let detail, detail.window?.firstResponder === detail.documentEditor.textView else { return nil }
            return detail.documentEditor.textView
        }
        voice.status = { [weak self] in self?.setStatus($0) }
        voice.install()
        detail.onCompanionActivity = { [weak self] ink in self?.activity(ink: ink) }
        detail.documentEditor.textView.onImage = { [weak self] data, offset in self?.storeImage(data, at: offset) }
    }

    /// The day's budget, for the window's status bar: text, tooltip, paused.
    var onBudget: ((String, String, Bool) -> Void)?

    private func makeProvider() -> any CompanionProvider { recordedProvider ?? preferences.makeProvider() }
    private var modelSettings: ModelSettings {
        recordedProvider != nil ? ModelSettings(gate: "recorded", answer: "recorded") : preferences.models
    }
    private func engine(for id: String) -> CompanionEngine {
        if let engine = engines[id] { return engine }
        let engine = CompanionEngine(provider: makeProvider(), models: modelSettings, stateFolder: stateFolder, budget: shownMeter)
        engines[id] = engine
        return engine
    }
    private func closeEngines(except keep: Set<String> = []) {
        for (id, engine) in engines where !keep.contains(id) { engines[id] = nil; inOrder { await engine.shutdown() } }
    }
    /// Runs `call` after every call made here before it. Loose tasks could let an idle tick overtake the typing it followed, or a
    /// configure arrive after the shutdown. Only calls that return at once belong here, never the reading of a pass's stream.
    @discardableResult private func inOrder<T: Sendable>(_ call: @escaping @MainActor () async -> T) -> Task<T, Never> {
        let before = engineCalls
        let next = Task { () -> T in await before?.value; return await call() }
        engineCalls = Task { _ = await next.value }
        return next
    }
    /// Tells the engine what the owner did since it last heard: typing, or only movement.
    private func reportActivity(to engine: CompanionEngine) {
        let time = lastActivity, dirty = pendingChange; pendingChange = false
        inOrder { if dirty { await engine.activity(at: time) } else { await engine.idleActivity(at: time) } }
    }
    private func setReadingAlong(_ on: Bool) {
        if !on { timer?.invalidate(); timer = nil }
        else if timer == nil { timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.readAlong() } } }
    }
    /// The shown note's mode, taken up by what runs for it. Off: the pass in flight is dropped, and there is no engine and no timer.
    /// The engine is turned off before it goes, so that a pass still holding it cannot send, and what it had spent is saved. On: both,
    /// configured for the mode.
    private func run(_ mode: SyncrCompanion.CompanionMode, unpinned: Int, for id: String) {
        setReadingAlong(mode != .off)
        guard mode != .off else {
            discardPass()
            if let engine = engines.removeValue(forKey: id) {
                inOrder { [self] in await engine.configure(mode: mode, unpinnedNotes: unpinned); keep(await engine.meter()); await engine.shutdown() }
            }
            shownMeter.rollover(day: BudgetMeter.dayKey())
            settingsView?.updateUsage()
            updateStatus()
            return
        }
        let engine = self.engine(for: id)
        inOrder { [self] in
            await engine.configure(mode: mode, unpinnedNotes: unpinned)
            await updateMeter()
        }
    }

    package func observe() {
        if folder != model.folder {
            folder = model.folder
            discardPass(forceSketch: true); closeEngines(); setReadingAlong(false)
            noteID = nil; snapshot = nil; revision = ""; requestGeneration += 1
            let state = CompanionLibraryFiles.state(model)
            preferences = state.preferences
            readers = state.readers; shownMeter = state.meter
            loadVoice(); images.forget()
            savedBudget = nil; renderColour = nil
            catalog.reset()
            #if SYNCR_DEBUG_CONTROL
            debugProvider = nil
            #endif
            settingsView?.reloadFromSource()
            if settingsView?.window?.isVisible == true { refreshModels() }
        }
        // A note that is no longer shown takes its engine (and its pi child) with it.
        closeEngines(except: Set([workspace.active, noteID].compactMap { $0 }))
        guard let id = workspace.active, model.shownNote == id, model.isWritable(id) else {
            if noteID != nil { discardPass(forceSketch: true); setReadingAlong(false); noteID = nil; snapshot = nil; revision = ""; requestGeneration += 1 }
            detail.showCompanion(items: [], colour: .systemBlue, controller: self)
            return
        }
        if noteID != id {
            discardPass(forceSketch: true); setReadingAlong(false)
            voice.stop(); voice.silence()
            threads.values.forEach { $0.window.close() }; threads = [:]
            noteID = id; requestGeneration += 1; snapshot = nil; revision = ""
            previousPassText = detail.documentEditor.textView.string; pendingChange = false; changedSincePause = false
            renderText = ""; renderItems = []; renderImages = []; renderColour = nil
            detail.showCompanion(items: [], colour: .systemBlue, controller: self)
        }
        let key = model.folder.path + id + String(model.notes.first { $0.id == id }?.localSequence ?? 0)
        guard key != revision else { return }; revision = key
        snapshotReads += 1
        model.readSnapshot(id:id) { [weak self] result in
            guard let self, self.noteID == id else { return }
            if case .success(let s) = result { self.adopt(s) }
        }
    }
    /// A read of the shown note arrived (after a change made here, or a phone's merge), unless a newer one already has.
    package func adopt(_ s: NoteSnapshot) {
        guard s.noteId == noteID, s.localSequence >= (snapshot?.localSequence ?? 0) else { return }
        if let old = snapshot, old.strokes != s.strokes { activity() }
        if snapshot == nil { spoken.formUnion(s.companionItems.map(\.id)) }
        snapshot = s; updateUI()
    }
    /// Reflow margin anchors after local typography changes without configuring the
    /// engine, issuing a provider request, or submitting a note command.
    func refreshPresentation() {
        guard snapshot != nil, noteID == workspace.active else { return }
        showAll()
    }
    private func showAll() {
        guard let s = snapshot else { return }
        detail.showCompanion(items: s.companionItems, colour: CompanionOverlay.colour(CompanionStore.settings(s).colour), controller: self, images: s.images)
    }

    private func updateUI() {
        guard let s = snapshot, let id = noteID else { return }
        let settings = CompanionStore.settings(s)
        let speak = voiceNotes.contains(id)
        for item in s.companionItems where !item.tombstone && !spoken.contains(item.id) {
            spoken.insert(item.id)
            if speak { readAloud(item.body) }
        }
        let text = detail.documentEditor.textView.string
        if renderItems != s.companionItems || renderText != text || renderImages != s.images || renderColour != settings.colour {
            renderItems = s.companionItems; renderText = text; renderImages = s.images; renderColour = settings.colour
            showAll()
        }
        for id in threads.keys where threads[id]?.window.isVisible == true { openThread(id) }
        run(CompanionStore.mode(settings.mode), unpinned: CompanionStore.unpinned(s), for: id)
    }
    private func saveNoteSettings(_ settings: CompanionSettings) {
        guard let s = snapshot, let id = noteID else { return }
        requestGeneration += 1
        run(CompanionStore.mode(settings.mode), unpinned: CompanionStore.unpinned(s), for: id)
        edit(id) { try CompanionStore.saveSettings(settings, note: $0) }
    }

    // MARK: Activity and reading along

    func activity(ink:Bool = false) {
        guard noteID != nil else { return }
        // The pen callback only updates a timestamp. Diffing, disk and provider work happen later.
        lastActivity = ProcessInfo.processInfo.systemUptime
        if !ink {
            pendingChange = true; changedSincePause = true; requestGeneration += 1
            discardSketch()
            // Typing drops the pass in flight now; the engine confirms with `.cancelled`, nothing is written.
            if let pass, !pass.ended, let id = noteID, let engine = engines[id] {
                discardPass(); let time = lastActivity; inOrder { await engine.activity(at: time) }
            }
        }
    }
    /// The same timing rule as the engine's trigger, so the host does not build a request for every half-second tick.
    nonisolated static func pauseDue(now: TimeInterval, lastActivity: TimeInterval, lastPause: TimeInterval, changed: Bool, mode: SyncrCompanion.CompanionMode) -> Bool {
        mode == .thinksWithYou && changed && now - lastActivity >= 3 && now - lastPause >= 20
    }
    private func readAlong() {
        guard let id = noteID, let s = snapshot, let engine = engines[id] else { return }
        reportActivity(to: engine)
        let now = ProcessInfo.processInfo.systemUptime
        let mode = CompanionStore.mode(CompanionStore.settings(s).mode)
        guard pass == nil, Self.pauseDue(now: now, lastActivity: lastActivity, lastPause: lastPause, changed: changedSincePause, mode: mode), CompanionStore.unpinned(s) < 3 else { return }
        lastPause = now; changedSincePause = false
        startPass(.pause)
    }
    package func ask(all:Bool = false) {
        guard let s = snapshot, CompanionStore.settings(s).mode != .off else { setStatus("Companion is off for this note"); return }
        detail.documentEditor.flush()
        notebook.flushAll { [weak self] ok in
            guard let self, ok else { return }
            guard all else { self.startDirectAsk(); return }
            let text = self.detail.documentEditor.textView.string
            self.askReaders(self.readers, text: text, passage: self.selection(in: text), generation: self.requestGeneration)
        }
    }
    private func askReaders(_ remaining:[Reader],text:String,passage:ByteSpan?,generation:Int) {
        guard let first = remaining.first, generation == requestGeneration, detail.documentEditor.textView.string == text else { return }
        startPass(.ask, reader: first, passage: passage) { [weak self] in self?.askReaders(Array(remaining.dropFirst()),text:text,passage:passage,generation:generation) }
    }
    private func selection(in text:String) -> ByteSpan? { CompanionRequestBuilder.selection(detail.documentEditor.textView.selectedRange(), in: text) }

    // MARK: The engine pass

    /// The named step as the strip and the answer show it.
    static func stepLabel(_ step: CompanionStep) -> String {
        switch step {
        case .deciding: "Deciding"
        case .thinking: "Thinking"
        case .writing: "Writing"
        }
    }

    /// ⌘J: the owner's passage becomes a thread (the ask is its first message), then the model answers on it and the
    /// answer appears directly under the passage. Without text to quote, or without a model chosen, a plain ask runs.
    private func startDirectAsk() {
        let text = detail.documentEditor.textView.string
        guard pass == nil, let id = noteID, model.isWritable(id), !text.isEmpty, let span = selection(in: text),
              recordedProvider != nil || preferences.hasBothModels else { startPass(.ask); return }
        let ask = CompanionRequestBuilder.passage(span, in: text)
        let thread = newId()
        edit(id, work: { try CompanionStore.addAsk(threadID: thread, span: span, ask: ask, note: $0) }, done: { [weak self] in
            #if SYNCR_DEBUG_CONTROL
            self?.bindScript(thread: thread)
            #endif
            self?.startPass(.ask, passage: span, askThread: thread)
        })
    }

    private func startPass(_ kind: CompanionPassKind, reader explicit: Reader? = nil, passage: ByteSpan? = nil, confirmed: Bool = false, askThread: String? = nil, sketch: SketchRun? = nil, done: (() -> Void)? = nil) {
        guard pass == nil, let s = snapshot, let id = noteID, model.isWritable(id), !workspace.isReading(id) else { done?(); return }
        let settings = CompanionStore.settings(s)
        guard settings.mode != .off else { done?(); return }
        var reading = false; if case .pause = kind { reading = true }
        let text = detail.documentEditor.textView.string
        let stored = s.textBlocks.first(where:{$0.role == .document && !$0.tombstone})?.text ?? ""
        // With nothing to quote only the ink page can be read, and only when asked; its notes point at regions of the page.
        if text.isEmpty { guard !reading, s.strokes.contains(where: { !$0.tombstone }) else { done?(); return } }
        guard !reading || text == stored else { done?(); return }
        let reader = CompanionRequestBuilder.reader(readers, active: settings.activeReader, explicit: explicit)
        if recordedProvider == nil, !preferences.hasBothModels {
            guard !reading else { done?(); return }
            setStatus("Choose a model in Companion Settings"); showSettings(); done?(); return
        }
        var input = text.isEmpty ? CompanionRequestBuilder.handwriting(settings: settings, reader: reader)
            : CompanionRequestBuilder.pass(kind, text: text, selection: passage ?? selection(in: text), settings: settings, reader: reader,
                                           threads: CompanionRequestBuilder.threads(s, text: text), askThread: askThread,
                                           namedReader: explicit != nil)
        let state = CompanionPass(noteID: id, reader: reader, text: text, generation: requestGeneration, reading: reading)
        state.done = done
        if let askThread, let span = input.selection {
            state.askThread = askThread
            state.passageEnd = CompanionRequestBuilder.passageEnd(span, in: text)
        }
        pass = state
        // A Sketch draws into its run; an ask on a passage may draw after its words, under the same passage.
        if let sketch { state.sketch = sketch }
        else if kind == .ask, !text.isEmpty, sketchRun == nil, let span = input.selection { state.sketch = makeSketchRun(id, text: text, span: span) }
        if let run = state.sketch { sketchRun = run; if kind == .sketch, !run.begun { beginSketchPen(run) } }
        let ink = state.sketch.map { CoreInkReader.support($0.stage.sketcher) }
        detail.onStreamingAskChanged = { [weak self] in self?.showAll() }
        setStatus(reading ? "Deciding…" : "Thinking…"); state.step = reading ? "Deciding" : "Thinking"
        if askThread != nil { scheduleStreamRefresh(state) }
        let engine = self.engine(for: id), previous = previousPassText
        let event: (RequestInput) -> EngineEvent = { value in
            switch kind { case .ask: .ask(value); case .reply: .reply(value); case .pause: .pause(value); case .sketch: .sketch(value) }
        }
        reportActivity(to: engine)
        Task { [weak self] in
            guard let self, self.pass === state else { return }
            if !s.strokes.allSatisfy(\.tombstone) {
                let strokes = self.model.drawing?.strokes ?? []
                let region = CompanionPage.region(snapshot:s,selection:input.selection,strokes:strokes)
                input.pagePNG = await CompanionPage.image(snapshot:s,selection:input.selection,strokes:strokes,region:region)
                if input.pagePNG != nil { input.pageRegion = region; state.pageRegion = region }
            }
            guard CompanionRequestBuilder.hasSubject(input) else {
                if self.pass === state { self.setStatus("The page could not be read"); self.end(state, commit: false) }
                return
            }
            // Stored images near the passage, scaled to 1280 on the worker; "seen" is set after the pass finishes.
            let near = reading ? [] : NoteImagesNear.ids(s, text: text, passage: input.selection)
            let copies = await self.images.providerCopies(near, note: id, model: self.model)
            input.images = copies.map { NoteImage(id: $0.id, mimeType: $0.mime, data: $0.data) }
            state.imageIDs = copies.map(\.id)
            guard self.pass === state else { return }
            let capture = input
            if !text.isEmpty {
                input.changed = await Task.detached(priority:.utility) {
                    CompanionRequestBuilder.changedSpan(from: previous, to: text) ?? capture.changed
                }.value
            }
            guard self.pass === state else { return }
            state.start = ProcessInfo.processInfo.systemUptime
            let request = event(input)
            // In line with the other engine calls, so that typing or Off from here on cancels the pass this starts.
            let started = await self.inOrder { [self] () -> Result<AsyncStream<EngineOutput>, any Error>? in
                guard pass === state else { return nil }
                do { return .success(try await engine.events(for: request, at: state.start, confirmedBudget: confirmed, ink: ink)) }
                catch { return .failure(error) }
            }.value
            switch started {
            case nil: return
            case .success(let stream)?:
                for await output in stream { self.handle(output, state) }
                // An ineligible pause (or a stream that ended without a terminal event) leaves nothing to write.
                self.end(state, commit: false)
            case .failure(let error)?:
                self.end(state, commit: false)
                if case CompanionError.budget = error, !reading {
                    SheetDialog.confirm(over: NSApp.keyWindow ?? NSApp.mainWindow, title: "Daily companion budget reached",
                                        detail: "Reading along is paused until tomorrow. Send this request anyway?", ok: "Send Request") { ok in
                        if ok { self.startPass(kind, reader: explicit, passage: passage, confirmed: true, askThread: askThread, sketch: sketch, done: done) }
                    }
                } else { self.setStatus(error.localizedDescription) }
            }
        }
    }

    private func elapsed(_ state: CompanionPass) -> Double { ProcessInfo.processInfo.systemUptime - state.start }

    private func handle(_ output: EngineOutput, _ state: CompanionPass) {
        #if SYNCR_DEBUG_CONTROL
        if let trace {
            let name: String
            switch output {
            case .step(let step): name = "step(\(step.rawValue))"
            case .firstToken: name = "firstToken"; case .textPreview(let p): name = "textPreview(\(p?.text.count ?? -1))"
            case .item(let i): name = "item(\(String(describing: i).prefix(24)))"
            case .usage: name = "usage"; case .gate(let d, let s): name = "gate(\(d.decision) \(s))"
            case .finished: name = "finished"; case .cancelled: name = "cancelled"; case .failed(let m): name = "failed(\(m))"
            case .ink(_, let e): name = "ink(\(e.kind))"
            }
            trace(String(format: "t=%.2f %@", elapsed(state), name))
        }
        #endif
        guard pass === state, !state.ended else { return }
        switch output {
        case .step(let step):
            state.step = Self.stepLabel(step); setStatus(Self.stepLabel(step) + "…"); scheduleStreamRefresh(state)
        case .firstToken(let seconds): state.firstText = seconds
        case .textPreview(let preview):
            state.preview = preview; scheduleStreamRefresh(state)
        case .item(let item):
            state.preview = nil
            if case .quiet = item { break }
            state.staged.append(item); scheduleStreamRefresh(state)
            if state.firstText == nil, item.isMargin { state.firstText = elapsed(state) }
        case .gate(let decision, _):
            setStatus(decision.speaks ? "Syncr has something to say" : "Syncr stayed quiet")
        case .usage: break
        case .ink(_, let event):
            guard let run = state.sketch, sketchRun === run, let e = event.payload as? SketchEvent else { break }
            if !run.begun { beginSketchPen(run) }
            // A refusal here is answered in words by the same pass, which says nothing about it.
            sketchEvents(run.stage.take([e]), run, wordsFollow: true)
        case .finished: end(state, commit: true)
        case .cancelled: end(state, commit: false)
        case .failed(let message): setStatus("Companion stopped: " + message); end(state, commit: true)
        }
    }
    /// Provisional words (staged complete items first, then the text still arriving) as one quiet block at the margin; replies go
    /// to their thread window. Coalesced so token-rate updates do not rebuild a view each time.
    private func scheduleStreamRefresh(_ state: CompanionPass) {
        streamRefresh.request(afterMs: 66) { [weak self] in
            guard let self, let state = self.pass, !state.ended else { return }
            var margin: [String] = [], answer: [String] = []
            for item in state.staged {
                switch item {
                case .margin(_, _, let text), .canvasMargin(_, _, let text): margin.append(text)
                case .reply(let id, let text):
                    if id == state.askThread { answer.append(text) } else { self.openThread(id, provisional: text) }
                default: break
                }
            }
            if let preview = state.preview {
                if let id = preview.threadID, id == state.askThread { answer.append(preview.text) }
                else if let id = preview.threadID { self.openThread(id, provisional: preview.text) } else { margin.append(preview.text) }
            }
            if state.askThread != nil { self.detail.showStreamAnswer(passageEnd: state.passageEnd, text: answer.joined(separator: "\n\n"), step: state.step, thread: state.askThread) }
            self.detail.showStreamText(margin.isEmpty ? nil : margin.joined(separator: "\n\n"))
        }
    }
    /// Drops everything provisional. Used on typing, Off and note switches; the engine is told separately.
    private func discardPass(forceSketch: Bool = false) {
        discardSketch(force: forceSketch)
        guard let state = pass else { return }
        end(state, commit: false, cancelEngine: true)
    }
    private func end(_ state: CompanionPass, commit: Bool, cancelEngine: Bool = false) {
        guard pass === state, !state.ended else { return }
        state.ended = true
        if status.hasSuffix("…") { setStatus("Ready") }
        streamRefresh.cancel()
        detail.clearStream(keepAnswer: commit)
        pass = nil
        // The drawing is kept only when the pass ended well and actually staged a whole item; otherwise drop the pen cleanly.
        if let run = state.sketch, sketchRun === run {
            if !run.begun { sketchRun = nil }
            else if commit, run.stage.staged != nil { run.finished = true; storeSketchIfWhole(run) }
            else if !run.storing { endSketch(run) }
        }
        if cancelEngine, let engine = engines[state.noteID] { inOrder { await engine.cancel() } }
        let seconds = state.firstText.map { String(format: "%.2f", $0) } ?? "-"
        lastTiming = "pass reading=\(state.reading) first-text=\(seconds) last=\(String(format: "%.2f", elapsed(state))) staged=\(state.staged.count) committed=\(commit)"
        inOrder { [self] in await updateMeter() }
        guard commit, noteID == state.noteID, requestGeneration == state.generation, snapshot.map({CompanionStore.settings($0).mode != .off}) == true else { state.done?(); return }
        let items = state.staged, region = state.pageRegion
        let reader = state.reader, text = state.text, reading = state.reading
        let seen = state.imageIDs
        guard !(items.isEmpty && seen.isEmpty) else { setStatus(state.reading ? "Syncr stayed quiet" : status); state.done?(); return }
        previousPassText = text
        if !items.isEmpty { setStatus("Response received") }
        edit(state.noteID, work: {
            try CompanionStore.apply(items, note: $0, reader: reader.name, expectedText: text, readingAlong: reading, pageRegion: region)
            try NoteImageStore.markSeen(seen, in: $0)
        }, done: { state.done?() })
    }
    private func updateMeter() async {
        guard let id = noteID, let engine = engines[id] else { return }
        keep(await engine.meter())
    }
    private func keep(_ meter: BudgetMeter) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(meter), data != savedBudget {
            savedBudget = data
            model.writeState("companion-budget.json", data)
        }
        shownMeter = meter
        settingsView?.updateUsage()
        updateStatus()
    }
    private func setStatus(_ text: String) {
        status = text
        updateStatus()
    }
    private func updateStatus() {
        let share = Int((Double(shownMeter.tokens) / Double(max(1, shownMeter.tokenLimit)) * 100).rounded())
        let budget = shownMeter.reached ? "Syncr paused: today's budget is used" : "Syncr \(share)% of today's budget"
        onBudget?(budget, "\(shownMeter.tokens) of \(shownMeter.tokenLimit) tokens today\n\(shownMeter.unmeteredRequests) of \(shownMeter.requestLimit) unmetered requests", shownMeter.reached)
    }
    private func edit(_ id:String,work:@escaping @Sendable (Note) throws -> Void,done:(() -> Void)? = nil) {
        // Reading view: the companion changes nothing in the note, not even a pin or a reply.
        guard !workspace.isReading(id) else { setStatus("Switch to Editing to change this note"); return }
        model.editNote(id:id,work:work) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let s): if self.noteID == id { self.snapshot = s; self.updateUI() }; self.model.publishText(s)
            case .failure(let e): self.setStatus(e.localizedDescription)
            }
            done?()
        }
    }

    // MARK: Voice

    private func loadVoice() {
        (voiceNotes, voicePreferences) = CompanionLibraryFiles.voice(model)
        voice.voiceID = voicePreferences.identifier; voice.rate = voicePreferences.rate
        spoken = []
    }
    package func saveVoice(_ value: VoicePreferences) {
        voicePreferences = value; voice.voiceID = value.identifier; voice.rate = value.rate
        CompanionLibraryFiles.save(value, in: model)
    }
    package func readAloud(_ body: CompanionBody) {
        switch body {
        case .marginNote(_, _, let text, _, let state, _): if state != .dismissed { voice.speak(text) }
        case .threadMessage(_, _, .companion, let text, _): voice.speak(text)
        default: break
        }
    }

    // MARK: Margin actions

    package func setState(_ id:String,_ state:MarginState) {
        guard let note = noteID else { return }
        if let s = snapshot, let item = s.companionItems.first(where:{$0.id == id}), case .marginNote(let anchor,_,_,_,_,_) = item.body, state != .open {
            let passage = CompanionRequestBuilder.quote(of: anchor, in: s, text: detail.documentEditor.textView.string), action: FeedbackAction = state == .pinned ? .pin : .dismiss, log = decisions
            Task { try? await log.recordFeedback(action: action, passage: passage, itemID: id) }
        }
        edit(note) { try CompanionStore.setState(id,state,note:$0) }
    }
    package func addToNote(_ text:String) {
        if let s = snapshot, let item = s.companionItems.first(where:{ if case .marginNote(_,_,let t,_,_,_) = $0.body { return t == text && !$0.tombstone }; return false }), case .marginNote(let anchor,_,_,_,_,_) = item.body {
            let passage = CompanionRequestBuilder.quote(of: anchor, in: s, text: detail.documentEditor.textView.string), log = decisions, id = item.id
            Task { try? await log.recordFeedback(action: .addToNote, passage: passage, itemID: id) }
        }
        detail.documentEditor.textView.insertText(text,replacementRange:detail.documentEditor.textView.selectedRange()); detail.documentEditor.flush()
    }
    func openThread(_ id: String, provisional: String? = nil) {
        guard let s = snapshot, let item = s.companionItems.first(where: { $0.id == id }), case .marginNote(_,_,let text,let reader,_,_) = item.body else { return }
        let view = threads[id] ?? CompanionThread(send: { [weak self] in self?.reply(id,text: $0) }, read: { [weak self] in self?.voice.speak($0) })
        threads[id] = view
        var messages = s.companionItems.compactMap { item -> (UInt32,String,String,Bool)? in
            guard !item.tombstone, case .threadMessage(let parent,let order,let who,let text,_) = item.body, parent == id else { return nil }
            return (order,who == .you ? "You" : "Syncr",text,who == .companion)
        }.sorted { $0.0 < $1.0 }.map { ($0.1,$0.2,$0.3) }
        if let provisional { messages.append(("Syncr",provisional,false)) }
        view.show([(reader,text,true)] + messages)
    }
    func reply(_ id:String,text:String) {
        guard let note = noteID, snapshot.map({CompanionStore.settings($0).mode != .off}) == true else { return }
        edit(note,work:{try CompanionStore.userReply(id,text:text,note:$0)}) { [weak self] in self?.startPass(.reply(thread: id)) }
    }
    package func undoAgent(redo: Bool = false) {
        guard let id = noteID else { return }
        edit(id) { handle in
            let s = try handle.agentSnapshot()
            guard let target = redo ? s.redoTarget : s.undoTarget else { return }
            let body: CommandBody = redo ? .redo(targetOperationId: target) : .undo(targetOperationId: target)
            _ = try handle.submitAgent(command: Command(operationId: newId(), dependencies: redo ? s.redoDependencies : s.undoDependencies, body: body))
        } done: { [weak self] in self?.model.reloadInPlace(id: id) }  // a sketch's strokes come and go with it
    }

    // MARK: Images

    /// The decoded stored image for drawing, or nil while its bytes are still being read (a redraw follows).
    package func storedImage(_ id: String) -> NSImage? {
        guard let note = noteID else { return nil }
        return images.image(id, note: note, model: model) { [weak self] in self?.showAll() }
    }

    /// Paste or drop: convert and downscale off the main thread, then store through the core under the caret's line.
    func storeImage(_ data: Data, at utf16Offset: Int) {
        guard let id = noteID, model.isWritable(id) else { setStatus("This note cannot take images"); return }
        let text = detail.documentEditor.textView.string
        let ns = text as NSString, offset = max(0, min(utf16Offset, ns.length))
        let utf8 = text.utf8.distance(from: text.utf8.startIndex, to: String.Index(utf16Offset: offset, in: text))
        setStatus("Adding image…")
        detail.documentEditor.flush()
        notebook.flushAll { [weak self] ok in
            guard let self, ok else { return }
            Task { [weak self] in
                guard let self else { return }
                do {
                    let prepared = try await Task.detached(priority: .userInitiated) { try NoteImages.prepare(data) }.value
                    self.edit(id, work: { try NoteImageStore.place(prepared, atUTF8: utf8, in: $0) }, done: { [weak self] in self?.setStatus("Image added") })
                } catch { self.setStatus(error.localizedDescription) }
            }
        }
    }

    // MARK: Inspection

    package func lastRequest() {
        Task {
            var wire = "No request has been sent."
            if let id = noteID, let engine = engines[id], let last = await engine.lastRequest { wire = last }
            let scroll = NSTextView.scrollableTextView()
            let text = scroll.documentView as! NSTextView
            text.isEditable = false
            text.string = wire
            text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            text.textContainerInset = NSSize(width: 8, height: 8)
            let window = lastWireWindow ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled, .closable, .resizable],
                                                    backing: .buffered, defer: false)
            window.title = "Last Companion Request (authentication omitted)"
            window.contentView = scroll
            window.isReleasedWhenClosed = false
            if lastWireWindow == nil { window.center() }
            window.makeKeyAndOrderFront(nil)
            lastWireWindow = window
        }
    }
    package func showSettings() { onShowSettings?() }
    func makeSettingsView() -> CompanionSettingsView {
        let view = CompanionSettingsView(source: self)
        settingsView = view
        view.update(models: catalog.models, state: catalog.state)
        return view
    }
    package func refreshModels() {
        let library = folder
        catalog.refresh(makeProvider(), current: { [self] in folder == library && model.folder == library }, offered: { [self] offered in
            if preferences.chooseDefaults(from: offered) { persistPreferences() }
        }, changed: { [self] in settingsView?.update(models: catalog.models, state: catalog.state) })
    }
    package func savePreferences(_ value:CompanionPreferences) {
        let change = CompanionPreferences.Change(from: preferences, to: value)
        preferences = value
        if change.provider { preferences.forgetModels(); catalog.clear(); discardPass(); closeEngines() }
        else if change.models { let models = modelSettings; discardPass(); for engine in engines.values { inOrder { await engine.setModels(models) } } }
        requestGeneration += 1
        let limits = (preferences.tokenLimit, preferences.requestLimit)
        inOrder { [self] in
            for engine in engines.values { await engine.setLimits(tokens: limits.0, requests: limits.1) }
            await updateMeter()
        }
        persistPreferences()
        settingsView?.reloadPreferences()
        if change.provider { refreshModels() }
        updateUI()
    }
    private func persistPreferences() { CompanionLibraryFiles.save(preferences, in: model) }
    package func saveReaders(_ value:[Reader]) throws { try CompanionLibraryFiles.save(value, in: model); readers = value; updateUI() }

    // MARK: Debug control (debug flag only)

    #if SYNCR_DEBUG_CONTROL
    package func debugMode(_ mode: Int) {
        guard let s = snapshot else { return }
        let modes: [SyncrCore.CompanionMode] = [.off, .whenAsked, .thinksWithYou]
        var settings = CompanionStore.settings(s)
        settings.mode = modes[max(0, min(2, mode))]
        saveNoteSettings(settings)
    }
    /// Replays recorded provider text, one pass per `-----` line, delivered in small chunks so streaming is visible.
    private func scriptProvider(_ script: String, chunk: Int, delayMs: Int) -> RecordedStreamProvider {
        let passes = script.components(separatedBy: "\n-----\n").map { text -> RecordedStreamPass in
            let characters = Array(text.hasSuffix("\n") ? text : text + "\n")
            var frames: [RecordedStreamFrame] = []
            for start in stride(from: 0, to: characters.count, by: max(1, chunk)) {
                frames.append(RecordedStreamFrame(.text(String(characters[start..<min(characters.count, start + chunk)])), afterNanoseconds: UInt64(delayMs) * 1_000_000))
            }
            frames.append(RecordedStreamFrame(.usage(Usage(input: 10, output: 5))))
            return RecordedStreamPass(frames: frames)
        }
        return RecordedStreamProvider(passes: Array(repeating: passes, count: 16).flatMap { $0 })
    }
    /// A recorded script may name the ask thread as `{{thread}}`; the id exists only once the ask has been stored.
    private func bindScript(thread: String) {
        guard let source = debugScriptSource, source.script.contains("{{thread}}"), let id = noteID else { return }
        debugProvider = scriptProvider(source.script.replacingOccurrences(of: "{{thread}}", with: thread), chunk: source.chunk, delayMs: source.delayMs)
        closeEngines(); _ = engine(for: id)
    }
    func debugScript(_ script: String, chunk: Int = 24, delayMs: Int = 12, askNow: Bool = true, all: Bool = false) {
        debugScriptSource = (script, chunk, delayMs)
        debugProvider = scriptProvider(script, chunk: chunk, delayMs: delayMs)
        closeEngines()
        if let id = noteID { _ = engine(for: id) }
        updateUI()
        if askNow { ask(all: all) }
    }
    func debugStrip(web: Bool? = nil, preset: Int? = nil, reader: Int? = nil) {
        guard let s = snapshot else { return }
        var settings = CompanionStore.settings(s)
        if let web { settings.web = web }
        if let preset, Reader.tellPresets.indices.contains(preset) { settings.tell = Reader.tellPresets[preset] }
        if let reader, readers.indices.contains(reader) { settings.activeReader = readers[reader].id }
        saveNoteSettings(settings)
    }
    func debugRecord(at url: URL) async {
        guard let id = noteID, let engine = engines[id], let wire = await engine.lastRequest else { return }
        try? Data(wire.utf8).write(to: url)
    }
    func debugCancel() { discardPass() }
    /// A recorded canvas margin note at this region (canvas units), as a handwriting pass on a canvas would add it.
    func debugCanvasCard(x: Double, y: Double, width: Double, height: Double, kind: String, text: String) {
        guard let id = noteID else { return }
        let region = CanvasRegion(x: x, y: y, width: width, height: height)
        edit(id, work: { try CompanionStore.apply([.canvasMargin(region: CanvasRegion(x: 0, y: 0, width: 1, height: 1), kind: kind, text: text)], note: $0, reader: "Editor", expectedText: "", pageRegion: region) })
    }
    /// Acceptance 3: a scripted hour of typing, with the host's own pause rule and the engine's, at simulated times.
    func debugHour(script: String) async -> String {
        guard snapshot != nil else { return "no note" }
        debugScript(script, chunk: 400, delayMs: 0, askNow: false)
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard let id = noteID else { return "no note" }
        let engine = self.engine(for: id)
        let text = detail.documentEditor.textView.string
        let passage = ByteSpan(start: 0, end: min(text.utf8.count, 40))
        let provider = debugProvider as? RecordedStreamProvider
        await engine.configure(mode: .thinksWithYou, unpinnedNotes: 0)
        var lastTyped = -100.0, lastPassAt = -100.0, changed = false, gates = 0, answers = 0, asked = 0
        // 60 minutes in seconds: 40 s of typing, 4 s pause, repeated; one pause in four is long enough to count.
        for second in stride(from: 0.0, to: 3600.0, by: 1) {
            let phase = second.truncatingRemainder(dividingBy: 44)
            if phase < 40 { lastTyped = second; changed = true; await engine.activity(at: second); continue }
            await engine.idleActivity(at: lastTyped)
            guard Self.pauseDue(now: second, lastActivity: lastTyped, lastPause: lastPassAt, changed: changed, mode: .thinksWithYou) else { continue }
            lastPassAt = second; changed = false; asked += 1
            let input = CompanionRequestBuilder.scriptedPause(text: text, changed: passage)
            guard let stream = try? await engine.events(for: .pause(input), at: second) else { continue }
            for await out in stream { if case .gate(let d, _) = out { gates += 1; if d.speaks { answers += 1 } } }
        }
        let attempts = provider?.attempts ?? -1
        return "hour typing-blocks=\(Int(3600/44)) pause-attempts=\(asked) gate-decisions=\(gates) speak=\(answers) provider-calls=\(attempts) (gate+answer)"
    }
    func debugReport() async -> String {
        let attempts = (debugProvider as? RecordedStreamProvider)?.attempts ?? -1
        let items = snapshot?.companionItems.filter { !$0.tombstone } ?? []
        let margins = items.compactMap { v -> String? in
            guard case .marginNote(_, _, _, let reader, let state, _) = v.body else { return nil }
            return v.id + ":" + reader + ":" + String(describing: state)
        }.joined(separator: ",")
        let anchors = items.compactMap { v -> String? in
            guard case .anchor(.text(_, let start, let end, let detached)) = v.body else { return nil }
            return "\(start)-\(end):\(detached)"
        }.joined(separator: ",")
        let live = Set(snapshot?.strokes.filter { !$0.tombstone }.map(\.id) ?? [])
        let sketches = items.compactMap { v -> String? in
            guard case .sketch(_, _, _, _, _, let parts, let steps) = v.body else { return nil }
            let strokes = parts.flatMap(\.strokes)
            return "\(v.id):steps=\(steps.count):strokes=\(strokes.filter(live.contains).count)/\(strokes.count)"
        }.joined(separator: ",")
        let imageMarks = snapshot?.images.filter { !$0.tombstone }.map { "\($0.id):\($0.pixelWidth)x\($0.pixelHeight):seen=\($0.seenByCompanion)" }.joined(separator: ",") ?? ""
        return "mode=\(snapshot.map { String(describing:CompanionStore.settings($0).mode) } ?? "none") items=\(items.count) attempts=\(attempts) engines=\(engines.count) images=[\(imageMarks)] margins=\(margins) anchors=\(anchors) sketches=[\(sketches)] pen=\(detail.sketchPen.active ? "drawing" : "idle") strokes=\(live.count) timing=(\(lastTiming)) status=\(status)"
    }
    #endif
}

extension CompanionController: CompanionCardActions {
    package func openThread(_ id: String) { openThread(id, provisional: nil) }
}

/// One sketch being drawn for the open note: its passage as it read when asked, and what the core has staged.
@MainActor final class SketchRun {
    let noteID: String, text: String, span: ByteSpan, passageEnd: Int, stage: SketchStage
    var task: Task<Void, Never>?
    var storing = false
    /// The pen has been sent to the anchor; and the pass (or the canned feed) is over, so the sketch may be kept.
    var begun = false, finished = false
    init(noteID: String, text: String, span: ByteSpan, passageEnd: Int, stage: SketchStage) {
        self.noteID = noteID; self.text = text; self.span = span; self.passageEnd = passageEnd; self.stage = stage
    }
}

// MARK: Sketches (companion ink v1, slice 3)

extension CompanionController {
    /// "Sketch This Selection" and `/sketch`: the companion draws under the passage with its pen, and the sketch is kept, as the
    /// companion's strokes, only once it is whole. It goes to the engine's ink pass (a refused drawing is answered in words);
    /// `source` feeds a canned item instead (the debug control).
    package func sketch(source: (any SketchSource)? = nil) {
        guard let s = snapshot, CompanionStore.settings(s).mode != .off else { setStatus("Companion is off for this note"); return }
        guard sketchRun == nil, pass == nil, !detail.sketchPen.active, let id = noteID, model.isWritable(id), !workspace.isReading(id) else { return }
        if source == nil, recordedProvider == nil, !preferences.hasBothModels { setStatus("Choose a model in Companion Settings"); showSettings(); return }
        if source == nil { prepareSketch() }
        detail.documentEditor.flush()
        notebook.flushAll { [weak self] ok in
            guard let self, ok, self.noteID == id, self.sketchRun == nil, self.pass == nil else { return }
            let text = self.detail.documentEditor.textView.string
            guard !text.isEmpty, let span = self.selection(in: text), let run = self.makeSketchRun(id, text: text, span: span) else { self.setStatus("Select a passage to sketch"); return }
            self.sketchRun = run
            self.beginSketchPen(run)
            guard let source else {
                self.startPass(.sketch, passage: span, sketch: run)
                if self.pass == nil, self.sketchRun === run { self.endSketch(run) }
                return
            }
            self.setStatus("Sketching…")
            run.task = Task { [weak self] in
                await source.run(run.stage) { events in self?.sketchEvents(events, run) }
                guard let self, self.sketchRun === run else { return }
                run.finished = true; self.storeSketchIfWhole(run)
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
    private func makeSketchRun(_ id: String, text: String, span: ByteSpan) -> SketchRun? {
        let end = CompanionRequestBuilder.passageEnd(span, in: text)
        let request = detail.sketchRequest(anchorID: newId(), passageEnd: end, seed: .random(in: 0 ... .max))
        guard let stage = try? SketchStage(request: request) else { return nil }
        return SketchRun(noteID: id, text: text, span: span, passageEnd: end, stage: stage)
    }
    /// The pen arrives at the anchor: as soon as a Sketch is asked for, or when an ask's drawing starts.
    private func beginSketchPen(_ run: SketchRun) {
        run.begun = true
        let o = detail.sketchSheetOrigin, request = run.stage.request
        detail.sketchPen.begin(at: CGPoint(x: o.x + CGFloat(request.columnX + request.columnWidth / 2), y: o.y + CGFloat(request.anchorY) + 40))
        detail.sketchPen.onCaption = { [weak self] caption in if self?.sketchRun === run { self?.detail.pendingSketch?.caption = caption } }
        detail.sketchPen.onCaughtUp = { [weak self] in self?.storeSketchIfWhole(run) }
        detail.sketchPen.onHandedOver = { [weak self] in
            guard let self, self.sketchRun === run else { return }
            self.sketchRun = nil; self.detail.pendingSketch = nil
        }
    }
    /// `wordsFollow`: the pass answers a refusal in words itself (the engine's), so nothing is said here.
    private func sketchEvents(_ events: [SketchEvent], _ run: SketchRun, wordsFollow: Bool = false) {
        guard sketchRun === run, !run.storing else { return }
        let o = detail.sketchSheetOrigin, place = InkAffine.translation(Double(o.x), Double(o.y))
        func pen(_ strokes: [SketchStroke]) -> [PenStroke] {
            strokes.compactMap { PenStroke(id: $0.markId, samples: $0.samples, brush: $0.brush, transform: place, delayMs: Double($0.delayMs)) }
        }
        for event in events {
            switch event {
            case .skeletonReady(let b):
                // From here the sketch's size is fixed: the text below makes room for it.
                detail.pendingSketch = (run.stage.recordID, run.passageEnd, CGFloat(b.y + b.height - run.stage.request.anchorY), "")
            case .step(_, let caption, let strokes): detail.sketchPen.add(pen(strokes), caption: caption)
            case .callout(_, let strokes): detail.sketchPen.add(pen(strokes))
            case .done(let strokes, _): detail.sketchPen.add(pen(strokes))
            case .refused:
                endSketch(run)
                if !wordsFollow { setStatus("Syncr could not sketch that") }
            }
        }
    }
    /// Stores the sketch once the item is whole and the pen has drawn it all; its played strokes stay until the stored ones are read back.
    private func storeSketchIfWhole(_ run: SketchRun) {
        guard sketchRun === run, run.finished, !run.storing, let sketch = run.stage.staged, detail.sketchPen.caughtUp else { return }
        guard !workspace.isReading(run.noteID) else { endSketch(run); setStatus("Switch to Editing to change this note"); return }
        run.storing = true
        let span = run.span, text = run.text, note = run.noteID, stored = WorkerBox(false)
        edit(note, work: { stored.set(try CompanionStore.storeSketch(sketch, span: span, expectedText: text, note: $0)) }) { [weak self] in
            guard let self, self.sketchRun === run else { return }
            guard stored.get() else { self.endSketch(run); return }
            self.setStatus("Ready")
            if self.detail.sketchPen.active { self.detail.sketchPen.handOver(Set(sketch.strokes.map(\.markId))) } else { self.sketchRun = nil; self.detail.pendingSketch = nil }
            self.model.reloadInPlace(id: note)
        }
    }
    /// Nothing of the sketch is left: not in the note, not on screen.
    private func endSketch(_ run: SketchRun) {
        guard sketchRun === run else { return }
        run.task?.cancel(); run.begun = false; sketchRun = nil
        detail.sketchPen.clear(); detail.pendingSketch = nil
        if status == "Sketching…" { setStatus("Ready") }
    }
    private func stopReplay() {
        if let hidden = replayHidden {
            hidden.drawing.setOverlay { $0.hidden.subtract(hidden.ids) }
            replayHidden = nil
        }
        if sketchRun == nil, detail.sketchPen.active { detail.sketchPen.clear() }
    }
    /// Typing, another note, or the companion turned off: a sketch not yet being stored is dropped (forced on note switch).
    private func discardSketch(force: Bool = false) {
        if let run = sketchRun, force || !run.storing { endSketch(run) }
        stopReplay()
    }

    /// Plays a stored sketch again from its record, over its own strokes (hidden meanwhile). Erased strokes are skipped; moved ones play where they are.
    package func replaySketch(_ id: String) {
        guard sketchRun == nil, !detail.sketchPen.active, !AppPreferences.shared.reducedMotion, let note = noteID, let s = snapshot,
              let item = s.companionItems.first(where: { $0.id == id && !$0.tombstone }), case .sketch(_, _, _, _, _, let parts, _) = item.body else { return }
        let views = Dictionary(s.strokes.filter { !$0.tombstone }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let ids = parts.flatMap(\.strokes).filter { views[$0] != nil }
        model.readNote(id: note, work: { handle in try ids.map { ($0, try handle.getSamples(markId: $0)) } }) { [weak self] result in
            guard let self, self.noteID == note, !self.detail.sketchPen.active, let drawing = self.model.drawing, case .success(let read) = result else { return }
            let samples = Dictionary(read, uniquingKeysWith: { a, _ in a })
            let strokes = SketchReplay.strokes(item.body) { sid in
                guard let v = views[sid], let data = samples[sid] else { return nil }
                let page = drawing.geometry.origin(ofSheet: v.sheetId), shift = drawing.overlay.shifts[sid] ?? .zero
                return (data, v.brush, InkAffine.compose(InkAffine.translation(Double(page.x) + Double(shift.x), Double(page.y) + Double(shift.y)), v.transform))
            }
            guard let first = strokes.first else { return }
            let hidden = Set(strokes.map(\.id))
            drawing.setOverlay { $0.hidden.formUnion(hidden) }
            self.replayHidden = (drawing, hidden)
            let pen = self.detail.sketchPen
            pen.begin(at: first.start)
            pen.onCaption = { _ in }; pen.onHandedOver = {}
            pen.onCaughtUp = { [weak self] in self?.stopReplay() }
            pen.add(strokes)
        }
    }
    /// Takes a sketch out of the note as the owner, in one step Undo brings back.
    package func removeSketch(_ id: String) {
        guard let note = noteID else { return }
        edit(note, work: { try CompanionStore.removeSketch(id, note: $0) }) { [weak self] in self?.model.reloadInPlace(id: note) }
    }
}

extension CompanionController: CommandCompanion {}
