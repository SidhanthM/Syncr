import Foundation
import Darwin

/// Every child the engine starts (pi, codex, the pi-ai helper's Node): spawn, pipes, capped line reading, kill and timeout live
/// here, so a route differs only in the arguments, limits and kill it picks. stderr is always discarded.
package final class ChildProcess: @unchecked Sendable {
    private let process = Process(), input = Pipe(), output = Pipe()
    private let lock = NSLock(), writeLock = NSLock()
    private let writer = DispatchQueue(label: "dev.syncr.companion.child.write", qos: .userInitiated)
    private var cancelled = false

    init() { _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) }

    /// Where `pi`, `codex` and the `node` their scripts ask `env` for are looked for. An app opened from Finder has only
    /// `/usr/bin:/bin:/usr/sbin:/sbin`, so the usual install folders follow our own `PATH`, and the login shell's `PATH` follows
    /// those when `node` is in none of them (nvm, fnm, volta and the like). Found once.
    // shortcut: the first use may wait for the login shell (5 s at most) on the caller's thread; make it async if it is ever felt.
    static let searchPath = searchFolders(ProcessInfo.processInfo.environment)

    package static func searchFolders(_ ours: [String: String], hasNode: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0 + "/node") },
                                      loginPath: (String) -> String = loginShellPath) -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var folders = (ours["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin"]
        if !folders.contains(where: hasNode) { folders += loginPath(ours["SHELL"] ?? "/bin/zsh").split(separator: ":").map(String.init) }
        return unique(folders)
    }

    private static func unique(_ folders: [String]) -> [String] { var seen = Set<String>(); return folders.filter { seen.insert($0).inserted } }

    private static func loginShellPath(_ shell: String) -> String {
        let child = ChildProcess()
        // Our environment as it is: asking for the search path here would be asking for what is being found.
        guard (try? child.launch(shell, ["-l", "-c", "printf %s \"$PATH\""], environment: ProcessInfo.processInfo.environment, discardInput: true)) != nil else { return "" }
        let timer = timeout(5) { child.killGroup() }; defer { timer.cancel() }
        var data = Data()
        while data.count < 64 * 1024 { let chunk = child.read(); if chunk.isEmpty { break }; data.append(chunk) }
        child.end()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? ""
    }

    /// `environment` nil passes ours on (pi, codex), with `PATH` widened to [searchPath] and the executable's own folder; a
    /// dictionary is the child's whole environment. `discardInput` gives the child
    /// an empty stdin instead of the pipe. Throws `CancellationError` once `cancel()` was called.
    func launch(_ executable: String, _ arguments: [String], directory: URL? = nil, environment: [String: String]? = nil,
                quality: QualityOfService? = nil, discardInput: Bool = false) throws {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        process.currentDirectoryURL = directory
        if let environment { process.environment = environment } else {
            var ours = ProcessInfo.processInfo.environment
            let inherited = (ours["PATH"] ?? "").split(separator: ":").map(String.init)
            // Beside the script is where the `node` it was installed with usually is.
            ours["PATH"] = Self.unique(inherited + [(executable as NSString).deletingLastPathComponent] + Self.searchPath).joined(separator: ":")
            process.environment = ours
        }
        if let quality { process.qualityOfService = quality }
        process.standardInput = discardInput ? FileHandle.nullDevice : input
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
    }

    var isRunning: Bool { process.isRunning }
    var processID: Int32 { process.processIdentifier }
    var terminationStatus: Int32 { process.terminationStatus }
    func waitUntilExit() { process.waitUntilExit() }

    // MARK: writing

    /// Blocking, one writer at a time; throws once the child's input is closed.
    func write(_ data: Data) throws { writeLock.lock(); defer { writeLock.unlock() }; try input.fileHandleForWriting.write(contentsOf: data) }
    /// Queued, so a large picture never holds up the caller; a failed write is dropped.
    func send(_ data: Data) { writer.async { [input] in try? input.fileHandleForWriting.write(contentsOf: data) } }
    func closeInput() { try? input.fileHandleForWriting.close() }
    /// After every `send` already queued.
    func closeInputAfterSends() { writer.async { [input] in try? input.fileHandleForWriting.close() } }
    func closeOutput() { try? output.fileHandleForReading.close() }
    /// Blocks until something is written or the output ends (empty).
    func read() -> Data { output.fileHandleForReading.availableData }

    // MARK: ending

    func terminate() { if process.isRunning { process.terminate() } }
    /// Ends the pass of a one-shot child: input closed, child terminated if it is still running, then reaped.
    func end() { closeInput(); terminate(); process.waitUntilExit() }
    /// `terminate()`, and no launch after it.
    func cancel() { lock.lock(); cancelled = true; lock.unlock(); terminate() }
    /// SIGKILL to the child's whole process group (Foundation gives each child its own), at once and even after the child has
    /// exited: a helper left holding the output would keep a read waiting.
    func killGroup() { Darwin.killpg(process.processIdentifier, SIGKILL) }
    /// SIGTERM to the group, SIGKILL half a second later, and the child reaped off the caller's thread.
    func stopGroup() {
        let group = process.processIdentifier, child = process
        if child.isRunning { DispatchQueue.global(qos: .utility).async { child.waitUntilExit() } }
        Darwin.killpg(group, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { Darwin.killpg(group, SIGKILL) }
    }

    /// Runs `action` once after `seconds`, unless the returned timer is cancelled first (`defer { timer.cancel() }`).
    static func timeout(_ seconds: TimeInterval, on queue: DispatchQueue? = nil, _ action: @escaping @Sendable () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + seconds); timer.setEventHandler(handler: action); timer.resume()
        return timer
    }

    /// Everything the child prints to stdout (at most 16 MiB), once it exits with status 0; it is terminated after `timeout`.
    package static func output(of executable: String, _ arguments: [String], timeout seconds: TimeInterval) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    let child = ChildProcess()
                    let timer = timeout(seconds) { child.terminate() }; defer { timer.cancel() }
                    try child.launch(executable, arguments, discardInput: true)
                    var data = Data()
                    while true {
                        let chunk = child.read(); if chunk.isEmpty { break }; data.append(chunk)
                        guard data.count <= 16 * 1024 * 1024 else { child.terminate(); throw CompanionError.invalid("subprocess output limit") }
                    }
                    child.waitUntilExit()
                    guard child.terminationStatus == 0 else { throw CompanionError.transport(Int(child.terminationStatus)) }
                    continuation.resume(returning: data)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

/// Splits a child's output into LF-ended lines and refuses more than `limit` bytes: of all it has written (`total`, for a
/// child that answers one request) or of what is waiting for an LF (for one that stays up).
struct LineReader {
    private(set) var pending = Data()
    private var received = 0
    let limit: Int, total: Bool, overflow: String
    init(limit: Int, total: Bool, overflow: String) { self.limit = limit; self.total = total; self.overflow = overflow }

    /// The next line without its LF, or nil when the output has ended. Throws `CompanionError.invalid(overflow)` past the limit.
    mutating func next(from child: ChildProcess) throws -> Data? {
        while true {
            if let lf = pending.firstIndex(of: 10) { let line = Data(pending[..<lf]); pending.removeSubrange(...lf); return line }
            let chunk = child.read(); if chunk.isEmpty { return nil }
            received += chunk.count; pending.append(chunk)
            guard (total ? received : pending.count) <= limit else { throw CompanionError.invalid(overflow) }
        }
    }
}
