import Foundation
import Darwin

/// Fallback when pi is absent, and for native subscription Web search. Codex owns the login.
/// User config, sessions, MCP/plugins/hooks, filesystem tools and agent spawning are disabled.
public struct CodexCLIProvider: CompanionProvider, Sendable {
    public let executable: String
    public init(executable: String = CodexProvider.locateCodex()) { self.executable = executable }
    public func carriesInk(_ request: StreamRequest) -> Bool { false }
    public func signInState() async -> String {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return "Codex is not installed. Install it, then open Settings again." }
        do { _ = try await ChildProcess.output(of: executable, ["login", "status"], timeout: 15); return "Signed in" }
        catch { return "Not signed in" }
    }
    private static let disabled = ["shell_tool", "unified_exec", "apps", "plugins", "hooks", "browser_use", "computer_use", "image_generation", "multi_agent", "view_image", "code_mode_host", "shell_snapshot", "workspace_dependencies", "tool_suggest", "sleep_tool", "unbounded_connection_retries"]
    private func arguments(model: String, web: Bool) -> [String] {
        var args = ["exec", "--json", "--ephemeral", "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check", "--sandbox", "read-only", "--model", model, "-c", "web_search=\"\(web ? "live" : "disabled")\"", "-c", "model_reasoning_effort=\"\(Effort.codexCLI)\"", "-c", "model_provider=\"openai\"", "-c", "check_for_update_on_startup=false", "-c", "project_doc_max_bytes=0"]
        for feature in Self.disabled { args += ["--disable", feature] }
        return args
    }
    /// Writes the images into the child's temporary folder and returns the arguments that attach them.
    private static func imageArguments(_ images: [NoteImage], in folder: URL) throws -> [String] {
        try images.enumerated().flatMap { i, image in
            let file = folder.appendingPathComponent("image-\(i)." + (image.mimeType == "image/png" ? "png" : "jpg"))
            try image.data.write(to: file); return ["--image", file.path]
        }
    }
    public func streamPreview(_ r: StreamRequest) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: ["executable": executable, "arguments": arguments(model: r.model, web: r.input.web) + ["-"], "stdin": r.system + "\n\n" + r.prompt, "images": r.images.map(\.summary), "route": "native Codex Web fallback; item-level streaming, not pi token deltas"], options: [.sortedKeys, .prettyPrinted]), as: UTF8.self)
    }
    public func stream(_ r: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let child = ChildProcess()
            continuation.onTermination = { reason in if case .cancelled = reason { child.cancel() } }
            DispatchQueue.global(qos: .utility).async {
                let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-web-" + UUID().uuidString)
                do {
                    try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
                    defer { try? FileManager.default.removeItem(at: cwd) }
                    let args = try arguments(model: r.model, web: r.input.web) + Self.imageArguments(r.images, in: cwd)
                    let timer = ChildProcess.timeout(180) { child.cancel() }; defer { timer.cancel() }
                    try child.launch(executable, args + ["-"], directory: cwd)
                    defer { child.end() }
                    try child.write(Data((r.system + "\n\n" + r.prompt).utf8)); child.closeInput()
                    var reader = LineReader(limit: 2*1024*1024, total: true, overflow: "Codex Web stream size"); var emitted=""; var completed=false
                    while let line = try reader.next(from: child) {
                        guard let obj=try JSONSerialization.jsonObject(with:line) as? [String:Any], let type=obj["type"] as? String else { throw CompanionError.invalid("Codex Web record") }
                        if type == "error" || type == "turn.failed" { throw CompanionError.unavailable("Codex could not search the web. Try again, or turn Web off.") }
                        if ["item.updated","item.completed"].contains(type), let item=obj["item"] as? [String:Any], item["type"] as? String == "agent_message", let text=item["text"] as? String {
                            guard text.hasPrefix(emitted) else { throw CompanionError.invalid("Codex replaced streamed output") }
                            continuation.yield(.text(String(text.dropFirst(emitted.count)))); emitted=text
                        }
                        if type == "turn.completed" {
                            completed=true
                            let u=obj["usage"] as? [String:Any] ?? [:]; let cached=u["cached_input_tokens"] as? Int ?? 0
                            continuation.yield(.usage(Usage(input:max(0,(u["input_tokens"] as? Int ?? 0)-cached),output:u["output_tokens"] as? Int ?? 0,cacheRead:cached,reported:u["input_tokens"] != nil)))
                        }
                    }
                    child.waitUntilExit()
                    guard completed, reader.pending.isEmpty, child.terminationStatus == 0 else { throw CompanionError.unavailable("Codex stopped before it finished. Try again.") }
                    continuation.finish()
                } catch { continuation.finish(throwing:error) }
            }
        }
    }
    public func models() async throws -> [ProviderModel] {
        let executable = self.executable
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let child = ChildProcess()
                do {
                    let timer = ChildProcess.timeout(30) { child.terminate() }; defer { timer.cancel() }
                    try child.launch(executable, ["app-server", "--stdio", "--disable", "apps", "--disable", "plugins", "--disable", "hooks"], directory: FileManager.default.temporaryDirectory)
                    defer { child.end() }
                    func send(_ object: [String: Any]) throws { try child.write(JSONSerialization.data(withJSONObject: object) + Data([10])) }
                    var reader = LineReader(limit: 4 * 1024 * 1024, total: true, overflow: "Codex catalog stream")
                    func response(_ id: Int) throws -> [String: Any] {
                        while true {
                            guard let line = try reader.next(from: child) else { throw CompanionError.invalid("Codex catalog stream") }
                            guard let r = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                            if r["id"] as? Int == id {
                                guard r["error"] == nil, let result = r["result"] as? [String: Any] else { throw CompanionError.invalid("Codex catalog response") }
                                return result
                            }
                        }
                    }
                    try send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "syncr-companion", "version": "1"]]])
                    _ = try response(1); try send(["method": "initialized"])
                    var models: [ProviderModel] = []; var cursor: String?
                    for page in 0..<100 {
                        var params: [String: Any] = ["limit": 100, "includeHidden": true]; if let cursor { params["cursor"] = cursor }
                        try send(["id": page + 2, "method": "model/list", "params": params]); let r = try response(page + 2)
                        guard let rows = r["data"] as? [[String: Any]] else { throw CompanionError.invalid("Codex catalog rows") }
                        models += rows.compactMap { row in guard let id = row["model"] as? String else { return nil }; return ProviderModel(id: id, name: row["displayName"] as? String ?? id) }
                        guard let next = r["nextCursor"] as? String else { continuation.resume(returning: models); return }
                        guard next != cursor else { throw CompanionError.invalid("Codex catalog cursor") }; cursor = next
                    }
                    throw CompanionError.invalid("Codex catalog page limit")
                } catch { child.terminate(); continuation.resume(throwing: error) }
            }
        }
    }
}
