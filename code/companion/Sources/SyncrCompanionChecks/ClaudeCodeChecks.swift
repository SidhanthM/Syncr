import Foundation
import SyncrCompanion
import SyncrCheckKit

// The Claude Code route against a stand-in `claude` that keeps what it was sent. No model, sign-in or network.

/// Writes a `claude` that reports `version` and answers with `lines`; what it was sent is kept beside it.
private func fake(_ folder: URL, version: String = "2.1.357 (Claude Code)", lines: [String] = [], then: String = "") throws -> URL {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try lines.map { $0 + "\n" }.joined().write(to: folder.appendingPathComponent("answer"), atomically: true, encoding: .utf8)
    let script = """
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo "\(version)"; exit 0; fi
    here="$(dirname "$0")"
    printf '%s\\n' "$@" > "$here/arguments"
    while [ $# -gt 0 ]; do if [ "$1" = "--system-prompt-file" ]; then cp "$2" "$here/system"; fi; shift; done
    ls -A > "$here/listing"
    cat > "$here/sent"
    cat "$here/answer"
    \(then)
    """
    let file = folder.appendingPathComponent("claude")
    try script.write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    return folder
}
private let start = #"{"type":"stream_event","event":{"type":"message_start","message":{}}}"#
private let done = #"{"type":"result","subtype":"success","is_error":false,"usage":{"input_tokens":2,"cache_creation_input_tokens":639,"cache_read_input_tokens":5,"output_tokens":6}}"#
private func text(_ words: String) -> String { #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(words)"}}}"# }
private func stop(_ reason: String) -> String { #"{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"\#(reason)"}}}"# }
private func collect(_ provider: any CompanionProvider, _ request: StreamRequest) async throws -> (text: String, usage: Usage?) {
    var text = "", usage: Usage?
    for try await event in provider.stream(request) { switch event { case .text(let delta): text += delta; case .usage(let value): usage = value } }
    return (text, usage)
}
private func says(_ words: String) -> (any Error) -> Bool { { String(describing: $0).contains(words) } }

private func routeChecks(tmp: URL) async throws {
    let folder = try fake(tmp.appendingPathComponent("good"), lines: [#"{"type":"system","subtype":"init"}"#, start, text("Hel"), text("lo"), stop("end_turn"), done])
    let provider = ClaudeCodeProvider(folders: [tmp.path, folder.path])
    var request = try StreamRequest(model: "claude-code/opus", input: RequestInput(markdown: "cache", images: [NoteImage(id: "p", data: Data([1, 2, 3]))]))
    request.effort = "off"
    let answer = try await collect(provider, request)
    try check(answer.text == "Hello" && answer.usage == Usage(input: 2, output: 6, cacheRead: 5, cacheWrite: 639), "text and usage: \(answer)")
    func kept(_ name: String) throws -> String { try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }
    let arguments = try kept("arguments").components(separatedBy: "\n")
    func after(_ flag: String) -> String? { arguments.firstIndex(of: flag).map { arguments[$0 + 1] } }
    try check(after("--model") == "opus" && after("--effort") == "low" && after("--tools") == "" && arguments.contains("--strict-mcp-config") && arguments.contains("--no-session-persistence"),
              "no tools, no servers, nothing saved, and the least effort it has: \(arguments)")
    try check(!arguments.contains { $0.contains("cache") } && (try kept("system")) == request.system && (try kept("listing")) == "system.txt\n", "the note is not on the command line, and it runs in an empty folder")
    let sent = try JSONSerialization.jsonObject(with: Data(kept("sent").utf8)) as? [String: Any]
    let content = (sent?["message"] as? [String: Any])?["content"] as? [[String: Any]]
    try check(content?.first?["text"] as? String == request.prompt && (content?.last?["source"] as? [String: Any])?["data"] as? String == "AQID", "the prompt, then the picture")
    let models = try await provider.models()
    try check(models.map(\.id) == ["opus", "sonnet", "haiku", "fable"].map { "claude-code/" + $0 } && models[0].levels == ["low", "medium", "high", "xhigh", "max"], "models: \(models)")
    let picked = try ModelSettings.defaults(from: models)
    try check(picked.gate == "claude-code/haiku" && picked.answer == "claude-code/sonnet", "Haiku reads along and Sonnet answers unless told otherwise: \(picked)")
}

private func failureChecks(tmp: URL) async throws {
    let request = try StreamRequest(model: "claude-code/sonnet", input: RequestInput(markdown: "cache"))
    for (name, lines, words) in [
        ("signed-out", [#"{"type":"assistant","error":"authentication_failed","message":{}}"#], "not signed in"),
        ("limit", [#"{"type":"assistant","error":"rate_limit","message":{}}"#], "limit is used up"),
        ("refused", [start, stop("refusal")], "refused"), ("cut", [start, text("half"), stop("max_tokens")], "cut off"),
        ("again", [start, text("half"), start, text("half and more"), done], "lost its connection"),
        ("error", [#"{"type":"result","subtype":"error_during_execution","is_error":true}"#], "could not answer"),
        ("died", [start, text("half")], "stopped before it finished")] {
        let provider = ClaudeCodeProvider(folders: [try fake(tmp.appendingPathComponent(name), lines: lines).path])
        try await expectError(name, matching: says(words)) { _ = try await collect(provider, request) }
    }
    let old = try fake(tmp.appendingPathComponent("old"), version: "2.1.90 (Claude Code)"), odd = try fake(tmp.appendingPathComponent("odd"), version: "hello")
    let new = try fake(tmp.appendingPathComponent("new"))
    var states: [ClaudeCodeStatus] = []
    for folders in [[tmp], [odd], [old], [odd, old, new]] { states.append(await ClaudeCodeProvider(folders: folders.map(\.path)).status()) }
    try check(states == [.missing, .unreadable, .outdated("2.1.90"), .ready("2.1.357")], "what is found: \(states)")
    try await expectError("too old", matching: says("too old")) { _ = try await collect(ClaudeCodeProvider(folders: [old.path]), request) }
    try await expectError("not there", matching: says("was not found")) { _ = try await collect(ClaudeCodeProvider(folders: [tmp.path]), request) }

    // Stop and the time limit both end the process.
    let slow = try fake(tmp.appendingPathComponent("slow"), lines: [start, text("half")], then: "exec sleep 20")
    let started = Date()
    try await expectError("late", matching: says("in time")) { _ = try await collect(ClaudeCodeProvider(folders: [slow.path], timeout: 0.5), request) }
    let provider = ClaudeCodeProvider(folders: [slow.path])
    let reader = Task { try await collect(provider, request) }
    try await Task.sleep(nanoseconds: 300_000_000); reader.cancel(); _ = try? await reader.value
    try check(Date().timeIntervalSince(started) < 8, "neither waits for the process: \(Date().timeIntervalSince(started))")
}

/// The model's ID says who is asked.
private func routerChecks(tmp: URL) async throws {
    let cli = ClaudeCodeProvider(folders: [try fake(tmp.appendingPathComponent("cli"), lines: [start, text("cli"), done]).path])
    func piAI(_ signedIn: Bool = true) -> PiAIProvider { PiAIProvider(helper: PiAIHelper(store: PiAIMemoryStore(signedIn ? ["faux": "{\"type\":\"api_key\",\"key\":\"k\"}"] : [:]), arguments: ["--faux"])) }
    let both = CompanionRouter(piAI: piAI(), claudeCode: cli)
    let plan = try StreamRequest(model: "faux/faux-large", input: RequestInput(markdown: "cache", instruction: "faux:say plan"))
    let code = try StreamRequest(model: "claude-code/haiku", input: RequestInput(markdown: "cache"))
    async let first = collect(both, plan), second = collect(both, code)
    let answers = try await [first.text, second.text]
    try check(answers == ["plan", "cli"], "two jobs, two sources, at once: \(answers)")
    let offered = try await both.models().map(\.id)
    try check(offered == ["faux/faux-large", "claude-code/opus", "claude-code/sonnet", "claude-code/haiku", "claude-code/fable"], "one list: \(offered)")
    try check(both.inkDeadlines(model: code.model)?.attempts == 1 && both.inkDeadlines(model: plan.model) == nil, "each route's own patience")
    let off = CompanionRouter(piAI: piAI(false), claudeCode: nil)
    try await expectError("switched off", matching: says("switched off")) { _ = try await collect(off, code) }
    let states = await [off.signInState(), CompanionRouter(piAI: piAI(false), claudeCode: cli).signInState()]
    try check(states == ["Not signed in", "Signed in"], "Claude Code alone is enough: \(states)")
}

let claudeCodeSuite: [AsyncCheck] = [
    AsyncCheck("claude-code.route", "claude-code") { try await withTempFolder { try await routeChecks(tmp: $0) } },
    AsyncCheck("claude-code.failures", "claude-code") { try await withTempFolder { try await failureChecks(tmp: $0) } },
    AsyncCheck("claude-code.router", "claude-code") { try await withTempFolder { try await routerChecks(tmp: $0) } },
]
