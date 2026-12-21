import Foundation

public enum HTTPStreamChunk: Sendable { case status(Int), data(Data) }
public struct SSEDecoder {
    private var pending = Data(); private var lines: [String] = []; private var size = 0
    public init() {}
    public mutating func append(_ data: Data) throws -> [Data] {
        size += data.count; guard size <= 2 * 1024 * 1024 else { throw CompanionError.invalid("SSE size") }
        pending.append(data); var events: [Data] = []
        while let lf = pending.firstIndex(of: 10) {
            var bytes = Data(pending[..<lf]); pending.removeSubrange(...lf)
            if bytes.last == 13 { bytes.removeLast() }
            guard let line = String(data: bytes, encoding: .utf8) else { throw CompanionError.invalid("SSE UTF8") }
            if line.isEmpty {
                if !lines.isEmpty { events.append(Data(lines.joined(separator: "\n").utf8)); lines = [] }
            } else if line.hasPrefix("data:") { var value = String(line.dropFirst(5)); if value.first == " " { value.removeFirst() }; lines.append(value) }
        }
        return events
    }
    public func finish() throws { guard pending.isEmpty, lines.isEmpty else { throw CompanionError.invalid("truncated SSE") } }
}
public extension HTTPTransport {
    func stream(_ request: URLRequest) -> AsyncThrowingStream<HTTPStreamChunk, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do { let (data, status) = try await send(request); continuation.yield(.status(status)); continuation.yield(.data(data)); continuation.finish() }
                catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
public extension URLSessionTransport {
    func stream(_ request: URLRequest) -> AsyncThrowingStream<HTTPStreamChunk, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 120; config.timeoutIntervalForResource = 180
                let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    continuation.yield(.status((response as? HTTPURLResponse)?.statusCode ?? 0))
                    var line = Data(); var size = 0
                    for try await byte in bytes {
                        try Task.checkCancellation(); line.append(byte); size += 1
                        guard size <= 2 * 1024 * 1024 else { throw CompanionError.invalid("HTTP stream size") }
                        if byte == 10 { continuation.yield(.data(line)); line.removeAll(keepingCapacity: true) }
                    }
                    if !line.isEmpty { continuation.yield(.data(line)) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
public enum SSEProviderRoute: Sendable { case claude, openAI }
public enum ProviderSSE {
    /// How many times one pass goes back to a paused Web search before it gives up.
    static let resumeLimit = 5
    public static func stream(transport: HTTPTransport, request: URLRequest, route: SSEProviderRoute) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var request = request; var total = Usage(reported: false)
                    for _ in 0...resumeLimit {
                        var decoder = SSEDecoder(); var usage = Usage(reported: false); var completed = false; var statusSeen = false
                        var turn = ClaudeTurn(); var paused = false
                        for try await chunk in transport.stream(request) {
                            try Task.checkCancellation()
                            switch chunk {
                            case .status(let code): guard code == 200 else { throw CompanionError.transport(code) }; statusSeen = true
                            case .data(let data):
                                guard statusSeen else { throw CompanionError.invalid("missing HTTP status") }
                                for event in try decoder.append(data) {
                                    guard !completed else { throw CompanionError.invalid("data after terminal SSE") }
                                    try StrictJSON.check(event)
                                    guard let obj = try JSONSerialization.jsonObject(with: event) as? [String: Any], let type = obj["type"] as? String else { throw CompanionError.invalid("SSE event") }
                                    if type == "error" || type == "response.failed" || type == "response.incomplete" { throw CompanionError.unavailable("Provider stream failed or was incomplete.") }
                                    switch route {
                                    case .claude:
                                        try turn.read(type, obj)
                                        if type == "content_block_delta", let delta = obj["delta"] as? [String: Any], delta["type"] as? String == "text_delta", let text = delta["text"] as? String { continuation.yield(.text(text)) }
                                        if type == "message_start", let message = obj["message"] as? [String: Any], let u = message["usage"] as? [String: Any] { usage = claudeUsage(u, previous: usage) }
                                        if type == "message_delta" {
                                            if let delta = obj["delta"] as? [String: Any], let stop = delta["stop_reason"] as? String {
                                                switch stop {
                                                case "end_turn", "stop_sequence": break
                                                case "pause_turn": paused = true
                                                case "refusal": throw CompanionError.unavailable("Claude refused to answer this.")
                                                case "max_tokens", "model_context_window_exceeded": throw CompanionError.unavailable("Claude's answer was cut off at its length limit.")
                                                default: throw CompanionError.invalid("incomplete Claude turn")
                                                }
                                            }
                                            if let u = obj["usage"] as? [String: Any] { usage = claudeUsage(u, previous: usage) }
                                        }
                                        if type == "message_stop" { completed = true }
                                    case .openAI:
                                        if type == "response.output_text.delta", let text = obj["delta"] as? String { continuation.yield(.text(text)) }
                                        if type == "response.completed" {
                                            guard let response = obj["response"] as? [String: Any], response["status"] as? String == "completed" else { throw CompanionError.invalid("OpenAI completion") }
                                            if let u = response["usage"] as? [String: Any] {
                                                let cached = (u["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0
                                                usage = Usage(input: max(0, (u["input_tokens"] as? Int ?? 0) - cached), output: u["output_tokens"] as? Int ?? 0, cacheRead: cached, reported: u["input_tokens"] != nil)
                                            }
                                            completed = true
                                        }
                                    }
                                }
                            }
                        }
                        try decoder.finish(); guard completed else { throw CompanionError.unavailable("Provider closed before terminal SSE event.") }
                        total = Usage(input: total.input + usage.input, output: total.output + usage.output, cacheRead: total.cacheRead + usage.cacheRead, cacheWrite: total.cacheWrite + usage.cacheWrite, reported: total.reported || usage.reported)
                        if !paused { continuation.yield(.usage(total)); continuation.finish(); return }
                        request.httpBody = try turn.resume(request.httpBody)
                    }
                    throw CompanionError.unavailable("Claude's Web search paused too many times to finish.")
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    private static func claudeUsage(_ u: [String: Any], previous p: Usage) -> Usage {
        Usage(input: u["input_tokens"] as? Int ?? p.input, output: u["output_tokens"] as? Int ?? p.output, cacheRead: u["cache_read_input_tokens"] as? Int ?? p.cacheRead, cacheWrite: u["cache_creation_input_tokens"] as? Int ?? p.cacheWrite, reported: p.reported || u["input_tokens"] != nil)
    }
}

/// One streamed Claude message put back together, since a paused turn is continued by sending its blocks back unchanged.
private struct ClaudeTurn {
    private var blocks: [[String: Any]] = [], partial = "", container: String?

    mutating func read(_ type: String, _ event: [String: Any]) throws {
        // The code execution behind Web search runs in a container, which the continued turn has to name.
        for holder in [event["message"], event["delta"]] {
            if let id = ((holder as? [String: Any])?["container"] as? [String: Any])?["id"] as? String { container = id }
        }
        if type == "content_block_start", let block = event["content_block"] as? [String: Any] { blocks.append(block); partial = "" }
        guard let last = blocks.indices.last else { return }
        if type == "content_block_delta", let delta = event["delta"] as? [String: Any] {
            for key in ["text", "thinking", "signature"] { if let more = delta[key] as? String { blocks[last][key] = (blocks[last][key] as? String ?? "") + more } }
            if let citation = delta["citation"] { blocks[last]["citations"] = (blocks[last]["citations"] as? [Any] ?? []) + [citation] }
            partial += delta["partial_json"] as? String ?? ""
        }
        if type == "content_block_stop", !partial.isEmpty {
            blocks[last]["input"] = try JSONSerialization.jsonObject(with: Data(partial.utf8)); partial = ""
        }
    }
    /// The request that carries on: the same one with this turn after its messages.
    func resume(_ body: Data?) throws -> Data {
        guard let body, var root = try JSONSerialization.jsonObject(with: body) as? [String: Any], let messages = root["messages"] as? [[String: Any]] else { throw CompanionError.invalid("paused Claude turn") }
        root["messages"] = messages + [["role": "assistant", "content": blocks]]
        if let container { root["container"] = container }
        // Only a Web ask pauses, and it carries no spliced schema, so encoding the body again moves nothing.
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }
}

/// A request body with the ink schema put in as the host's own bytes. Encoding it with the rest would sort its keys, and a model
/// writes an item's properties in schema order: skeleton before steps is what lets the pen start early. `body` holds `placeholder`
/// where the schema goes.
enum SchemaSplice {
    static let placeholder = "@syncr-ink-schema"
    static func data(_ body: [String: Any], schema: Data?) throws -> Data {
        var encoded = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        // The quotes are bare only where `body` put them: inside a note's text they would be escaped.
        if let schema, let range = encoded.range(of: Data("\"schema\":\"\(placeholder)\"".utf8)) {
            encoded.replaceSubrange(range, with: Data("\"schema\":".utf8) + schema)
        }
        return encoded
    }
}

/// Claude refuses the count limits, so they are cut out of the text, order untouched; the core's reader enforces them.
/// First the limits that a comma follows, then those that end an object, with the comma before if there is one.
func cutSchemaArrayLimits(_ schema: Data) -> Data {
    Data([#""(minItems|maxItems)"\s*:\s*\d+\s*,\s*"#, #"(,\s*)?"(minItems|maxItems)"\s*:\s*\d+"#]
        .reduce(String(decoding: schema, as: UTF8.self)) { $0.replacingOccurrences(of: $1, with: "", options: .regularExpression) }.utf8)
}
