import Foundation
import SyncrCompanion
import SyncrCheckKit

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
func check(_ value: Bool, _ label: String) throws { if !value { throw CheckFailure(label) } }
/// Fails unless `action` throws an error that `matching` takes. A failed check inside `action` is never the expected error.
func expectError(_ label: String, matching: (any Error) -> Bool = { _ in true }, _ action: () async throws -> Void) async throws {
    do { try await action() } catch let failure as CheckFailure { throw failure } catch {
        if matching(error) { return }
        throw error
    }
    throw CheckFailure(label)
}
func isOff(_ error: any Error) -> Bool { if case CompanionError.off = error { return true }; return false }
func isBudget(_ error: any Error) -> Bool { if case CompanionError.budget = error { return true }; return false }
/// Runs `body` with a folder of its own, removed afterwards.
func withTempFolder(_ body: (URL) async throws -> Void) async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-companion-checks-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    try await body(tmp)
}
actor Capture {
    var requests: [URLRequest] = []
    func record(_ r: URLRequest) { requests.append(r) }
    func count() -> Int { requests.count }
}

private func passageAnchorChecks() async throws {
    try check(PassageFinder.find("cache is", in: "é cache is fresh") == ByteSpan(start: 3, end: 11), "UTF8 exact anchor")
    try check(PassageFinder.find("cache is fresh", in: "cache \n is\t fresh") == ByteSpan(start: 0, end: 17), "whitespace matching")
    try check(PassageFinder.find("not present", in: "cache") == nil, "no-match drop")
    try check(PassageFinder.find(" \n ", in: "cache") == nil, "empty quote drop")
}

/// Handwriting with no text: the prompt asks for a region of the page picture, and only such a request accepts one.
private func inkRegionChecks() async throws {
    let ink = RequestInput(markdown: "", pagePNG: Data([1, 2, 3]))
    let request = try StreamRequest(model: "m", input: ink)
    try check(request.system.contains("\"region\"") && !request.system.contains("\"quote\":") && request.images.map(\.id) == ["ink-page"], "ink-only prompt")
    func line(_ region: String, extra: String = "") -> String { "{\"type\":\"margin\",\(extra)\"region\":\(region),\"kind\":\"question\",\"text\":\"What connects these boxes?\"}\n" }
    func items(_ text: String, _ input: RequestInput) throws -> [StreamItem] {
        var parser = ItemStreamParser(input: input); var found: [StreamItem] = []
        try parser.append(text) { if case .item(let item) = $0 { found.append(item) } }
        try parser.finish(); return found
    }
    let found = try items(line("{\"x\":0.5,\"y\":0.2,\"width\":0.25,\"height\":3}"), ink)
    guard case .canvasMargin(let region, _, _) = found.first else { throw CheckFailure("region margin dropped") }
    try check(region.x == 0.5 && region.width == 0.25 && region.height == 0.8, "the region is pulled inside the picture")
    let whole = "{\"x\":0,\"y\":0,\"width\":1,\"height\":1}"
    try await expectError("region accepted beside typed text") { _ = try items(line(whole), RequestInput(markdown: "cache", pagePNG: Data([1]))) }
    try await expectError("quote and region together accepted") { _ = try items(line(whole, extra: "\"quote\":\"cache\","), ink) }
    try await expectError("boolean coordinate accepted") { _ = try items(line("{\"x\":true,\"y\":0,\"width\":1,\"height\":1}"), ink) }
    // A reply to a margin note on handwriting is answered in its thread: the prompt offers the item, and the thread's ID is enough.
    var replying = ink; replying.threads = [Conversation(id: "t1", quote: "", kind: "question", text: "Why?", reader: "Editor", state: "open", messages: [])]
    replying.askThreadID = "t1"; replying.instruction = "Reply to thread_id t1, using reply."
    try check(try StreamRequest(model: "m", input: replying).system.contains("\"type\":\"reply\""), "ink-only prompt offers a reply")
    let answered = try items("{\"type\":\"reply\",\"threadID\":\"t1\",\"text\":\"Because.\"}\n", replying)
    try check(answered == [.reply(threadID: "t1", text: "Because.")], "a reply on a handwriting note is taken")
    try await expectError("reply to an unknown thread accepted beside handwriting") { _ = try items("{\"type\":\"reply\",\"threadID\":\"t9\",\"text\":\"No.\"}\n", replying) }
    try check(ResponsePlan.additions(found, markdown: "", threadIDs: []).isEmpty, "no page picture region means no canvas anchor")
    let plan = ResponsePlan.additions(found, markdown: "", threadIDs: [], pageRegion: CanvasRegion(x: 0, y: 100, width: 3200, height: 1800))
    guard case .canvasMargin(let placed, _, _, _) = plan.first else { throw CheckFailure("canvas margin dropped") }
    try check(placed.x == 1600 && placed.y == 460 && placed.width == 800, "normalized image region maps to canvas")
    let engine = CompanionEngine(provider: RecordedStreamProvider(passes: [RecordedStreamPass(text: line(whole))]), models: ModelSettings(gate: "g", answer: "a"))
    var stored = 0
    for await output in try await engine.events(for: .ask(ink), at: 0) { if case .item(.canvasMargin) = output { stored += 1 } }
    try check(stored == 1, "an ink ask runs through the engine")
}

