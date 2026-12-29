import Foundation

/// What is known of the Claude Code CLI on this Mac: whether it is there and its version. Nothing about its sign-in, plan or limits.
public enum ClaudeCodeStatus: Equatable, Sendable {
    case missing, unreadable, outdated(String), ready(String)
}

/// The Claude Code CLI, signed in to and paid for in the person's own terminal. One process answers one request: no tools, MCP
/// servers, hooks, CLAUDE.md files or saved session. Model IDs are `claude-code/<alias>`.
public final class ClaudeCodeProvider: CompanionProvider, @unchecked Sendable {
    public static let prefix = "claude-code/"
    /// The first version with `--permission-prompts none`.
    public static let minimumVersion = "2.1.259"
    /// What the CLI takes by name; it cannot be asked for a list.
    public static let offered = ["Opus", "Sonnet", "Haiku", "Fable"].map {
        ProviderModel(id: prefix + $0.lowercased(), name: "Claude \($0) (Claude Code)", levels: ["low", "medium", "high", "xhigh", "max"])
    }

    /// Process-wide cache for default (`folders == nil`) lookups so Settings and engines do not spawn duplicate `claude --version` probes.
    private actor SharedProbe {
        private var cached: (status: ClaudeCodeStatus, path: String?)?
        private var inFlight: Task<(ClaudeCodeStatus, String?), Never>?

        func check(fresh: Bool) async -> (ClaudeCodeStatus, String?) {
            if fresh { cached = nil; inFlight = nil }
            if let cached, case .ready = cached.status, let path = cached.path, FileManager.default.isExecutableFile(atPath: path) {
                return cached
            }
            if let inFlight { return await inFlight.value }
            let task = Task { await ClaudeCodeProvider.probe(folders: nil) }
            inFlight = task
            let result = await task.value
            inFlight = nil
            cached = result
            return result
        }
    }
    private static let sharedProbe = SharedProbe()

    private let folders: [String]?, timeout: TimeInterval
    private let lock = NSLock()
    private var ready: String?

    public convenience init() { self.init(folders: nil) }
    /// `folders`: where to look for `claude`, instead of the usual places.
    package init(folders: [String]?, timeout: TimeInterval = 180) { self.folders = folders; self.timeout = timeout }

