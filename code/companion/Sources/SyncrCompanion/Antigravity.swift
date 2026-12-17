import Foundation
import Darwin

/// The owner's Antigravity sign-in, through the official `agy` tool in headless mode. No credentials are read: `agy` owns sign-in.
/// `agy` is a coding agent that saves what it is told, so each child gets a data folder of its own (`--gemini_dir`), removed with
/// it, holding an agent without the built-in prompt or tools and rules that deny whatever is left. A child serves one pass.
/// The headless stream mode takes words only, so a request with pictures goes through `agy acp` instead.
public struct AntigravityProvider: CompanionProvider, Sendable {
    /// Sent on every call. `low` is the lowest `agy` has.
    public static let effort = "low"
    public static let installCommand = "curl -fsSL https://antigravity.google/cli/install.sh | bash"
    public let executable: String
    private let pool: AgyPool

    public init(executable: String = AntigravityProvider.locateAgy()) { self.init(executable: executable, idleTimeout: 300, passTimeout: 180) }
    package init(executable: String, idleTimeout: TimeInterval, passTimeout: TimeInterval) {
        _ = Self.swept
        self.executable = executable
        pool = AgyPool(executable: executable, idleTimeout: idleTimeout, passTimeout: passTimeout)
    }
    /// What an app that crashed in the middle of a pass left behind, once per launch.
    private static let swept: Void = AgyChild.sweep()

    public static func locateAgy() -> String {
        CodexProvider.locate("agy", or: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path)
    }
    private var installed: Bool { FileManager.default.isExecutableFile(atPath: executable) }

    public func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        let refusal: String? = !installed ? "Antigravity is not installed. In Terminal: \(Self.installCommand)"
            : request.input.web ? "Web is not available with the Antigravity sign-in. Turn Web off."
            : nil
        guard let refusal else { return pool.stream(request) }
        return AsyncThrowingStream { $0.finish(throwing: CompanionError.unavailable(refusal)) }
    }
    public func cancelStream() async { await pool.cancelCurrent() }
    public func warmUp(model: String) { if installed { pool.warmUp(model) } }
    public func shutdown() async { await pool.shutdown() }
    public var supportsConcurrentStreams: Bool { true }

    static func prompt(_ request: StreamRequest) -> String { request.system + "\n\n" + request.prompt }
    public func streamPreview(_ request: StreamRequest) throws -> String {
        let object: [String: Any] = ["executable": executable, "mode": request.images.isEmpty ? "stream-json" : "acp", "images": request.images.map(\.summary), "childPerPass": true, "dataFolder": "temporary, removed after the pass", "tools": [], "systemPrompt": PersistentCodexRPC.system, "model": request.model, "effort": Self.effort, "prompt": Self.prompt(request)]
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]), as: UTF8.self)
    }

    /// A command that starts no conversation, in a data folder of its own.
    private func command(_ arguments: [String]) async throws -> Data {
        let folder = try AgyChild.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        return try await CodexProvider.command(executable, ["--gemini_dir=\(folder.path)", "--log-file=\(folder.path)/agy.log"] + arguments, timeout: 30)
    }
    public func signInState() async -> String {
        guard installed else { return "Antigravity is not installed. In Terminal: \(Self.installCommand)" }
        let usage = try? await command(["usage", "--json"])
        let status = usage.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["status"] as? String
        return status == "SUCCESS" ? "Signed in with Antigravity" : "Not signed in to Antigravity. In Terminal: agy"
    }
    public func models() async throws -> [ProviderModel] {
        guard installed else { return [] }
        return Self.models(listing: String(decoding: try await command(["models"]), as: UTF8.self))
    }
    /// `agy models` lists one line per model and level (`id-low<TAB>Name (Low)`), and refuses such an id beside `--effort`. So a model
    /// is its id without the level, offered only if it has the level this route sends. Ids without a level take no `--effort`.
    package static func models(listing: String) -> [ProviderModel] {
        listing.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t")
            guard parts.count == 2, parts[0].hasSuffix("-" + effort) else { return nil }
            let name = parts[1].components(separatedBy: " (").first ?? String(parts[1])
            return ProviderModel(id: String(parts[0].dropLast(effort.count + 1)), name: name)
        }
    }
}

