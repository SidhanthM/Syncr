import Foundation
import Darwin
import SyncrCompanion
import SyncrCheckKit

/// Real owned subprocesses, but only the offline stand-in for `agy`.
private struct FakeAgy {
    let script: URL, calls: URL
    init(_ tmp: URL, name: String = "agy.py") throws {
        script = tmp.appendingPathComponent(name); calls = tmp.appendingPathComponent("agy-calls.jsonl")
        try FileManager.default.copyItem(at: Bundle.module.url(forResource: "agy-stream", withExtension: "py", subdirectory: "Fixtures")!, to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    }
    func records(_ event: String? = nil) -> [[String: Any]] {
        ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }.filter { event == nil || $0["ev"] as? String == event }
    }
    func provider(idle: TimeInterval = 60, timeout: TimeInterval = 20) -> AntigravityProvider { AntigravityProvider(executable: script.path, idleTimeout: idle, passTimeout: timeout) }
    /// Every process that ran is gone and so is every folder it was given.
    func nothingLeft() throws {
        for record in records() {
            let pid = Int32(record["pid"] as! Int)
            try check(kill(pid, 0) == -1 && errno == ESRCH, "child \(pid) is gone")
            try check(!FileManager.default.fileExists(atPath: record["folder"] as! String), "its data folder is removed")
        }
    }
}
private func request(_ instruction: String, model: String = "gemini-4-neon", markdown: String = "cache") throws -> StreamRequest {
    try StreamRequest(model: model, input: RequestInput(markdown: markdown, instruction: instruction))
}
private func collect(_ stream: AsyncThrowingStream<ProviderStreamEvent, Error>) async throws -> (text: String, usage: Usage) {
    var text = "", usage = Usage(reported: false)
    for try await event in stream { switch event { case .text(let delta): text += delta; case .usage(let value): usage = value } }
    return (text, usage)
}
private func says(_ words: String) -> (any Error) -> Bool { { if case CompanionError.unavailable(let message) = $0 { return message.contains(words) }; return false } }

private func modelChecks(tmp: URL) async throws {
    let fake = try FakeAgy(tmp)
    let models = try await fake.provider().models()
    try check(models.map(\.id) == ["gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen", "claude-opus-5-5"], "ids without their level, only those with low: \(models.map(\.id))")
    try check(models.first?.name == "Gemini 4 Neon", "name without its level")
    try check(try ModelSettings.defaults(from: models) == ModelSettings(gate: "gemini-4-hydrogen", answer: "gemini-4-neon", ink: "gemini-4-carbon"), "small Gemini gates, strongest Gemini answers, Carbon draws")
    let state = await fake.provider().signInState(); try check(state == "Signed in with Antigravity", state)
    let signedOut = try FakeAgy(tmp, name: "agy-signedout.py")
    let out = await signedOut.provider().signInState()
    try check(out.contains("In Terminal: agy"), out)
    let missing = await AntigravityProvider(executable: tmp.appendingPathComponent("none").path).signInState()
    try check(missing.contains(AntigravityProvider.installCommand), missing)
}

private func streamChecks(tmp: URL) async throws {
    let fake = try FakeAgy(tmp), provider = fake.provider()
    let first = try await collect(provider.stream(try request("zebra")))
    try check(first.text == "{\"type\":\"margin\",\"quote\":\"cache\",\"kind\":\"question\",\"text\":\"When is it invalidated?\"}\n", "text deltas in order")
    try check(first.usage.output == 5 && first.usage.cacheRead == 2 && first.usage.reported, "usage from the result")
    let second = try await collect(provider.stream(try request("walrus SIMULATE_NO_LF")))
    try check(second.text == first.text && second.usage.output == 5, "a final record with no newline is read")
    await provider.shutdown()
    // Two passes share nothing: another process, another folder, one turn each.
    let messages = fake.records("message")
    try check(messages.count == 2 && messages.allSatisfy { $0["turns"] as? Int == 1 }, "one turn per child")
    try check(messages[0]["pid"] as? Int != messages[1]["pid"] as? Int && messages[0]["folder"] as? String != messages[1]["folder"] as? String, "own process and folder")
    try check(!(messages[1]["content"] as! String).contains("zebra"), "the second pass does not carry the first's words")
    try check(fake.records("spawn").allSatisfy { $0["effort"] as? String == "low" }, "effort on every call")
    try fake.nothingLeft()
}

