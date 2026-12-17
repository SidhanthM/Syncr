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
    /// An event of the pass's ink item (`item` is 0: a pass draws at most one). Stage its strokes like any item; drop them on `.refused`.
    case ink(item: Int, event: InkEvent)
    case usage(Usage)
    case gate(GateDecision, seconds: Double)
    case finished, cancelled, failed(String)
}
public actor CompanionEngine {
    private let provider: CompanionProvider; private let log: LocalDecisionLog?
    public var models: ModelSettings
    private var trigger = TriggerMachine(); private var budget: BudgetMeter
    private var task: Task<Void, Never>?; private var active: UUID?; private var cancelling = false; private var readingPass = false
    private var sink: AsyncStream<EngineOutput>.Continuation?
    private var lastStep: CompanionStep?; private var timedFirstToken = false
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
    /// The owner is typing: an ask or a pause is likely next, so get the provider's process ready now (it is cheap when already ready).
    public func activity(at time: TimeInterval) async { trigger.activity(at: time); if trigger.mode != .off { provider.warmUp(model: models.answer) }; await cancel() }
    /// A Sketch looks likely (a selection was made, the command is opening): start the ink model's process now, so the first
    /// sketch does not pay the cold start. Nothing keeps one otherwise; an unused one retires on the provider's idle rule.
    public func prepareSketch() { if trigger.mode != .off { provider.warmUp(model: models.ink) } }
    public func idleActivity(at time: TimeInterval) { trigger.idleActivity(at: time) }
    public func meter() -> BudgetMeter { budget.rollover(day: BudgetMeter.dayKey()); return budget }
    public func setLimits(tokens: Int, requests: Int) { budget.tokenLimit = max(1, tokens); budget.requestLimit = max(1, requests) }
    public func setModels(_ value: ModelSettings) async { await cancel(); models = value }
    public func cancel() async {
        guard active != nil else { return }
        active = nil; readingPass = false; cancelling = true; task?.cancel(); task = nil; endTrace("cancelled")
        sink?.yield(.textPreview(nil)); sink?.yield(.cancelled); sink?.finish(); sink = nil; trigger.finish()
        await provider.cancelStream(); cancelling = false
        if trigger.mode != .off { provider.warmUp(model: models.answer) }   // cancelling ended the child; have the next one starting before the next ask
    }
    public func shutdown() async { await cancel(); await provider.shutdown() }
    public func events(for event: EngineEvent, at time: TimeInterval, confirmedBudget: Bool = false, ink: InkSupport? = nil) throws -> AsyncStream<EngineOutput> {
        let input: RequestInput; var reading = false, sketch = false
        switch event {
        case .ask(let v), .reply(let v): input = v
        case .pause(let v): input = v; reading = true
        case .sketch(let v):
            input = v; sketch = true
            guard ink != nil else { throw CompanionError.unavailable("Sketch is not available here.") }
        }
        guard !cancelling else {
            if reading { return AsyncStream { $0.finish() } }
            throw CompanionError.unavailable("The previous pass is being cancelled.")
        }
        budget.rollover(day: BudgetMeter.dayKey()); trigger.budgetReached = budget.reached
        if reading {
            guard trigger.tick(at: time) else { return AsyncStream { $0.finish() } }
        } else { try trigger.ask(at: time, confirmedBudget: confirmedBudget) }
        let id = UUID(); active = id; readingPass = reading; lastStep = nil; timedFirstToken = false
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
                try step(.deciding, id: id)
                let start = Date(); var gateInput = input; gateInput.web = false; gateInput.pagePNG = nil; gateInput.images = []
                var request = try StreamRequest(model: models.gate, input: gateInput, purpose: .gate)
                request.trace = pass?.leg("gate"); request.trace?.mark(.requestBuilt)
                var text = ""
                lastRequest = try provider.streamPreview(request)
                try await receive(request, id: id) { delta in
                    text += delta
                    guard text.utf8.count <= 2048 else { throw CompanionError.invalid("collected stream limit") }
                    return true
                }
                let decision = try GateDecision.decode(text); let elapsed = Date().timeIntervalSince(start)
                record(LocalLogEntry(event: "gate", passage: selected(input), model: models.gate, gate: decision, seconds: elapsed))
                try emit(.gate(decision, seconds: elapsed), id: id)
                if !decision.speaks { try emit(.item(.quiet), id: id); await flushLog(); finish(id); return }
                // Budget includes the gate. Never silently run an answer beyond its limit.
                if budget.reached { throw CompanionError.budget }
                // A picture is a sketch of the changed passage; with nothing to draw it, an explanation in words.
                if decision.kind == "picture" && ink != nil { sketching = true; sketched.instruction = "" }
                let kind = decision.kind == "picture" ? "explanation" : decision.kind
                input.instruction = "Read along: add at most one margin note. Give a \(kind) about this passage. " + input.instruction
            }
            if sketching, let ink {
                if try await draw(sketched, ink: ink, id: id) { pass?.fact("ink_fallback", "0"); await flushLog(); finish(id); return }
                // No drawing: the same pass answers in words, as an explain ask would, and says nothing about it.
                pass?.fact("ink_fallback", "1")
                if budget.reached && !confirmedBudget { throw CompanionError.budget }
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
            let answered = try await answer(input, reading: reading, ink: answerInk, id: id) { about in
                guard let ink = answerInk, parallelSketch == nil else { return }
                if self.provider.supportsConcurrentStreams {
                    guard !self.budget.reached || confirmedBudget else { return }
                    var asked = original; asked.instruction = about
                    parallelSketch = Task {
                        do { return .success(try await self.draw(asked, ink: ink, id: id)) }
                        catch { return .failure(error) }
                    }
                } else {
                    self.provider.warmUp(model: self.models.ink)
                }
            }
            // Collect a parallel sketch (started when line 1 emitted the brief), or run it sequentially on serial providers.
            if let about = answered.about, let ink {
                var drew = false
                if let running = parallelSketch {
                    switch await running.value {
                    case .success(let ok): drew = ok
                    case .failure(let error):
                        if error is CancellationError { throw CancellationError() }
                        guard answered.words else { throw error }
                        try emit(.ink(item: 0, event: InkEvent(.refused("The follow-up sketch failed."))), id: id)
                        drew = false
                    }
                    pass?.fact("ink_fallback", drew ? "0" : "1")
                } else if !budget.reached || confirmedBudget {
                    var asked = original; asked.instruction = about
                    do {
                        drew = try await draw(asked, ink: ink, id: id)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Words already succeeded: a failed optional follow-up sketch drops its ink rather than failing the pass.
                        guard answered.words else { throw error }
                        try emit(.ink(item: 0, event: InkEvent(.refused("The follow-up sketch failed."))), id: id)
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
    private struct Answered { var margins = 0; var words = false; var about: String? }
    private func answer(_ input: RequestInput, reading: Bool, ink: InkSupport?, id: UUID, onBrief: (String) -> Void = { _ in }) async throws -> Answered {
        var request = try StreamRequest(model: models.answer, input: input, ink: ink)
        var briefs = ink != nil && !input.isInkOnly
        if briefs && !provider.carriesInk(request) { briefs = false; request = try StreamRequest(model: models.answer, input: input) }
        request.trace = pass?.leg("answer"); request.trace?.mark(.requestBuilt)
        var parser = ItemStreamParser(input: input, marginWords: reading || input.askThreadID != nil ? 60 : 150, sketches: briefs)
        var state = Answered()
        lastRequest = try provider.streamPreview(request)
        try step(.thinking, id: id)
        try await receive(request, id: id) { text in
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
                switch item { case .margin, .canvasMargin, .reply: try step(.writing, id: id); state.words = true; default: break }
                if !reading || state.margins < 1 {
                    try emit(.item(item), id: id)
                    if item.isMargin { state.margins += 1 }
                }
            case .sketch(let about): if state.about == nil { state.about = about; pass?.mark(.sketchBrief); onBrief(about) }
            }
        }
    }
    /// One provider request: its usage is metered (or counted as unreported), its first text timed, and each delta handed to `text`,
    /// which returns false to stop reading.
    private func receive(_ request: StreamRequest, id: UUID, _ text: (String) throws -> Bool) async throws {
        let start = Date(); var first = true, metered = false
        defer { if !metered { budget.record(Usage(reported: false), day: BudgetMeter.dayKey()) } }
        for try await event in provider.stream(request) {
            try alive(id)
            switch event {
            case .usage(let usage): budget.record(usage, day: BudgetMeter.dayKey()); metered = true; try emit(.usage(usage), id: id)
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
    /// The sketch pass: the ink model's bytes go to the host's reader and its events go out. False when there is no drawing to
    /// keep, because the route cannot draw or the item was refused: no repair and no second try, the caller answers in words.
    private func draw(_ input: RequestInput, ink: InkSupport, id: UUID) async throws -> Bool {
        if input.isInkOnly && input.clusters.isEmpty { return false }   // handwriting can be marked only through its tagged clusters
        var request = try StreamRequest(model: models.ink, input: input, purpose: .ink, ink: ink)
        guard provider.carriesInk(request), let reader = try? ink.reader(input) else { return false }
        request.trace = pass?.leg("ink"); request.trace?.mark(.requestBuilt)
        lastRequest = try provider.streamPreview(request)
        try step(.thinking, id: id)
        var refused = false, head = ""
        try await receive(request, id: id) { text in
            // The schema puts the frame first, so the item's first bytes name it. Only the four fixed words are ever traced.
            if pass != nil && head.utf8.count < 200 {
                head += text
                if let found = head.range(of: #""frame"\s*:\s*"(graph|grid|axes|canvas_anchor)""#, options: .regularExpression) {
                    pass?.fact("ink_frame", String(head[found].dropLast().split(separator: "\"").last ?? ""))
                }
            }
            refused = try forward(reader.feed(Data(text.utf8)), id: id)
            return !refused
        }
        if !refused { refused = try forward(reader.finish(), id: id) }
        // The words must not wait for, or collide with, the rest of the item. A route that runs asks side by side ends this one when
        // its stream is dropped, and `cancelStream` there would end the answer being written too.
        if refused && !provider.supportsConcurrentStreams { await provider.cancelStream(); try alive(id) }
        return !refused
    }
    /// Passes a reader's events on. True when the item was refused.
    private func forward(_ events: [InkEvent], id: UUID) throws -> Bool {
        for event in events {
            switch event.kind {
            case .skeletonReady: pass?.mark(.inkSkeleton); try step(.writing, id: id)
            case .step, .callout, .done:
                if event.payload != nil { pass?.mark(.inkStrokes) }
                if event.kind == .done { pass?.mark(.inkDone) }
            case .refused: break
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
