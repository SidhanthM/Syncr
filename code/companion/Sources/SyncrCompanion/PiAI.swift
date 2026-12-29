import Foundation
import Security

/// Where the pi-ai sign-ins are kept: one credential per provider, as the helper gives it (JSON).
public protocol PiAICredentialStore: Sendable {
    func read(_ provider: String) throws -> Data?
    func write(_ provider: String, _ credential: Data) throws
    func delete(_ provider: String) throws
    /// The providers with a stored credential.
    func list() throws -> [String]
    /// This installation's UUID, the same on every call. Some sign-ins name the app by it.
    func deviceID() throws -> String
    /// Every stored credential by provider ID. Default reads one at a time; Keychain overrides with one query.
    func readAll() throws -> [String: Data]
}

public extension PiAICredentialStore {
    func readAll() throws -> [String: Data] {
        var found: [String: Data] = [:]
        for id in try list() { if let data = try read(id) { found[id] = data } }
        return found
    }
}

/// The app's store: device-only generic passwords, service `dev.syncr.companion.pi`, account = provider ID.
public struct PiAIKeychain: PiAICredentialStore {
    private static let service = "dev.syncr.companion.pi"
    public init() {}
    private func item(_ provider: String, service: String = PiAIKeychain.service) -> KeychainAPIKey { KeychainAPIKey(service: service, account: provider, limit: 65536) }
    public func read(_ provider: String) throws -> Data? { try item(provider).read().map { Data($0.utf8) } }
    public func write(_ provider: String, _ credential: Data) throws { try item(provider).set(String(decoding: credential, as: UTF8.self)) }
    public func delete(_ provider: String) throws { try item(provider).delete() }
    public func list() throws -> [String] {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service, kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
        var found: CFTypeRef?; let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = found as? [[String: Any]] else { throw CompanionError.transport(Int(status)) }
        return rows.compactMap { $0[kSecAttrAccount as String] as? String }
    }
    public func readAll() throws -> [String: Data] {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
                                    kSecReturnAttributes as String: true, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
        var found: CFTypeRef?; let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let rows = found as? [[String: Any]] else { throw CompanionError.transport(Int(status)) }
        var out: [String: Data] = [:]
        for row in rows {
            if let account = row[kSecAttrAccount as String] as? String, let data = row[kSecValueData as String] as? Data { out[account] = data }
        }
        return out
    }
    /// Keys typed in before pi-ai held them all move here, once.
    public func adoptOldKeys() throws {
        for (service, provider) in [("dev.syncr.companion.claude", "anthropic"), ("dev.syncr.companion.openai", "openai")] {
            let old = KeychainAPIKey(service: service)
            guard let key = try old.read() else { continue }
            if try read(provider) == nil { try write(provider, JSONSerialization.data(withJSONObject: ["type": "api_key", "key": key])) }
            try old.delete()
        }
    }
    public func deviceID() throws -> String {
        let device = item("device-id", service: Self.service + ".device")
        if let id = try device.read() { return id }
        let id = UUID().uuidString.lowercased(); try device.set(id); return id
    }
}

/// For checks and the replay tool's fake run: nothing outlives the process.
package final class PiAIMemoryStore: PiAICredentialStore, @unchecked Sendable {
    private let lock = NSLock(); private var items: [String: Data]
    package init(_ items: [String: String] = [:]) { self.items = items.mapValues { Data($0.utf8) } }
    package func read(_ provider: String) -> Data? { lock.withLock { items[provider] } }
    package func write(_ provider: String, _ credential: Data) { lock.withLock { items[provider] = credential } }
    package func delete(_ provider: String) { lock.withLock { items[provider] = nil } }
    package func list() -> [String] { lock.withLock { Array(items.keys) } }
    package func deviceID() -> String { "00000000-0000-4000-8000-000000000000" }
}

public struct PiAIProviderInfo: Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    /// The name of the sign-in, when the provider has one: "Sign in with …".
    public var oauth: String?
    /// The OAuth sign-in uses a subscription plan.
    public var subscription: Bool
    /// The name of the API key, when one can be typed in.
    public var apiKey: String?
    public init(id: String, name: String, oauth: String? = nil, subscription: Bool = false, apiKey: String? = nil) {
        self.id = id; self.name = name; self.oauth = oauth; self.subscription = subscription; self.apiKey = apiKey
    }
    init?(_ record: [String: Any]) {
        guard let id = record["id"] as? String, let name = record["name"] as? String else { return nil }
        let oauth = record["oauth"] as? [String: Any]
        self.init(id: id, name: name, oauth: oauth?["name"] as? String, subscription: oauth?["subscription"] as? Bool ?? false, apiKey: (record["apiKey"] as? [String: Any])?["name"] as? String)
    }
}

public enum PiAISignInMethod: String, Sendable { case oauth, apiKey = "api_key" }

