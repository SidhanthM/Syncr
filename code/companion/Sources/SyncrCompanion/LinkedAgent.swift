import Foundation

/// One request for the linked agent, in the words it reads. The engine's own prompt and the note's text, untouched.
public struct AgentRequest: Sendable {
    public var id: String
    /// `answer` (words, as the instructions' protocol) or `drawing` (one JSON item that fits `schema`).
    public var kind: String
    public var instructions: String, content: String
    public var images: [NoteImage]
    public var schema: String?
    /// What an agent that started it itself said it is for (`AgentLink.expect`).
    public var about: String?
}

/// What `AgentLink.wait` came to.
public enum AgentWait: Sendable {
    case request(AgentRequest)
    /// Time ran out, or the caller was cancelled.
    case nothing
    /// A newer agent is linked now.
    case tookOver
    /// The link was closed: the person chose another provider.
    case closed
}

/// The meeting point of the engine and the one agent that answers for it. It knows nothing of sockets or MCP: the provider offers a
/// request and waits; whoever speaks to the agent takes it with `wait` and hands the answer back with `answer`.
public final class AgentLink: @unchecked Sendable {
    public static let noAgent = "No agent is linked. In Claude Code, run /syncr:link."
    public static let tookOver = "Another agent took over."
    public static let taken = "Syncr took it."
    private static let gaveNone = "Your agent gave no answer Syncr can show. Ask again."
    private final class Pending {
        var request: AgentRequest; let check: @Sendable (String) -> String?
        var continuation: CheckedContinuation<String, Error>?
        /// Who took it; nil while it waits to be taken.
        var connection: String?
        /// Answers that were refused, and waits for the next request with this one unanswered.
        var misses = 0
        var timer: Task<Void, Never>?
        var done = false
        init(_ request: AgentRequest, _ check: @escaping @Sendable (String) -> String?) { self.request = request; self.check = check }
    }
    private final class Waiter {
        let connection: String
        var continuation: CheckedContinuation<AgentWait, Never>?
        var timer: Task<Void, Never>?
        var done = false
        init(_ connection: String) { self.connection = connection }
    }
    private let lock = NSLock()
    private let takeSeconds: Double, busySeconds: Double, answerSeconds: Double
    private var linked: (connection: String, name: String)?
    /// The linked agent was given a request and has not been back since: a withdrawn one keeps it busy until it answers.
    private var away = false
    private var expected: String?
    private var queue: [Pending] = []
    private var taken: [String: Pending] = [:]
    private var waiters: [Waiter] = []
    /// The last requests that were withdrawn, so that a late answer can be told why it is not wanted.
    private var withdrawn: [String] = []

    /// `takeSeconds`: how long a request waits for the agent to ask for it; `busySeconds`: when the agent is still on one before it.
    /// `answerSeconds`: how long the agent has once it has it.
    public init(takeSeconds: Double = 20, busySeconds: Double = 120, answerSeconds: Double = 300) {
        self.takeSeconds = takeSeconds; self.busySeconds = busySeconds; self.answerSeconds = answerSeconds
    }

    /// Called after who is linked changes, with no lock held.
    public var changed: (@Sendable () -> Void)?
    /// Who is linked, as the person knows them ("Claude Code"); nil when no one is.
    public var linkedName: String? { lock.withLock { linked?.name } }

    /// Someone is waiting for requests now, and takes the next one.
    public var isAwaited: Bool { lock.withLock { !waiters.isEmpty } }
    /// What the next request is for, when an agent starts it: it goes with that request, whoever takes it.
    public func expect(_ about: String?) { lock.withLock { expected = about } }

    // MARK: The agent's side

    /// `connection` is the newest to ask for requests: it is the linked agent from now on, and an older one's waiting calls end.
    public func attach(connection: String, name: String) {
        var out: [() -> Void] = []
        lock.lock()
        if let old = linked?.connection, old != connection {
            for waiter in waiters where waiter.connection == old { out.append(finish(waiter, .tookOver)) }
            // What the old agent had taken but not answered goes to the new one.
            for pending in taken.values.filter({ $0.connection == old }).sorted(by: { $0.request.id < $1.request.id }) {
                taken[pending.request.id] = nil; pending.connection = nil; queue.insert(pending, at: 0)
                pending.timer?.cancel(); pending.timer = timer(takeSeconds) { [self] in expire(pending, taken: false) }
            }
        }
        let same = linked?.connection == connection && linked?.name == name
        linked = (connection, name); away = false
        pump(&out)
        lock.unlock()
        out.forEach { $0() }
        if !same { changed?() }
    }

