import Foundation
import Darwin

/// The one Node helper (`code/companion-helper`): starts on first use, ends after five idle minutes or with the app. One JSON
/// line per message with an ID; its credential questions have a `req`.
package actor PiAIHelper {
    package typealias Record = [String: Any]
    /// How long a cancelled ask may go unanswered before the helper's process group is killed.
    private let cancelGrace: TimeInterval
    private let passTimeout: TimeInterval, idleTimeout: TimeInterval
    private nonisolated let store: any PiAICredentialStore
    private let script: String
    private let arguments: [String]
    private let search: [String]?

    private struct Pending {
        var onRecord: (Record) -> Void
        var finish: CheckedContinuation<Record, Error>
        var cancelled = false
        var failure: Error?
        var child: PiAIChild
    }
    private var pending: [Int: Pending] = [:]
    private var nextID = 0
    private var child: PiAIChild?
    private var starting: Task<PiAIChild, Error>?
    private var idle: Task<Void, Never>?
    private var startFailed: Date?
    /// What `ready` said, kept while this helper object lives: the offered providers do not change.
    private var offered: [PiAIProviderInfo] = []

    package init(store: any PiAICredentialStore, script: String = PiAIProvider.locateHelper(), arguments: [String] = [], search: [String]? = nil,
                 cancelGrace: TimeInterval = 2, passTimeout: TimeInterval = 180, idleTimeout: TimeInterval = 300) {
        self.store = store; self.script = script; self.arguments = arguments; self.search = search
        self.cancelGrace = cancelGrace; self.passTimeout = passTimeout; self.idleTimeout = idleTimeout
    }
    deinit { child?.close() }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var app: PiAIHelper?
    /// One helper per app, however many providers are made. The first store given keeps the credentials.
    static func shared(store: any PiAICredentialStore) -> PiAIHelper {
        lock.withLock {
            if let app { return app }
            let made = PiAIHelper(store: store); app = made; return made
        }
    }

    package nonisolated func signedIn() throws -> [String] { try store.list() }
    package nonisolated func signIns() throws -> [String: PiAISignInMethod] {
        var found: [String: PiAISignInMethod] = [:]
        for (id, data) in try store.readAll() {
            let credential = try JSONSerialization.jsonObject(with: data) as? Record
            found[id] = (credential?["type"] as? String).flatMap(PiAISignInMethod.init) ?? .apiKey
        }
        return found
    }
    package nonisolated var deviceID: String { get throws { try store.deviceID() } }
    package nonisolated func forget(_ provider: String) throws { try store.delete(provider) }
    package var isRunning: Bool { child?.isRunning == true }
    package var processID: Int32? { child?.processID }

    package func providers() async throws -> [PiAIProviderInfo] { _ = try await connect(); return offered }

    /// Nil when this Mac has a Node the helper can run on.
    package func nodeProblem() async -> String? {
        if child?.isRunning == true { return nil }
        do { _ = try await PiAINode.locate(search: search); return nil } catch { return String(describing: error) }
    }

    /// Cheap enough for every keystroke: after a failure it waits a minute before looking for Node again.
    package func warmUp() async {
        guard startFailed.map({ Date().timeIntervalSince($0) > 60 }) ?? true else { return }
        do { try await connect(); startFailed = nil } catch { startFailed = Date() }
    }

    @discardableResult
    package func connect() async throws -> PiAIChild {
        if let child, child.isRunning { return child }
        if let starting { return try await starting.value }
        let task = Task { try await start() }
        starting = task
        defer { starting = nil }
        return try await task.value
    }

    private func start() async throws -> PiAIChild {
        let node = try await PiAINode.locate(search: search)
        guard FileManager.default.fileExists(atPath: script) else { throw CompanionError.unavailable("This copy of Syncr cannot use providers. Install Syncr again.") }
        let made = try PiAIChild(node: node.path, arguments: [script] + arguments, path: node.environmentPath)
        let lines = made.lines()
        made.send(["type": "hello", "protocol": 1])
        // A helper that never says `ready` is killed, which ends the wait below.
        let watchdog = Task { try await Task.sleep(nanoseconds: 15_000_000_000); made.kill() }
        defer { watchdog.cancel() }
        var iterator = lines.makeAsyncIterator()
        guard let ready = await iterator.next(), ready["type"] as? String == "ready" else {
            made.kill()
            throw CompanionError.unavailable("The sign-in service did not start. Install Syncr again.")
        }
        offered = (ready["providers"] as? [Record] ?? []).compactMap(PiAIProviderInfo.init)
        child = made
        retireWhenIdle()   // a warm-up that no ask follows must not leave it running
        Task { [weak self] in
            var iterator = iterator
            while let record = await iterator.next() { await self?.receive(record, from: made) }
            await self?.ended(made)
        }
        return made
    }

    private func receive(_ record: Record, from source: PiAIChild) {
        if let type = record["type"] as? String, type.hasPrefix("cred_") { return credential(type, record, source) }
        guard let id = record["id"] as? Int, let entry = pending[id], entry.child === source else { return }
        let type = record["type"] as? String ?? ""
        guard ["done", "failed", "models", "login_done", "login_failed"].contains(type) else { return entry.onRecord(record) }
        finish(id, entry.cancelled ? .failure(entry.failure ?? CancellationError()) : .success(record))
    }

    private func credential(_ type: String, _ record: Record, _ source: PiAIChild) {
        guard let req = record["req"] as? Int else { return }
        let provider = record["provider"] as? String ?? ""
        var reply: Record = ["type": type == "cred_read" || type == "cred_list" ? "cred_value" : "cred_ok", "req": req]
        do {
            guard type == "cred_list" || (!provider.isEmpty && provider.utf8.count <= 128) else { throw CompanionError.invalid("provider id") }
            func object(_ data: Data?) throws -> Record? { try data.flatMap { try JSONSerialization.jsonObject(with: $0) as? Record } }
            switch type {
            case "cred_read": reply["credential"] = try object(store.read(provider)).map { $0 as Any } ?? NSNull()
            case "cred_list": reply["items"] = try store.readAll().map { id, data in ["providerId": id, "type": (try object(data))?["type"] as? String ?? "api_key"] }
            case "cred_modify":
                guard let value = record["credential"] as? Record else { throw CompanionError.invalid("credential") }
                try store.write(provider, JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]))
            case "cred_delete": try store.delete(provider)
            default: return
            }
        } catch { reply["error"] = true }
        source.send(reply)
    }

    private func finish(_ id: Int, _ result: Result<Record, Error>) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.finish.resume(with: result)
        if pending.isEmpty { retireWhenIdle() }
    }
    private func retireWhenIdle() {
        idle?.cancel()
        idle = Task { [weak self, idleTimeout] in
            guard (try? await Task.sleep(nanoseconds: UInt64(idleTimeout * 1e9))) != nil else { return }
            await self?.retire()
        }
    }
    private func retire() {
        guard pending.isEmpty else { return }
        child?.close(); child = nil
    }
    private func ended(_ source: PiAIChild) {
        if child === source { child = nil }
        for (id, entry) in pending where entry.child === source {
            finish(id, .failure(entry.failure ?? (entry.cancelled ? CancellationError() : CompanionError.unavailable("The sign-in service stopped before finishing. Try again."))))
        }
    }

    /// Sends a message and waits for its last record; `onRecord` gets earlier ones. Cancellation sends `cancel` and throws
    /// `CancellationError`.
    package func exchange(_ message: Record, timeout: TimeInterval? = nil, onRecord: @escaping (Record) -> Void = { _ in }, started: (Int) -> Void = { _ in }) async throws -> Record {
        let child = try await connect()
        try Task.checkCancellation()
        nextID += 1; let id = nextID
        var message = message; message["id"] = id
        idle?.cancel()
        let limit = timeout ?? passTimeout
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(nanoseconds: UInt64(limit * 1e9))) != nil else { return }
            await self?.cancel(id, because: CompanionError.unavailable("The sign-in service did not answer in time. Try again."))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = Pending(onRecord: onRecord, finish: continuation, child: child)
                child.send(message)
                started(id)
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: Int, because failure: Error? = nil) {
        guard let entry = pending[id], !entry.cancelled else { return }
        pending[id]?.cancelled = true; pending[id]?.failure = failure
        entry.child.send(["type": "cancel", "id": id])
        Task { [weak self, cancelGrace] in
            try? await Task.sleep(nanoseconds: UInt64(cancelGrace * 1e9))
            await self?.killIfStalled(id)
        }
    }
    private func killIfStalled(_ id: Int) {
        guard let entry = pending[id] else { return }
        entry.child.kill()
        ended(entry.child)
    }

    package func answer(login: Int, prompt: Int, value: String) {
        pending[login]?.child.send(["type": "login_answer", "id": login, "prompt": prompt, "value": value])
    }
}