/// A question a sign-in asks; answer it with `PiAIProvider.answer`. For `select`, the answer is an option's ID.
public struct PiAIPrompt: Equatable, Sendable {
    public enum Kind: String, Sendable { case text, secret, select, manualCode = "manual_code" }
    public struct Option: Equatable, Sendable {
        public var id: String; public var label: String
        public init(id: String, label: String) { self.id = id; self.label = label }
    }
    public let signIn: Int, id: Int
    public var kind: Kind
    public var message: String
    public var placeholder: String?
    public var options: [Option]
    public init(signIn: Int, id: Int, kind: Kind, message: String, placeholder: String? = nil, options: [Option] = []) {
        self.signIn = signIn; self.id = id; self.kind = kind; self.message = message; self.placeholder = placeholder; self.options = options
    }
}

public enum PiAISignInEvent: Equatable, Sendable {
    /// Open this in the browser.
    case openURL(URL, instructions: String)
    /// Show the code and the page it is typed into.
    case deviceCode(String, at: URL)
    case prompt(PiAIPrompt)
    /// That question was answered some other way (the browser came back): take its field away.
    case promptClosed(Int)
    case message(String, links: [URL])
    case done
    case failed(String)
}

/// Any provider pi-ai supports, signed in to through pi-ai, run by the Node helper. Make one per engine: they share the helper.
public final class PiAIProvider: CompanionProvider, @unchecked Sendable {
    private let helper: PiAIHelper
    private let lock = NSLock()
    private var passes: [UUID: Task<Void, Never>] = [:]

    public convenience init(store: any PiAICredentialStore = PiAIKeychain()) { self.init(helper: PiAIHelper.shared(store: store)) }
    package init(helper: PiAIHelper) { self.helper = helper }

    /// The bundled helper (copied by `bundle.sh`), else the source tree's. A standalone Node runtime is still P4.
    public static func locateHelper() -> String {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("companion-helper/main.ts").path, FileManager.default.fileExists(atPath: bundled) { return bundled }
        var code = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { code.deleteLastPathComponent() }
        return code.appendingPathComponent("companion-helper/main.ts").path
    }

    // MARK: Sign-in

    /// Every provider that can be signed in to, as the helper's pi-ai lists them.
    public func providers() async throws -> [PiAIProviderInfo] { try await helper.providers() }
    /// What is signed in to, by ID, and how. Reads the store only.
    public func signIns() throws -> [String: PiAISignInMethod] { try helper.signIns() }

    /// One sign-in. It ends with `.done` or `.failed`; dropping the stream cancels it.
    public func signIn(provider: String, method: PiAISignInMethod) -> AsyncStream<PiAISignInEvent> {
        AsyncStream { continuation in
            let task = Task { [helper] in
                do {
                    let box = IDBox()
                    let last = try await helper.exchange(["type": "login", "provider": provider, "method": method.rawValue, "deviceId": try helper.deviceID],
                                                         timeout: 900, onRecord: { record in
                        if let event = Self.event(record, signIn: box.id) { continuation.yield(event) }
                    }, started: { box.id = $0 })
                    continuation.yield(last["type"] as? String == "login_done" ? .done : .failed(last["detail"] as? String ?? "The sign-in failed."))
                } catch is CancellationError {
                } catch { continuation.yield(.failed(String(describing: error))) }
                continuation.finish()
            }
            continuation.onTermination = { if case .cancelled = $0 { task.cancel() } }
        }
    }
    private final class IDBox: @unchecked Sendable { var id = 0 }
    private static func event(_ record: [String: Any], signIn: Int) -> PiAISignInEvent? {
        func text(_ key: String) -> String { record[key] as? String ?? "" }
        // Only web pages are ever handed to the Mac to open.
        func web(_ value: Any?) -> URL? { (value as? String).flatMap(URL.init(string:)).flatMap { ["https", "http"].contains($0.scheme ?? "") ? $0 : nil } }
        switch text("type") {
        case "auth_url": return web(record["url"]).map { .openURL($0, instructions: text("instructions")) }
        case "device_code": return web(record["url"]).map { .deviceCode(text("userCode"), at: $0) }
        case "login_prompt":
            guard let id = record["prompt"] as? Int, let kind = PiAIPrompt.Kind(rawValue: text("kind")) else { return nil }
            let options = (record["options"] as? [[String: Any]] ?? []).compactMap { row in (row["id"] as? String).map { PiAIPrompt.Option(id: $0, label: row["label"] as? String ?? $0) } }
            return .prompt(PiAIPrompt(signIn: signIn, id: id, kind: kind, message: text("message"), placeholder: record["placeholder"] as? String, options: options))
        case "login_prompt_done": return (record["prompt"] as? Int).map { .promptClosed($0) }
        case "login_info": return .message(text("message"), links: (record["links"] as? [[String: Any]] ?? []).compactMap { web($0["url"]) })
        default: return nil
        }
    }
    public func answer(_ prompt: PiAIPrompt, with value: String) async { await helper.answer(login: prompt.signIn, prompt: prompt.id, value: value) }