    /// The connection ended. If it was the linked one, nothing is linked now and what waited on it fails.
    public func detach(connection: String) {
        var out: [() -> Void] = [], wasLinked = false
        lock.lock()
        for waiter in waiters where waiter.connection == connection { out.append(finish(waiter, .nothing)) }
        if linked?.connection == connection {
            let relink = linked?.name == "Claude Code" ? "Run /syncr:link again." : "Link it again."
            linked = nil
            for pending in queue + Array(taken.values) { settle(pending, .failure(CompanionError.unavailable(pending.connection == nil ? Self.noAgent : "Your agent closed before it answered. \(relink)")), &out) }
            wasLinked = true
        }
        lock.unlock()
        out.forEach { $0() }
        if wasLinked { changed?() }
    }

    /// Nothing is linked and everything waiting ends: Syncr stops listening for an agent.
    public func close() {
        var out: [() -> Void] = []
        lock.lock()
        linked = nil
        for waiter in waiters { out.append(finish(waiter, .closed)) }
        for pending in queue + Array(taken.values) { settle(pending, .failure(CompanionError.unavailable(Self.noAgent)), &out) }
        lock.unlock()
        out.forEach { $0() }
        changed?()
    }

    /// The next request, or `.nothing` after `seconds`. Cancelling the calling task ends the wait early. `goesOn`: more of a wait that has
    /// already begun, not a new one.
    public func wait(connection: String, seconds: Double, goesOn: Bool = false) async -> AgentWait {
        let waiter = Waiter(connection)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<AgentWait, Never>) in
                var out: [() -> Void] = []
                lock.lock()
                if waiter.done { out.append { continuation.resume(returning: .nothing) } }
                else if linked?.connection != connection { waiter.done = true; out.append { continuation.resume(returning: .tookOver) } }
                else if !goesOn, let open = taken.values.first(where: { $0.connection == connection }), !missed(open, &out) {
                    // Its reply was lost, or another helper of the same program goes on for the one that had it.
                    waiter.done = true; out.append { continuation.resume(returning: .request(open.request)) }
                }
                else {
                    away = false
                    waiter.continuation = continuation; waiters.append(waiter)
                    waiter.timer = timer(seconds) { [self] in lock.lock(); let resume = finish(waiter, .nothing); lock.unlock(); resume() }
                    pump(&out)
                }
                lock.unlock()
                out.forEach { $0() }
            }
        } onCancel: {
            lock.lock(); let resume = finish(waiter, .nothing); lock.unlock(); resume()
        }
    }

    /// The answer to a taken request. What it says goes back to the agent as it is: either the answer is taken, or why not.
    public func answer(connection: String, id: String, text: String) -> String {
        /// Under the lock: the request this answers, or why there is none.
        func asked() -> (Pending?, String) {
            guard linked?.connection == connection else { return (nil, Self.tookOver) }
            away = false
            if let pending = taken[id], pending.connection == connection { return (pending, "") }
            return (nil, withdrawn.contains(id) ? "That request was cancelled. Call wait_for_request." : "No request is waiting with that id. Call wait_for_request.")
        }
        let (first, why) = lock.withLock { asked() }
        guard let first else { return why }
        // Reading a whole drawing takes a moment: not under the lock.
        let problem = first.check(text)
        var out: [() -> Void] = [], said = Self.taken
        lock.lock()
        let (pending, late) = asked()
        if let pending, let problem { said = "Syncr refused that answer: \(problem). " + (missed(pending, &out) ? "The person was told that no answer came. Call wait_for_request." : "Send the whole answer again.") }
        else if let pending { settle(pending, .success(text), &out) }
        else { said = late }
        lock.unlock()
        out.forEach { $0() }
        return said
    }

    // MARK: The engine's side

    /// Offers `request` and waits for its answer. Fails at once when no agent is linked, and when none takes it or answers in time.
    /// `check` is told the answer first: nil to accept it, else what is wrong with it, which goes back to the agent.
    func offer(_ request: AgentRequest, check: @escaping @Sendable (String) -> String?) async throws -> String {
        let pending = Pending(request, check)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                var out: [() -> Void] = []
                lock.lock()
                if pending.done { out.append { continuation.resume(throwing: CancellationError()) } }
                else if linked == nil { pending.done = true; out.append { continuation.resume(throwing: CompanionError.unavailable(Self.noAgent)) } }
                else {
                    pending.request.about = expected; expected = nil
                    pending.continuation = continuation; queue.append(pending)
                    pending.timer = timer(away ? busySeconds : takeSeconds) { [self] in expire(pending, taken: false) }
                    pump(&out)
                }
                lock.unlock()
                out.forEach { $0() }
            }
        } onCancel: {
            var out: [() -> Void] = []
            lock.lock()
            if !pending.done { withdrawn = Array((withdrawn + [request.id]).suffix(64)); settle(pending, .failure(CancellationError()), &out) }
            lock.unlock()
            out.forEach { $0() }
        }
    }

    // MARK: Under the lock

    /// Gives waiting requests to waiting calls of the linked agent.
    private func pump(_ out: inout [() -> Void]) {
        while let pending = queue.first, let waiter = waiters.first(where: { $0.connection == linked?.connection }) {
            queue.removeFirst(); away = true
            pending.connection = waiter.connection; taken[pending.request.id] = pending
            pending.timer?.cancel(); pending.timer = timer(answerSeconds) { [self] in expire(pending, taken: true) }
            out.append(finish(waiter, .request(pending.request)))
        }
    }
    private func finish(_ waiter: Waiter, _ result: AgentWait) -> () -> Void {
        guard !waiter.done else { return {} }
        waiter.done = true; waiter.timer?.cancel(); waiters.removeAll { $0 === waiter }
        let continuation = waiter.continuation; waiter.continuation = nil
        return { continuation?.resume(returning: result) }
    }
    private func settle(_ pending: Pending, _ result: Result<String, Error>, _ out: inout [() -> Void]) {
        guard !pending.done else { return }
        pending.done = true; pending.timer?.cancel()
        queue.removeAll { $0 === pending }; taken[pending.request.id] = nil
        let continuation = pending.continuation; pending.continuation = nil
        out.append { continuation?.resume(with: result) }
    }
    /// The agent did not answer `pending` as it should. The second time the request ends, so that the person is not left waiting; whether it did.
    private func missed(_ pending: Pending, _ out: inout [() -> Void]) -> Bool {
        pending.misses += 1
        guard pending.misses > 1 else { return false }
        settle(pending, .failure(CompanionError.unavailable(Self.gaveNone)), &out)
        return true
    }
    private func expire(_ pending: Pending, taken wasTaken: Bool) {
        var out: [() -> Void] = []
        lock.lock()
        if !pending.done, (pending.connection != nil) == wasTaken {
            let why = wasTaken ? "Your agent took the request and did not answer in 5 minutes. Ask again."
                : linked.map {
                    let again = $0.name == "Claude Code" ? "run /syncr:link there again." : "link it again."
                    return "\($0.name) is linked but is not taking requests. See what it is doing, then \(again)"
                } ?? Self.noAgent
            settle(pending, .failure(CompanionError.unavailable(why)), &out)
        }
        lock.unlock()
        out.forEach { $0() }
    }
    private func timer(_ seconds: Double, _ fire: @escaping @Sendable () -> Void) -> Task<Void, Never> {
        Task { guard (try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1e9))) != nil else { return }; fire() }
    }
}

