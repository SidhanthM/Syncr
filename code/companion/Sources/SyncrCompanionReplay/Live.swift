import Foundation
import SyncrCompanion
import SyncrJudgment

/// Real provider, real engine, the same trace. Each ask is one live model call: at most 20 per run, each appended to the ledger
/// before it is made. Prints per-ask first text plus the engine's own stage times (from the trace),
/// then p50 and max. Without a signed-in pi it stops before any call.
func liveRun(_ options: Options, _ fixtures: Fixtures) async -> Never {
    func stop(_ message: String, _ code: Int32) -> Never { print(message); exit(code) }
    guard (1...20).contains(options.live), let ledger = options.ledger else { stop("--live needs 1...20 and --ledger <live-calls.jsonl>", 2) }
    let provider = CodexProvider()
    let state = await provider.signInState()
    guard state == "Signed in with Codex (pi)" else { stop("not signed in (\(state)); no call made. Run `pi auth login openai-codex`.", 3) }
    guard let model = CodexProvider.newestSol((try? await provider.models()) ?? []) else { stop("pi offers no Sol model; no call made.", 3) }
    let scenario = fixtures.scenarios.first { $0.name == "ask-text" }!
    let trace = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-live-trace-" + UUID().uuidString + ".jsonl")
    defer { try? FileManager.default.removeItem(at: trace) }
    var texts: [Double] = [], engines: [Double] = []
    var clock = 0.0
    // One engine for the run, as in the app: the first ask may be cold; typing before each ask warms the next.
    let engine = CompanionEngine(provider: provider, models: ModelSettings(gate: model, answer: model), trace: .file(trace))
    await engine.configure(mode: .whenAsked, unpinnedNotes: 0)
    for n in 1...options.live {
        await engine.activity(at: clock)
        try? await Task.sleep(nanoseconds: UInt64(max(options.gaps.last ?? 2, 0) * 1e9))
        do { try appendLedger(ledger, model: model, purpose: "speed \(scenario.name) \(n)/\(options.live)") }
        catch { stop("cannot write the ledger; no further call made.", 2) }
        let input = RequestInput(tell: scenario.tell, markdown: scenario.markdown, selection: nil, instruction: "Asked directly: explain.")
        clock += 40
        let start = Date(); var text: Double?
        do {
            for await out in try await engine.events(for: .ask(input), at: clock) {
                switch out {
                case .textPreview(let p?) where !p.text.isEmpty: if text == nil { text = Date().timeIntervalSince(start) }
                case .item(.margin), .item(.reply): if text == nil { text = Date().timeIntervalSince(start) }
                case .failed(let m): print("  ask \(n) failed: \(m)")
                default: break
                }
            }
        } catch { print("  ask \(n) not started: \(error)") }
        try? await Task.sleep(nanoseconds: 100_000_000)
        var engineSide = "-"
        if let line = ((try? String(contentsOf: trace)) ?? "").split(separator: "\n").last, let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let ms = o["ms"] as? [String: Double] {
            let sent = ms["answer.prompt_sent"] ?? 0, firstText = ms["answer.first_text"], shown = ms["text_shown"]
            engineSide = String(format: "before-prompt %.0f ms, first-delta-to-shown %.0f ms, provider %.0f ms", sent, (shown ?? 0) - (firstText ?? 0), (firstText ?? sent) - sent)
            engines.append(sent / 1000)
        }
        print(String(format: "ask %2d  text %@   %@", n, text.map { String(format: "%.0f ms", $0 * 1000) } ?? "-", engineSide))
        if let text { texts.append(text) }
    }
    func line(_ v: [Double]) -> String { v.isEmpty ? "-" : String(format: "p50 %.0f ms, max %.0f ms (n=%d)", median(v)! * 1000, v.max()! * 1000, v.count) }
    print("first text: \(line(texts))\nengine before prompt: \(line(engines))")
    await engine.shutdown()
    exit(0)
}

func appendLedger(_ path: String, model: String, purpose: String) throws {
    let url = URL(fileURLWithPath: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    var data = try JSONSerialization.data(withJSONObject: ["time": ISO8601DateFormatter().string(from: Date()), "agent": "companion-speed", "model": model, "purpose": purpose], options: [.sortedKeys])
    data.append(10)
    guard FileManager.default.fileExists(atPath: path) else { return try data.write(to: url) }
    let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }
    try handle.seekToEnd(); try handle.write(contentsOf: data)
}