    /// Asks each `claude` found for its version; the first that is new enough is the one used.
    /// With default folders, caches a ready binary and coalesces concurrent probes unless `fresh` is true.
    public func status(fresh: Bool = false) async -> ClaudeCodeStatus {
        let (found, path): (ClaudeCodeStatus, String?)
        if let folders {
            (found, path) = await Self.probe(folders: folders)
        } else {
            (found, path) = await Self.sharedProbe.check(fresh: fresh)
        }
        lock.withLock { ready = path }
        return found
    }
    private static func probe(folders custom: [String]?) async -> (ClaudeCodeStatus, String?) {
        let folders = custom ?? ChildProcess.searchPath + [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/local").path]
        var found: ClaudeCodeStatus = .missing
        for path in folders.map({ $0 + "/claude" }) where FileManager.default.isExecutableFile(atPath: path) {
            guard let data = try? await ChildProcess.output(of: path, ["--version"], timeout: 5),
                  let version = Self.version(String(decoding: data, as: UTF8.self)) else { if found == .missing { found = .unreadable }; continue }
            if version.compare(Self.minimumVersion, options: .numeric) != .orderedAscending {
                return (.ready(version), path)
            }
            if case .outdated = found {} else { found = .outdated(version) }
        }
        return (found, nil)
    }
    /// "2.1.357 (Claude Code)" is 2.1.357.
    private static func version(_ text: String) -> String? {
        guard let word = text.split(whereSeparator: \.isWhitespace).first else { return nil }
        let parts = word.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 3 && parts.allSatisfy { Int($0) != nil } ? String(word) : nil
    }
    private func executable() async throws -> String {
        if let path = lock.withLock({ ready }), FileManager.default.isExecutableFile(atPath: path) { return path }
        let status = await status()
        if let path = lock.withLock({ ready }) { return path }
        if case .outdated(let version) = status { throw CompanionError.unavailable("Claude Code \(version) is too old. Update it to \(Self.minimumVersion) or later.") }
        throw CompanionError.unavailable("Claude Code was not found on this Mac. Install it, then check again in Settings, under Providers.")
    }

    public func signInState() async -> String { if case .ready = await status() { return "Signed in" }; return "Not signed in" }
    public func models() async throws -> [ProviderModel] {
        guard case .ready = await status() else { return [] }
        return Self.offered
    }
    public var supportsConcurrentStreams: Bool { true }
    /// A process has to start first, and a second one beside it would spend the plan twice.
    public func inkDeadlines(model: String) -> InkDeadlines? { InkDeadlines(hedge: 1e6, firstByte: 90, stall: 60, attempts: 1) }

    private static func arguments(_ request: StreamRequest, system: String) -> [String] {
        ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
         "--model", String(request.model.dropFirst(prefix.count)), "--effort", ["off", "minimal"].contains(request.effort) ? "low" : request.effort,
         "--system-prompt-file", system, "--tools", "", "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence",
         // The person's own settings say how Claude Code signs in; the rest of what they set is switched off.
         "--setting-sources", "user", "--settings", #"{"disableAllHooks":true,"outputStyle":"default","env":{"CLAUDE_CODE_DISABLE_CLAUDE_MDS":"1"}}"#,
         "--permission-mode", "default", "--permission-prompts", "none"]
    }
    public func streamPreview(_ request: StreamRequest) throws -> String {
        let object: [String: Any] = ["executable": "claude", "arguments": Self.arguments(request, system: "<system>"), "system": request.system, "text": request.prompt,
                                     "images": request.images.map(\.summary)]
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]), as: UTF8.self)
    }

    public func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let child = ChildProcess()
            request.trace?.mark(.providerStart); request.trace?.fact("cold", "1"); request.trace?.fact("thinking", request.effort)
            let task = Task { [self] in
                do {
                    let path = try await executable()
                    try Task.checkCancellation()
                    DispatchQueue.global(qos: .userInitiated).async { [self] in
                        do { try run(path, request, child) { continuation.yield($0) }; continuation.finish() }
                        catch { continuation.finish(throwing: error) }
                    }
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { if case .cancelled = $0 { task.cancel(); child.cancel() } }
        }
    }
    /// One request from start to end, on the caller's thread.
    private func run(_ path: String, _ request: StreamRequest, _ child: ChildProcess, _ yield: (ProviderStreamEvent) -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-claude-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let system = folder.appendingPathComponent("system.txt")
        try Data(request.system.utf8).write(to: system)
        let content: [[String: Any]] = [["type": "text", "text": request.prompt]] + request.images.map {
            ["type": "image", "source": ["type": "base64", "media_type": $0.mimeType, "data": $0.data.base64EncodedString()]]
        }
        let message = try JSONSerialization.data(withJSONObject: ["type": "user", "message": ["role": "user", "content": content]]) + Data([10])
        let late = Late()
        let timer = ChildProcess.timeout(timeout) { late.set(); child.cancel() }; defer { timer.cancel() }
        try child.launch(path, Self.arguments(request, system: system.path), directory: folder)
        defer { child.end() }
        request.trace?.mark(.childReady)
        child.send(message); child.closeInputAfterSends()
        request.trace?.mark(.promptSent)
        var reader = LineReader(limit: 16 * 1024 * 1024, total: true, overflow: "Claude Code stream size"), wrote = false, finished = false
        while let line = try reader.next(from: child) {
            guard !line.isEmpty else { continue }
            guard let record = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw CompanionError.invalid("Claude Code record") }
            request.trace?.mark(.firstRecord)
            switch record["type"] as? String {
            case "stream_event":
                let event = record["event"] as? [String: Any] ?? [:], delta = event["delta"] as? [String: Any] ?? [:]
                // It asks again by itself when a connection breaks: what was already shown cannot be taken back.
                if event["type"] as? String == "message_start", wrote { throw CompanionError.unavailable("Claude Code lost its connection before it finished. Try again.") }
                if delta["type"] as? String == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                    wrote = true; request.trace?.mark(.firstText); yield(.text(text))
                }
                if delta["stop_reason"] as? String == "max_tokens" { throw CompanionError.unavailable("The answer was cut off.") }
                if delta["stop_reason"] as? String == "refusal" { throw CompanionError.unavailable("The model refused this request.") }
            case "assistant":
                if let error = record["error"] as? String { throw Self.failure(error) }
            case "result":
                if let usage = record["usage"] as? [String: Any] {
                    func count(_ key: String) -> Int { usage[key] as? Int ?? 0 }
                    yield(.usage(Usage(input: count("input_tokens"), output: count("output_tokens"), cacheRead: count("cache_read_input_tokens"), cacheWrite: count("cache_creation_input_tokens"))))
                }
                guard record["is_error"] as? Bool != true, record["subtype"] as? String == "success" else { throw Self.failure("") }
                finished = true
            default: break
            }
        }
        guard finished else { throw CompanionError.unavailable(late.isSet ? "Claude Code did not answer in time. Try again." : "Claude Code stopped before it finished. Try again.") }
    }
    private static func failure(_ kind: String) -> CompanionError {
        switch kind {
        case "authentication_failed", "oauth_org_not_allowed": .unavailable("Claude Code is not signed in. Run claude in Terminal and sign in there.")
        case "billing_error", "rate_limit": .unavailable("Claude Code’s plan or rate limit is used up.")
        default: .unavailable("Claude Code could not answer. Try it in Terminal to see why.")
        }
    }
    private final class Late: @unchecked Sendable {
        private let lock = NSLock(); private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }
}

