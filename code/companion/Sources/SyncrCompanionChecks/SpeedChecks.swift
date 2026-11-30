import Foundation
import SyncrCompanion
import SyncrReferenceInspector
import SyncrCheckKit

/// A sink that keeps the lines the engine's trace writes.
final class TraceLines: @unchecked Sendable {
    private let lock = NSLock(); private var values: [String] = []
    var sink: TraceSink { TraceSink { [self] line in lock.lock(); values.append(line); lock.unlock() } }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return values }
}
/// Passes its filter at once and holds the geometry check until told, to prove a step is shown before its check finishes.
final class HeldCheckInspector: PictureInspector, @unchecked Sendable {
    private let base = ReferencePictureInspector(); let released = DispatchSemaphore(value: 0)
    private let lock = NSLock(); private var timedOut = false, failChecks: Bool
    init(failChecks: Bool = false) { self.failChecks = failChecks }
    var checkWaitedForShow: Bool { lock.lock(); defer { lock.unlock() }; return !timedOut }
    func filter(svg: String) throws -> String { try base.filter(svg: svg) }
    func displayList(svg: String) throws -> PictureDisplayList {
        if released.wait(timeout: .now() + 3) == .timedOut { lock.lock(); timedOut = true; lock.unlock() }
        if failChecks { throw CompanionError.invalid("held check fails") }
        return try base.displayList(svg: svg)
    }
}

private func run(_ engine: CompanionEngine, _ event: EngineEvent, at time: TimeInterval = 0) async throws -> [EngineOutput] {
    var out: [EngineOutput] = []; for await v in try await engine.events(for: event, at: time) { out.append(v) }; return out
}
private func json(_ line: String) -> [String: Any] { (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:] }
private let note = "A zebra-quartz claim about the cache."
private let margin = "{\"type\":\"margin\",\"quote\":\"zebra-quartz claim\",\"kind\":\"question\",\"text\":\"Which walrus-lantern invalidates it?\"}\n"
private let input = RequestInput(markdown: note, selection: ByteSpan(start: 2, end: 20), instruction: "Explain marmalade-sonata")

private func promptWithoutPicturesChecks() async throws {
    // Pictures off: the same protocol without picture house style or examples.
    var textOnly = input; textOnly.pictures = false
    let full = try StreamRequest(model: "m", input: input), lean = try StreamRequest(model: "m", input: textOnly)
    try check(full.system.contains("Picture house style") && !full.prefix.isEmpty, "pictures on keeps the picture prompt")
    try check(!lean.system.contains("Picture house style") && !lean.system.contains("data-step") && lean.prefix.isEmpty && lean.system.contains("\"type\":\"margin\""), "pictures off drops picture style and examples, keeps the item protocol")
    try check(lean.wirePreview.utf8.count + 4000 < full.wirePreview.utf8.count, "pictures off cuts the prompt by several KB")
    try check(try JSONDecoder().decode(RequestInput.self, from: Data("{\"markdown\":\"x\"}".utf8)).pictures, "old request JSON decodes with pictures on")
    try check(try JSONDecoder().decode(RequestInput.self, from: JSONEncoder().encode(textOnly)).pictures == false, "pictures flag round-trips")
}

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
    try check(stages["ask"] == 0 && stages["done"]! >= stages["text_shown"]! && stages["text_shown"]! >= stages["answer.first_byte"]!, "trace stages are in order")
    try check(line.utf8.count < 1500 && (parsed["facts"] as? [String: String])?["outcome"] == "finished", "trace line is bounded and carries the outcome")
    for secret in ["zebra", "quartz", "walrus", "lantern", "marmalade", "sonata", "cache", "Explain"] { try check(!line.contains(secret), "trace carries no note, prompt or answer text (\(secret))") }
    let quiet = CompanionEngine(provider: RecordedStreamProvider(passes: [RecordedStreamPass(text: margin)]), models: ModelSettings(gate: "g", answer: "a"), trace: nil)
    await quiet.configure(mode: .whenAsked, unpinnedNotes: 0)
    try check(try await run(quiet, .ask(input)).contains { if case .finished = $0 { return true }; return false }, "pass without a trace sink is unchanged")
}

private func stepBeforeCheckChecks() async throws {
    let svg = "{\"type\":\"picture\",\"quote\":\"zebra-quartz claim\",\"title\":\"Flow\"}\n<svg viewBox=\"0 0 320 120\" fill=\"none\">\n<g data-step=\"1\" data-caption=\"One box.\"><rect x=\"20\" y=\"20\" width=\"80\" height=\"40\" stroke=\"var(--ink)\" stroke-width=\"1.25\"/><text x=\"30\" y=\"44\" fill=\"var(--ink)\" font-family=\"var(--font-sans)\" font-size=\"12\">Cache</text></g>\n<g data-step=\"2\" data-caption=\"A second.\"><rect x=\"160\" y=\"20\" width=\"80\" height=\"40\" stroke=\"var(--ink)\" stroke-width=\"1.25\"/><text x=\"170\" y=\"44\" fill=\"var(--ink)\" font-family=\"var(--font-sans)\" font-size=\"12\">Source</text></g>\n</svg>\n"
    for failing in [false, true] {
        let inspector = HeldCheckInspector(failChecks: failing)
        let engine = CompanionEngine(provider: RecordedStreamProvider(passes: [RecordedStreamPass(frames: [RecordedStreamFrame(.text(svg)), RecordedStreamFrame(.usage(Usage(input: 1, output: 1)))]), RecordedStreamPass(text: "")]), models: ModelSettings(gate: "g", answer: "a"), inspector: inspector, trace: nil)
        await engine.configure(mode: .whenAsked, unpinnedNotes: 0)
        var seen: [String] = []
        for await v in try await engine.events(for: .ask(input), at: 0) {
            switch v {
            case .pictureStep(_, _, let n): seen.append("step\(n)"); inspector.released.signal(); inspector.released.signal()
            case .pictureReplace(_, nil, _): seen.append("withdrawn")
            default: break
            }
        }
        try check(inspector.checkWaitedForShow, "the first step reaches the host before its geometry check completes")
        try check(seen.first == "step1", "first picture step is shown (\(failing))")
        if failing { let w = seen.firstIndex(of: "withdrawn"); try check(w != nil && w! > 0 && !seen[w!...].contains { $0.hasPrefix("step") }, "a step whose check fails is taken back, and nothing is shown after") }
    }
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

let speedSuite: [AsyncCheck] = [
    AsyncCheck("speed.prompt-without-pictures") { try await promptWithoutPicturesChecks() },
    AsyncCheck("speed.trace") { try await traceChecks() },
    // A step is shown before its geometry check ends; a failing check takes it back.
    AsyncCheck("speed.step-before-check") { try await stepBeforeCheckChecks() },
    AsyncCheck("speed.warm-process") { try await withTempFolder { try await warmProcessChecks(tmp: $0) } },
]