private func failureChecks(tmp: URL) async throws {
    let fake = try FakeAgy(tmp), provider = fake.provider()
    try await expectError("quota", matching: says("quota is used up")) { _ = try await collect(provider.stream(try request("SIMULATE_QUOTA"))) }
    try await expectError("signed out", matching: says("Not signed in")) { _ = try await collect(provider.stream(try request("x", model: "noauth"))) }
    try await expectError("tool step", matching: says("more than answer")) { _ = try await collect(provider.stream(try request("SIMULATE_TOOL"))) }
    try await expectError("died", matching: says("stopped before finishing")) { _ = try await collect(provider.stream(try request("SIMULATE_DIE"))) }
    let before = fake.records("message").count
    try await expectError("settings not taken", matching: says("nothing was sent")) { _ = try await collect(provider.stream(try request("x", model: "loose"))) }
    for pictured in [RequestInput(markdown: "cache", web: true), RequestInput(markdown: "cache", web: true, pagePNG: Data([1]))] {
        try await expectError("web", matching: says("Web is not available")) { _ = try await collect(provider.stream(try StreamRequest(model: "m", input: pictured))) }
    }
    try check(fake.records("message").count == before, "a refused request sends nothing")
    await provider.shutdown()
    let slow = fake.provider(timeout: 0.5)
    try await expectError("timeout", matching: says("did not answer in time")) { _ = try await collect(slow.stream(try request("SIMULATE_SLOW"))) }
    await slow.shutdown()
    try fake.nothingLeft()
}

private func lifecycleChecks(tmp: URL) async throws {
    let fake = try FakeAgy(tmp), provider = fake.provider(idle: 0.6)
    // Cancel ends the child.
    let stream = provider.stream(try request("SIMULATE_SLOW"))
    let reader = Task { () -> Bool in do { _ = try await collect(stream); return false } catch { return true } }
    try await Task.sleep(nanoseconds: 400_000_000)
    let cancelled = Int32(fake.records("message").last!["pid"] as! Int)
    await provider.cancelStream()
    try check(await reader.value, "cancel ends the stream")
    try check(kill(cancelled, 0) == -1 && errno == ESRCH, "cancel kills the child")
    // The next child is started ahead, and the next ask takes it.
    try await Task.sleep(nanoseconds: 300_000_000)
    let spare = fake.records("spawn").last!["pid"] as! Int
    try check(spare != Int(cancelled), "a spare follows a pass")
    let trace = PassTrace(purpose: "ask")
    var warm = try request("again"); warm.trace = trace.leg("answer")
    let used = try await collect(provider.stream(warm))
    try check(used.usage.input == spare, "the ask uses the spare")
    try check(trace.line().contains("\"answer.cold\":\"0\"") && trace.line().contains("\"answer.thinking\":\"low\""), "trace: warm, and the level in effect \(trace.line())")
    // Idle spares retire.
    provider.warmUp(model: "other"); provider.warmUp(model: "other")
    try await Task.sleep(nanoseconds: 300_000_000)
    let idle = fake.records("spawn").filter { $0["model"] as? String == "other" }
    try check(idle.count == 1, "one spare per model")
    try await Task.sleep(nanoseconds: 800_000_000)
    try check(kill(Int32(idle[0]["pid"] as! Int), 0) == -1, "an idle spare is retired")
    provider.warmUp(model: "other")
    await provider.shutdown()
    try fake.nothingLeft()
    // A folder whose app is gone is swept; one in use is not.
    let gone = tmp.appendingPathComponent("syncr-agy-999999999-x"), mine = tmp.appendingPathComponent("syncr-agy-\(getpid())-x")
    for folder in [gone, mine] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    AgyChild.sweep(tmp)
    try check(!FileManager.default.fileExists(atPath: gone.path) && FileManager.default.fileExists(atPath: mine.path), "sweep")
}

/// A sketch leaves no spare for the ink model behind; one is there only when it was asked for.
private func sketchSpareChecks(tmp: URL) async throws {
    let fake = try FakeAgy(tmp), provider = fake.provider(), model = "gemini-4-hydrogen"
    let sketch = try StreamRequest(model: model, input: RequestInput(markdown: "cache", instruction: ""), purpose: .ink, ink: InkSupport(prompt: Data("rules".utf8), schema: Data("{}".utf8)) { _ in throw CompanionError.off })
    _ = try await collect(provider.stream(sketch)); try await Task.sleep(nanoseconds: 700_000_000)
    try check(fake.records("spawn").count == 1, "no spare after a sketch: \(fake.records("spawn").count) started")
    provider.warmUp(model: model); try await Task.sleep(nanoseconds: 700_000_000)
    let spare = fake.records("spawn").last!["pid"] as! Int
    let used = try await collect(provider.stream(sketch))
    try check(used.usage.input == spare && fake.records("spawn").count == 2, "the sketch takes the spare asked for")
    await provider.shutdown()
    try fake.nothingLeft()
}
private func pictured(_ instruction: String, model: String = "gemini-4-neon", markdown: String = "cache") throws -> StreamRequest {
    try StreamRequest(model: model, input: RequestInput(markdown: markdown, instruction: instruction, pagePNG: Data([1, 2, 3])))
}