/// A quote that stands twice hangs from the copy asked about, not the first.
private func repeatedQuoteChecks() async throws {
    let text = "Total cost is n log n.\nOther words.\nTotal cost is n log n.\n"
    let first = ByteSpan(start: 0, end: 22), second = ByteSpan(start: 36, end: 58)
    try check(PassageFinder.find("Total cost is n log n.", in: text) == first, "with no passage, the first copy")
    try check(PassageFinder.find("Total cost is n log n.", in: text, near: second) == second, "the copy inside the passage asked about")
    try check(PassageFinder.find("Total cost is n log n.", in: text, near: ByteSpan(start: 30, end: 35)) == second, "else the nearest copy")
    try check(PassageFinder.find("Total  cost\nis n log n.", in: text, near: second) == second, "also when the spacing differs")
    try check(PassageFinder.find("absent", in: text, near: second) == nil, "a quote that is not there is still none")
    let plan = ResponsePlan.additions([.margin(quote: "Total cost is n log n.", kind: "flag", text: "Why?")], markdown: text, threadIDs: [], selection: second)
    guard case .margin(let span, _, _, _) = plan.first else { throw CheckFailure("margin planned") }
    try check(span == second, "the plan places the note at the copy that was asked about")
}

private func responsePlanChecks() async throws {
    let source = Source(title: "Evidence", url: "https://example.org/")
    let margin = StreamItem.margin(quote: "cache", kind: "flag", text: "When?")
    let dropped = ResponsePlan.additions([.margin(quote: "invented", kind: "flag", text: "No"), .reply(threadID: "invented", text: "No")], markdown: "cache", threadIDs: [])
    try check(dropped.isEmpty, "unmatched passages and unknown threads dropped")
    let sourced = ResponsePlan.additions([margin, .sources([source])], markdown: "cache", threadIDs: [])
    guard sourced.count == 1, case .margin(_, _, _, let cited) = sourced[0] else { throw CheckFailure("margin planned") }
    try check(cited == [source], "sources belong to the margin note before them")
    let capped = ResponsePlan.additions([margin, margin], markdown: "cache", threadIDs: [], readingAlong: true, unpinnedNotes: 2)
    try check(capped.count == 1, "one margin per reading pass")
    let blocked = ResponsePlan.additions([margin], markdown: "cache", threadIDs: [], readingAlong: true, unpinnedNotes: 3)
    try check(blocked.isEmpty, "read along screen cap at application boundary")
}