/// Sends each request where its model's ID says: `claude-code/…` to the Claude Code CLI, any other to pi-ai.
public struct CompanionRouter: CompanionProvider {
    private let piAI: any CompanionProvider, claudeCode: (any CompanionProvider)?
    /// `claudeCode` is nil while it is switched off.
    public init(piAI: any CompanionProvider, claudeCode: (any CompanionProvider)?) { self.piAI = piAI; self.claudeCode = claudeCode }

    private func route(_ model: String) throws -> any CompanionProvider {
        guard model.hasPrefix(ClaudeCodeProvider.prefix) else { return piAI }
        guard let claudeCode else { throw CompanionError.unavailable("Claude Code is switched off. Switch it on in Settings, under Providers, or choose another model.") }
        return claudeCode
    }
    public func signInState() async -> String {
        let state = await piAI.signInState()
        if !state.hasPrefix("Signed in"), let claudeCode, await claudeCode.signInState().hasPrefix("Signed in") { return "Signed in" }
        return state
    }
    /// Both lists or neither: half a list would look like the other models had been withdrawn.
    public func models() async throws -> [ProviderModel] {
        async let pi = piAI.models()
        async let cli = claudeCode?.models() ?? []
        return try await pi + cli
    }
    public func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        do { return try route(request.model).stream(request) } catch { return AsyncThrowingStream { $0.finish(throwing: error) } }
    }
    public func streamPreview(_ request: StreamRequest) throws -> String { try route(request.model).streamPreview(request) }
    public func cancelStream() async { await piAI.cancelStream(); await claudeCode?.cancelStream() }
    public func warmUp(model: String) { try? route(model).warmUp(model: model) }
    public func shutdown() async { await piAI.shutdown(); await claudeCode?.shutdown() }
    public var supportsConcurrentStreams: Bool { true }
    public func inkDeadlines(model: String) -> InkDeadlines? { try? route(model).inkDeadlines(model: model) }
}
