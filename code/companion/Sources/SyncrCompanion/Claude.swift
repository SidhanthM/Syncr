import Foundation
import Security

/// One secret (a provider's API key or pi-ai credential), kept as a device-only generic password.
struct KeychainAPIKey {
    let service: String
    var account = "api-key"
    var limit = 4096
    private var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account] }
    func read() throws -> String? {
        var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?; let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data, let key = String(data: data, encoding: .utf8) else { throw CompanionError.transport(Int(status)) }
        return key
    }
    func set(_ key: String) throws {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, key.utf8.count <= limit, !key.contains("\n") else { throw CompanionError.unavailable("That does not look like an API key. Copy it again.") }
        let data = Data(key.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query; q[kSecValueData as String] = data; q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let result = SecItemAdd(q as CFDictionary, nil)
            guard result == errSecSuccess else { throw CompanionError.transport(Int(result)) }
        } else if status != errSecSuccess { throw CompanionError.transport(Int(status)) }
    }
    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CompanionError.transport(Int(status)) }
    }
}
public enum ClaudeKeychain {
    private static let item = KeychainAPIKey(service: "dev.syncr.companion.claude")
    public static func read() throws -> String? { try item.read() }
    public static func set(_ key: String) throws { try item.set(key) }
    public static func delete() throws { try item.delete() }
}
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, Int)
    func stream(_ request: URLRequest) -> AsyncThrowingStream<HTTPStreamChunk, Error>
}
public struct URLSessionTransport: HTTPTransport {
    public init() {}
    public func send(_ request: URLRequest) async throws -> (Data, Int) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120; config.timeoutIntervalForResource = 180
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard data.count <= 2 * 1024 * 1024 else { throw CompanionError.invalid("provider response too large") }
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}
public struct ClaudeProvider: CompanionProvider {
    private let transport: HTTPTransport
    private let key: @Sendable () throws -> String?
    public init(transport: HTTPTransport = URLSessionTransport(), key: @escaping @Sendable () throws -> String? = { try ClaudeKeychain.read() }) { self.transport = transport; self.key = key }
    public func signInState() async -> String { ((try? key()) ?? nil) == nil ? "Not signed in. Paste your Claude API key." : "Signed in with your API key" }
    private func request(_ path: String, body: Data? = nil) throws -> URLRequest {
        guard let value = try key() else { throw CompanionError.unavailable("Paste your Claude API key in Settings, under Companion.") }
        var r = URLRequest(url: URL(string: "https://api.anthropic.com/v1/" + path)!)
        r.httpMethod = body == nil ? "GET" : "POST"; r.httpBody = body
        r.setValue(value, forHTTPHeaderField: "x-api-key")
        r.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        return r
    }
    public func models() async throws -> [ProviderModel] {
        var models: [ProviderModel] = []; var after: String?
        for _ in 0..<100 {
            let suffix = after.map { "&after_id=" + ($0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "") } ?? ""
            let (data, status) = try await transport.send(request("models?limit=100" + suffix))
            guard status == 200 else { throw CompanionError.transport(status) }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], let rows = root["data"] as? [[String: Any]] else { throw CompanionError.invalid("model list") }
            for row in rows { if let id = row["id"] as? String { models.append(ProviderModel(id: id, name: row["display_name"] as? String ?? id)) } }
            if root["has_more"] as? Bool != true { return models }
            guard let last = root["last_id"] as? String, last != after else { throw CompanionError.invalid("model pagination") }; after = last
        }
        throw CompanionError.invalid("model page limit")
    }
    public func streamPreview(_ r: StreamRequest) throws -> String {
        "POST https://api.anthropic.com/v1/messages\nanthropic-version: 2026-10-21\ncontent-type: application/json\nx-api-key: [Keychain credential omitted]\n" + String(decoding: try Self.streamingBody(r, preview: true), as: UTF8.self)
    }
    public func stream(_ r: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        do { return ProviderSSE.stream(transport: transport, request: try request("messages", body: Self.streamingBody(r)), route: .claude) }
        catch { return AsyncThrowingStream { $0.finish(throwing: error) } }
    }
    package static func streamingBody(_ r: StreamRequest, preview: Bool = false) throws -> Data {
        func block(_ text: String, cached: Bool) -> [String: Any] {
            var value: [String: Any] = ["type": "text", "text": text]
            if cached { value["cache_control"] = ["type": "ephemeral"] }; return value
        }
        var content: [[String: Any]] = []
        if !r.context.isEmpty { content.append(block(r.context, cached: r.purpose != .ink)) }   // a sketch's paragraph is not asked about twice
        content.append(block(r.changed, cached: false))
        for image in r.images {
            content.append(["type": "image", "source": ["type": "base64", "media_type": image.mimeType, "data": preview ? image.summary : image.data.base64EncodedString()]])
        }
        var body: [String: Any] = ["model": r.model, "stream": true, "max_tokens": r.purpose == .gate ? StreamRequest.gateOutputCap : 12000, "system": [block(r.system, cached: true)], "messages": [["role": "user", "content": content]]]
        let schema = r.purpose == .ink ? r.schema.map(cutSchemaArrayLimits) : nil
        let effort = Effort.claude(r.model, r.purpose)
        var output: [String: Any] = [:]
        if let level = effort.effort { output["effort"] = level }
        if schema != nil { output["format"] = ["type": "json_schema", "schema": SchemaSplice.placeholder] }
        if !output.isEmpty { body["output_config"] = output }
        if let off = effort.thinkingOff { body["thinking"] = ["type": off] }
        if r.input.web { body["tools"] = [["type": "web_search_20260318", "name": "web_search", "max_uses": 3]] }
        return try SchemaSplice.data(body, schema: schema)
    }
    public var supportsConcurrentStreams: Bool { true }
}
