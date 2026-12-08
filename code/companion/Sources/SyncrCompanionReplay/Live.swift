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

/// The latency sheet: the authored ask and explain cases through the engine, worded as the Mac words an ask, one at a time.
/// One call per case, written to the ledger first; the ledger's lines never pass --max-calls. The trace is kept.
func asksRun(_ options: Options, executable: String) async -> Never {
    func stop(_ message: String, _ code: Int32) -> Never { print(message); exit(code) }
    guard let ledger = options.ledger, options.maxCalls > 0, let tracePath = ProcessInfo.processInfo.environment["SYNCR_COMPANION_TRACE"], !tracePath.isEmpty
    else { stop("--asks needs --ledger <file>, --max-calls N and SYNCR_COMPANION_TRACE=<file>", 2) }
    func lines(_ path: String) -> [Substring] { ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n") }
    let agy = options.route == "antigravity", tool = agy ? "agy" : "pi"
    guard FileManager.default.isExecutableFile(atPath: executable) else { stop("\(tool) not found; no call made.", 3) }
    let provider: any CompanionProvider = agy ? AntigravityProvider(executable: executable) : CodexProvider(executable: executable)
    let state = await provider.signInState()
    guard state == (agy ? "Signed in with Antigravity" : "Signed in with Codex (pi)") else { stop("not signed in (\(state)); no call made.", 3) }
    let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Judgment")
    guard var models = try? ModelSettings.defaults(from: await provider.models()), let cases = try? JudgmentCase.load(folder: folder).filter({ ["ask", "explain"].contains($0.expected) })
    else { stop("no models or no cases; no call made.", 3) }
    if let model = options.model { models.answer = model }
    let engine = CompanionEngine(provider: provider, models: models)
    await engine.configure(mode: .whenAsked, unpinnedNotes: 0)
    var rows: [(kind: String, ok: Bool, ms: [String: Double], facts: [String: String], usage: Usage?)] = []
    var clock = 0.0
    for c in cases {
        guard lines(ledger).count < options.maxCalls else { print("ledger holds \(options.maxCalls) calls; stopping before \(c.id)."); break }
        await engine.activity(at: clock)
        try? await Task.sleep(nanoseconds: UInt64(max(options.gaps.last ?? 2, 0) * 1e9))
        do { try appendLedger(ledger, model: models.answer, purpose: "asks/\(c.id)") }
        catch { stop("cannot write the ledger; no further call made.", 2) }
        let input = RequestInput(tell: c.tell, markdown: c.markdown, selection: PassageFinder.find(c.passage, in: c.markdown), instruction: "Respond to the selected passage with one margin note.")
        let before = lines(tracePath).count
        var failure: String?, usage: Usage?
        clock += 40
        do {
            for await output in try await engine.events(for: .ask(input), at: clock, confirmedBudget: true) {
                if case .failed(let message) = output { failure = message }
                if case .usage(let value) = output { usage = value }
            }
        }
        catch { failure = String(describing: error) }
        let traced = lines(tracePath)
        let object = traced.count > before ? (try? JSONSerialization.jsonObject(with: Data(traced.last!.utf8))) as? [String: Any] : nil
        let ms = object?["ms"] as? [String: Double] ?? [:], facts = object?["facts"] as? [String: String] ?? [:]
        rows.append((c.expected, failure == nil, ms, facts, usage))
        print("\(c.id) \(c.expected): \(failure ?? "ok")")
        if failure != nil && ms["answer.first_text"] == nil { print("no text came back (sign-in or provider); stopping."); break }
    }
    await engine.shutdown()
    func cell(_ values: [Double]) -> String {
        guard !values.isEmpty else { return "-" }
        let v = values.sorted(), middle = (v[(v.count - 1) / 2] + v[v.count / 2]) / 2
        return String(format: "%.0f (%.0f–%.0f) n=%d", middle, v[0], v[v.count - 1], v.count)
    }
    let levels = Dictionary(grouping: rows, by: { $0.facts["answer.thinking"] ?? "unknown" }).map { "\($0.key) on \($0.value.count)" }.sorted().joined(separator: ", ")
    let asked = agy ? AntigravityProvider.effort : ProcessInfo.processInfo.environment["SYNCR_CODEX_THINKING"] ?? "low (default)"
    print("\nmodel \(models.answer); thinking requested \(asked); \(tool) reports in effect: \(levels)")
    print("ms since ask, median (range). Successful passes only. Trace kept at \(tracePath)\n")
    print("| Kind | ok/run | cold/warm | first token | first text | done | prompt bytes | input tokens | cached tokens |\n|---|---|---|---|---|---|---|---|---|")
    for kind in ["ask", "explain"] {
        let all = rows.filter { $0.kind == kind }, ok = all.filter(\.ok)
        func stage(_ name: String) -> String { cell(ok.compactMap { $0.ms[name] }) }
        let cold = ok.filter { $0.facts["answer.cold"] == "1" }.count
        print("| \(kind) | \(ok.count)/\(all.count) | \(cold)/\(ok.count - cold) | \(stage("answer.first_text")) | \(stage("text_shown")) | \(stage("done")) | \(cell(ok.compactMap { $0.facts["answer.promptBytes"].flatMap(Double.init) })) | \(cell(ok.compactMap { $0.usage.map { Double($0.input) } })) | \(cell(ok.compactMap { $0.usage.map { Double($0.cacheRead) } })) |")
    }
    exit(rows.count == cases.count && rows.allSatisfy(\.ok) ? 0 : 1)
}