private func readerChecks(tmp: URL) async throws {
    let readers = try Reader.load(at: tmp.appendingPathComponent("readers.json"))
    try check(readers.count == 4, "starters")
    let reloaded = try Reader.load(at: tmp.appendingPathComponent("readers.json"))
    try check(reloaded == readers, "reader round trip")
    // The largest set the rules allow is refused, or loads again.
    let big = (0..<100).map { Reader(id: "r\($0)", name: "N", description: String(repeating: "x", count: 4096)) }
    let large = tmp.appendingPathComponent("large.json")
    if (try? Reader.save(big, at: large)) != nil { try check((try? Reader.load(at: large)) == big, "what saves loads") }
    // A file that cannot be read is kept when the next save replaces it.
    let damaged = tmp.appendingPathComponent("damaged/readers.json")
    try FileManager.default.createDirectory(at: damaged.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("the owner's readers".utf8).write(to: damaged)
    try Reader.save(Reader.starters, at: damaged)
    let kept = try FileManager.default.contentsOfDirectory(at: damaged.deletingLastPathComponent(), includingPropertiesForKeys: nil)
    try check(kept.contains { (try? String(contentsOf: $0, encoding: .utf8)) == "the owner's readers" } && (try Reader.load(at: damaged)) == Reader.starters,
              "an unreadable file is moved aside, not overwritten")
}

private func decisionLogChecks(tmp: URL) async throws {
    let log = LocalDecisionLog(stateFolder: tmp)
    let passage = String(repeating: "p", count: 16000)
    for n in 0..<150 { try await log.recordFeedback(action: .dismiss, passage: passage, itemID: "\(n)") }
    let files = try FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.fileSizeKey])
    let sizes = try files.map { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 }
    try check(sizes.allSatisfy { $0 <= 1_048_576 } && files.count <= 2, "the log stays under its cap: \(sizes)")
    try check(try String(contentsOf: tmp.appendingPathComponent("companion-decisions.jsonl"), encoding: .utf8).contains("\"149\""), "with the newest line in it")
}

private func triggerChecks() async throws {
    var trigger = TriggerMachine(); trigger.mode = .thinksWithYou
    trigger.activity(at: 0); try check(!trigger.tick(at: 2.49), "idle minimum"); try check(trigger.tick(at: 2.5), "idle pass")
    trigger.activity(at: 4); try check(!trigger.tick(at: 25), "in flight")
    trigger.finish(); try check(trigger.tick(at: 25), "edits during flight kept")
    trigger.finish(); try check(!trigger.ready(at: 60), "unchanged document never rereads")
    trigger.activity(at: 26); try check(!trigger.tick(at: 30), "20 seconds minimum")
    trigger.idleActivity(at: 45); try check(!trigger.ready(at: 47), "ink activity postpones idle")
    trigger.undismissedUnpinned = 3; try check(!trigger.tick(at: 50), "screen cap")
    trigger.undismissedUnpinned = 2; trigger.budgetReached = true; try check(!trigger.tick(at: 50), "budget stops reading")
    try await expectError("unconfirmed budget accepted", matching: isBudget) { try trigger.ask(at: 50) }
    try trigger.ask(at: 50, confirmedBudget: true)
}

/// The cases the phone's copy of the rule runs too.
private func pauseRuleChecks() async throws {
    struct Vectors: Decodable {
        struct Case: Decodable { var name: String; var moment: PauseRule.Moment; var due: PauseRule.Began? }
        struct Count: Decodable { var count: Int; var began: PauseRule.Began; var spoke: Bool; var then: Int }
        var cases: [Case]; var nothingToSay: [Count]
    }
    var code = URL(fileURLWithPath: #filePath); for _ in 0..<4 { code.deleteLastPathComponent() }
    let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: code.appendingPathComponent("shared/companion/pause-v1.json")))
    try check(vectors.cases.count >= 19 && !vectors.nothingToSay.isEmpty, "the shared cases are there")
    for c in vectors.cases { try check(PauseRule.due(c.moment) == c.due, c.name) }
    for n in vectors.nothingToSay { try check(PauseRule.nothingToSay(n.count, after: n.began, spoke: n.spoke) == n.then, "quiet count after \(n)") }
}