/// Which way `agy` is run. The stream mode takes its model when it starts; an ACP child is told per session, so one spare serves all.
private enum AgyMode: Hashable, Sendable {
    case stream(model: String), acp
    init(_ request: StreamRequest) { self = request.images.isEmpty ? .stream(model: request.model) : .acp }
}

/// Spare children started ahead of their asks, one per model in use and one for pictures, and any active passes in flight.
fileprivate final class AgyPool: @unchecked Sendable {
    private struct ActivePass { var child: AgyChild?; var aborted: Error? }
    private let executable: String, idleTimeout: TimeInterval, passTimeout: TimeInterval
    private let worker = DispatchQueue(label: "dev.syncr.companion.agy", qos: .userInitiated, attributes: .concurrent)
    private let workerGroup = DispatchGroup()
    private let launcher = DispatchQueue(label: "dev.syncr.companion.agy-spare", qos: .utility)
    private let lock = NSLock()   // guards everything below
    private var spares: [AgyMode: AgyChild] = [:], starting = Set<AgyMode>()
    private var picturesUsed = false   // an ACP spare costs memory, so none is kept until a picture has been asked about
    private var active: [UUID: ActivePass] = [:]
    private var retired = false   // shut down, so no spare until the next ask
    init(executable: String, idleTimeout: TimeInterval, passTimeout: TimeInterval) { self.executable = executable; self.idleTimeout = idleTimeout; self.passTimeout = passTimeout }
    deinit { for child in spares.values { child.discard() } }

    /// Safe to call at every keystroke: it returns at once when a spare is there or coming.
    func warmUp(_ model: String) {
        if !model.isEmpty { warm(.stream(model: model)) }
        if lock.withLock({ picturesUsed }) { warm(.acp) }
    }
    private func start(_ mode: AgyMode) throws -> AgyChild {
        switch mode {
        case .stream(let model): return try AgyChild(executable: executable, model: model)
        case .acp: return try AgyChild(executable: executable, model: nil)
        }
    }
    private func warm(_ mode: AgyMode) {
        lock.lock(); defer { lock.unlock() }
        guard !retired, spares[mode] == nil, !starting.contains(mode) else { return }
        starting.insert(mode)
        launcher.async { [self] in
            let child = try? start(mode)
            lock.lock()
            starting.remove(mode)
            guard let child, !retired, spares[mode] == nil else { lock.unlock(); child?.discard(); return }
            spares[mode] = child
            lock.unlock()
            // A child is a spare once only, so finding the same one still here means it sat idle all along.
            launcher.asyncAfter(deadline: .now() + idleTimeout) { [weak self, weak child] in
                guard let self, let child else { return }
                self.lock.lock()
                let idle = self.spares[mode] === child
                if idle { self.spares[mode] = nil }
                self.lock.unlock()
                if idle { child.discard() }
            }
        }
    }

    func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let id = UUID()
            lock.lock()
            active[id] = ActivePass(); retired = false
            lock.unlock()
            continuation.onTermination = { [weak self] reason in if case .cancelled = reason { self?.abort(id, CancellationError()) } }
            request.trace?.mark(.providerStart)
            workerGroup.enter()
            worker.async { [self] in
                defer { workerGroup.leave() }
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + passTimeout)
                timer.setEventHandler { [weak self] in self?.abort(id, CompanionError.unavailable("Antigravity did not answer in time.")) }
                timer.resume()
                var child: AgyChild?, failure: Error?
                do {
                    let mode = AgyMode(request)
                    lock.lock()
                    let spare = spares.removeValue(forKey: mode)
                    if mode == .acp { picturesUsed = true }
                    lock.unlock()
                    var cold = false
                    if let spare, spare.isRunning { child = spare }
                    else { spare?.discard(); child = try start(mode); cold = true }
                    lock.lock()
                    active[id]?.child = child
                    let stop = active[id]?.aborted
                    lock.unlock()
                    if let stop { throw stop }
                    if mode == .acp { try runPictures(child!, request, cold: cold, continuation) }
                    else { try run(child!, request, cold: cold, continuation) }
                } catch { failure = error }
                timer.cancel()
                child?.discard()   // before the pass ends: nothing of the note outlives it
                lock.lock()
                if let stop = active[id]?.aborted { failure = stop }   // the kill is the cause of whatever the read saw
                active.removeValue(forKey: id)
                lock.unlock()
                if let failure { continuation.finish(throwing: failure) } else { continuation.finish() }
                // The next one starts off the next ask's clock. Not after a sketch: the app says when another looks likely.
                if request.purpose != .ink { warm(AgyMode(request)) }
            }
        }
    }

    private func run(_ child: AgyChild, _ request: StreamRequest, cold: Bool, _ continuation: AsyncThrowingStream<ProviderStreamEvent, Error>.Continuation) throws {
        let leg = request.trace
        let first = try child.record()
        guard first?["event"] as? String == "init", let setup = first?["init"] as? [String: Any] else { throw Self.failure(first) }
        // Nothing of the note is sent to a child that did not take the agent without tools or the strict rules.
        func restricted(_ setup: [String: Any]?) -> Bool { setup?["agent"] as? String == AgyChild.agent && setup?["permission_mode"] as? String == "strict" }
        guard restricted(setup) else { throw CompanionError.unavailable("agy did not take Syncr's no-tools settings, so nothing was sent.") }
        leg?.mark(.childReady); leg?.fact("cold", cold ? "1" : "0")
        let prompt = AntigravityProvider.prompt(request)
        try child.send(prompt)
        leg?.mark(.promptSent); leg?.fact("promptBytes", String(prompt.utf8.count))
        var wrote = false
        while let record = try child.record() {
            leg?.mark(.firstRecord)
            // Fail closed: these are all the events a pass may see.
            switch record["event"] as? String {
            case "init":
                guard restricted(record["init"] as? [String: Any]) else { throw Self.overstepped }
            case "step_update":
                let step = record["step_update"] as? [String: Any] ?? [:]
                switch step["step_type"] as? String {
                case "user_input", "error_message": continue
                case "agent_response":
                    if let text = step["text_delta"] as? String, !text.isEmpty { wrote = true; leg?.mark(.firstText); continuation.yield(.text(text)) }
                    // `agy` retries a failed answer by itself, which is harmless only while none of it has been shown.
                    if wrote && step["state"] as? String == "ERROR" { throw CompanionError.unavailable("Antigravity's answer broke off.") }
                // A tool call, or a step this code does not know.
                default: throw Self.overstepped
                }
            case "result":
                let result = record["result"] as? [String: Any] ?? [:]
                guard result["status"] as? String == "SUCCESS" else { throw Self.failure(record) }
                if leg != nil, let level = child.effortInEffect() { leg?.fact("thinking", level) }
                let usage = result["usage"] as? [String: Any] ?? [:]
                continuation.yield(.usage(Usage(input: usage["input_tokens"] as? Int ?? 0, output: usage["output_tokens"] as? Int ?? 0, cacheRead: usage["cache_read_tokens"] as? Int ?? 0, reported: !usage.isEmpty)))
                return
            default: throw Self.overstepped
            }
        }
        throw Self.failure(nil)
    }

    /// A pass with pictures, over ACP. `initialize` and `session/new` were written when the child started.
    private func runPictures(_ child: AgyChild, _ request: StreamRequest, cold: Bool, _ continuation: AsyncThrowingStream<ProviderStreamEvent, Error>.Continuation) throws {
        let leg = request.trace
        _ = try reply(AgyChild.initializeID, from: child)
        guard let session = try reply(AgyChild.sessionID, from: child)["sessionId"] as? String else { throw Self.failure("") }
        // ACP does not say which agent it took, and falls back to the full coding agent without an error.
        guard child.tookAgent() else { throw CompanionError.unavailable("agy did not take Syncr's no-tools agent, so nothing was sent.") }
        // The level defaults to high, and choosing a model does not lower it: set after the model, and read back.
        var chosen: [String: String] = [:]
        for (id, option, value) in [(3, "model", request.model), (4, "thought_level", AntigravityProvider.effort)] {
            try child.call(id, "session/set_config_option", ["sessionId": session, "configId": option, "value": value])
            let options = try reply(id, from: child)["configOptions"] as? [[String: Any]] ?? []
            chosen = Dictionary(options.compactMap { row in (row["id"] as? String).map { ($0, row["currentValue"] as? String ?? "") } }, uniquingKeysWith: { _, b in b })
        }
        guard chosen["model"] == request.model, chosen["thought_level"] == AntigravityProvider.effort else { throw CompanionError.unavailable("agy did not take the model and level asked for, so nothing was sent.") }
        leg?.mark(.childReady); leg?.fact("cold", cold ? "1" : "0"); leg?.fact("thinking", AntigravityProvider.effort)
        let prompt = AntigravityProvider.prompt(request)
        let blocks = [["type": "text", "text": prompt]] + request.images.map { ["type": "image", "mimeType": $0.mimeType, "data": $0.data.base64EncodedString()] }
        try child.call(5, "session/prompt", ["sessionId": session, "prompt": blocks])
        leg?.mark(.promptSent); leg?.fact("promptBytes", String(prompt.utf8.count))
        while let record = try child.record() {
            leg?.mark(.firstRecord)
            if record["method"] != nil {
                let update = try update(record, from: child)
                guard update["sessionUpdate"] as? String == "agent_message_chunk" else { continue }
                guard let text = (update["content"] as? [String: Any])?["text"] as? String else { throw Self.overstepped }
                if !text.isEmpty { leg?.mark(.firstText); continuation.yield(.text(text)) }
            } else if record["id"] as? Int == 5 {
                guard let result = record["result"] as? [String: Any] else { throw Self.failure(record) }
                guard result["stopReason"] as? String == "end_turn" else { throw CompanionError.unavailable("Antigravity stopped before the end of its answer.") }
                let usage = result["usage"] as? [String: Any] ?? [:]
                continuation.yield(.usage(Usage(input: usage["inputTokens"] as? Int ?? 0, output: usage["outputTokens"] as? Int ?? 0, cacheRead: usage["cachedReadTokens"] as? Int ?? 0, cacheWrite: usage["cachedWriteTokens"] as? Int ?? 0, reported: !usage.isEmpty)))
                return
            } else { throw Self.overstepped }
        }
        throw Self.failure("")
    }
    /// Fail closed: all that a pass may be sent unasked, before the prompt or after it, is a `session/update` of these kinds.
    private static let updates: Set = ["agent_message_chunk", "agent_thought_chunk", "available_commands_update", "config_option_update", "session_info_update", "usage_update"]
    private func update(_ record: [String: Any], from child: AgyChild) throws -> [String: Any] {
        let method = record["method"] as? String ?? ""
        if let id = record["id"] { throw child.refuse(id, method) }
        guard method == "session/update", let update = (record["params"] as? [String: Any])?["update"] as? [String: Any], let kind = update["sessionUpdate"] as? String, Self.updates.contains(kind) else { throw Self.overstepped }
        return update
    }
    /// The answer to an ACP request made before the prompt.
    private func reply(_ id: Int, from child: AgyChild) throws -> [String: Any] {
        while let record = try child.record() {
            if record["method"] != nil { _ = try update(record, from: child); continue }
            guard record["id"] as? Int == id else { throw Self.overstepped }
            guard let result = record["result"] as? [String: Any] else { throw Self.failure(record) }
            return result
        }
        throw Self.failure("")
    }

    fileprivate static let overstepped = CompanionError.unavailable("Antigravity tried to do more than answer, so the pass was stopped.")
    /// The error of a stream result or of an ACP response.
    private static func failure(_ record: [String: Any]?) -> CompanionError {
        failure(((record?["result"] as? [String: Any])?["error"] as? String) ?? ((record?["error"] as? [String: Any])?["message"] as? String) ?? "")
    }
    private static func failure(_ message: String) -> CompanionError {
        let lower = message.lowercased()
        func says(_ words: String...) -> Bool { words.contains { lower.contains($0) } }
        if says("authentication", "sign in", "log in", "logged into") { return .unavailable("Not signed in to Antigravity. In Terminal: agy") }
        if says("usage limit", "quota", "resource_exhausted", "resource has been exhausted", "429") { return .unavailable("The Antigravity quota is used up. \(message.prefix(200))") }
        return .unavailable(message.isEmpty ? "agy stopped before finishing." : "Antigravity failed: \(message.prefix(200))")
    }

    private func abort(_ id: UUID, _ reason: Error) {
        lock.lock()
        guard var pass = active[id] else { lock.unlock(); return }
        if pass.aborted == nil { pass.aborted = reason }
        active[id] = pass
        let child = pass.child
        lock.unlock()
        child?.kill()
    }
    func cancelCurrent() async {
        let ids = lock.withLock { Array(active.keys) }
        for id in ids { abort(id, CancellationError()) }
        await withCheckedContinuation { done in workerGroup.notify(queue: DispatchQueue.global(qos: .utility)) { done.resume() } }
    }
    func shutdown() async {
        lock.withLock { retired = true }
        await cancelCurrent()
        await drain(launcher)
        let idle = lock.withLock { let all = Array(spares.values); spares = [:]; return all }
        for child in idle { child.discard() }
    }
    private func drain(_ queue: DispatchQueue) async { await withCheckedContinuation { done in queue.async { done.resume() } } }
}

