import Foundation
import Darwin
import SyncrCompanion
import SyncrCheckKit

// The pi-ai route against the real helper running pi-ai's fake provider (`--faux`), and against a helper that dies or stalls.
// No model is called and the Keychain is never touched. They need `npm ci` in `code/companion-helper`.

private func helper(_ store: PiAIMemoryStore, cancelGrace: TimeInterval = 2, passTimeout: TimeInterval = 60, idleTimeout: TimeInterval = 60) -> PiAIHelper {
    PiAIHelper(store: store, arguments: ["--faux"], cancelGrace: cancelGrace, passTimeout: passTimeout, idleTimeout: idleTimeout)
}
private func signedIn() -> PiAIMemoryStore { PiAIMemoryStore(["faux": "{\"type\":\"api_key\",\"key\":\"k\"}"]) }
private func request(_ text: String, model: String = "faux/faux-large", purpose: StreamPurpose = .answer, ink: InkSupport? = nil) throws -> StreamRequest {
    var request = try StreamRequest(model: model, input: RequestInput(markdown: "cache"), purpose: purpose, ink: ink)
    request.changed = text
    request.context = ""
    return request
}
private func collect(_ provider: PiAIProvider, _ request: StreamRequest) async throws -> (text: String, usage: Usage?) {
    var text = "", usage: Usage?
    for try await event in provider.stream(request) {
        switch event { case .text(let delta): text += delta; case .usage(let value): usage = value }
    }
    return (text, usage)
}
private func says(_ words: String) -> (any Error) -> Bool { { if case CompanionError.unavailable(let message) = $0 { return message.contains(words) }; return false } }
private func gone(_ pid: Int32) async throws -> Bool {
    for _ in 0..<200 { if Darwin.kill(pid, 0) == -1 { return true }; try await Task.sleep(nanoseconds: 10_000_000) }
    return false
}

