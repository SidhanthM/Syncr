import Foundation

public enum EngineEvent: Sendable { case ask(RequestInput), reply(RequestInput), pause(RequestInput) }
/// The named stage a pass is in. Reported through `EngineOutput.step`, at each change only.
public enum CompanionStep: String, Sendable, Equatable { case deciding, thinking, writing }
public enum EngineOutput: Sendable {
    case step(CompanionStep)
    case firstToken(seconds: Double)
    case textPreview(StreamTextPreview?)
    case item(StreamItem)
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
    private var lastStep: CompanionStep?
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
    public func events(for event: EngineEvent, at time: TimeInterval, confirmedBudget: Bool = false) throws -> AsyncStream<EngineOutput> {
        let input: RequestInput; let reading: Bool
        switch event { case .ask(let v), .reply(let v): input = v; reading = false; case .pause(let v): input = v; reading = true }
        guard !cancelling else {
            if reading { return AsyncStream { $0.finish() } }
            throw CompanionError.unavailable("The previous pass is being cancelled.")
        }
        budget.rollover(day: BudgetMeter.dayKey()); trigger.budgetReached = budget.reached
        if reading {
            guard trigger.tick(at: time) else { return AsyncStream { $0.finish() } }
        } else { try trigger.ask(at: time, confirmedBudget: confirmedBudget) }
        let id = UUID(); active = id; readingPass = reading; lastStep = nil
        pass = traceSink == nil ? nil : PassTrace(purpose: reading ? "read" : "ask"); pass?.mark(.ask)
        return AsyncStream { continuation in
            sink = continuation
            continuation.onTermination = { [weak self] reason in if case .cancelled = reason { Task { await self?.cancelIfActive(id) } } }
            task = Task { await self.run(id: id, input: input, reading: reading) }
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
    private func run(id: UUID, input original: RequestInput, reading: Bool) async {
        do {
            var input = original; pass?.mark(.started)
            if reading {
                try step(.deciding, id: id)
                let start = Date(); var gateInput = input; gateInput.web = false; gateInput.pagePNG = nil; gateInput.images = []
                var request = try StreamRequest(model: models.gate, input: gateInput, purpose: .gate)
                request.trace = pass?.leg("gate"); request.trace?.mark(.requestBuilt)
                let text = try await collect(request, id: id, limit: 2048)
                let decision = try GateDecision.decode(text); let elapsed = Date().timeIntervalSince(start)
                record(LocalLogEntry(event: "gate", passage: selected(input), model: models.gate, gate: decision, seconds: elapsed))
                try emit(.gate(decision, seconds: elapsed), id: id)
                if !decision.speaks { try emit(.item(.quiet), id: id); await flushLog(); finish(id); return }
                // Budget includes the gate. Never silently run an answer beyond its limit.
                if budget.reached { throw CompanionError.budget }
                // The gate may still ask for a picture; there is none to give until ink, so it is explained in words.
                let kind = decision.kind == "picture" ? "explanation" : decision.kind
                input.instruction = "Read along: add at most one margin note. Give a \(kind) about this passage. " + input.instruction
            } else if let thread = input.askThreadID {
                input.instruction = "Asked directly in thread \(thread): answer with reply items whose threadID is \"\(thread)\", not margin items. At most about 400 words in all: short paragraphs, lists, inline code and fenced code blocks with a language tag; split a longer walkthrough into several reply items in order. Margin items only for brief side notes of at most 60 words. " + input.instruction
            } else {
                input.instruction = "Asked directly: answer in margin items of at most 150 words each, kind explanation; split a longer walkthrough into several in order. " + input.instruction
            }
            var request = try StreamRequest(model: models.answer, input: input)
            request.trace = pass?.leg("answer"); request.trace?.mark(.requestBuilt)
            var parser = ItemStreamParser(input: input, marginWords: reading || input.askThreadID != nil ? 60 : 150); var marginCount = 0
            let start = Date(); var first = true; var metered = false
            lastRequest = try provider.streamPreview(request)
            try step(.thinking, id: id)
            do {
                for try await event in provider.stream(request) {
                    try alive(id)
                    switch event {
                    case .usage(let usage): budget.record(usage, day: BudgetMeter.dayKey()); metered = true; try emit(.usage(usage), id: id)
                    case .text(let text):
                        if first && !text.isEmpty { first = false; request.trace?.mark(.firstByte); try emit(.firstToken(seconds: Date().timeIntervalSince(start)), id: id) }
                        var parsed: [ParsedStreamEvent] = []
                        do { try parser.append(text) { parsed.append($0) } }
                        catch {
                            // Preserve all complete items from this very chunk before reporting malformed trailing input.
                            try consume(parsed, id: id, reading: reading, marginCount: &marginCount)
                            throw error
                        }
                        try consume(parsed, id: id, reading: reading, marginCount: &marginCount)
                    }
                }
                var final: [ParsedStreamEvent] = []
                try parser.finish { final.append($0) }
                try consume(final, id: id, reading: reading, marginCount: &marginCount)
            } catch {
                if !metered { budget.record(Usage(reported: false), day: BudgetMeter.dayKey()) }
                throw error
            }
            if !metered { budget.record(Usage(reported: false), day: BudgetMeter.dayKey()) }
            await flushLog(); finish(id)
        } catch is CancellationError {
            if active == id { await cancel() }
        } catch {
            await flushLog()
            guard active == id else { return }
            sink?.yield(.failed(String(describing: error))); finish(id, success: false)
        }
    }
    private func consume(_ parsed: [ParsedStreamEvent], id: UUID, reading: Bool, marginCount: inout Int) throws {
        for value in parsed {
            switch value {
            case .textPreview(let preview): if preview != nil { try self.step(.writing, id: id) }; try emit(.textPreview(preview), id: id)
            case .item(let item):
                switch item { case .margin, .canvasMargin, .reply: try step(.writing, id: id); default: break }
                if !reading || marginCount < 1 {
                    try emit(.item(item), id: id)
                    if item.isMargin { marginCount += 1 }
                }
            }
        }
    }
    private func collect(_ request: StreamRequest, id: UUID, limit: Int = 262144) async throws -> String {
        lastRequest = try provider.streamPreview(request); var text = ""; var metered = false
        do {
            for try await event in provider.stream(request) {
                try alive(id)
                switch event {
                case .text(let delta): text += delta; guard text.utf8.count <= limit else { throw CompanionError.invalid("collected stream limit") }
                case .usage(let usage): budget.record(usage, day: BudgetMeter.dayKey()); metered = true; try emit(.usage(usage), id: id)
                }
            }
        } catch { if !metered { budget.record(Usage(reported: false), day: BudgetMeter.dayKey()) }; throw error }
        if !metered { budget.record(Usage(reported: false), day: BudgetMeter.dayKey()) }; return text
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