/// One helper process. Writes go through a queue of their own, so a large picture never holds up the reader.
package final class PiAIChild: @unchecked Sendable {
    private let child = ChildProcess()

    init(node: String, arguments: [String], path: String) throws {
        // An allow list, so a stray *_API_KEY or proxy variable cannot change who pays or where a note goes.
        let ours = ProcessInfo.processInfo.environment
        var environment = ["PATH": path]
        for name in ["HOME", "USER", "TMPDIR", "LANG"] { environment[name] = ours[name] }
        try child.launch(node, arguments, environment: environment)
    }
    var isRunning: Bool { child.isRunning }
    var processID: Int32 { child.processID }

    /// The helper's records, until its output ends or it writes something that is not one.
    func lines() -> AsyncStream<PiAIHelper.Record> {
        AsyncStream { continuation in
            let child = child
            Thread.detachNewThread { [weak self] in
                var reader = LineReader(limit: 4 * 1024 * 1024, total: false, overflow: "pi-ai record size")
                while let line = try? reader.next(from: child) {
                    guard let record = try? JSONSerialization.jsonObject(with: line) as? PiAIHelper.Record else { break }
                    continuation.yield(record)
                }
                if self?.isRunning == true { self?.kill() }
                continuation.finish()
            }
        }
    }
    func send(_ record: PiAIHelper.Record) {
        guard var line = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
        line.append(10)
        child.send(line)
    }
    /// Closing its input is how the helper is asked to end.
    func close() { child.closeInputAfterSends() }
    func kill() { child.killGroup() }
}