/// The latency sheet: the authored ask and explain cases through the engine, worded as the Mac words an ask, one at a time. With
/// `--reader`, the draw cases too, as Sketch, and the asks may end with a brief for a drawing. Every provider request is written to the ledger before it is
/// made, and the ledger's lines never pass --max-calls. The trace is kept.
func asksRun(_ options: Options, executable: String) async -> Never {
    func stop(_ message: String, _ code: Int32) -> Never { print(message); exit(code) }
    guard let ledger = options.ledger, options.maxCalls > 0, let tracePath = ProcessInfo.processInfo.environment["SYNCR_COMPANION_TRACE"], !tracePath.isEmpty
    else { stop("--asks needs --ledger <file>, --max-calls N and SYNCR_COMPANION_TRACE=<file>", 2) }
    func lines(_ path: String) -> [Substring] { ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n") }
    let agy = options.route == "antigravity", piAI = options.route == "pi-ai", tool = agy ? "agy" : piAI ? "pi-ai" : "pi"
    guard piAI || FileManager.default.isExecutableFile(atPath: executable) else { stop("\(tool) not found; no call made.", 3) }
    // pi-ai reads the sign-ins the Mac app stored (macOS asks before letting this tool read them). Faked, it is pi-ai's own fake provider.
    let provider: any CompanionProvider = agy ? AntigravityProvider(executable: executable) : !piAI ? CodexProvider(executable: executable)
        : !options.fake ? PiAIProvider() : PiAIProvider(helper: PiAIHelper(store: PiAIMemoryStore(["faux": "{\"type\":\"api_key\",\"key\":\"fake\"}"]), arguments: ["--faux"]))
    let state = await provider.signInState()
    guard piAI ? state.hasPrefix("Signed in with pi-ai") : state == (agy ? "Signed in with Antigravity" : "Signed in with Codex (pi)") else { stop("not signed in (\(state)); no call made.", 3) }
    let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Judgment")
    let known = options.reader == nil ? ["ask", "explain"] : ["ask", "explain", "draw"], picked = options.only?.split(separator: ",").map(String.init)
    // The plot, table and sequence cases are sketch-only, so they sit apart from the judgment set and its recorded answers.
    let frames = (try? JSONDecoder().decode([JudgmentCase].self, from: Data(contentsOf: folder.appendingPathComponent("frames/frames.json")))) ?? []
    guard var models = try? ModelSettings.defaults(from: await provider.models()), let cases = try? (JudgmentCase.load(folder: folder) + frames).filter({ c in known.contains(c.expected) && (picked.map { $0.contains(c.expected) || $0.contains(c.id) } ?? true) }), !cases.isEmpty
    else { stop("no models or no cases; no call made.", 3) }
    let kinds = known.filter { kind in cases.contains { $0.expected == kind } }
    if let model = options.model { models.answer = model }
    if let model = options.inkModel { models.ink = model }
    let seen = InkSeen()
    var ink: InkSupport?
    if let reader = options.reader {
        guard let prompt = try? await CodexProvider.command(reader, ["--prompt"], timeout: 30), let schema = try? await CodexProvider.command(reader, ["--schema"], timeout: 30)
        else { stop("the reader gave no prompt or schema; no call made.", 3) }
        ink = InkSupport(prompt: prompt, schema: schema) { _ in try ProcessReader(reader, seen) }
    }
    let ledgered = Ledgered(inner: provider, ledger: ledger, maxCalls: options.maxCalls, inkOnly: options.inkOnly)
    let engine = CompanionEngine(provider: ledgered, models: models)
    await engine.configure(mode: .whenAsked, unpinnedNotes: 0)
    var rows: [(kind: String, ok: Bool, ms: [String: Double], facts: [String: String], usage: Usage?)] = []
    var clock = 0.0
    for c in cases {
        guard lines(ledger).count < options.maxCalls else { print("ledger holds \(options.maxCalls) calls; stopping before \(c.id)."); break }
        let sketch = c.expected == "draw" && !options.asAsk
        await engine.activity(at: clock)
        if sketch { await engine.prepareSketch() }   // as the app does when a sketch looks likely
        try? await Task.sleep(nanoseconds: UInt64(max(options.gaps.last ?? 2, 0) * 1e9))
        let input = RequestInput(tell: c.tell, markdown: c.markdown, selection: PassageFinder.find(c.passage, in: c.markdown), instruction: sketch ? "" : "Respond to the selected passage with one margin note.")
        let before = lines(tracePath).count
        var failure: String?, usage: Usage?, words: [String] = []
        seen.start()
        clock += 40
        do {
            for await output in try await engine.events(for: sketch ? .sketch(input) : .ask(input), at: clock, confirmedBudget: true, ink: ink) {
                if case .failed(let message) = output { failure = message }
                if case .usage(let value) = output, usage == nil { usage = value }   // the first request's: the answer's, before any sketch
                if case .item(.margin(_, _, let text)) = output { words.append(text) }
            }
        }
        catch { failure = String(describing: error) }
        let traced = lines(tracePath)
        let object = traced.count > before ? (try? JSONSerialization.jsonObject(with: Data(traced.last!.utf8))) as? [String: Any] : nil
        let ms = object?["ms"] as? [String: Double] ?? [:], facts = object?["facts"] as? [String: String] ?? [:]
        rows.append((c.expected, failure == nil, ms, facts, usage))
        print("\(c.id) \(c.expected): \(failure ?? "ok")")
        if ink != nil {
            func at(_ key: String) -> String { ms[key].map { String(format: "%.0f", $0) } ?? "-" }
            print("  model \(sketch ? models.ink : models.answer); ms: ink first text \(at("ink.first_text")), skeleton \(at("ink_skeleton")), strokes \(at("ink_strokes")), item done \(at("ink_done")), frame \(facts["ink_frame"] ?? "-"), words shown \(at("text_shown")), brief \(at("sketch_brief")), pass \(at("done")); input tokens \(usage?.input ?? -1), answer prompt bytes \(facts["answer.promptBytes"] ?? "-")")
            for item in seen.items() { print("  item (\(item.verdict)): \(item.text)") }
            if !words.isEmpty { print("  words: \(words.joined(separator: " / "))") }
        }
        if failure != nil && ms["answer.first_text"] == nil && ms["ink.first_text"] == nil { print("no text came back (sign-in or provider); stopping."); break }
    }
    await engine.shutdown()
    func cell(_ values: [Double]) -> String {
        guard !values.isEmpty else { return "-" }
        let v = values.sorted(), middle = (v[(v.count - 1) / 2] + v[v.count / 2]) / 2
        return String(format: "%.0f (%.0f–%.0f) n=%d", middle, v[0], v[v.count - 1], v.count)
    }
    let levels = Dictionary(grouping: rows, by: { $0.facts["answer.thinking"] ?? $0.facts["ink.thinking"] ?? "unknown" }).map { "\($0.key) on \($0.value.count)" }.sorted().joined(separator: ", ")
    let asked = piAI ? "low for words, the lowest for ink" : agy ? AntigravityProvider.effort : ProcessInfo.processInfo.environment["SYNCR_CODEX_THINKING"] ?? "low (default)"
    print("\nanswer model \(models.answer), ink model \(models.ink); thinking requested \(asked); \(tool) reports in effect: \(levels)")
    print("ms since ask, median (range). Successful passes only. \(lines(ledger).count) calls in the ledger. Trace kept at \(tracePath)\n")
    print("| Kind | ok/run | cold/warm | first token | first text | skeleton | item done | done | prompt bytes | input tokens | cached tokens |\n|---|---|---|---|---|---|---|---|---|---|---|")
    for kind in kinds {
        let all = rows.filter { $0.kind == kind }, ok = all.filter(\.ok), leg = kind == "draw" ? "ink." : "answer."
        func stage(_ name: String) -> String { cell(ok.compactMap { $0.ms[name] }) }
        let cold = ok.filter { $0.facts[leg + "cold"] == "1" }.count
        print("| \(kind) | \(ok.count)/\(all.count) | \(cold)/\(ok.count - cold) | \(stage(leg + "first_text")) | \(stage("text_shown")) | \(stage("ink_skeleton")) | \(stage("ink_done")) | \(stage("done")) | \(cell(ok.compactMap { $0.facts[leg + "promptBytes"].flatMap(Double.init) })) | \(cell(ok.compactMap { $0.usage.map { Double($0.input) } })) | \(cell(ok.compactMap { $0.usage.map { Double($0.cacheRead) } })) |")
    }
    exit(rows.count == cases.count && rows.allSatisfy(\.ok) ? 0 : 1)
}

/// Counts every provider request against the ledger before it is made. `inkOnly` also stops the words that follow a refused
/// sketch, to spend a capped run on items.
final class Ledgered: CompanionProvider, @unchecked Sendable {
    private let inner: any CompanionProvider; private let ledger: String; private let maxCalls: Int; private let inkOnly: Bool
    private let lock = NSLock(); private var sketching = false
    init(inner: any CompanionProvider, ledger: String, maxCalls: Int, inkOnly: Bool) { self.inner = inner; self.ledger = ledger; self.maxCalls = maxCalls; self.inkOnly = inkOnly }
    func signInState() async -> String { await inner.signInState() }
    func models() async throws -> [ProviderModel] { try await inner.models() }
    func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        func refuse(_ why: String) -> AsyncThrowingStream<ProviderStreamEvent, Error> { AsyncThrowingStream { $0.finish(throwing: CompanionError.unavailable(why)) } }
        let wasSketching = lock.withLock { let was = sketching; sketching = request.purpose == .ink; return was }
        if inkOnly && wasSketching && request.purpose == .answer { return refuse("words wanted; not asked for (--ink-only)") }
        if request.purpose == .ink && !request.input.instruction.isEmpty { print("  brief: \(request.input.instruction)") }
        let made = ((try? String(contentsOfFile: ledger, encoding: .utf8)) ?? "").split(separator: "\n").count
        guard made < maxCalls else { return refuse("the ledger is full; no call made") }
        do { try appendLedger(ledger, model: request.model, purpose: "asks/\(request.purpose)") } catch { return refuse("cannot write the ledger; no call made") }
        return inner.stream(request)
    }
    func streamPreview(_ request: StreamRequest) throws -> String { try inner.streamPreview(request) }
    func cancelStream() async { await inner.cancelStream() }
    func warmUp(model: String) { inner.warmUp(model: model) }
    func shutdown() async { await inner.shutdown() }
    func carriesInk(_ request: StreamRequest) -> Bool { inner.carriesInk(request) }
}

