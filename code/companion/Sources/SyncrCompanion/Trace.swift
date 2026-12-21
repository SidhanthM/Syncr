import Foundation

/// A stage a pass goes through, ask to first thing shown. Names are fixed, so a trace line is bounded and can never carry text.
public enum TraceStage: String, Sendable, CaseIterable {
    /// The host called `events(for:)`.
    case ask
    /// The pass task started (after the trigger accepted the ask).
    case started
    /// The request for this leg is built (prompt assembled).
    case requestBuilt = "request_built"
    /// The provider's `stream` was called.
    case providerStart = "provider_start"
    /// The provider child is running and its session is reset (cold: it had to be started).
    case childReady = "child_ready"
    /// The prompt is on the wire.
    case promptSent = "prompt_sent"
    /// The first record of any kind came back after the prompt.
    case firstRecord = "first_record"
    /// The provider handed over its first text delta.
    case firstText = "first_text"
    /// The engine received that first delta.
    case firstByte = "first_byte"
    /// The engine emitted the first visible text (preview or item) for the host.
    case textShown = "text_shown"
    /// A text answer's brief for a drawing was read.
    case sketchBrief = "sketch_brief"
    /// The ink reader reported the skeleton, the first event the host made strokes for, and the whole item.
    case inkSkeleton = "ink_skeleton", inkStrokes = "ink_strokes", inkDone = "ink_done"
    case done
}

/// Per-pass stage clock. Only the first time each stage is reached is kept, so a pass holds at most
/// `TraceStage.allCases.count` numbers per request leg (gate, answer). It never sees prompt, note or answer text.
public final class PassTrace: @unchecked Sendable {
    private let lock = NSLock()
    private let origin = DispatchTime.now().uptimeNanoseconds
    private var marks: [String: Double] = [:]
    private var facts: [String: String] = [:]
    private let purpose: String
    public init(purpose: String) { self.purpose = purpose }
    public func mark(_ stage: TraceStage, leg: String = "") {
        let key = leg.isEmpty ? stage.rawValue : leg + "." + stage.rawValue
        let ms = Double(DispatchTime.now().uptimeNanoseconds &- origin) / 1_000_000
        lock.lock(); if marks[key] == nil { marks[key] = ms }; lock.unlock()
    }
    /// A short label or number (`cold`, `promptBytes`, `outcome`); numbers and fixed words only. The first value for a key is kept.
    public func fact(_ key: String, _ value: String) { lock.lock(); if facts.count < 16, facts[key] == nil { facts[key] = String(value.prefix(32)) }; lock.unlock() }
    public func leg(_ name: String) -> TraceLeg { TraceLeg(pass: self, name: name) }
    public func stage(_ key: String) -> Double? { lock.lock(); defer { lock.unlock() }; return marks[key] }
    /// One JSON line: `{"v":1,"purpose":"ask","ms":{...},"facts":{...}}`, times in milliseconds since `ask`.
    public func line() -> String {
        lock.lock(); let marks = marks, facts = facts; lock.unlock()
        return Self.line(purpose: purpose, ms: marks, facts: facts)
    }
    static func line(purpose: String, ms marks: [String: Double], facts: [String: String]) -> String {
        let rounded = marks.mapValues { ($0 * 10).rounded() / 10 }
        let object: [String: Any] = ["v": 1, "purpose": purpose, "ms": rounded, "facts": facts]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// One provider request inside a pass, with its own stage-name prefix (`gate`, `answer`).
public struct TraceLeg: Sendable {
    let pass: PassTrace; let name: String
    public func mark(_ stage: TraceStage) { pass.mark(stage, leg: name) }
    public func fact(_ key: String, _ value: String) { pass.fact(name + "." + key, value) }
}

/// Opt-in trace output. Off unless a sink is given or `SYNCR_COMPANION_TRACE` names a file; then one line is appended per pass.
public struct TraceSink: Sendable {
    public let write: @Sendable (String) -> Void
    public init(_ write: @escaping @Sendable (String) -> Void) { self.write = write }
    /// One lock for every file sink: a host's lines and the engine's go to the same file.
    private static let fileLock = NSLock()
    /// A line of the host's own, after a pass: what the engine cannot know, such as when the pen finished.
    /// The trace's rule holds: fixed names and numbers only, never note, prompt or answer text.
    public func note(purpose: String, ms: [String: Double], facts: [String: String] = [:]) {
        write(PassTrace.line(purpose: purpose, ms: ms.filter { $0.value.isFinite }, facts: facts.mapValues { String($0.prefix(32)) }))
    }
    public static func file(_ url: URL) -> TraceSink {
        TraceSink { line in
            fileLock.lock(); defer { fileLock.unlock() }
            guard let data = (line + "\n").data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) { defer { try? handle.close() }; _ = try? handle.seekToEnd(); try? handle.write(contentsOf: data) }
            else { try? data.write(to: url) }
        }
    }
    public static func fromEnvironment() -> TraceSink? {
        guard let path = ProcessInfo.processInfo.environment["SYNCR_COMPANION_TRACE"], !path.isEmpty else { return nil }
        return .file(URL(fileURLWithPath: path))
    }
}