/// The Node the helper runs on: the login shell's, then Homebrew's and `~/.local/bin`'s.
enum PiAINode {
    struct Found: Sendable { var path: String; var environmentPath: String }
    static let minimum = (22, 19)

    /// Caches the default lookup and coalesces concurrent callers so opening Settings does not spawn duplicate login shells.
    private actor Cache {
        var found: Found?
        var inFlight: Task<Found, Error>?

        func locate() async throws -> Found {
            if let found, FileManager.default.isExecutableFile(atPath: found.path) { return found }
            found = nil
            if let inFlight { return try await inFlight.value }
            let task = Task { try await PiAINode.probe(search: nil) }
            inFlight = task
            defer { inFlight = nil }
            let result = try await task.value
            found = result
            return result
        }
    }
    private static let cache = Cache()

    static func locate(search: [String]?) async throws -> Found {
        if search == nil { return try await cache.locate() }
        return try await probe(search: search)
    }

    private static func probe(search: [String]?) async throws -> Found {
        var folders = search ?? []
        if search == nil {
            let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            let login = try? await ChildProcess.output(of: shell, ["-l", "-c", "printf %s \"$PATH\""], timeout: 5)
            folders = String(decoding: login ?? Data(), as: UTF8.self).split(separator: "\n").last.map { $0.split(separator: ":").map(String.init) } ?? []
            folders += ["/opt/homebrew/bin", "/usr/local/bin", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path]
        }
        var old: String?, seen = Set<String>()
        for folder in folders where seen.insert(folder).inserted {
            let path = folder + "/node"
            guard FileManager.default.isExecutableFile(atPath: path),
                  let data = try? await ChildProcess.output(of: path, ["--version"], timeout: 5) else { continue }
            let version = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = version.drop { $0 == "v" }.split(separator: ".").compactMap { Int($0) }
            if parts.count >= 2 && (parts[0], parts[1]) >= minimum { return Found(path: path, environmentPath: folders.joined(separator: ":")) }
            old = old ?? version
        }
        let need = "Providers need Node \(minimum.0).\(minimum.1) or later, from nodejs.org"
        throw CompanionError.unavailable(old.map { "Node \($0) is too old. \(need)." } ?? "Node is not installed. \(need).")
    }
}
