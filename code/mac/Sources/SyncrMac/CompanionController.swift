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
    /// The passage the request was about: a quote that stands twice hangs from the copy in it.
    var selection: ByteSpan?
    var imageIDs: [String] = []
    var start = 0.0
    var firstText: Double?
    var ended = false
    /// A read-along: why Syncr began, and whether it has started to write.
    var began: PauseRule.Began?
    var writing = false
    /// A direct ask: the thread the answer goes to, the UTF-16 offset where the asked passage ends, and the named step.
    var askThread: String?; var passageEnd = 0; var step: String?
    /// The ask or Challenge this pass started: if it is never answered, it is taken out again.
    var asked: String?
    /// Where this pass's drawing goes: a Sketch, or an ask that may draw after its words.
    var sketch: SketchRun?
    /// A pass with no words of its own.
    var sketchOnly = false
    /// The strip while a refused drawing is answered in words.
    var inWords: SketchWait?
    /// What waits on this pass; told whether the owner confirmed going over the budget, so a run of passes asks once.
    var done: ((Bool) -> Void)?
    var confirmed = false
    init(noteID: String, reader: Reader, text: String, generation: Int, reading: Bool) { self.noteID = noteID; self.reader = reader; self.text = text; self.generation = generation; self.reading = reading }
}
@MainActor package final class CompanionController: CompanionSettingsSource {
    let model: LibraryModel; let workspace: Workspace; let notebook: NotebookController
    let detail: NoteDetailView
    private(set) var snapshot: NoteSnapshot?
    package private(set) var readers = Reader.starters
    package private(set) var preferences = CompanionPreferences()
    let voice = CompanionVoice()
    /// Where the pen's own trace lines go: the engine's file, when tracing is on.
    package var penTrace = TraceSink.fromEnvironment()
    let images = NoteImageStore()
    private(set) var voiceNotes: Set<String> = []
    package private(set) var voicePreferences = VoicePreferences()
    private var spoken = Set<String>()
    /// One engine per shown note whose companion is on: created when the note is first used, shut down when another is shown or the
    /// note's companion is turned off.
    var engines: [String: CompanionEngine] = [:]
    var pass: CompanionPass?
    /// The sketch being drawn for the shown note (companion ink v1, slice 3).
    var sketchRun: SketchRun? {
        didSet {
            if sketchRun == nil { detail.sketchPen.held = false }
            showPlan()
        }
    }
    /// Parametric sketch hidden while a replay is playing over it, so note switch or cancel restores it.
    var replayHidden: (drawing: Drawing, sketchID: String)?
    var lastSketchPrepare: TimeInterval = -.infinity
    /// The crop and clusters of the chosen handwriting, being made ahead of the tap.
    var preparedInk: (choice: CompanionInkChoice, task: Task<TaggedCrop?, Never>)?
    /// The last of the calls that change an engine, which run one at a time (`inOrder`).
    private var engineCalls: Task<Void, Never>?
    private var revision = ""; var noteID: String?; private var requestGeneration = 0
    /// Reading along looks every half second, while the shown note's companion is on.
    private var timer: Timer?
    /// Checks only: what exists now, and how many snapshots `observe` has asked for.
    package var engineCount: Int { engines.count }
    package var readingAlong: Bool { timer != nil }
    package var passInFlight: Bool { pass != nil }
    /// What the sketch being drawn was told.
    package var sketchInstruction: String? { sketchRun?.instruction }
    #if SYNCR_DEBUG_CONTROL
    /// Checks only: how long a sketch may stay silent, for engines made from here on.
    package var debugInkDeadlines: InkDeadlines?
    /// Checks only: an engine output for the pass in flight, for what a recorded provider cannot say (a backup request).
    package func debugDeliver(_ output: EngineOutput) { if let pass { handle(output, pass) } }
    #endif
    /// The strokes staged for the sketch being drawn.
    package var sketchStrokeCount: Int { sketchRun?.stage.strokes.count ?? 0 }
    package private(set) var snapshotReads = 0
    private weak var settingsView: CompanionSettingsView?
    var onShowSettings: (() -> Void)?
    private let catalog = CompanionModelCatalog()
    package var settingsProviderState: String { agentEndpoint.map { $0.state == "Listening" ? catalog.state : $0.state } ?? catalog.state }
    package var settingsAgentSocket: String { agentFolder.appendingPathComponent("agent.sock").path }
    package var settingsModels: [ProviderModel] { catalog.models }
    package var settingsMeter: BudgetMeter {
        var meter = shownMeter; meter.rollover(day: BudgetMeter.dayKey()); return meter
    }
    private var previousPassText = ""
    var lastActivity = -TimeInterval.infinity; var pendingChange = false
    /// Writing made here since the last read, by note; and when the last request of any kind went out.
    var written: [String: Written] = [:]
    /// The snapshot in which a noticed line was last seen unopened.
    var heldAt: UInt64?
    package var lastRead = -TimeInterval.infinity
    /// What the rule cannot know by itself; the checks answer these.
    package var inFront: () -> Bool = { NSApp.isActive }
    package var online: () -> Bool = { CompanionController.network.currentPath.status == .satisfied }
    private var folder: URL
    /// The linked agent's route: where it meets the engine, and the socket it connects through (open only while it is the provider).
    package let agentLink = AgentLink()
    var agentEndpoint: AgentEndpoint?
    /// Where the socket lives: beside `hotkeys.json`; `SYNCR_MAC_SETTINGS_FOLDER` moves it.
    package var agentFolder = ProcessInfo.processInfo.environment["SYNCR_MAC_SETTINGS_FOLDER"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Syncr")
    private var renderItems: [CompanionItemView] = []; private var renderText = ""; private var renderImages: [ImageMarkView] = []
    private var renderColour: InkColour?
    private var savedBudget: Data?
    private(set) var shownMeter = BudgetMeter(day: BudgetMeter.dayKey())
    private let streamRefresh = Coalescer()
    package private(set) var status = "Ready"; private var lastWireWindow: NSWindow?
    private(set) var lastTiming = "none"
    #if SYNCR_DEBUG_CONTROL
    /// A recorded provider in place of the settings' one: the debug control and the checks.
    package var debugProvider: (any CompanionProvider)?
    var recordedProvider: (any CompanionProvider)? { debugProvider }
    var debugScriptSource: (script: String, chunk: Int, delayMs: Int)?
    /// Debug control only: one line per engine output with its time since the pass began.
    package var trace: ((String) -> Void)?
    #else
    var recordedProvider: (any CompanionProvider)? { nil }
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
        voice.target = { [weak detail] in
            // Dictation goes to the note's text, or to a thread's reply line (its field editor).
            guard let detail, let typing = detail.window?.firstResponder as? NSTextView,
                  typing === detail.documentEditor.textView || typing.delegate is ReplyField else { return nil }
            return typing
        }
        voice.status = { [weak self] in self?.setStatus($0) }
        voice.install()
        detail.onCompanionActivity = { [weak self] ink in self?.activity(ink: ink) }
        detail.onCompanionTyped = { [weak self] text in self?.typed(text) }
        detail.answers.onChoose = { [weak self] mode in self?.choose(mode) }
        model.onStroke = { [weak self] commit in self?.wrote(commit) }
        detail.companionPage.available = { [weak self] in self?.canBeAsked == true }
        detail.companionPage.ask = { [weak self] in self?.ask() }
        detail.companionPage.sketch = { [weak self] in self?.sketch() }
        detail.companionPage.challenge = { [weak self] in self?.challenge() }
        detail.companionPage.strip.stop = { [weak self] in self?.stopSketch() }
        detail.companionPage.strip.hold = { [weak self] in self?.holdSketch($0) }
        detail.companionPage.strip.redirect = { [weak self] in self?.redirectSketch($0) }
        detail.companionPage.onInkChoice = { [weak self] in self?.inkChosen($0) }
        detail.documentEditor.textView.onImage = { [weak self] data, offset in self?.storeImage(data, at: offset) }
        // Who is linked is shown in Settings as it changes.
        agentLink.changed = { [weak self] in Task { @MainActor in if self?.preferences.provider == "agent" { self?.refreshModels() } } }
        updateAgentEndpoint()
    }

    /// The day's budget, for the window's status bar: text, tooltip, paused.
    var onBudget: ((String, String, Bool) -> Void)?

    /// Whether the pill, the ring and the AI Lasso may offer anything now.
    package var canBeAsked: Bool {
        guard let s = snapshot, let id = noteID, pass == nil, sketchRun == nil else { return false }
        return CompanionStore.settings(s).mode != .off && model.isWritable(id)
    }
    private func makeProvider() -> any CompanionProvider {
        recordedProvider ?? (preferences.provider == "agent" ? LinkedAgentProvider(link: agentLink) : preferences.makeProvider())
    }
    private var modelSettings: ModelSettings {
        recordedProvider != nil ? ModelSettings(gate: "recorded", answer: "recorded") : preferences.models
    }
    func engine(for id: String) -> CompanionEngine {
        if let engine = engines[id] { return engine }
        let engine = CompanionEngine(provider: makeProvider(), models: modelSettings, stateFolder: stateFolder, budget: shownMeter)
        engines[id] = engine
        // A closing engine saves what it spent first (`closeEngines`); this one starts from that, not from what was shown before it.
        inOrder { [self] in await engine.setMeter(shownMeter) }
        #if SYNCR_DEBUG_CONTROL
        if let deadlines = debugInkDeadlines { inOrder { await engine.setInkDeadlines(deadlines) } }
        #endif
        return engine
    }
    /// `saveSpend` is false for another library, whose budget is not the one this engine spent.
    func closeEngines(except keep: Set<String> = [], saveSpend: Bool = true) {
        for (id, engine) in engines where !keep.contains(id) {
            engines[id] = nil
            inOrder { [self] in if saveSpend { self.keep(await engine.meter()) }; await engine.shutdown() }
        }
    }
    /// Runs `call` after every call made here before it. Loose tasks could let an idle tick overtake the typing it followed, or a
    /// configure arrive after the shutdown. Only calls that return at once belong here, never the reading of a pass's stream.
    @discardableResult func inOrder<T: Sendable>(_ call: @escaping @MainActor () async -> T) -> Task<T, Never> {
        let before = engineCalls
        let next = Task { () -> T in await before?.value; return await call() }
        engineCalls = Task { _ = await next.value }
        return next
    }
    /// Tells the engine what the owner did since it last heard: typing, or only movement.
    func reportActivity(to engine: CompanionEngine) {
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
        if mode != .thinksWithYou { dropRead(evenWriting: true) }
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
            discardPass(forceSketch: true); closeEngines(saveSpend: false); setReadingAlong(false)
            noteID = nil; snapshot = nil; revision = ""; requestGeneration += 1; written = [:]; heldAt = nil
            let state = CompanionLibraryFiles.state(model)
            preferences = state.preferences
            updateAgentEndpoint()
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
            detail.showCompanion(items: [], colour: CompanionOverlay.colour(.blue), controller: self)
            showAnswers()
            return
        }
        if noteID != id {
            discardPass(forceSketch: true); setReadingAlong(false)
            voice.stop(); voice.silence()
            noteID = id; requestGeneration += 1; snapshot = nil; revision = ""
            previousPassText = detail.documentEditor.textView.string; pendingChange = false
            renderText = ""; renderItems = []; renderImages = []; renderColour = nil
            detail.showCompanion(items: [], colour: CompanionOverlay.colour(.blue), controller: self)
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
        if snapshot == nil { spoken.formUnion(s.companionItems.map(\.id)) }
        snapshot = s; updateUI()
        detail.companionPage.refresh()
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

    func updateUI() {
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
        run(CompanionStore.mode(settings.mode), unpinned: CompanionStore.unpinned(s), for: id)
        showAnswers()
    }
    func saveNoteSettings(_ settings: CompanionSettings) {
        guard let s = snapshot, let id = noteID else { return }
        // What was asked for still comes: only the switch to Off drops it (`run`).
        run(CompanionStore.mode(settings.mode), unpinned: CompanionStore.unpinned(s), for: id)
        edit(id) { try CompanionStore.saveSettings(settings, note: $0) }
    }
    /// Whether the companion is turned off for the open note.
    package var isCompanionOffForActiveNote: Bool { snapshot.map { CompanionStore.settings($0).mode == .off } ?? false }
    /// Toggles the open note between Companion Off and When Asked, cancelling any pass in flight when turned off.
    package func toggleCompanionOff() {
        guard let s = snapshot, let id = noteID, model.isWritable(id) else { return }
        var settings = CompanionStore.settings(s)
        settings.mode = settings.mode == .off ? .whenAsked : .off
        saveNoteSettings(settings)
    }

    // MARK: Activity and reading along

    func activity(ink:Bool = false) {
        guard let id = noteID else { return }
        // The pen callback only updates a timestamp. Diffing, disk and provider work happen later.
        lastActivity = ProcessInfo.processInfo.systemUptime
        if !ink {
            pendingChange = true; written[id]?.at = lastActivity
            stopReplay()
            // What was asked for goes on while they write.
            dropRead()
            carryPlaces()
        }
    }
    package func ask(all: Bool = false) { ask(all: all, under: nil) }
    /// `under`: words of the note to ask about, in place of what is selected. `about`: what the person asked an agent for, when one starts it.
    func ask(all: Bool, under: String?, about: String? = nil) {
        guard let s = snapshot, CompanionStore.settings(s).mode != .off else { setStatus("Companion is off for this note"); return }
        dropRead(evenWriting: true)
        // Handwriting alone is answered by marking it; typed text caught with it is asked about as text.
        if !all, under == nil, let choice = detail.companionPage.ink, choice.text == nil { sketchMarks(choice, instruction: CompanionStore.words.markInstruction); return }
        detail.documentEditor.flush()
        notebook.flushAll { [weak self] ok in
            guard let self, ok else { return }
            guard all else { self.startDirectAsk(under: under, about: about); return }
            let text = self.detail.documentEditor.textView.string
            self.askReaders(self.readers, text: text, passage: self.selection(in: text), generation: self.requestGeneration)
        }
    }
    private func askReaders(_ remaining:[Reader],text:String,passage:ByteSpan?,generation:Int,confirmed:Bool = false) {
        guard let first = remaining.first, generation == requestGeneration else { return }
        let here = passage.flatMap { CompanionStore.moved($0, from: text, to: detail.documentEditor.textView.string) }
        startPass(.ask, reader: first, passage: here, confirmed: confirmed) { [weak self] confirmed in self?.askReaders(Array(remaining.dropFirst()),text:text,passage:passage,generation:generation,confirmed:confirmed) }
    }
    /// "Challenge": the companion asks the owner about the passage, in a thread in the margin.
    package func challenge() {
        guard let s = snapshot, CompanionStore.settings(s).mode != .off else { setStatus("Companion is off for this note"); return }
        dropRead(evenWriting: true)
        detail.documentEditor.flush()
        notebook.flushAll { [weak self] ok in if ok { self?.startDirectAsk(challenge: true) } }
    }
    /// What to work on: `words` where they are in `text`, when they are given, else what is selected.
    func selection(in text: String, under words: String? = nil) -> ByteSpan? {
        if let words { return PassageFinder.find(words, in: text) }
        return CompanionRequestBuilder.selection(detail.documentEditor.textView.selectedRange(), in: text)
    }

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
    private func startDirectAsk(challenge: Bool = false, under: String? = nil, about: String? = nil) {
        let text = detail.documentEditor.textView.string
        let ready = recordedProvider != nil || preferences.hasBothModels
        guard pass == nil, let id = noteID, model.isWritable(id), !text.isEmpty, let span = selection(in: text, under: under), ready else {
            if !challenge { startPass(.ask, askedFor: about) }
            else if !ready { setStatus("Choose a model in Settings, under Companion"); showSettings() }
            else if pass == nil { setStatus("Select a passage to be asked about") }
            return
        }
        let ask = challenge ? CompanionStore.words.challengeQuestion : CompanionRequestBuilder.passage(span, in: text)
        let thread = newId()
        edit(id, work: { try CompanionStore.addAsk(threadID: thread, span: span, ask: ask, note: $0) }, stored: { [weak self] kept in
            guard kept else { return }  // nothing to answer on; the status says why
            #if SYNCR_DEBUG_CONTROL
            self?.bindScript(thread: thread)
            #endif
            if challenge { self?.detail.reveal(thread: thread) }
            self?.startPass(challenge ? .challenge : .ask, passage: span, askThread: thread, askedFor: about)
            if self?.pass?.asked != thread { self?.dropUnanswered(thread, in: id) }
        })
    }

    func startPass(_ kind: CompanionPassKind, reader explicit: Reader? = nil, passage: ByteSpan? = nil, confirmed: Bool = false, askThread: String? = nil, askedFor: String? = nil, sketch: SketchRun? = nil, began: PauseRule.Began? = nil, done: ((Bool) -> Void)? = nil) {
        guard pass == nil, let s = snapshot, let id = noteID, model.isWritable(id) else { done?(confirmed); return }
        let settings = CompanionStore.settings(s)
        guard settings.mode != .off else { done?(confirmed); return }
        var reading = false; if case .pause = kind { reading = true }
        let text = detail.documentEditor.textView.string
        let stored = s.textBlocks.first(where:{$0.role == .document && !$0.tombstone})?.text ?? ""
        // With nothing to quote only the ink page can be read; its notes point at regions of the page.
        if text.isEmpty { guard s.strokes.contains(where: { !$0.tombstone }) else { done?(confirmed); return } }
        guard !reading || text == stored else { done?(confirmed); return }
        let reader = CompanionRequestBuilder.reader(readers, active: settings.activeReader, explicit: explicit)
        if recordedProvider == nil, !preferences.hasBothModels {
            guard !reading else { done?(confirmed); return }
            setStatus("Choose a model in Settings, under Companion"); showSettings(); done?(confirmed); return
        }
        // A pause reads, and may draw, the paragraph that changed; its drawing hangs under that.
        let about = passage ?? (reading ? CompanionRequestBuilder.changedParagraph(from: previousPassText, to: text) : nil) ?? selection(in: text)
        var replyThread: String?; if case .reply(let thread) = kind { replyThread = thread }
        var input = sketch?.crop.map { CompanionRequestBuilder.marks($0, text: text, selection: sketch?.passage, instruction: sketch?.instruction ?? "", settings: settings, reader: reader) }
            ?? (text.isEmpty ? CompanionRequestBuilder.handwriting(settings: settings, reader: reader, threads: CompanionRequestBuilder.threads(s, text: text), replyThread: replyThread)
            : CompanionRequestBuilder.pass(kind, text: text, selection: about, settings: settings, reader: reader,
                                           threads: CompanionRequestBuilder.threads(s, text: text), askThread: askThread ?? replyThread,
                                           namedReader: explicit != nil))
        input.noteTitle = s.title
        if reading && text.isEmpty { input.instruction = CompanionRequestBuilder.instruction(.pause) }
        // The strokes made here since the last read: the first look sees them alone.
        let new = reading ? Set(written[id]?.strokes ?? []) : []
        if case .sketch = kind { input.instruction = sketch?.instruction ?? "" }
        let state = CompanionPass(noteID: id, reader: reader, text: text, generation: requestGeneration, reading: reading)
        state.done = done; state.confirmed = confirmed; state.selection = input.selection
        state.asked = askThread; state.began = began
        state.sketchOnly = kind == .sketch
        if let thread = askThread ?? replyThread, let span = input.selection ?? (replyThread == nil ? nil : ByteSpan(start: 0, end: 0)) {
            state.askThread = thread
            state.passageEnd = CompanionRequestBuilder.passageEnd(span, in: text)
        }
        pass = state
        lastRead = ProcessInfo.processInfo.systemUptime
        // An ask is a read too: Syncr does not answer the same writing again by itself.
        if !reading { written[id]?.read() }
        agentLink.expect(askedFor)
        detail.companionPage.refresh()
        // A Sketch draws into its run; an ask on a passage may draw after its words, and a pause instead of them, under the same passage.
        if let sketch { state.sketch = sketch; state.pageRegion = input.pageRegion }
        else if kind == .ask || reading, !text.isEmpty, sketchRun == nil, !detail.sketchPen.active, let span = input.selection,
                !CompanionRequestBuilder.passage(span, in: text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            state.sketch = makeSketchRun(id, text: text, span: span)
            state.sketch?.began = began.map(Self.stored)
        }
        if let run = state.sketch { sketchRun = run; if kind == .sketch, !run.begun { beginSketchPen(run) } }
        input.earlier = state.sketch?.earlier ?? ""
        let ink = state.sketch.map { CoreInkReader.support($0.stage.request) }
        detail.onStreamingAskChanged = { [weak self] in self?.showAll() }
        // Nothing shows while Syncr reads by itself.
        if !reading { setStatus("Thinking…") }
        state.step = reading ? "Deciding" : "Thinking"
        if state.askThread != nil { scheduleStreamRefresh(state) }
        let engine = self.engine(for: id), previous = previousPassText
        let event: (RequestInput) -> EngineEvent = { value in
            switch kind { case .ask, .challenge: .ask(value); case .reply: .reply(value); case .pause: .pause(value); case .sketch: .sketch(value) }
        }
        reportActivity(to: engine)
        Task { [weak self] in
            guard let self, self.pass === state else { return }
            // Marks on handwriting already carry their one picture, the tagged crop.
            // For typed-text asks, attach a page PNG ONLY when owner handwriting actually sits in the
            // region near the selection (or the note is ink-only). Pure-text notes with companion sketches
            // never trigger vision rasterization or the 2x ACP title call.
            let tagged = sketch?.crop != nil
            if !tagged, let drawing = self.model.drawing, !drawing.strokes.isEmpty {
                let ownerStrokes = drawing.strokes
                let fresh = ownerStrokes.filter { $0.markId.map(new.contains) ?? false }
                // A read looks where the new writing is, wherever the caret was left.
                let region = fresh.isEmpty ? CompanionPage.region(snapshot: s, selection: input.selection, strokes: ownerStrokes, visible: self.detail.visibleCanvas, gaps: self.detail.documentEditor.imageGaps)
                    : CompanionPage.around(fresh)
                if !fresh.isEmpty { input.writingPNG = await CompanionPage.writing(fresh, paper: s.pageStyle?.style?.paper ?? s.canvasBackground?.paper) }
                let band = CGRect(x: region.x, y: region.y, width: region.width, height: region.height)
                let hasOwnerInkNear = text.isEmpty || !fresh.isEmpty || ownerStrokes.contains { stroke in
                    let m = stroke.mesh
                    return band.intersects(CGRect(x: CGFloat(m.minX + stroke.originX), y: CGFloat(m.minY + stroke.originY),
                                                  width: CGFloat(m.maxX - m.minX), height: CGFloat(m.maxY - m.minY)))
                }
                if hasOwnerInkNear {
                    let liveSketches = drawing.sketches.values.map { (strokes: $0.strokes, offset: drawing.overlay.sketchOffsets[$0.id] ?? .zero) }
                    input.pagePNG = await CompanionPage.image(snapshot: s, selection: input.selection, strokes: ownerStrokes, sketches: liveSketches, region: region, gaps: self.detail.documentEditor.imageGaps)
                    if input.pagePNG != nil { input.pageRegion = region; state.pageRegion = region }
                }
            }
            guard CompanionRequestBuilder.hasSubject(input) else {
                if self.pass === state { self.setStatus("The page could not be read"); self.end(state, commit: false) }
                return
            }
            // Stored images near the passage, scaled to 1280 on the worker; "seen" is set after the pass finishes.
            let near = reading || tagged ? [] : NoteImagesNear.ids(s, text: text, passage: input.selection)
            let copies = await self.images.providerCopies(near, note: id, model: self.model)
            input.images = copies.map { NoteImage(id: $0.id, mimeType: $0.mime, data: $0.data) }
            state.imageIDs = copies.map(\.id)
            guard self.pass === state else { return }
            let capture = input
            if !text.isEmpty, !tagged {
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
                state.sketch?.asked = ProcessInfo.processInfo.systemUptime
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
                if case CompanionError.budget = error, !reading {
                    // The question waits for the owner's answer to this.
                    // Once for a run of readers: the next one starts only when this is confirmed, and carries the answer on.
                    state.asked = nil; state.done = nil
                    self.end(state, commit: false)
                    SheetDialog.confirm(over: NSApp.keyWindow ?? NSApp.mainWindow, title: "Today’s limit is used up",
                                        detail: "Reading along stops until tomorrow. Send this one anyway?", ok: "Send") { ok in
                        if ok { self.startPass(kind, reader: explicit, passage: passage, confirmed: true, askThread: askThread, askedFor: askedFor, sketch: sketch, done: done) }
                        else if let askThread { self.dropUnanswered(askThread, in: id) }
                    }
                } else { self.end(state, commit: false); if !reading { self.setStatus(error.localizedDescription) } }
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
            case .sketchBrief: name = "sketchBrief"
            }
            trace(String(format: "t=%.2f %@", elapsed(state), name))
        }
        #endif
        guard pass === state, !state.ended else { return }
        switch output {
        case .step(let step):
            // The first look has the new writing now.
            if step == .deciding { written[state.noteID]?.read() }
            if step == .writing { state.writing = true }
            state.step = Self.stepLabel(step)
            if !state.reading || state.writing { setStatus(Self.stepLabel(step) + "…"); scheduleStreamRefresh(state) }
        case .firstToken(let seconds): state.firstText = seconds
        case .textPreview(let preview):
            state.preview = preview; scheduleStreamRefresh(state)
        case .item(let item):
            state.preview = nil
            if case .quiet = item { break }
            state.staged.append(item); scheduleStreamRefresh(state)
            if state.firstText == nil, item.isMargin { state.firstText = elapsed(state) }
        case .sketchBrief(let about):
            guard let run = state.sketch, sketchRun === run else { break }
            plan(run) { if !about.isEmpty { $0.brief = about } }
        case .gate, .usage: break
        case .ink(_, let event):
            guard let run = state.sketch, sketchRun === run else { break }
            if event.kind == .restart { run.kept = []; restartSketch(run); break }
            // A pass not yet showing anything (a read-along) keeps quiet about it.
            if event.kind == .hedging { if run.plan != nil { plan(run) { $0.hedging = true } }; break }
            // The engine's own refusal (a drawing that stalled for good) carries nothing of the core's.
            var sketched = event.payload as? SketchEvent
            if sketched == nil, case .refused(let reason) = event.kind { sketched = .refused(reason: reason) }
            guard let e = sketched else { break }
            var events = run.stage.take([e])
            if !run.begun {
                // A read-along shows nothing until there is a stroke to draw: what came before it waits, and a refusal before
                // then stays unshown.
                if state.reading {
                    if case .refused = e { sketchRun = nil; break }
                    guard case .drawn = e else { run.kept += events; break }
                }
                beginSketchPen(run); events = run.kept + events
            }
            // A refusal here is answered in words by the same pass, which says nothing about it.
            sketchEvents(events, run, wordsFollow: true)
        case .finished: end(state, commit: true)
        case .cancelled: end(state, commit: false)
        case .failed(let message):
            if !state.reading || state.writing { setStatus("Syncr could not answer. " + message) }
            end(state, commit: true)
        }
    }
    /// Provisional words (staged complete items first, then the text still arriving) as one quiet block at the margin; replies go
    /// into their thread's card. Coalesced so token-rate updates do not rebuild a view each time.
    private func scheduleStreamRefresh(_ state: CompanionPass) {
        streamRefresh.request(afterMs: 66) { [weak self] in
            guard let self, let state = self.pass, !state.ended else { return }
            var margin: [String] = [], answer: [String] = []
            var thread = state.askThread
            @MainActor func reply(_ id: String, _ text: String) {
                if thread == nil { thread = id; state.passageEnd = self.span(ofThread: id).map { CompanionRequestBuilder.passageEnd($0, in: state.text) } ?? 0 }
                if id == thread { answer.append(text) }
            }
            for item in state.staged {
                switch item {
                case .margin(_, _, let text), .canvasMargin(_, _, let text): margin.append(text)
                case .reply(let id, let text): reply(id, text)
                default: break
                }
            }
            if let preview = state.preview {
                if let id = preview.threadID { reply(id, preview.text) } else { margin.append(preview.text) }
            }
            if let thread { self.detail.showStreamAnswer(passageEnd: state.passageEnd, text: answer.joined(separator: "\n\n"), step: state.step, thread: thread) }
            self.detail.showStreamText(margin.isEmpty ? nil : margin.joined(separator: "\n\n"))
        }
    }
    /// Drops everything provisional. Used on typing, Off and note switches; the engine is told separately.
    func discardPass(forceSketch: Bool = false) {
        discardSketch(force: forceSketch)
        guard let state = pass else { return }
        end(state, commit: false, cancelEngine: true)
    }
    func end(_ state: CompanionPass, commit: Bool, cancelEngine: Bool = false) {
        guard pass === state, !state.ended else { return }
        state.ended = true
        if status.hasSuffix("…") { setStatus("Ready") }
        streamRefresh.cancel()
        detail.clearStream(keepAnswer: commit)
        pass = nil
        if state.inWords != nil { showPlan() }
        // The drawing is kept only when the pass ended well and actually staged a whole drawing; otherwise drop the pen cleanly.
        // While the redirect field is open the run stays, and what would have ended it is applied when the field closes.
        if let run = state.sketch, sketchRun === run {
            if commit, run.begun, run.stage.staged != nil { run.finished = true; storeSketchIfWhole(run) }
            else if run.plan?.held == true { run.over = true }
            else if !run.begun { sketchRun = nil }
            else if !run.storing { endSketch(run) }
        }
        detail.companionPage.refresh()
        // A pause that drew has read this text: the next one looks only at what changes after it.
        if commit, state.reading, state.sketch?.begun == true { previousPassText = state.text }
        if cancelEngine, let engine = engines[state.noteID] { inOrder { await engine.cancel() } }
        let seconds = state.firstText.map { String(format: "%.2f", $0) } ?? "-"
        lastTiming = "pass reading=\(state.reading) first-text=\(seconds) last=\(String(format: "%.2f", elapsed(state))) staged=\(state.staged.count) committed=\(commit)"
        inOrder { [self] in await updateMeter() }
        // A read that had nothing to say waits twice as long before the next one without a sign.
        if commit, state.reading, let began = state.began, let note = written[state.noteID] {
            written[state.noteID]?.nothingToSay = PauseRule.nothingToSay(note.nothingToSay, after: began, spoke: !state.staged.isEmpty || state.sketch?.begun == true)
        }
        guard commit, noteID == state.noteID, requestGeneration == state.generation, snapshot.map({CompanionStore.settings($0).mode != .off}) == true else {
            if let asked = state.asked { dropUnanswered(asked, in: state.noteID) }
            state.done?(state.confirmed); return
        }
        let items = state.staged, region = state.pageRegion, selection = state.selection
        let reader = state.reader, text = state.text, reading = state.reading
        let seen = state.imageIDs, asked = state.asked
        guard !(items.isEmpty && seen.isEmpty) else {
            if let asked = state.asked { dropUnanswered(asked, in: state.noteID) }
            state.done?(state.confirmed); return
        }
        previousPassText = text
        let began = state.began.map(Self.stored)
        if !items.isEmpty { setStatus("Syncr answered") }
        edit(state.noteID, work: {
            try CompanionStore.apply(items, note: $0, reader: reader.name, expectedText: text, readingAlong: reading, pageRegion: region, selection: selection, began: began)
            try NoteImageStore.markSeen(seen, in: $0)
            if let asked { try CompanionStore.dropUnanswered(asked, note: $0) }
        }, done: { state.done?(state.confirmed) })
        // Reading view refuses that write without calling back: what waits on this pass is still told it is over.
    }
    private func dropUnanswered(_ thread: String, in note: String) {
        guard model.notes.contains(where: { $0.id == note }) else { return }
        edit(note) { try CompanionStore.dropUnanswered(thread, note: $0) }
    }
    private func updateMeter() async {
        guard let id = noteID, let engine = engines[id] else { return }
        keep(await engine.meter())
    }
    func keep(_ meter: BudgetMeter) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(meter), data != savedBudget {
            savedBudget = data
            model.writeState("companion-budget.json", data)
        }
        shownMeter = meter
        showAnswers()
        settingsView?.updateUsage()
        updateStatus()
    }
    /// The status bar's words: nothing until half of either limit is used.
    package static func budgetLine(_ meter: BudgetMeter) -> String {
        if meter.unlimited { return "" }
        if meter.reached { return "Syncr has used all of today’s limit" }
        let share = max(Double(meter.tokens) / Double(max(1, meter.tokenLimit)), Double(meter.unmeteredRequests) / Double(max(1, meter.requestLimit)))
        return share < 0.5 ? "" : "Syncr has used \(Int(share * 100))% of today’s limit"
    }
    func setStatus(_ text: String) {
        status = text
        updateStatus()
    }
    private func updateStatus() {
        onBudget?(Self.budgetLine(shownMeter), "\(shownMeter.tokens) of \(shownMeter.tokenLimit) tokens today\n\(shownMeter.unmeteredRequests) of \(shownMeter.requestLimit) requests without a token count", shownMeter.reached)
    }
    /// `done` runs whatever happened to the write; `stored` is told whether it was kept.
    func edit(_ id:String,work:@escaping @Sendable (Note) throws -> Void,done:(() -> Void)? = nil,stored:((Bool) -> Void)? = nil) {
        // Reading view: the companion changes nothing in the note, not even a pin or a reply.
        model.editNote(id:id,work:work) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let s): if self.noteID == id { self.snapshot = s; self.updateUI() }; self.model.publishText(s); stored?(true)
            case .failure(let e): self.setStatus(e.localizedDescription); stored?(false)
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
        edit(note, work: { try CompanionStore.setState(id,state,note:$0) }) { [weak self] in if state == .pinned { self?.detail.reveal(thread: id) } }
    }
    package func addToNote(_ text:String) {
        let view = detail.documentEditor.textView
        guard !detail.documentEditor.isHidden, view.isEditable else { return }
        if let s = snapshot, let item = s.companionItems.first(where:{ if case .marginNote(_,_,let t,_,_,_) = $0.body { return t == text && !$0.tombstone }; return false }), case .marginNote(let anchor,_,_,_,_,_) = item.body {
            let passage = CompanionRequestBuilder.quote(of: anchor, in: s, text: detail.documentEditor.textView.string), log = decisions, id = item.id
            Task { try? await log.recordFeedback(action: .addToNote, passage: passage, itemID: id) }
        }
        // Added after what is selected, on a line of its own: the selected words stay.
        let ns = view.string as NSString, end = min(NSMaxRange(view.selectedRange()), ns.length), newline: unichar = 10
        var insert = text
        if end > 0, ns.character(at: end - 1) != newline { insert = "\n" + insert }
        if end < ns.length, ns.character(at: end) != newline { insert += "\n" }
        view.insertText(insert, replacementRange: NSRange(location: end, length: 0)); detail.documentEditor.flush()
    }
    /// The passage a thread hangs from, while it still reads in the text.
    private func span(ofThread id: String) -> ByteSpan? {
        guard let items = snapshot?.companionItems, let item = items.first(where: { $0.id == id }), case .marginNote(let a, _, _, _, _, _) = item.body,
              let anchor = items.first(where: { $0.id == a }), case .anchor(.text(_, let start, let end, false), _) = anchor.body,
              Int(end) <= detail.documentEditor.textView.string.utf8.count else { return nil }
        return ByteSpan(start: Int(start), end: Int(end))
    }
    /// A reply typed in a thread's card: stored as the owner's, then answered. False when it cannot be sent now.
    /// The field clears when this says yes; `restore` gives it its words back if the write is then refused, and nothing is asked.
    @discardableResult package func reply(_ id: String, text: String, restore: @escaping (String) -> Void = { _ in }) -> Bool {
        guard let note = noteID, snapshot.map({CompanionStore.settings($0).mode != .off}) == true else { setStatus("Companion is off for this note"); return false }
        dropRead(evenWriting: true)
        guard pass == nil else { setStatus("Syncr is still writing"); return false }
        edit(note,work:{try CompanionStore.userReply(id,text:text,note:$0)},stored:{ [weak self] ok in
            guard let self else { return }
            if ok { self.startPass(.reply(thread: id), passage: self.span(ofThread: id)) } else { restore(text) }
        })
        return true
    }
    /// The card's Stop: the answer being written is dropped, and nothing of it is kept.
    package func stopWriting() { discardPass() }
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
            window.title = "Last request (keys left out)"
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
        guard value != preferences else { return }
        let change = CompanionPreferences.Change(from: preferences, to: value)
        preferences = value
        // Only a new provider or model drops the answer being written; a limit has nothing to do with it.
        if change.provider { preferences.forgetModels(); catalog.clear(); discardPass(); closeEngines(); requestGeneration += 1 }
        else if change.models { let models = modelSettings; discardPass(); for engine in engines.values { inOrder { await engine.setModels(models) } }; requestGeneration += 1 }
        let limits = (preferences.tokenLimit, preferences.requestLimit, preferences.unlimited)
        // The meter every new engine starts from keeps the limits too, whether or not the shown note has an engine.
        shownMeter.tokenLimit = max(1, limits.0); shownMeter.requestLimit = max(1, limits.1); shownMeter.unlimited = limits.2
        inOrder { [self] in
            for engine in engines.values { await engine.setLimits(tokens: limits.0, requests: limits.1, unlimited: limits.2) }
            await updateMeter()
        }
        settingsView?.updateUsage(); updateStatus()
        persistPreferences()
        settingsView?.reloadPreferences()
        if change.provider { updateAgentEndpoint(); refreshModels() }
        updateUI()
    }
    private func persistPreferences() { CompanionLibraryFiles.save(preferences, in: model) }
    package func saveReaders(_ value:[Reader]) throws { try CompanionLibraryFiles.save(value, in: model); readers = value; updateUI() }
}

extension CompanionController: CompanionCardActions {}
extension CompanionController: CommandCompanion {}