/// The items one pass's readers were fed, and how each ended. Only authored cases are ever run, so they are printed.
final class InkSeen: @unchecked Sendable {
    private let lock = NSLock(); private var all: [(bytes: Data, verdict: String)] = []
    func start() { lock.withLock { all = [] } }
    func open() -> Int { lock.withLock { all.append((Data(), "unfinished")); return all.count - 1 } }
    func feed(_ index: Int, _ bytes: Data) { lock.withLock { if all.indices.contains(index) { all[index].bytes.append(bytes) } } }
    func verdict(_ index: Int, _ value: String) { lock.withLock { if all.indices.contains(index) { all[index].verdict = value } } }
    func items() -> [(text: String, verdict: String)] { lock.withLock { all.map { (String(decoding: $0.bytes, as: UTF8.self), $0.verdict) } } }
}

/// The core's reader, run as `ink_read` (see `code/core/examples/ink_read.rs`). The payload is the number of strokes.
final class ProcessReader: InkReader, @unchecked Sendable {
    private let process = Process(), input = Pipe(), output = Pipe()
    private var pending = Data(), strokes = 0
    private let seen: InkSeen, index: Int
    init(_ executable: String, _ seen: InkSeen) throws {
        process.executableURL = URL(fileURLWithPath: executable); process.standardInput = input; process.standardOutput = output
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        self.seen = seen; index = seen.open()
    }
    // Closing its input ends the reader. No `waitUntilExit`: off the thread that started the process it can wait for ever.
    deinit { try? input.fileHandleForWriting.close() }
    func feed(_ bytes: Data) -> [InkEvent] { seen.feed(index, bytes); return exchange(["bytes": bytes.map { Int($0) }]) }
    func finish() -> [InkEvent] { exchange(["end": true]) }
    private func exchange(_ line: [String: Any]) -> [InkEvent] {
        let broken = [InkEvent(.refused("the reader process stopped"))]
        guard var data = try? JSONSerialization.data(withJSONObject: line) else { return broken }
        data.append(10)
        guard (try? input.fileHandleForWriting.write(contentsOf: data)) != nil else { return broken }
        while !pending.contains(10) {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { return broken }
            pending.append(chunk)
        }
        let lf = pending.firstIndex(of: 10)!, answer = Data(pending[..<lf]); pending.removeSubrange(...lf)
        guard let events = (try? JSONSerialization.jsonObject(with: answer) as? [String: Any])?["events"] as? [[String: Any]] else { return broken }
        return events.compactMap { event in
            let count = event["strokes"] as? Int
            strokes += count ?? 0
            switch event["kind"] as? String {
            case "skeletonReady": return InkEvent(.skeletonReady)
            case "step": return InkEvent(.step, payload: count)
            case "callout": return InkEvent(.callout, payload: count)
            case "done": seen.verdict(index, "accepted, \(strokes) strokes"); return InkEvent(.done, payload: count)
            case "refused":
                let reason = event["reason"] as? String ?? ""
                seen.verdict(index, "refused: " + reason); return InkEvent(.refused(reason))
            default: return nil
            }
        }
    }
}
