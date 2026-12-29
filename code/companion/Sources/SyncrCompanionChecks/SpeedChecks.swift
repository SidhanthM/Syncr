import Foundation
import SyncrCompanion
import SyncrCheckKit

/// A sink that keeps the lines the engine's trace writes.
final class TraceLines: @unchecked Sendable {
    private let lock = NSLock(); private var values: [String] = []
    var sink: TraceSink { TraceSink { [self] line in lock.lock(); values.append(line); lock.unlock() } }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return values }
}
private func run(_ engine: CompanionEngine, _ event: EngineEvent, at time: TimeInterval = 0) async throws -> [EngineOutput] {
    var out: [EngineOutput] = []; for await v in try await engine.events(for: event, at: time) { out.append(v) }; return out
}
private func json(_ line: String) -> [String: Any] { (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:] }
private let note = "A zebra-quartz claim about the cache."
private let margin = "{\"type\":\"margin\",\"quote\":\"zebra-quartz claim\",\"kind\":\"question\",\"text\":\"Which walrus-lantern invalidates it?\"}\n"
private let input = RequestInput(markdown: note, selection: ByteSpan(start: 2, end: 20), instruction: "Explain marmalade-sonata")

private func traceChecks() async throws {
    // The trace: opt-in, fixed stages, numbers only.
    let lines = TraceLines()
    let traced = CompanionEngine(provider: RecordedStreamProvider(passes: [RecordedStreamPass(text: margin)]), models: ModelSettings(gate: "g", answer: "a"), trace: lines.sink)
    await traced.configure(mode: .whenAsked, unpinnedNotes: 0)
    let output = try await run(traced, .ask(input))
    try check(output.contains { if case .finished = $0 { return true }; return false }, "traced pass finishes")
    try check(lines.lines.count == 1, "one trace line per pass")
    let line = lines.lines[0], parsed = json(line), stages = parsed["ms"] as? [String: Double] ?? [:]
    try check(["ask", "started", "answer.request_built", "answer.first_byte", "text_shown", "done"].allSatisfy { stages[$0] != nil }, "trace has the engine stages")
    // Not `ask == 0`: a machine that stalls for 0.05 ms before the first mark rounds it to 0.1.
    let order = ["ask", "started", "answer.request_built", "answer.first_byte", "text_shown", "done"].map { stages[$0]! }
    try check(order == order.sorted(), "trace stages are in order")
    try check(line.utf8.count < 1500 && (parsed["facts"] as? [String: String])?["outcome"] == "finished", "trace line is bounded and carries the outcome")
    for secret in ["zebra", "quartz", "walrus", "lantern", "marmalade", "sonata", "cache", "Explain"] { try check(!line.contains(secret), "trace carries no note, prompt or answer text (\(secret))") }
    let quiet = CompanionEngine(provider: RecordedStreamProvider(passes: [RecordedStreamPass(text: margin)]), models: ModelSettings(gate: "g", answer: "a"), trace: nil)
    await quiet.configure(mode: .whenAsked, unpinnedNotes: 0)
    try check(try await run(quiet, .ask(input)).contains { if case .finished = $0 { return true }; return false }, "pass without a trace sink is unchanged")
}

private func warmProcessChecks() async throws {
    // The helper process is started before the ask: typing warms it, and cancelling leaves it up.
    let pi = RequestInput(markdown: "cache", changed: ByteSpan(start: 0, end: 5), instruction: "Explain cache")
    func engine(_ trace: TraceLines) -> CompanionEngine {
        let store = PiAIMemoryStore(["faux": "{\"type\":\"api_key\",\"key\":\"k\"}"])
        return CompanionEngine(provider: PiAIProvider(helper: PiAIHelper(store: store, arguments: ["--faux"])), models: ModelSettings(gate: "faux/faux-large", answer: "faux/faux-large"), trace: trace.sink)
    }
    func cold(_ trace: TraceLines) -> String? { ((json(trace.lines.last ?? "")["facts"]) as? [String: String])?["answer.cold"] }
    let t2 = TraceLines(), coldEngine = engine(t2)
    _ = try await run(coldEngine, .ask(pi)); try check(cold(t2) == "1", "first ask with no typing starts the provider process"); await coldEngine.shutdown()
    let t3 = TraceLines(), warmed = engine(t3)
    await warmed.configure(mode: .whenAsked, unpinnedNotes: 0); await warmed.activity(at: 0)
    try await Task.sleep(nanoseconds: 3_000_000_000)
    _ = try await run(warmed, .ask(pi), at: 1); try check(cold(t3) == "0", "typing warms the provider process before the ask")
    var slow = pi; slow.instruction = "faux:slow"
    let slowStream = try await warmed.events(for: .ask(slow), at: 2); let slowReader = Task { for await _ in slowStream {} }
    try await Task.sleep(nanoseconds: 150_000_000); await warmed.cancel(); await slowReader.value
    _ = try await run(warmed, .ask(pi), at: 30); try check(cold(t3) == "0", "a cancelled pass leaves a warm process for the next ask")
    await warmed.shutdown()
}

/// Each job is told how hard to think, and a model that lacks the level gets the nearest it has.
private func effortChecks() async throws {
    let provider = EffortProvider()
    let models = ModelSettings(gate: "g", answer: "a", ink: "i", gateEffort: "minimal", answerEffort: "high", inkEffort: "max")
    let engine = CompanionEngine(provider: provider, models: models)
    await engine.configure(mode: .thinksWithYou, unpinnedNotes: 0); await engine.activity(at: 0)
    _ = try await run(engine, .ask(input))
    for await _ in try await engine.events(for: .sketch(RequestInput(markdown: note, selection: ByteSpan(start: 2, end: 20))), at: 40, ink: fakeInk()) {}
    await engine.activity(at: 80)
    _ = try await run(engine, .pause(RequestInput(markdown: note, changed: ByteSpan(start: 0, end: 7))), at: 90)
    try check(Set(provider.asked) == ["a high", "i max", "g minimal"], "each job's own effort: \(provider.asked)")
    let kept = try JSONDecoder().decode(ModelSettings.self, from: JSONEncoder().encode(models))
    try check(kept == models, "the efforts survive coding")
    let model = ProviderModel(id: "m", name: "", levels: ["low", "medium", "high"])
    try check(["off", "low", "medium", "max"].map { model.level(for: $0) } == ["low", "low", "medium", "high"] && ProviderModel(id: "n", name: "").level(for: "low") == nil, "the nearest level a model has")
}
private final class EffortProvider: CompanionProvider, @unchecked Sendable {
    private let lock = NSLock(); private var seen: [String] = []
    var asked: [String] { lock.withLock { seen } }
    func signInState() async -> String { "Signed in" }
    func models() async throws -> [ProviderModel] { [] }
    func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        lock.withLock { seen.append("\(request.model) \(request.effort)") }
        return AsyncThrowingStream {
            $0.yield(.text(request.purpose == .gate ? #"{"decision":"quiet","reason":"nothing","kind":"question"}"# : "{\"type\":\"quiet\"}\n")); $0.finish()
        }
    }
}

let speedSuite: [AsyncCheck] = [
    AsyncCheck("speed.trace") { try await traceChecks() },
    AsyncCheck("speed.warm-process") { try await warmProcessChecks() },
    AsyncCheck("speed.effort") { try await effortChecks() },
]
