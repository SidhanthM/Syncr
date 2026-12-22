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

private func warmProcessChecks(tmp: URL) async throws {
    // The provider process is started before the ask: typing warms it, and cancelling leaves the next one starting.
    let script = tmp.appendingPathComponent("pi-speed.py")
    try FileManager.default.copyItem(at: Bundle.module.url(forResource: "pi-stream", withExtension: "py", subdirectory: "Fixtures")!, to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let pi = RequestInput(markdown: "cache", changed: ByteSpan(start: 0, end: 5), instruction: "Explain cache")
    func cold(_ trace: TraceLines) -> String? { ((json(trace.lines.last ?? "")["facts"]) as? [String: String])?["answer.cold"] }
    let t2 = TraceLines()
    let coldEngine = CompanionEngine(provider: CodexProvider(executable: script.path), models: ModelSettings(gate: "g", answer: "a"), trace: t2.sink)
    _ = try await run(coldEngine, .ask(pi)); try check(cold(t2) == "1", "first ask with no typing starts the provider process"); await coldEngine.shutdown()
    let t3 = TraceLines()
    let warmed = CompanionEngine(provider: CodexProvider(executable: script.path), models: ModelSettings(gate: "g", answer: "a"), trace: t3.sink)
    await warmed.configure(mode: .whenAsked, unpinnedNotes: 0); await warmed.activity(at: 0)
    try await Task.sleep(nanoseconds: 400_000_000)
    _ = try await run(warmed, .ask(pi), at: 1); try check(cold(t3) == "0", "typing warms the provider process before the ask")
    try await Task.sleep(nanoseconds: 300_000_000)
    var slow = pi; slow.instruction = "SIMULATE_SLOW"
    let slowStream = try await warmed.events(for: .ask(slow), at: 2); let slowReader = Task { for await _ in slowStream {} }
    try await Task.sleep(nanoseconds: 150_000_000); await warmed.activity(at: 3); await slowReader.value   // typing cancels it
    try await Task.sleep(nanoseconds: 600_000_000)
    _ = try await run(warmed, .ask(pi), at: 30); try check(cold(t3) == "0", "a cancelled pass leaves a warm process for the next ask")
    await warmed.shutdown()
}

/// pi puts its thinking level back to the default on `set_model`, so on every path the level must follow the model's reply.
private func thinkingOrderChecks(tmp: URL) async throws {
    let script = tmp.appendingPathComponent("pi-order.py")
    try FileManager.default.copyItem(at: Bundle.module.url(forResource: "pi-stream", withExtension: "py", subdirectory: "Fixtures")!, to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let request = RequestInput(markdown: "cache", instruction: "Explain cache")
    let wire = TraceLines()
    func pass(_ provider: CodexProvider, _ model: String) async throws {
        for try await _ in provider.stream(try StreamRequest(model: model, input: request)) {}
        try await Task.sleep(nanoseconds: 400_000_000)   // the reset that follows a pass
    }
    let cold = CodexProvider(executable: script.path, trace: wire.sink.write)
    try await pass(cold, "a"); try await pass(cold, "b"); await cold.shutdown()
    let warmed = CodexProvider(executable: script.path, trace: wire.sink.write)
    warmed.warmUp(model: "a"); try await Task.sleep(nanoseconds: 400_000_000)
    try await pass(warmed, "a"); await warmed.shutdown()
    // ">" a command written, "<" pi's reply to it.
    let tokens = wire.lines.compactMap { line -> String? in
        let record = json(line)
        if record["direction"] as? String == "stdin" { return ">" + (record["type"] as? String ?? "") }
        return (record["command"] as? String).map { "<" + $0 }
    }
    let asks = tokens.split(separator: ">prompt", omittingEmptySubsequences: false).map(Array.init)
    func sent(_ ask: [String]) -> [String] { ask.filter { $0.hasPrefix(">") }.map { String($0.dropFirst()) } }
    let setup = ["set_auto_retry", "set_auto_compaction", "set_thinking_level"], switchModel = ["set_model", "set_thinking_level"]
    try check(asks.count >= 4, "three prompts were sent")
    try check(sent(asks[0]) == ["set_model"] + setup, "cold start order \(sent(asks[0]))")
    try check(sent(asks[1]) == ["new_session"] + setup + switchModel, "after a reset, with a new model \(sent(asks[1]))")
    // asks[2] also holds the reset that followed the second pass, before the second provider started.
    try check(Array(sent(asks[2]).suffix(5)) == setup + switchModel, "warm ask order \(sent(asks[2]))")
    for ask in asks.prefix(3) {
        guard let model = ask.lastIndex(of: ">set_model"), let reply = ask[model...].firstIndex(of: "<set_model") else { throw CheckFailure("set_model without a reply") }
        try check(!ask[(model + 1)..<reply].contains { $0.hasPrefix(">") } && ask[reply...].contains(">set_thinking_level"), "the level waits for the model's reply: \(ask)")
    }
}

let speedSuite: [AsyncCheck] = [
    AsyncCheck("speed.trace") { try await traceChecks() },
    AsyncCheck("speed.warm-process") { try await withTempFolder { try await warmProcessChecks(tmp: $0) } },
    AsyncCheck("speed.thinking-order") { try await withTempFolder { try await thinkingOrderChecks(tmp: $0) } },
]
