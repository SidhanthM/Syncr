import Foundation

public enum OpenAIKeychain {
    private static let item = KeychainAPIKey(service: "dev.syncr.companion.openai")
    public static func read() throws -> String? { try item.read() }
    public static func set(_ key: String) throws { try item.set(key) }
    public static func delete() throws { try item.delete() }
}
public struct OpenAIProvider: CompanionProvider {
    private let transport: HTTPTransport; private let key: @Sendable () throws -> String?
    public init(transport: HTTPTransport = URLSessionTransport(), key: @escaping @Sendable () throws -> String? = { try OpenAIKeychain.read() }) { self.transport = transport; self.key = key }
    public func signInState() async -> String { ((try? key()) ?? nil) == nil ? "Not signed in. Paste your OpenAI API key." : "Signed in with your API key" }
    private func request(_ path: String, body: Data? = nil) throws -> URLRequest {
        guard let key = try key() else { throw CompanionError.unavailable("Paste your OpenAI API key in Settings, under Companion.") }
        var r = URLRequest(url: URL(string: "https://api.openai.com/v1/" + path)!); r.httpMethod = body == nil ? "GET" : "POST"; r.httpBody = body
        r.setValue("Bearer " + key, forHTTPHeaderField: "authorization"); r.setValue("application/json", forHTTPHeaderField: "content-type"); return r
    }
    public func models() async throws -> [ProviderModel] {
        let (data, status) = try await transport.send(request("models")); guard status == 200 else { throw CompanionError.transport(status) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], let rows = root["data"] as? [[String: Any]] else { throw CompanionError.invalid("OpenAI models") }
        return rows.compactMap { row in (row["id"] as? String).map { ProviderModel(id: $0, name: $0) } }.sorted { $0.id < $1.id }
    }
    package static func streamingBody(_ r: StreamRequest, preview: Bool = false) throws -> Data {
        var content: [[String: Any]] = [["type": "input_text", "text": r.prompt]]
        for image in r.images { content.append(["type": "input_image", "image_url": preview ? image.summary : "data:\(image.mimeType);base64,\(image.data.base64EncodedString())"]) }
        var body: [String: Any] = ["model": r.model, "instructions": r.system, "input": [["role": "user", "content": content]], "stream": true, "store": false, "max_output_tokens": r.purpose == .gate ? StreamRequest.gateOutputCap : 12000]
        if let effort = Effort.openAI(r.model, r.purpose) { body["reasoning"] = ["effort": effort] }
        let schema = r.purpose == .ink ? r.schema : nil
        if schema != nil {
            // The frozen prompt leads as a developer message: `instructions` are placed after the input on newer models and never cache.
            body["instructions"] = nil
            body["input"] = [["role": "developer", "content": [["type": "input_text", "text": r.system]]], ["role": "user", "content": content]]
            body["text"] = ["format": ["type": "json_schema", "name": "ink_item", "strict": true, "schema": SchemaSplice.placeholder]]
        }
        if r.input.web { body["tools"] = [["type": "web_search"]] }
        return try SchemaSplice.data(body, schema: schema)
    }
    public var supportsConcurrentStreams: Bool { true }
    public func streamPreview(_ r: StreamRequest) throws -> String {
        "POST https://api.openai.com/v1/responses\ncontent-type: application/json\nauthorization: [Keychain credential omitted]\n" + String(decoding: try Self.streamingBody(r, preview: true), as: UTF8.self)
    }
    public func stream(_ r: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        do { return ProviderSSE.stream(transport: transport, request: try request("responses", body: Self.streamingBody(r)), route: .openAI) }
        catch { return AsyncThrowingStream { $0.finish(throwing: error) } }
    }
}