private func budgetMeterChecks() async throws {
    var meter = BudgetMeter(day: "2026-11-14", tokenLimit: 150)
    meter.record(Usage(input: 120, output: 30), day: "2026-11-14"); try check(meter.tokens == 150 && meter.reached, "exact usage")
    meter.rollover(day: "2026-11-15"); try check(!meter.reached && meter.tokens == 0, "day reset")
    // Half for what Syncr begins by itself, in both counts.
    meter = BudgetMeter(day: "d", tokenLimit: 100, requestLimit: 4)
    meter.record(Usage(input: 49), day: "d", byItself: true); try check(!meter.reached(byItself: true), "under half")
    meter.record(Usage(input: 1), day: "d", byItself: true)
    try check(meter.reached(byItself: true) && !meter.reached(byItself: false), "half used: asking still works")
    meter = BudgetMeter(day: "d", tokenLimit: 100, requestLimit: 4)
    for _ in 0..<2 { meter.record(Usage(reported: false), day: "d", byItself: true) }
    try check(meter.reached(byItself: true) && !meter.reached, "half of the requests without a count")
    meter = BudgetMeter(day: "d", tokenLimit: 100)
    meter.record(Usage(input: 90), day: "d"); try check(!meter.reached(byItself: true), "what was asked for is not in the half")
    meter.record(Usage(input: 10), day: "d"); try check(meter.reached(byItself: true), "a whole limit stops both")
    meter.unlimited = true; try check(!meter.reached && !meter.reached(byItself: true), "unlimited ends both")
    let again = try JSONDecoder().decode(BudgetMeter.self, from: JSONEncoder().encode(meter))
    try check(again.unlimited && again.tokens == 100, "round trip")
    let old = try JSONDecoder().decode(BudgetMeter.self, from: Data(#"{"day":"d","tokenLimit":100,"requestLimit":4,"tokens":70,"requests":3,"unmeteredRequests":1}"#.utf8))
    try check(!old.unlimited && old.tokens == 70 && old.requests == 3 && old.unmeteredRequests == 1 && old.selfTokens == 0, "a saved meter keeps today's count")
}

private func claudeCaptureChecks() async throws {
    // Acceptance 1: injected transport records EVERY attempt, with 10 minutes of typing.
    func sse(_ json: String) -> String { "data: " + json + "\n\n" }
    let reply = sse("{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":8,\"cache_read_input_tokens\":3,\"cache_creation_input_tokens\":1}}}")
        + sse("{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"{\\\"type\\\":\\\"quiet\\\"}\\n\"}}")
        + sse("{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}") + sse("{\"type\":\"message_stop\"}")
    let capture = Capture(); let claude = ClaudeProvider(transport: StreamHTTPFixture(chunks: [Data(reply.utf8)], capture: capture), key: { "test-placeholder-not-a-credential" })
    let engine = CompanionEngine(provider: claude, models: ModelSettings(gate: "g", answer: "a"))
    let input = RequestInput(markdown: "A cache is always fresh.")
    await engine.configure(mode: .off, unpinnedNotes: 0)
    for tick in 0...600 {
        await engine.activity(at: Double(tick))
        for await _ in try await engine.events(for: .pause(input), at: Double(tick)) {}
        try await expectError("Off ask accepted", matching: isOff) { _ = try await engine.events(for: .ask(input), at: Double(tick)) }
    }
    let offCount = await capture.count(); try check(offCount == 0, "Off: zero injected transport attempts in 600 seconds")
    await engine.configure(mode: .whenAsked, unpinnedNotes: 0)
    var total = 0
    for await output in try await engine.events(for: .ask(input), at: 601) { if case .usage(let usage) = output { total = usage.total } }
    try check(total == 14, "Claude reported all token categories")
    let onCount = await capture.count(); try check(onCount == 1, "transport capture actually records enabled attempts")
}

/// Answers each request with the next reply, the last one for good, and keeps what was asked.
private final class Replies: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock(); private let replies: [String]; private var asked: [Data] = []
    init(_ replies: [String]) { self.replies = replies }
    var bodies: [Data] { lock.withLock { asked } }
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        lock.withLock { asked.append(request.httpBody ?? Data()); return (Data(replies[min(asked.count, replies.count) - 1].utf8), 200) }
    }
}

/// A refusal and a cut-off answer each say which they are, and a paused Web search is carried on.
private func claudeStopChecks() async throws {
    func sse(_ events: [String]) -> String { events.map { "data: " + $0 + "\n\n" }.joined() }
    func end(_ reason: String) -> [String] { ["{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"\(reason)\"},\"usage\":{\"output_tokens\":2}}", "{\"type\":\"message_stop\"}"] }
    func start(_ block: String) -> String { "{\"type\":\"content_block_start\",\"content_block\":\(block)}" }
    func delta(_ delta: String) -> String { "{\"type\":\"content_block_delta\",\"delta\":\(delta)}" }
    let stop = "{\"type\":\"content_block_stop\"}", usage = "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":8}}}"
    var input = RequestInput(markdown: "cache"); input.web = true
    let request = try StreamRequest(model: "claude-sonnet-5-5", input: input)
    func run(_ replies: Replies) async throws -> (text: String, usage: [Usage]) {
        var text = "", usage: [Usage] = []
        for try await event in ClaudeProvider(transport: replies, key: { "test-placeholder-not-a-credential" }).stream(request) {
            switch event { case .text(let more): text += more; case .usage(let used): usage.append(used) }
        }
        return (text, usage)
    }
    for (reason, words) in [("refusal", "refused"), ("max_tokens", "cut off"), ("model_context_window_exceeded", "cut off")] {
        try await expectError("\(reason) is not named", matching: { String(describing: $0).contains(words) }) { _ = try await run(Replies([sse([usage] + end(reason))])) }
    }
    let paused = sse([usage,
        start("{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}"), delta("{\"type\":\"signature_delta\",\"signature\":\"sig\"}"), stop,
        start("{\"type\":\"text\",\"text\":\"\"}"), delta("{\"type\":\"text_delta\",\"text\":\"half \"}"), stop,
        start("{\"type\":\"server_tool_use\",\"id\":\"s1\",\"name\":\"web_search\",\"input\":{}}"),
        delta("{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"query\\\":\"}"), delta("{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"lru\\\"}\"}"), stop,
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"pause_turn\",\"container\":{\"id\":\"box\"}},\"usage\":{\"output_tokens\":5}}", "{\"type\":\"message_stop\"}"])
    let replies = Replies([paused, sse([usage, delta("{\"type\":\"text_delta\",\"text\":\"whole\"}")] + end("end_turn"))])
    let answered = try await run(replies)
    try check(answered.text == "half whole" && answered.usage == [Usage(input: 16, output: 7)], "one answer and one usage across the pause: \(answered)")
    let bodies = try replies.bodies.map { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let messages = bodies.last??["messages"] as? [[String: Any]], blocks = messages?.last?["content"] as? [[String: Any]]
    try check(bodies.count == 2 && messages?.count == 2 && messages?.last?["role"] as? String == "assistant" && bodies[1]?["container"] as? String == "box" && bodies[1]?["tools"] != nil, "the same request with the turn so far")
    try check(blocks?.map { $0["type"] as? String } == ["thinking", "text", "server_tool_use"] && blocks?[0]["signature"] as? String == "sig" && blocks?[1]["text"] as? String == "half " && blocks?[2]["input"] as? [String: String] == ["query": "lru"], "its blocks, whole")
    let stuck = Replies([paused])
    try await expectError("a search that never ends", matching: { String(describing: $0).contains("paused too many times") }) { _ = try await run(stuck) }
    try check(stuck.bodies.count == 6, "five continuations: \(stuck.bodies.count)")
}