/// Requests with pictures go through `agy acp`: one child and folder per pass, under the stream route's rules.
private func pictureChecks(tmp: URL) async throws {
    let fake = try FakeAgy(tmp), provider = fake.provider()
    let trace = PassTrace(purpose: "ask")
    var request = try pictured("zebra"); request.trace = trace.leg("answer")
    let first = try await collect(provider.stream(request))
    try check(first.text == "{\"type\":\"margin\",\"quote\":\"cache\",\"kind\":\"question\",\"text\":\"When is it invalidated?\"}\n", "a picture pass streams the answer, not the thought")
    try check(first.usage.output == 5 && first.usage.cacheRead == 2, "usage from the response")
    let line = trace.line()
    try check(["answer.child_ready", "answer.prompt_sent", "answer.first_text"].allSatisfy { line.contains($0) } && line.contains("\"answer.thinking\":\"low\""), "the same trace: \(line)")
    let sent = fake.records("message")[0], options = sent["options"] as? [String: String]
    try check(sent["images"] as? [String] == ["image/png"] && !(sent["content"] as! String).contains("not sent"), "the picture is sent")
    try check(options?["model"] == "gemini-4-neon" && options?["thought_level"] == "low", "model and level set for the session")
    let flags = fake.records("spawn").first { $0["model"] as? String == "acp" }?["flags"] as? [String] ?? []
    try check(flags.first == "acp" && flags.contains("--disable-telemetry") && flags.contains("syncr"), "acp, its agent and no telemetry: \(flags)")
    // Ink alone, and a second pass: its own process and folder, started ahead.
    try await Task.sleep(nanoseconds: 400_000_000)
    let spare = fake.records("spawn").last!["pid"] as! Int
    let second = try await collect(provider.stream(try pictured("walrus", markdown: "")))
    try check(second.usage.input == spare, "the next picture pass takes the spare")
    let messages = fake.records("message")
    try check(messages[0]["folder"] as? String != messages[1]["folder"] as? String && !(messages[1]["content"] as! String).contains("zebra"), "passes share nothing")
    try await expectError("quota", matching: says("quota is used up")) { _ = try await collect(provider.stream(try pictured("SIMULATE_QUOTA"))) }
    try await expectError("tool call", matching: says("more than answer")) { _ = try await collect(provider.stream(try pictured("SIMULATE_TOOL"))) }
    try await expectError("permission", matching: says("more than answer")) { _ = try await collect(provider.stream(try pictured("SIMULATE_PERMISSION"))) }
    try await Task.sleep(nanoseconds: 200_000_000)
    // The refusal is written before the child is killed; the fake may or may not live to log it.
    if let answer = fake.records("permission").first?["answer"] as? [String: [String: String]] { try check(answer["outcome"]?["outcome"] == "cancelled", "permission refused") }
    let before = fake.records("message").count
    try await expectError("level not lowered", matching: says("nothing was sent")) { _ = try await collect(provider.stream(try pictured("x", model: "stuck"))) }
    try check(fake.records("message").count == before, "nothing is sent at the wrong level")
    // Cancel ends the child.
    let stream = provider.stream(try pictured("SIMULATE_SLOW"))
    let reader = Task { () -> Bool in do { _ = try await collect(stream); return false } catch { return true } }
    try await Task.sleep(nanoseconds: 500_000_000)
    let slow = Int32(fake.records("message").last!["pid"] as! Int)
    await provider.cancelStream()
    try check(await reader.value, "cancel ends the stream")
    try check(kill(slow, 0) == -1 && errno == ESRCH, "cancel kills the child")
    await provider.shutdown()
    try fake.nothingLeft()
    // No proof of the agent, no send.
    let unproven = try FakeAgy(tmp, name: "agy-noproof.py"), refused = unproven.provider(), sentBefore = unproven.records("message").count
    try await expectError("no proof", matching: says("nothing was sent")) { _ = try await collect(refused.stream(try pictured("secret"))) }
    await refused.shutdown()
    try check(unproven.records("message").count == sentBefore, "nothing is sent without proof of the agent")
    try unproven.nothingLeft()
}