/// The person's own agent as the companion: each request goes to the agent that is linked, which answers it whole. Everything else
/// (prompts, parser, pen, strip, budgets, Stop, undo) is the engine's, as for any provider.
public final class LinkedAgentProvider: CompanionProvider, @unchecked Sendable {
    private let link: AgentLink
    public init(link: AgentLink) { self.link = link }

    public func signInState() async -> String { link.linkedName.map { "\($0) is linked" } ?? "No agent is linked yet" }
    public func models() async throws -> [ProviderModel] { [ProviderModel(id: "agent", name: "Your agent")] }
    public let supportsConcurrentStreams = false
    /// An agent answers whole, not in tokens: no backup request, and no limit shorter than the time it has to answer.
    public var inkDeadlines: InkDeadlines? { InkDeadlines(hedge: 1e6, firstByte: 330, stall: 330, attempts: 1) }

    public func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        // Reading along is never sent: the person's agent must not be woken every 20 seconds.
        if request.purpose == .gate {
            return AsyncThrowingStream { stream in
                stream.yield(.text(#"{"decision":"quiet","reason":"Your own agent is not asked to read along.","kind":"question"}"#))
                stream.yield(.usage(Usage())); stream.finish()
            }
        }
        let asked = AgentRequest(id: UUID().uuidString.lowercased(), kind: request.purpose == .ink ? "drawing" : "answer", instructions: request.system, content: request.prompt,
                                 images: request.images, schema: request.schema.map { String(decoding: $0, as: UTF8.self) })
        return AsyncThrowingStream { stream in
            let task = Task {
                do {
                    let text = try await link.offer(asked) { $0.utf8.count > 262_144 ? "it is over 256 KiB" : request.check?($0) }
                    // The agent's use is its own: nothing is counted against the day's budget.
                    stream.yield(.text(text)); stream.yield(.usage(Usage())); stream.finish()
                } catch { stream.finish(throwing: error) }
            }
            stream.onTermination = { _ in task.cancel() }
        }
    }
}
