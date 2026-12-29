import Foundation

public enum EngineEvent: Sendable {
    case ask(RequestInput), reply(RequestInput), pause(RequestInput)
    /// Draw the selection: needs `InkSupport`. `instruction` is the user's own words, or empty.
    case sketch(RequestInput)
}
/// The named stage a pass is in. Reported through `EngineOutput.step`, at each change only.
public enum CompanionStep: String, Sendable, Equatable { case deciding, thinking, writing }
public enum EngineOutput: Sendable {
    case step(CompanionStep)
    case firstToken(seconds: Double)
    case textPreview(StreamTextPreview?)
    case item(StreamItem)
    /// An Ask or reply said that a sketch follows and what of. Once per pass, before the ink model is asked.
    case sketchBrief(about: String)
    /// An event of the pass's ink item (`item` is 0: a pass draws at most one). Stage its strokes like any item; drop them on `.refused`.
    case ink(item: Int, event: InkEvent)
    case usage(Usage)
    case gate(GateDecision, seconds: Double)
    case finished, cancelled, failed(String)
}
public actor CompanionEngine {
    private let provider: CompanionProvider; private let log: LocalDecisionLog?
    public var models: ModelSettings
    private var inkDeadlines: InkDeadlines?
    private var trigger = TriggerMachine(); private var budget: BudgetMeter
    private var task: Task<Void, Never>?; private var active: UUID?; private var cancelling = false; private var readingPass = false
    private var sink: AsyncStream<EngineOutput>.Continuation?
    private var lastStep: CompanionStep?; private var timedFirstToken = false
    /// Requests sent and not yet recorded by the meter: a hedge or retry counts them.
    private var inFlight = 0
    /// The host dropped this pass's drawing; `wakeSketch` ends a silent wait for it.
    private var sketchDropped = false, wakeSketch: (@Sendable () -> Void)?
    private var logWrites: Task<Void, Never>?
    public private(set) var lastRequest: String?
    private let traceSink: TraceSink?; private var pass: PassTrace?
    public init(provider: CompanionProvider, models: ModelSettings, stateFolder: URL? = nil, budget: BudgetMeter = BudgetMeter(day: BudgetMeter.dayKey()), trace: TraceSink? = TraceSink.fromEnvironment()) {
        traceSink = trace; self.provider = provider; self.models = models; self.budget = budget
        log = stateFolder.map { LocalDecisionLog(stateFolder: $0) }
    }
    public func configure(mode: CompanionMode, unpinnedNotes: Int) async {
        trigger.mode = mode; trigger.undismissedUnpinned = unpinnedNotes
        if mode != .off { provider.warmUp(model: models.answer) }
        if mode == .off || (readingPass && (mode != .thinksWithYou || unpinnedNotes >= 3)) { await cancel() }
    }
    /// The owner is writing, so warm the provider's process (cheap if ready). Asked-for work goes on; a pass Syncr began itself
    /// is dropped unless it has started to write.
    public func activity(at time: TimeInterval) async {
        trigger.activity(at: time); if trigger.mode != .off { provider.warmUp(model: models.answer) }
        if readingPass && lastStep != .writing { await cancel() }
    }
    /// A Sketch looks likely (selection made, command opening): start the ink model's process now to skip the cold start. An
    /// unused one retires on the idle rule.
    public func prepareSketch() { if trigger.mode != .off { provider.warmUp(model: models.ink) } }
    public func idleActivity(at time: TimeInterval) { trigger.idleActivity(at: time) }
    public func meter() -> BudgetMeter { budget.rollover(day: BudgetMeter.dayKey()); return budget }
    /// The budget a new engine starts from, once the engine it follows has saved what it spent.
    public func setMeter(_ value: BudgetMeter) { budget = value }
    public func setLimits(tokens: Int, requests: Int, unlimited: Bool = false) { budget.tokenLimit = max(1, tokens); budget.requestLimit = max(1, requests); budget.unlimited = unlimited }
    public func setInkDeadlines(_ value: InkDeadlines) { inkDeadlines = value }
    public func setModels(_ value: ModelSettings) async { await cancel(); models = value }
    public func cancel() async {
        guard active != nil else { return }
        active = nil; readingPass = false; cancelling = true; task?.cancel(); task = nil; endTrace("cancelled")
        sink?.yield(.textPreview(nil)); sink?.yield(.cancelled); sink?.finish(); sink = nil; trigger.finish()
        await provider.cancelStream(); cancelling = false
        if trigger.mode != .off { provider.warmUp(model: models.answer) }   // cancelling ended the child; have the next one starting before the next ask
    }
    /// The pass in flight keeps its words and draws nothing more: a drawing being asked for is cancelled (metered), one not yet
    /// asked never is. No `.ink` event follows.
    public func dropSketch() {
        guard active != nil else { return }
        sketchDropped = true; wakeSketch?()
    }
    public func shutdown() async { await cancel(); await provider.shutdown() }
    public func events(for event: EngineEvent, at time: TimeInterval, confirmedBudget: Bool = false, ink: InkSupport? = nil) throws -> AsyncStream<EngineOutput> {
        let input: RequestInput; var reading = false, sketch = false, asking = false
        switch event {
        case .ask(let v), .reply(let v): input = v; asking = true
        case .pause(let v): input = v; reading = true
        case .sketch(let v):
            input = v; sketch = true
            guard ink != nil else { throw CompanionError.unavailable("Sketching does not work here.") }
        }
        guard !cancelling else {
            if reading { return AsyncStream { $0.finish() } }
            throw CompanionError.unavailable("The last request is still stopping. Try again.")
        }
        budget.rollover(day: BudgetMeter.dayKey()); trigger.budgetReached = budget.reached(byItself: reading)
        if reading {
            guard trigger.tick(at: time) else { return AsyncStream { $0.finish() } }
        } else { try trigger.ask(at: time, confirmedBudget: confirmedBudget) }
        // The answer may end with a brief: have the ink model's process starting while the words are asked for.
        if asking && ink != nil { provider.warmUp(model: models.ink) }
        let id = UUID(); active = id; readingPass = reading; lastStep = nil; timedFirstToken = false; sketchDropped = false; wakeSketch = nil
        pass = traceSink == nil ? nil : PassTrace(purpose: reading ? "read" : "ask"); pass?.mark(.ask)
        return AsyncStream { continuation in
            sink = continuation
            continuation.onTermination = { [weak self] reason in if case .cancelled = reason { Task { await self?.cancelIfActive(id) } } }
            task = Task { await self.run(id: id, input: input, reading: reading, sketch: sketch, ink: ink, confirmedBudget: confirmedBudget) }
        }
    }
    private func cancelIfActive(_ id: UUID) async { if active == id { await cancel() } }
    private func alive(_ id: UUID) throws { guard active == id, !Task.isCancelled else { throw CancellationError() } }
    private func emit(_ event: EngineOutput, id: UUID) throws {
        try alive(id)
        switch event {
        case .textPreview(let preview?) where !preview.text.isEmpty: pass?.mark(.textShown)
        case .item(.margin), .item(.canvasMargin), .item(.reply): pass?.mark(.textShown)
        default: break
        }
        sink?.yield(event)
    }
    private func endTrace(_ outcome: String) {
        guard let pass else { return }
        pass.mark(.done); pass.fact("outcome", outcome); traceSink?.write(pass.line()); self.pass = nil
    }
    private func step(_ value: CompanionStep, id: UUID) throws { guard lastStep != value else { return }; try emit(.step(value), id: id); lastStep = value }
    private func run(id: UUID, input original: RequestInput, reading: Bool, sketch: Bool, ink: InkSupport?, confirmedBudget: Bool) async {
        do {
            var input = original; pass?.mark(.started)
            var sketching = sketch, sketched = original
            if reading {
                if input.mustAnswer && ink == nil {
                    // Nothing can be drawn and quiet is disallowed, so the first look has nothing to decide.
                    if budget.reached(byItself: true) { throw CompanionError.budget }
                    input.instruction = "Answer what they left open at the end." + (input.instruction == RequestInput.defaultInstruction ? "" : " " + input.instruction)
                    input.instruction = "Read along: add at most one margin note. Give a explanation about this passage. " + input.instruction
                } else {
                    try step(.deciding, id: id)
                    // The first look may see the new writing, and nothing else of the page.
                    let start = Date(); var gateInput = input; gateInput.web = false; gateInput.pagePNG = nil; gateInput.images = []; gateInput.clusters = []
                    var request = try StreamRequest(model: models.gate, input: gateInput, purpose: .gate); request.effort = models.gateEffort
                    request.trace = pass?.leg("gate"); request.trace?.mark(.requestBuilt)
                    var text = ""
                    lastRequest = try provider.streamPreview(request)
                    try await receive(request, id: id, byItself: true) { delta in
                        text += delta
                        guard text.utf8.count <= 2048 else { throw CompanionError.invalid("collected stream limit") }
                        return true
                    }
                    let decision = try GateDecision.decode(text); let elapsed = Date().timeIntervalSince(start)
                    record(LocalLogEntry(event: "gate", passage: selected(input), model: models.gate, gate: decision, seconds: elapsed))
                    try emit(.gate(decision, seconds: elapsed), id: id)
                    // Their own sign asks for the answer: the first look only chooses how to give it, never to stay quiet.
                    if !decision.speaks && !input.mustAnswer { try emit(.item(.quiet), id: id); await flushLog(); finish(id); return }
                    // Budget includes the gate. Never silently run an answer beyond its limit.
                    if budget.reached(byItself: true) { throw CompanionError.budget }
                    // A picture is a sketch of the changed passage; with nothing to draw it, an explanation in words.
                    if decision.kind == "picture" && ink != nil { sketching = true; sketched.instruction = "" }
                    let kind = decision.kind == "picture" || input.mustAnswer ? "explanation" : decision.kind
                    if input.mustAnswer { input.instruction = "Answer what they left open at the end." + (input.instruction == RequestInput.defaultInstruction ? "" : " " + input.instruction) }
                    input.instruction = "Read along: add at most one margin note. Give a \(kind) about this passage. " + input.instruction
                }
            }
            if sketching, let ink {
                if try await draw(sketched, ink: ink, id: id, confirmedBudget: confirmedBudget, byItself: reading) { pass?.fact("ink_fallback", "0"); await flushLog(); finish(id); return }
                // Dropped: a pass that was only to draw has nothing more to give.
                if sketchDropped { await flushLog(); finish(id); return }
                // No drawing: the same pass answers in words, as an explain ask would, and says nothing about it.
                pass?.fact("ink_fallback", "1")
                if budget.reached(byItself: reading) && (reading || !confirmedBudget) { throw CompanionError.budget }
                if !reading {
                    let what = input.clusters.isEmpty ? "Explain the selected passage." : "Explain the handwriting in the picture; its small numbers are tags, not part of the writing."
                    input.instruction = what + (input.instruction.isEmpty || input.instruction == RequestInput.defaultInstruction ? "" : " " + input.instruction)
                }
                input.instruction += Self.wordsOnly
            }
            if reading {
                // Framed above, after the gate.
            } else if let thread = input.askThreadID {
                input.instruction = "Asked directly in thread \(thread): answer with reply items whose threadID is \"\(thread)\", not margin items. At most about 400 words in all: short paragraphs, lists, inline code and fenced code blocks with a language tag; split a longer walkthrough into several reply items in order. Margin items only for brief side notes of at most 60 words. " + input.instruction
            } else {
                input.instruction = "Asked directly: answer in margin items of at most 150 words each, kind explanation; split a longer walkthrough into several in order. " + input.instruction
            }
            // A read-along note stays words, and a refused sketch gets no second try.
            let answerInk = reading || sketching ? nil : ink
            var parallelSketch: Task<Result<Bool, Error>, Never>?
            defer { parallelSketch?.cancel() }   // a cancelled or failed pass leaves no sketch running
            // What the drawing of a brief is asked: the brief alone, on one line. The request's own instruction is the host's wording for
            // the text model, and what was asked is in the passage.
            func briefed(_ about: String) -> RequestInput {
                var asked = original
                asked.instruction = String(("Draw: " + about.split(whereSeparator: \.isWhitespace).joined(separator: " ")).prefix(512))
                return asked
            }
            let answered = try await answer(input, reading: reading, ink: answerInk, id: id) { brief in
                guard let ink = answerInk, parallelSketch == nil else { return }
                if self.provider.supportsConcurrentStreams {
                    guard !self.budget.reached || confirmedBudget else { return }
                    let asked = briefed(brief)
                    parallelSketch = Task {
                        do { return .success(try await self.draw(asked, ink: ink, id: id, confirmedBudget: confirmedBudget, byItself: false)) }
                        catch { return .failure(error) }
                    }
                } else {
                    self.provider.warmUp(model: self.models.ink)
                }
            }
            // Collect a parallel sketch (started when line 1 emitted the brief), or run it sequentially on serial providers.
            if let brief = answered.brief, let ink {
                var drew = false
                if let running = parallelSketch {
                    switch await withTaskCancellationHandler(operation: { await running.value }, onCancel: { running.cancel() }) {
                    case .success(let ok): drew = ok
                    case .failure(let error):
                        if error is CancellationError { throw CancellationError() }
                        if !sketchDropped {
                            guard answered.words else { throw error }
                            try emit(.ink(item: 0, event: InkEvent(.refused("The follow-up sketch failed."))), id: id)
                        }
                        drew = false
                    }
                    pass?.fact("ink_fallback", drew ? "0" : "1")
                } else if !budget.reached || confirmedBudget {
                    do {
                        drew = try await draw(briefed(brief), ink: ink, id: id, confirmedBudget: confirmedBudget, byItself: false)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Words already succeeded: a failed optional follow-up sketch drops its ink rather than failing the pass.
                        if !sketchDropped {
                            guard answered.words else { throw error }
                            try emit(.ink(item: 0, event: InkEvent(.refused("The follow-up sketch failed."))), id: id)
                        }
                        drew = false
                    }
                    pass?.fact("ink_fallback", drew ? "0" : "1")
                }
                // All the answer gave was a brief, and there is no drawing: ask again for words.
                if !drew && !answered.words {
                    if budget.reached && !confirmedBudget { throw CompanionError.budget }
                    input.instruction += Self.wordsOnly
                    _ = try await answer(input, reading: reading, ink: nil, id: id)
                }
            }
            await flushLog(); finish(id)
        } catch is CancellationError {
            if active == id { await cancel() }
        } catch {
            await flushLog()
            guard active == id else { return }
            sink?.yield(.failed(String(describing: error))); finish(id, success: false)
        }
    }
    private static let wordsOnly = " Words only: no drawing made of characters."
    /// What an answer has given: whether it showed any words, and the brief for a drawing it ended with.
    private struct Answered { var margins = 0; var words = false; var brief: String? }
    private func answer(_ input: RequestInput, reading: Bool, ink: InkSupport?, id: UUID, onBrief: (String) -> Void = { _ in }) async throws -> Answered {
        var request = try StreamRequest(model: models.answer, input: input, ink: ink)
        let briefs = ink != nil && !input.isInkOnly
        request.effort = models.answerEffort
        request.trace = pass?.leg("answer"); request.trace?.mark(.requestBuilt)
        var parser = ItemStreamParser(input: input, marginWords: reading || input.askThreadID != nil ? 60 : 150, sketches: briefs)
        request.check = { [parser, waitsInNote = input.askThreadID != nil] text in
            var trial = parser, words = false, quiet = false
            let see: (ParsedStreamEvent) -> Void = {
                switch $0 {
                case .item(.quiet): quiet = true
                case .item(let item): words = words || item.isWords
                case .sketch: words = true
                case .textPreview: break
                }
            }
            do { try trial.append(text, emit: see); try trial.finish(emit: see) }
            catch CompanionError.invalid(let why) { return why } catch { return "it is not the JSON lines asked for" }
            // Staying quiet is an answer too, but not to a question that waits in the note.
            return words || (quiet && !waitsInNote) ? nil : "it has no words to show, and the person is waiting for them"
        }
        var state = Answered()
        lastRequest = try provider.streamPreview(request)
        try step(.thinking, id: id)
        try await receive(request, id: id, byItself: reading) { text in
            var parsed: [ParsedStreamEvent] = []
            do { try parser.append(text) { parsed.append($0) } }
            catch {
                // Preserve all complete items from this very chunk before reporting malformed trailing input.
                try consume(parsed, id: id, reading: reading, state: &state, onBrief: onBrief)
                throw error
            }
            try consume(parsed, id: id, reading: reading, state: &state, onBrief: onBrief)
            return true
        }
        try alive(id)   // a cancelled stream ends without an error: its last line must not start a sketch
        var final: [ParsedStreamEvent] = []
        try parser.finish { final.append($0) }
        try consume(final, id: id, reading: reading, state: &state, onBrief: onBrief)
        return state
    }
    private func consume(_ parsed: [ParsedStreamEvent], id: UUID, reading: Bool, state: inout Answered, onBrief: (String) -> Void) throws {
        for value in parsed {
            switch value {
            case .textPreview(let preview): if preview != nil { try self.step(.writing, id: id) }; try emit(.textPreview(preview), id: id)
            case .item(let item):
                if item.isWords { try step(.writing, id: id); state.words = true }
                if !reading || state.margins < 1 {
                    try emit(.item(item), id: id)
                    if item.isMargin { state.margins += 1 }
                }
            case .sketch(let about):
                if state.brief == nil { state.brief = about; pass?.mark(.sketchBrief); try emit(.sketchBrief(about: about), id: id); onBrief(about) }
            }
        }
    }
    /// One provider request: its usage is metered (or counted as unreported), its first text timed, and each delta handed to `text`,
    /// which returns false to stop reading.
    private func receive(_ request: StreamRequest, id: UUID, byItself: Bool, _ text: (String) throws -> Bool) async throws {
        let start = Date(); var first = true, metered = false
        inFlight += 1
        defer { if !metered { inFlight -= 1; budget.record(Usage(reported: false), day: BudgetMeter.dayKey(), byItself: byItself) } }
        for try await event in provider.stream(request) {
            try alive(id)
            switch event {
            case .usage(let usage):
                if !metered { inFlight -= 1; metered = true }
                budget.record(usage, day: BudgetMeter.dayKey(), byItself: byItself); try emit(.usage(usage), id: id)
            case .text(let delta):
                // The gate's answer is not shown, so its first token is not the pass's.
                if first && !delta.isEmpty && request.purpose != .gate {
                    first = false; request.trace?.mark(.firstByte)
                    // Once per pass: a sketch after the words must not restate when the words began.
                    if !timedFirstToken { timedFirstToken = true; try emit(.firstToken(seconds: Date().timeIntervalSince(start)), id: id) }
                }
                if try !text(delta) { return }
            }
        }
    }
    /// What reaches a sketch's loop: an attempt's stream, or a deadline that passed.
    private enum InkSignal: Sendable { case event(Int, ProviderStreamEvent), ended(Int, (any Error)?), late(Int), dropped }
    /// Runs the sketch pass and returns false when there is nothing to keep, for example when the model stalled or the host
    /// dropped it. A stalled request is retried up to `inkDeadlines.attempts`, but a refused item is never asked again.
    private func draw(_ input: RequestInput, ink: InkSupport, id: UUID, confirmedBudget: Bool, byItself: Bool) async throws -> Bool {
        try alive(id)
        if sketchDropped { return false }
        if input.isInkOnly && input.clusters.isEmpty { return false }   // handwriting can be marked only through its tagged clusters
        var request = try StreamRequest(model: models.ink, input: input, purpose: .ink, ink: ink); request.effort = models.inkEffort
        guard var reader = try? ink.reader(input) else { return false }
        // A drawing nobody asked for is one request: a route that can ask again is not told what was wrong.
        if !byItself {
            request.check = { text in
                guard let trial = try? ink.reader(input) else { return nil }
                for event in trial.feed(Data(text.utf8)) + trial.finish() { if case .refused(let why) = event.kind { return why } }
                return nil
            }
        }
        request.trace = pass?.leg("ink"); request.trace?.mark(.requestBuilt)
        lastRequest = try provider.streamPreview(request)
        try step(.thinking, id: id)
        let limits = inkDeadlines ?? provider.inkDeadlines(model: models.ink) ?? InkDeadlines(), sideBySide = provider.supportsConcurrentStreams
        let (signals, signal) = AsyncStream.makeStream(of: InkSignal.self)
        var live: [Int: Task<Void, Never>] = [:], unmetered = Set<Int>(), made = 0, winner: Int?, beside = 0
        var timer: Task<Void, Never>?, armed = 0, hedging = false
        var refused = false
        let start = Date()
        wakeSketch = { signal.yield(.dropped) }
        defer {
            wakeSketch = nil
            timer?.cancel(); live.values.forEach { $0.cancel() }
            inFlight -= unmetered.count
            for _ in 0..<unmetered.count { budget.record(Usage(reported: false), day: BudgetMeter.dayKey(), byItself: byItself) }
            if made > 1 && active == id { pass?.fact("ink_retry", String(made - 1)) }
        }
        /// One more request is allowed: of this sketch's attempts, and of the budget with everything in flight counted.
        /// A drawing nobody asked for has no backup and no retry.
        func another() -> Bool {
            var meter = budget
            for _ in 0..<inFlight { meter.record(Usage(reported: false), day: BudgetMeter.dayKey()) }
            return !byItself && made < limits.attempts && (!meter.reached || confirmedBudget)
        }
        func arm(_ seconds: Double, hedge: Bool = false) {
            timer?.cancel(); armed += 1; let generation = armed; hedging = hedge
            timer = Task {
                guard (try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1e9))) != nil else { return }
                signal.yield(.late(generation))
            }
        }
        func attempt() {
            made += 1; let number = made
            unmetered.insert(number); inFlight += 1
            let stream = provider.stream(request)
            live[number] = Task {
                do { for try await event in stream { signal.yield(.event(number, event)) }; signal.yield(.ended(number, nil)) }
                catch { signal.yield(.ended(number, error)) }
            }
            if sideBySide && another() { arm(limits.hedge, hedge: true) } else { arm(limits.firstByte) }
        }
        // A side-by-side route ends an ask when its stream is dropped; `cancelStream` there would also end the answer being
        // written. A serial route is waited for, so the next ask does not collide.
        func stop() async {
            let running = Array(live.values); live = [:]
            running.forEach { $0.cancel() }
            guard !sideBySide, !running.isEmpty else { return }
            for task in running { await task.value }
            await provider.cancelStream()
        }
        attempt()
        reading: for await next in signals {
            try alive(id)
            if sketchDropped { break reading }
            switch next {
            case .dropped: break reading
            case .event(let number, .usage(let usage)):
                if unmetered.remove(number) != nil { inFlight -= 1 }
                budget.record(usage, day: BudgetMeter.dayKey(), byItself: byItself); try emit(.usage(usage), id: id)
            case .event(let number, .text(let delta)):
                guard live[number] != nil, !delta.isEmpty else { continue }
                if winner == nil {
                    winner = number; request.trace?.mark(.firstByte)
                    if number == beside { pass?.fact("ink_hedged", "1") }
                    for (other, task) in live where other != number { task.cancel(); live[other] = nil }
                    // Once per pass: a sketch after the words must not restate when the words began.
                    if !timedFirstToken { timedFirstToken = true; try emit(.firstToken(seconds: Date().timeIntervalSince(start)), id: id) }
                }
                arm(limits.stall)
                let events = reader.feed(Data(delta.utf8))
                refused = try forward(events, id: id)
                if refused { break reading }
            case .ended(let number, let error):
                guard live.removeValue(forKey: number) != nil else { continue }
                if winner == nil && !live.isEmpty { continue }   // the other request may still answer
                if let error { throw error }
                break reading
            case .late(let generation):
                guard generation == armed else { continue }
                if hedging {
                    if another() { attempt(); beside = made; try emit(.ink(item: 0, event: InkEvent(.hedging)), id: id) }
                    else { arm(limits.firstByte - limits.hedge) }
                    continue
                }
                pass?.fact("ink_stall", winner == nil ? "first_byte" : "mid")
                if another() {
                    await stop(); try alive(id)
                    if sketchDropped { break reading }
                    winner = nil
                    if let fresh = try? ink.reader(input) {
                        reader = fresh
                        try emit(.ink(item: 0, event: InkEvent(.restart)), id: id)
                        attempt(); continue
                    }
                }
                refused = try forward([InkEvent(.refused("The drawing took too long."))], id: id)
                break reading
            }
        }
        try alive(id)
        await stop(); try alive(id)
        if sketchDropped { return false }
        if !refused { refused = try forward(reader.finish(), id: id) }
        return !refused
    }
    /// Passes a reader's events on. True when the item was refused.
    private func forward(_ events: [InkEvent], id: UUID) throws -> Bool {
        for event in events {
            switch event.kind {
            case .say: try step(.writing, id: id)
            case .drawn: try step(.writing, id: id); if event.payload != nil { pass?.mark(.inkStrokes) }
            case .done: pass?.mark(.inkDone)
            case .room, .hedging, .refused, .restart: break
            }
            try emit(.ink(item: 0, event: event), id: id)
            if case .refused = event.kind { return true }
        }
        return false
    }
    /// The decision log is bookkeeping: write it behind the pass, not between the gate and the answer.
    /// It is all written before the pass reports `.finished`, so a host reading the log after that sees every line.
    private func record(_ entry: LocalLogEntry) {
        guard let log else { return }
        let previous = logWrites
        logWrites = Task.detached(priority: .utility) { await previous?.value; try? await log.append(entry) }
    }
    private func flushLog() async { let last = logWrites; logWrites = nil; await last?.value }
    private func finish(_ id: UUID, success: Bool = true) {
        guard active == id else { return }
        endTrace(success ? "finished" : "failed")
        sink?.yield(.textPreview(nil))
        if success { sink?.yield(.finished) }; sink?.finish(); sink = nil; active = nil; readingPass = false; task = nil; trigger.finish()
    }
    private func selected(_ input: RequestInput) -> String {
        let bytes = Array(input.markdown.utf8)
        if let span = input.changed ?? input.selection, span.start >= 0, span.end <= bytes.count, span.end >= span.start { return String(decoding: bytes[span.start..<span.end], as: UTF8.self) }
        return String(input.markdown.suffix(2400))
    }
}