/// Sign in over the pipe, list, ask, fail, sign out.
private func routeChecks() async throws {
    let store = PiAIMemoryStore()
    let provider = PiAIProvider(helper: helper(store))
    let before = await provider.signInState()
    try check(before == "Not signed in to any pi-ai provider", "signed out: \(before)")
    let none = try await provider.models()
    try check(none.isEmpty, "no models before a sign-in")
    try await expectError("asked with nothing stored", matching: says("Sign in to faux")) { _ = try await collect(provider, try request("faux:say hi")) }
    let offered = try await provider.providers()
    try check(offered == [PiAIProviderInfo(id: "faux", name: "faux", oauth: "Faux plan", subscription: true, apiKey: "Faux key")], "offered: \(offered)")

    var seen: [String] = [], last: PiAISignInEvent?
    for await event in provider.signIn(provider: "faux", method: .oauth) {
        switch event {
        case .openURL(let url, _): seen.append(url.absoluteString)
        case .deviceCode(let code, _): seen.append(code)
        case .prompt(let prompt): seen.append(prompt.kind.rawValue); await provider.answer(prompt, with: "stale")
        default: break
        }
        last = event
    }
    try check(seen == ["https://example.org/sign-in", "ABCD-1234", "manual_code"] && last == .done, "sign-in events: \(seen) \(String(describing: last))")
    func credential() throws -> [String: Any]? { try store.read("faux").flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
    let stored = try credential()
    try check(stored?["type"] as? String == "oauth" && stored?["refresh"] as? String == store.deviceID(), "stored by the app, naming this installation")
    let signed = try provider.signedInProviders(), state = await provider.signInState()
    try check(signed == ["faux"] && state == "Signed in with pi-ai (faux)", "signed in: \(state)")

    let models = try await provider.models()
    // faux-small takes no pictures, so it is left out.
    try check(models.map(\.id) == ["faux/faux-large"] && models[0].name == "Faux large (faux)", "models: \(models)")
    let answer = try await collect(provider, try request("faux:say one two three"))
    try check(answer.text == "one two three" && (answer.usage?.output ?? 0) > 0, "answer: \(answer)")
    // The token was already expired, so that ask refreshed it through the pipe.
    let refreshed = try credential()?["access"] as? String
    try check(refreshed == "refreshed", "the refreshed credential came back to the store")

    let words = try await collect(provider, try request("faux:see"))
    let sent = try JSONSerialization.jsonObject(with: Data(words.text.utf8)) as? [String: Any]
    // The process was started with a stray key in its own environment.
    let allowed: Set = ["PATH", "HOME", "USER", "TMPDIR", "LANG", "__CF_USER_TEXT_ENCODING"]
    let environment = sent?["environment"] as? [String] ?? []
    try check(Set(environment).isSubset(of: allowed) && environment.contains("PATH"), "environment allow list: \(environment)")
    try check(sent?["system"] as? String == StreamRequest.instructions && sent?["reasoning"] as? String == "low", "system first and unchanged; low for words")
    var sketch = try request("faux:see", purpose: .ink, ink: fakeInk())
    sketch.images = [NoteImage(id: "ink-page", data: Data([1, 2, 3]))]
    let drawn = try await collect(provider, sketch)
    let ink = try JSONSerialization.jsonObject(with: Data(drawn.text.utf8)) as? [String: Any]
    try check(ink?["system"] as? String == "INK RULES − exactly\n" && ink?["images"] as? Int == 1 && ink?["reasoning"] is NSNull, "the frozen prompt, the picture and the least effort: \(drawn.text)")

    try await expectError("limit", matching: says("limit is used up")) { _ = try await collect(provider, try request("faux:fail 429 usage limit reached")) }
    try await expectError("signed out", matching: says("Sign in to faux")) { _ = try await collect(provider, try request("faux:fail 401 nope")) }
    try await expectError("cut off", matching: says("cut off")) { _ = try await collect(provider, try request("faux:length")) }
    try await expectError("bare model id", matching: says("Pick a pi-ai model")) { _ = try await collect(provider, try request("faux:say hi", model: "faux-large")) }

    try await provider.signOut(provider: "faux")
    try check(store.list().isEmpty, "signed out")
}

/// The real engine over the route: words, then the sketch the answer asked for.
private func engineChecks() async throws {
    let provider = PiAIProvider(helper: helper(signedIn()))
    let engine = CompanionEngine(provider: provider, models: ModelSettings(gate: "faux/faux-small", answer: "faux/faux-large"))
    let line = "{\"type\":\"margin\",\"quote\":\"cache\",\"kind\":\"question\",\"text\":\"What fills it?\"}"
    var margins = 0, finished = false
    for await output in try await engine.events(for: .ask(RequestInput(markdown: "cache", instruction: "faux:say " + line)), at: 0) {
        if case .item(.margin) = output { margins += 1 }
        if case .finished = output { finished = true }
    }
    try check(margins == 1 && finished, "a margin note through the engine")
    await engine.shutdown()
}

private func cancelChecks() async throws {
    let shared = helper(signedIn(), idleTimeout: 0.3)
    let provider = PiAIProvider(helper: shared), other = PiAIProvider(helper: shared)
    var iterator = provider.stream(try request("faux:slow")).makeAsyncIterator()
    _ = try await iterator.next()
    let pid = await shared.processID ?? 0
    // A second ask runs while the first is still being written, and one provider's cancel leaves the other's alone.
    let beside = try await collect(other, try request("faux:say beside"))
    try check(beside.text == "beside", "two asks at once")
    let started = Date()
    await provider.cancelStream()
    try check(Date().timeIntervalSince(started) < 1.5, "cancel is answered, not killed")
    try await expectError("a cancelled stream went on to the end", matching: { $0 is CancellationError }) { while try await iterator.next() != nil {} }
    let alive = await shared.processID
    try check(alive == pid, "the helper outlives a cancel")
    let quit = try await gone(pid)
    try check(quit, "an idle helper ends when its input closes")
    let again = try await collect(provider, try request("faux:say back"))
    try check(again.text == "back", "a new helper after the idle one")
}

/// The ink schema goes to the helper only under `SYNCR_PI_STRICT=1`, as the host's bytes; refused, the ask is made again without it.
private func strictChecks() async throws {
    var sketch = try request("faux:see", purpose: .ink, ink: fakeInk())
    for flag in [false, true] {
        if flag { setenv("SYNCR_PI_STRICT", "1", 1) } else { unsetenv("SYNCR_PI_STRICT") }
        defer { unsetenv("SYNCR_PI_STRICT") }
        let provider = PiAIProvider(helper: helper(signedIn()))
        let seen = try await collect(provider, sketch).text
        // The order is the host's: a model writes properties as the schema lists them.
        try check(seen.contains("\"schema\":{\"z\":1,\"a\":") == flag && seen.contains("json_schema") == flag, "schema with the flag \(flag): \(seen)")
        _ = try provider.streamPreview(sketch)
        let words = try await collect(provider, try request("faux:see", ink: fakeInk())).text
        try check(!words.contains("json_schema"), "a text answer is never constrained")
    }
    let script = Bundle.module.url(forResource: "pi-helper-fake", withExtension: "mjs", subdirectory: "Fixtures")!.path
    sketch.changed = "refuse-schema"
    let second = try await collect(PiAIProvider(helper: PiAIHelper(store: signedIn(), script: script), strict: true), sketch)
    try check(second.text == "{\"frame\":\"graph\"}", "asked again without the schema: \(second.text)")
    // Both asks are in the meter.
    let engine = CompanionEngine(provider: PiAIProvider(helper: PiAIHelper(store: signedIn(), script: script), strict: true),
                                 models: ModelSettings(gate: "faux/a", answer: "faux/a", ink: "faux/a"))
    for await _ in try await engine.events(for: .sketch(RequestInput(markdown: "refuse-schema", instruction: "")), at: 0, ink: fakeInk()) {}
    let requests = await engine.meter().requests
    try check(requests == 2, "the refused ask is metered: \(requests)")
    await engine.shutdown()
}

private func failingHelperChecks() async throws {
    let script = Bundle.module.url(forResource: "pi-helper-fake", withExtension: "mjs", subdirectory: "Fixtures")!.path
    let broken = PiAIHelper(store: signedIn(), script: script, cancelGrace: 0.2)
    let provider = PiAIProvider(helper: broken)
    try await expectError("death", matching: says("stopped before finishing")) { _ = try await collect(provider, try request("die")) }
    let next = try await collect(provider, try request("fine"))
    try check(next.text == "half", "a new helper after one died")

    var iterator = provider.stream(try request("stall")).makeAsyncIterator()
    _ = try await iterator.next()
    let pid = await broken.processID ?? 0
    await provider.cancelStream()
    let killed = try await gone(pid)
    try check(killed, "a helper that ignores cancel is killed")

    let slow = PiAIProvider(helper: PiAIHelper(store: signedIn(), script: script, cancelGrace: 0.2, passTimeout: 0.3))
    try await expectError("stall", matching: says("did not answer in time")) { _ = try await collect(slow, try request("stall")) }
}

private func nodeChecks(tmp: URL) async throws {
    let missing = PiAIHelper(store: signedIn(), search: [tmp.path])
    var state = await PiAIProvider(helper: missing).signInState()
    try check(state.contains("Node is not installed"), "no node: \(state)")
    let node = tmp.appendingPathComponent("node")
    try Data("#!/bin/sh\necho v20.11.1\n".utf8).write(to: node)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: node.path)
    state = await PiAIProvider(helper: missing).signInState()
    try check(state.contains("v20.11.1 is too old"), "old node: \(state)")
    // Signing out needs no helper: works without Node and when helper/node_modules cannot start.
    let store = signedIn()
    try await PiAIProvider(helper: PiAIHelper(store: store, search: [tmp.path])).signOut(provider: "faux")
    try check(store.list().isEmpty, "signed out without Node")
    let brokenStore = signedIn()
    try await PiAIProvider(helper: PiAIHelper(store: brokenStore, script: tmp.appendingPathComponent("missing-helper.ts").path)).signOut(provider: "faux")
    try check(brokenStore.list().isEmpty, "signed out when helper is missing or cannot start")
}

let piAISuite: [AsyncCheck] = [
    AsyncCheck("pi-ai.route", "pi-ai") { setenv("ANTHROPIC_API_KEY", "stray", 1); defer { unsetenv("ANTHROPIC_API_KEY") }; try await routeChecks() },
    AsyncCheck("pi-ai.engine", "pi-ai") { try await engineChecks() },
    AsyncCheck("pi-ai.cancel", "pi-ai") { try await cancelChecks() },
    AsyncCheck("pi-ai.strict", "pi-ai") { try await strictChecks() },
    AsyncCheck("pi-ai.failing-helper", "pi-ai") { try await failingHelperChecks() },
    AsyncCheck("pi-ai.node", "pi-ai") { try await withTempFolder { try await nodeChecks(tmp: $0) } },
]