/// Sonnet answers and draws, Haiku gates, and a dearer tier is never filled in.
private func claudeDefaultChecks() async throws {
    let offered = ["claude-fable-5-2", "claude-mythos-5-2", "claude-opus-5-5", "claude-sonnet-4-5-20250929", "claude-sonnet-5-5", "claude-haiku-4-5-20251001", "claude-haiku-5-5"].map { ProviderModel(id: $0, name: $0) }
    try check(try ModelSettings.defaults(from: offered) == ModelSettings(gate: "claude-haiku-5-5", answer: "claude-sonnet-5-5", ink: "claude-sonnet-5-5"), "Sonnet and Haiku by default")
    let unnamed = try JSONDecoder().decode(ModelSettings.self, from: Data(#"{"gate":"g","answer":"a"}"#.utf8))
    try check(unnamed.ink == "a" && ModelSettings(gate: "g", answer: "a").ink == "a", "the answering model draws unless one is named")
    let carbon = ["gemini-3-carbon", "gemini-3-carbon-lite", "claude-sonnet-5-5"].map { ProviderModel(id: $0, name: $0) }
    try check(try ModelSettings.defaults(from: carbon).ink == "gemini-3-carbon", "Carbon draws where offered")
    try await expectError("Opus or Fable filled in unasked") { _ = try ModelSettings.defaults(from: Array(offered.prefix(3))) }
    // Family names match whole tokens only: "mini" never matches "gemini" or "minimax", and newest compares model IDs before provider prefixes.
    let mixed = ["google/gemini-2.5-pro", "minimax/minimax-m1", "openai/gpt-4o-mini"].map { ProviderModel(id: $0, name: $0) }
    try check(try ModelSettings.defaults(from: mixed) == ModelSettings(gate: "openai/gpt-4o-mini", answer: "google/gemini-2.5-pro", ink: "google/gemini-2.5-pro"), "mini matches whole token only")
    let noMini = ["google/gemini-2.5-pro", "minimax/minimax-m1", "anthropic/claude-sonnet-4-5", "z-provider/claude-sonnet-4-0"].map { ProviderModel(id: $0, name: $0) }
    let picked = try ModelSettings.defaults(from: noMini)
    try check(picked.answer == "google/gemini-2.5-pro", "pro beats sonnet")
    let sonnets = ["anthropic/claude-sonnet-5-5", "z-provider/claude-sonnet-4-5"].map { ProviderModel(id: $0, name: $0) }
    try check(try ModelSettings.defaults(from: sonnets).answer == "anthropic/claude-sonnet-5-5", "newest compares model id before provider name")
}

private func codexCatalogChecks(tmp: URL) async throws {
    try check(CodexProvider.newestSol([ProviderModel(id: "gpt-6-sol", name: ""), ProviderModel(id: "gpt-6.1-sol", name: ""), ProviderModel(id: "gpt-5.6-sol", name: "")]) == "gpt-6.1-sol", "newest discovered Sol")
    let script = tmp.appendingPathComponent("pi-rpc.py")
    try FileManager.default.copyItem(at: Bundle.module.url(forResource: "pi-rpc", withExtension: "py", subdirectory: "Fixtures")!, to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let discovered = try await CodexProvider(executable: script.path).models()
    try check(discovered.count == 1 && discovered[0].id == "gpt-6.1-sol", "RPC provider model filtering")
}

/// Finder starts an app with a `PATH` that has no `node` (R11): a `#!/usr/bin/env node` script must still start.
private func childPathChecks(tmp: URL) async throws {
    let finder = "/usr/bin:/bin:/usr/sbin:/sbin"
    let found = ChildProcess.searchFolders(["PATH": finder], hasNode: { $0 == "/opt/homebrew/bin" }, loginPath: { _ in "/never/asked" })
    try check(found.starts(with: finder.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]) && !found.contains("/never/asked"), "our PATH, then the install folders: \(found)")
    let nvm = ChildProcess.searchFolders(["PATH": finder, "SHELL": "/bin/fake"], hasNode: { _ in false }, loginPath: { "/nvm/bin:/usr/bin:" + $0 })
    try check(nvm.suffix(2) == ["/nvm/bin", "/bin/fake"] && nvm.filter { $0 == "/usr/bin" }.count == 1, "the login shell's PATH when node is nowhere else: \(nvm)")

    // The interpreter `env` is asked for sits beside the script, as `node` does beside an npm install of `pi`.
    for (name, text) in [("tool", "#!/usr/bin/env syncr-check-interpreter\n"), ("syncr-check-interpreter", "#!/bin/sh\nprintf found\n")] {
        let file = tmp.appendingPathComponent(name)
        try text.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }
    let said = try await ChildProcess.output(of: tmp.appendingPathComponent("tool").path, [], timeout: 10)
    try check(said == Data("found".utf8), "the script's interpreter was found")

    // What a login profile leaves running on stdout does not hold the answer past the time limit.
    let started = Date()
    let left = try await ChildProcess.output(of: "/bin/sh", ["-c", "sleep 20 & echo x"], timeout: 1)
    try check(left == Data("x\n".utf8) && Date().timeIntervalSince(started) < 5, "a background child holding the output is killed: \(Date().timeIntervalSince(started))")
}

/// The companion's smaller rules: anchors, ink regions, the write plan, readers, triggers, budgets and the catalog.
private let companionSuite: [AsyncCheck] = [
    AsyncCheck("companion.passage-anchors") { try await passageAnchorChecks() },
    AsyncCheck("companion.ink-regions") { try await inkRegionChecks() },
    AsyncCheck("companion.response-plan") { try await responsePlanChecks() },
    AsyncCheck("companion.repeated-quote") { try await repeatedQuoteChecks() },
    AsyncCheck("agent.provider") { try await agentProviderChecks() },
    AsyncCheck("agent.reach") { try await agentReachChecks() },
    AsyncCheck("companion.readers") { try await withTempFolder { try await readerChecks(tmp: $0) } },
    AsyncCheck("companion.decision-log") { try await withTempFolder { try await decisionLogChecks(tmp: $0) } },
    AsyncCheck("companion.triggers") { try await triggerChecks() },
    AsyncCheck("companion.pause-rule") { try await pauseRuleChecks() },
    AsyncCheck("companion.budget-meter") { try await budgetMeterChecks() },
    AsyncCheck("companion.claude-off") { try await claudeCaptureChecks() },
    AsyncCheck("companion.claude-stop") { try await claudeStopChecks() },
    AsyncCheck("companion.claude-defaults") { try await claudeDefaultChecks() },
    AsyncCheck("companion.child-path") { try await withTempFolder { try await childPathChecks(tmp: $0) } },
    AsyncCheck("companion.codex-catalog") { try await withTempFolder { try await codexCatalogChecks(tmp: $0) } },
]

/// Every check, in the order a full run takes them. A group is the command-line flag that runs its checks.
private let allChecks: [AsyncCheck] = companionSuite + v2Suite + speedSuite + inkSuite + piAISuite + [
    AsyncCheck("codex-idle", "codex-idle") { try await withTempFolder { try await codexIdleChecks(tmp: $0) } },
]

@main struct Checks {
    static func main() async {
        exit(await AsyncCheck.runAll(allChecks, title: "Companion checks", arguments: Array(CommandLine.arguments.dropFirst())))
    }
}