/// A sketch over handwriting goes through `agy acp` with the ink model at `low`, and leaves nothing and no spare behind.
private func sketchPictureChecks(tmp: URL) async throws {
    let fake = try FakeAgy(tmp), provider = fake.provider()
    var input = RequestInput(markdown: "", instruction: "", pagePNG: Data([1, 2, 3])); input.clusters = [1, 2]
    let sketch = try StreamRequest(model: "gemini-4-hydrogen", input: input, purpose: .ink, ink: InkSupport(prompt: Data("INK RULES".utf8), schema: Data("{}".utf8)) { _ in throw CompanionError.off })
    _ = try await collect(provider.stream(sketch)); try await Task.sleep(nanoseconds: 500_000_000)
    let sent = fake.records("message").first, options = sent?["options"] as? [String: String]
    try check(sent?["images"] as? [String] == ["image/png"] && sent?["content"] as? String == "INK RULES\n\nTagged clusters: m1, m2", "the frozen prompt, the cluster line and the picture")
    try check(options?["model"] == "gemini-4-hydrogen" && options?["thought_level"] == "low", "the ink model at low")
    try check(fake.records("spawn").count == 1 && fake.records("spawn")[0]["model"] as? String == "acp", "acp, and no spare after a sketch")
    await provider.shutdown()
    try fake.nothingLeft()
}

/// Only the events and updates on the route's list pass; anything else ends the pass, in both modes.
private func unknownChecks(tmp: URL) async throws {
    let fake = try FakeAgy(tmp), provider = fake.provider()
    for marker in ["SIMULATE_EVENT_TOOL", "SIMULATE_EVENT_PERMISSION", "SIMULATE_LOOSE_INIT"] {
        try await expectError(marker, matching: says("more than answer")) { _ = try await collect(provider.stream(try request(marker))) }
    }
    let same = try await collect(provider.stream(try request("SIMULATE_SAME_INIT")))
    try check(same.usage.output == 5, "the same init again is harmless")
    for marker in ["SIMULATE_METHOD", "SIMULATE_MALFORMED", "SIMULATE_STRAY"] {
        try await expectError(marker, matching: says("more than answer")) { _ = try await collect(provider.stream(try pictured(marker))) }
    }
    let before = fake.records("message").count
    try await expectError("unknown update before the prompt", matching: says("more than answer")) { _ = try await collect(provider.stream(try pictured("x", model: "nosy"))) }
    try check(fake.records("message").count == before, "and nothing is sent")
    await provider.shutdown()
    try fake.nothingLeft()
}

/// A helper of the child that holds its output open ends with it, at the timeout and at a cancel.
private func helperChecks(tmp: URL) async throws {
    let fake = try FakeAgy(tmp)
    func gone() async throws {
        try await Task.sleep(nanoseconds: 300_000_000)
        for record in fake.records("helper") {
            try check(kill(Int32(record["helper"] as! Int), 0) == -1 && errno == ESRCH, "helper is gone")
        }
    }
    // With the child still there, and with it gone and only the helper holding on.
    let asks = ["SIMULATE_HELPER", "SIMULATE_HELPER_ORPHAN"].flatMap { marker in [{ try request(marker) }, { try pictured(marker) }] }
    for make in asks {
        let timed = fake.provider(timeout: 1), started = Date()
        try await expectError("timeout with a helper", matching: says("did not answer in time")) { _ = try await collect(timed.stream(try make())) }
        try check(-started.timeIntervalSinceNow < 4, "the timeout holds: \(-started.timeIntervalSinceNow) s")
        await timed.shutdown()
        let provider = fake.provider(), stream = provider.stream(try make())
        let reader = Task { () -> Bool in do { _ = try await collect(stream); return false } catch { return true } }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let cancelled = Date()
        await provider.cancelStream()
        try check(await reader.value, "cancel ends the stream")
        try check(-cancelled.timeIntervalSinceNow < 3, "cancel holds: \(-cancelled.timeIntervalSinceNow) s")
        await provider.shutdown()
    }
    try check(fake.records("helper").count == 2 * asks.count, "every pass had its helper")
    try await gone()
    try fake.nothingLeft()
}

let antigravitySuite: [AsyncCheck] = [
    AsyncCheck("antigravity.models", "antigravity") { try await withTempFolder { try await modelChecks(tmp: $0) } },
    AsyncCheck("antigravity.stream", "antigravity") { try await withTempFolder { try await streamChecks(tmp: $0) } },
    AsyncCheck("antigravity.failures", "antigravity") { try await withTempFolder { try await failureChecks(tmp: $0) } },
    AsyncCheck("antigravity.lifecycle", "antigravity") { try await withTempFolder { try await lifecycleChecks(tmp: $0) } },
    AsyncCheck("antigravity.sketch-spare", "antigravity") { try await withTempFolder { try await sketchSpareChecks(tmp: $0) } },
    AsyncCheck("antigravity.sketch-picture", "antigravity") { try await withTempFolder { try await sketchPictureChecks(tmp: $0) } },
    AsyncCheck("antigravity.pictures", "antigravity") { try await withTempFolder { try await pictureChecks(tmp: $0) } },
    AsyncCheck("antigravity.unknown", "antigravity") { try await withTempFolder { try await unknownChecks(tmp: $0) } },
    AsyncCheck("antigravity.helpers", "antigravity") { try await withTempFolder { try await helperChecks(tmp: $0) } },
]