/// One `agy` process and the folder that is the only place it keeps anything.
package final class AgyChild: @unchecked Sendable, Hashable {
    static let agent = "syncr"
    private static let prefix = "syncr-agy-"
    private let folder: URL
    private let process = Process(), input = Pipe(), output = Pipe()
    private var pending = Data()
    private let lock = NSLock(); private var discarded = false
    private let exited = DispatchSemaphore(value: 0)

    static let initializeID = 1, sessionID = 2

    /// With a model, the headless stream mode; without, an ACP server with its session already asked for.
    init(executable: String, model: String?) throws {
        _ = Self.atExit
        folder = try Self.makeFolder()
        do {
            try Self.writeSettings(in: folder)
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            process.executableURL = URL(fileURLWithPath: executable)
            process.currentDirectoryURL = folder.appendingPathComponent("work")
            let common = ["--gemini_dir=\(folder.path)", "--log-file=\(folder.path)/agy.log", "--agent", Self.agent, "--sandbox"]
            process.arguments = model.map { common + ["--input-format", "stream-json", "--output-format", "stream-json", "--model", $0, "--effort", AntigravityProvider.effort, "--disable-slash-commands"] }
                ?? ["acp"] + common + ["--disable-telemetry"]
            process.environment = ProcessInfo.processInfo.environment.merging(["AGY_CLI_DISABLE_AUTO_UPDATE": "true"], uniquingKeysWith: { _, b in b })
            process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [exited] _ in exited.signal() }
            try process.run()
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
        Self.live.insert(self)
        guard model == nil else { return }
        // Written ahead, so a spare has its session by the time it is needed. A child that is already gone is found by the read.
        try? call(Self.initializeID, "initialize", ["protocolVersion": 1, "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false]])
        try? call(Self.sessionID, "session/new", ["cwd": folder.appendingPathComponent("work").path, "mcpServers": [String]()])
    }

    /// The name carries our process ID, so a later launch can tell an abandoned folder from one in use.
    static func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)\(getpid())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }
    private static func writeSettings(in folder: URL) throws {
        for name in ["config/agents", "antigravity-cli", "work"] { try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true) }
        func write(_ text: String, _ name: String) throws { try Data(text.utf8).write(to: folder.appendingPathComponent(name)) }
        // `excludeDefaultComponents` drops the coding agent's prompt and tools (10,305 input tokens to under 500). One task tool is
        // left, which the hook denies; the pass also stops if any tool step is seen.
        try write("---\nname: \(agent)\ndescription: Syncr note companion\nmainAgent: true\nexcludeDefaultComponents: true\ntools: []\n---\n# Role\n\(PersistentCodexRPC.system)\n", "config/agents/\(agent).md")
        try write(#"{"syncr-deny":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"printf %s '{\"decision\":\"deny\"}'"}]}]}}"#, "config/hooks.json")
        try write(#"{"plugins":{"swarm":{"enabled":false}}}"#, "config/config.json")
        try write(#"{"agentMode":"","toolPermission":"strict","enableTelemetry":false,"permissions":{"deny":["command(*)","read_file(*)","write_file(*)","read_url(*)","mcp(*)"]}}"#, "antigravity-cli/settings.json")
    }

    var isRunning: Bool { process.isRunning }
    func send(_ prompt: String) throws { try write(["event": "user", "message": ["content": prompt]]) }
    func call(_ id: Int, _ method: String, _ params: [String: Any]) throws { try write(["jsonrpc": "2.0", "id": id, "method": method, "params": params]) }
    /// ACP lets the agent ask the client for things: permission, files, a terminal. All are refused, and the pass is over.
    func refuse(_ id: Any, _ method: String) -> CompanionError {
        let answer: [String: Any] = method == "session/request_permission" ? ["result": ["outcome": ["outcome": "cancelled"]]] : ["error": ["code": -32601, "message": "Refused"]]
        try? write(answer.merging(["jsonrpc": "2.0", "id": id], uniquingKeysWith: { a, _ in a }))
        return AgyPool.overstepped
    }
    private func write(_ object: [String: Any]) throws {
        var line = try JSONSerialization.data(withJSONObject: object); line.append(10)
        try input.fileHandleForWriting.write(contentsOf: line)
    }
    private var log: String { (try? String(contentsOf: folder.appendingPathComponent("agy.log"), encoding: .utf8)) ?? "" }
    /// An ACP session's only word on its agent is in the log: `agentScript` is true only when a custom agent drives it, and the one
    /// agent in this folder is ours. Anything else, a missing line included, counts as not taken.
    func tookAgent() -> Bool {
        let log = log
        return log.contains("agentScript=true") && !log.contains("agentScript=false") && !log.contains("falling back to default")
    }
    /// The next event, or nil once the child's output has ended. A last line without its LF still counts if it is whole.
    func record() throws -> [String: Any]? {
        while true {
            if let lf = pending.firstIndex(of: 10) {
                let line = Data(pending[..<lf]); pending.removeSubrange(...lf)
                if line.isEmpty { continue }
                guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw CompanionError.invalid("agy record") }
                return object
            }
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty {
                let last = pending; pending = Data()
                return (try? JSONSerialization.jsonObject(with: last)) as? [String: Any]
            }
            pending.append(chunk)
            guard pending.count <= 4 * 1024 * 1024 else { throw CompanionError.invalid("agy record size") }
        }
    }
    /// The level `agy` says it sent to its backend, read from the child's own log.
    func effortInEffect() -> String? {
        guard let line = log.components(separatedBy: "\n").last(where: { $0.contains("label=\"") }),
              let label = line.components(separatedBy: "label=\"").last?.components(separatedBy: "\"").first,
              let level = label.components(separatedBy: " (").last?.dropLast().lowercased(), ["low", "medium", "high", "xhigh", "max"].contains(level) else { return nil }
        return level
    }
    /// The whole group, which Foundation gives each child, and whether or not the child is still there: a helper left holding
    /// the output would keep the read waiting past a timeout or a cancel.
    /// shortcut: a helper that starts a group of its own is missed, so stop waiting on the pipe if `agy` ever does that.
    func kill() { Darwin.killpg(process.processIdentifier, SIGKILL) }
    /// Ends the process, then removes its folder: in that order, so nothing is written back.
    func discard() {
        lock.lock(); defer { lock.unlock() }
        guard !discarded else { return }
        discarded = true
        kill()
        // Not `waitUntilExit`, which can miss the exit when called off the thread that started the process.
        _ = exited.wait(timeout: .now() + 2)
        try? input.fileHandleForWriting.close()
        try? FileManager.default.removeItem(at: folder)
        Self.live.remove(self)
    }

    /// Quitting does not shut the engines down, so whatever is still running is discarded on the way out.
    private final class Live: @unchecked Sendable {
        private let lock = NSLock(); private var children = Set<AgyChild>()
        func insert(_ child: AgyChild) { lock.withLock { _ = children.insert(child) } }
        func remove(_ child: AgyChild) { lock.withLock { _ = children.remove(child) } }
        var all: Set<AgyChild> { lock.withLock { children } }
    }
    private static let live = Live()
    private static let atExit: Void = { atexit { for child in AgyChild.live.all { child.discard() } } }()
    package static func == (a: AgyChild, b: AgyChild) -> Bool { a === b }
    package func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    /// Removes folders whose app is no longer running.
    package static func sweep(_ directory: URL = FileManager.default.temporaryDirectory) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(prefix) {
            guard let owner = Int32(name.dropFirst(prefix.count).prefix { $0 != "-" }), Darwin.kill(owner, 0) == -1, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