    public func signOut(provider: String) async throws {
        // Without a running helper there is no refresh to wait for, and signing out must still work when Node or node_modules is missing.
        guard await helper.isRunning else { return try helper.forget(provider) }
        do {
            let last = try await helper.exchange(["type": "logout", "provider": provider], timeout: 30)
            guard last["type"] as? String == "done" else { throw CompanionError.unavailable("Signing out did not work. Try again.") }
        } catch {
            if !(await helper.isRunning) { try helper.forget(provider); return }
            throw error
        }
    }

    // MARK: CompanionProvider

    public func signInState() async -> String {
        if let problem = await helper.nodeProblem() { return problem }
        guard let signed = try? helper.signedIn() else { return "Your sign-ins could not be read from the Keychain. Unlock it and open Settings again." }
        return signed.isEmpty ? "Not signed in" : "Signed in"
    }

    /// The signed-in providers' models that take pictures. An ID is `provider/model`.
    public func models() async throws -> [ProviderModel] {
        guard try !helper.signedIn().isEmpty else { return [] }
        let last = try await helper.exchange(["type": "models"], timeout: 30)
        guard last["type"] as? String == "models", let rows = last["models"] as? [[String: Any]] else { throw CompanionError.unavailable("The list of models did not come. Open Settings again.") }
        // Handwriting goes as a picture: a model that takes none is not offered.
        return rows.compactMap { row in
            guard row["vision"] as? Bool != false, let provider = row["provider"] as? String, let id = row["id"] as? String else { return nil }
            return ProviderModel(id: provider + "/" + id, name: "\(row["name"] as? String ?? id) (\(row["providerName"] as? String ?? provider))",
                                 inputCost: row["inputCost"] as? Double, outputCost: row["outputCost"] as? Double, levels: row["reasoning"] as? [String] ?? [])
        }
    }

    private func ask(_ request: StreamRequest) throws -> [String: Any] {
        guard let slash = request.model.firstIndex(of: "/") else { throw CompanionError.unavailable("Choose a model in Settings, under Agent.") }
        return ["type": "ask", "provider": String(request.model[..<slash]), "model": String(request.model[request.model.index(after: slash)...]),
                "reasoning": request.effort, "system": request.system, "text": request.prompt,
                "images": request.images.map { ["mimeType": $0.mimeType, "data": $0.data.base64EncodedString()] }]
    }

    public func streamPreview(_ request: StreamRequest) throws -> String {
        var object = try ask(request)
        object["images"] = request.images.map(\.summary)
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]), as: UTF8.self)
    }

    public func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let message: [String: Any]
            do { message = try ask(request) } catch { return continuation.finish(throwing: error) }
            let key = UUID(), leg = request.trace
            leg?.mark(.providerStart)
            lock.lock(); defer { lock.unlock() }   // the pass is listed before it can remove itself
            let task = Task { [helper, weak self] in
                do {
                    leg?.fact("cold", await helper.isRunning ? "0" : "1")
                    try await helper.connect()
                    leg?.mark(.childReady); leg?.fact("promptBytes", String((request.system + request.prompt).utf8.count))
                    let last = try await helper.exchange(message, onRecord: { record in
                        leg?.mark(.firstRecord)
                        switch record["type"] as? String {
                        case "text":
                            guard let delta = record["delta"] as? String, !delta.isEmpty else { return }
                            leg?.mark(.firstText); continuation.yield(.text(delta))
                        case "usage":
                            if let level = record["reasoning"] as? String { leg?.fact("thinking", level) }
                            func count(_ key: String) -> Int { record[key] as? Int ?? 0 }
                            continuation.yield(.usage(Usage(input: count("input"), output: count("output"), cacheRead: count("cacheRead"), cacheWrite: count("cacheWrite"))))
                        default: break
                        }
                    }, started: { _ in leg?.mark(.promptSent) })
                    guard last["type"] as? String == "done" else { throw Self.failure(last, provider: message["provider"] as? String ?? "the provider") }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
                _ = self?.lock.withLock { self?.passes.removeValue(forKey: key) }
            }
            passes[key] = task
            continuation.onTermination = { if case .cancelled = $0 { task.cancel() } }
        }
    }

    private static func failure(_ record: [String: Any], provider: String) -> CompanionError {
        let detail = (record["detail"] as? String).map { " (\($0))" } ?? ""
        let said: String
        switch record["reason"] as? String {
        case "signed_out": said = "Sign in to \(provider) again in Settings, under Providers."
        case "limit": said = "The plan or rate limit is used up."
        case "refused": said = "The model refused this request."
        case "cut_off": said = "The answer was cut off."
        case "outdated": said = "That model is not available. Pick another in Settings."
        default: said = "pi-ai could not get an answer."
        }
        return .unavailable(said + detail)
    }

    public func cancelStream() async {
        let running = lock.withLock { Array(passes.values) }
        for task in running { task.cancel() }
        for task in running { await task.value }
    }
    public func warmUp(model: String) { Task { [helper] in await helper.warmUp() } }
    public func shutdown() async { await cancelStream() }
    public var supportsConcurrentStreams: Bool { true }
}
