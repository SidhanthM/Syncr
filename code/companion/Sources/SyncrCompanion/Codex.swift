import Foundation
import Darwin

/// No credentials are read: pi owns OAuth, refresh, and transport. The child has no tools,
/// extensions, MCP, repository context or persisted session.
public struct CodexProvider: CompanionProvider, Sendable {
    public let executable: String
    private let streamingRPC: PersistentCodexRPC
    public init(executable: String = CodexProvider.locatePi(), trace: (@Sendable (String) -> Void)? = nil) { self.executable = executable; streamingRPC = PersistentCodexRPC(executable: executable, trace: trace) }
    public func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        if request.input.web || !FileManager.default.isExecutableFile(atPath: executable) { return CodexCLIProvider().stream(request) }
        return streamingRPC.stream(request)
    }
    /// pi draws, Web or not: an ink request never asks for Web, so a Web answer may still end with a brief.
    public func carriesInk(_ request: StreamRequest) -> Bool { FileManager.default.isExecutableFile(atPath: executable) }
    public func cancelStream() async { await streamingRPC.cancelCurrent() }
    public func warmUp(model: String) { if FileManager.default.isExecutableFile(atPath: executable) { streamingRPC.warm() } }
    public func shutdown() async { await streamingRPC.shutdown() }
    public func streamPreview(_ request: StreamRequest) throws -> String {
        if request.input.web || !FileManager.default.isExecutableFile(atPath: executable) { return try CodexCLIProvider().streamPreview(request) }
        let object: [String: Any] = ["executable": executable, "mode": "rpc", "persistent": true, "noSession": true, "tools": [], "extensions": [], "mcp": false, "systemPrompt": PersistentCodexRPC.system, "resetPerPass": "new_session", "provider": "openai-codex", "model": request.model, "thinking": Effort.pi(request.purpose), "autoRetry": false, "autoCompaction": false, "prompt": request.system + "\n\n" + request.prompt, "images": request.images.map(\.summary)]
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]), as: UTF8.self)
    }
    public static func locatePi() -> String { locate("pi", or: "/opt/homebrew/bin/pi") }
    static func locate(_ name: String, or fallback: String) -> String {
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/opt/homebrew/bin:/usr/bin").split(separator: ":").map(String.init) + [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path]
        return paths.map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) } ?? fallback
    }
    public func signInState() async -> String {
        if !FileManager.default.isExecutableFile(atPath: executable) { return await CodexCLIProvider().signInState() }
        do {
            let data = try await ChildProcess.output(of: executable, ["auth", "check", "--provider", "openai-codex", "--no-refresh"], timeout: 30)
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "ready" ? "Signed in with Codex (pi)" : "Sign in with pi /login"
        } catch { return "Sign in with pi /login" }
    }
    public func models() async throws -> [ProviderModel] {
        if !FileManager.default.isExecutableFile(atPath: executable) { return try await CodexCLIProvider().models() }
        let result = try await modelRecord()
        guard let root = result["data"] as? [String: Any], let rows = root["models"] as? [[String: Any]] else { throw CompanionError.invalid("pi model list") }
        return rows.filter { $0["provider"] as? String == "openai-codex" }.compactMap { row in
            guard let id = row["id"] as? String else { return nil }
            let cost = row["cost"] as? [String: Any]
            return ProviderModel(id: id, name: row["name"] as? String ?? id, inputCost: cost?["input"] as? Double, outputCost: cost?["output"] as? Double)
        }
    }
    package static func newestSol(_ models: [ProviderModel]) -> String? {
        models.filter { $0.id.lowercased().contains("sol") }.sorted { $0.id.compare($1.id, options: .numeric) == .orderedDescending }.first?.id
    }
    /// One throwaway child, asked for pi's model list and ended as soon as it answers.
    private func modelRecord() async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let child = ChildProcess()
                let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-companion-" + UUID().uuidString)
                do {
                    try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
                    defer { try? FileManager.default.removeItem(at: cwd) }
                    let timer = ChildProcess.timeout(180) { child.terminate() }; defer { timer.cancel() }
                    try child.launch(executable, ["--mode", "rpc", "--no-session", "--no-tools", "--no-extensions", "--no-mcp", "--no-skills", "--no-prompt-templates", "--no-themes", "--no-context-files", "--offline", "--system-prompt", "You are Syncr."], directory: cwd)
                    defer { child.end() }
                    try child.write(Data("{\"id\":\"models\",\"type\":\"get_available_models\"}\n".utf8))
                    var reader = LineReader(limit: 16 * 1024 * 1024, total: true, overflow: "pi stream limit")
                    while let line = try reader.next(from: child) {
                        guard !line.isEmpty, let record = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                        if record["type"] as? String == "response", record["success"] as? Bool == false { throw CompanionError.unavailable("pi rejected a companion command.") }
                        if record["id"] as? String == "models" { continuation.resume(returning: record); return }
                    }
                    throw CompanionError.unavailable("pi exited before completing the request.")
                } catch { child.terminate(); continuation.resume(throwing: error) }
            }
        }
    }
}
