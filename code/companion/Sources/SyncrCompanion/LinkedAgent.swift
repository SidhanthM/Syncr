import Foundation

/// One request for the linked agent, in the words it reads. The engine's own prompt and the note's text, untouched.
public struct AgentRequest: Sendable {
    public var id: String
    /// `answer` (words, as the instructions' protocol) or `drawing` (lines of the drawing language, as the instructions say).
    public var kind: String
    public var instructions: String, content: String
    public var images: [NoteImage]
    /// What an agent that started it itself said it is for (`AgentLink.expect`).
    public var about: String?
}

/// What `AgentLink.wait` came to.
public enum AgentWait: Sendable {
    case request(AgentRequest)
    /// Time ran out, or the caller was cancelled.
    case nothing
    /// A newer agent is linked now, within this reach.
    case tookOver
    /// This connection left the reach it was waiting in (`leave`).
    case moved
    /// The link was closed: the person chose another provider.
    case closed
}

/// Where the engine meets the agents answering for it; knows nothing of sockets or MCP. The provider offers and waits; the
/// agent side uses `wait` and `answer`. Agents are held by reach: a note, or nil for every note. A request goes to its note's
/// agent, else to the one for every note.
public final class AgentLink: @unchecked Sendable {
    public static let noAgent = "No agent is linked to this note. In Claude Code, run /syncr:link."
    public static let tookOver = "Another agent took over."
    public static let taken = "Syncr took it."
    private static let gaveNone = "Your agent gave no answer Syncr can show. Ask again."
    private final class Pending {
        var request: AgentRequest; let note: String?; let check: @Sendable (String) -> String?
        var continuation: CheckedContinuation<String, Error>?
        /// Who took it, in which reach and by what name; nil while it waits to be taken.
        var connection, reach, name: String?
        /// Answers that were refused, and waits for the next request with this one unanswered.
        var misses = 0
        var timer: Task<Void, Never>?
        var done = false
        init(_ request: AgentRequest, _ note: String?, _ check: @escaping @Sendable (String) -> String?) { self.request = request; self.note = note; self.check = check }
    }
    private final class Waiter {
        let connection: String, reach: String?
        var continuation: CheckedContinuation<AgentWait, Never>?
        var timer: Task<Void, Never>?
        var done = false
        init(_ connection: String, _ reach: String?) { self.connection = connection; self.reach = reach }
    }
    private struct Agent {
        let connection, name: String
        /// Attached by a `start` for its request alone.
        let once: Bool
        /// Was given a request and has not been back since: a withdrawn one keeps it busy until it answers.
        var away = false
    }
    private let lock = NSLock()
    private let takeSeconds: Double, busySeconds: Double, answerSeconds: Double
    private var agents: [String?: Agent] = [:]
    private var expected: [String?: String] = [:]
    private var queue: [Pending] = []
    private var taken: [String: Pending] = [:]
    private var waiters: [Waiter] = []
    /// The last requests that were withdrawn, so that a late answer can be told why it is not wanted.
    private var withdrawn: [(id: String, connection: String?, reach: String?)] = []

    /// `takeSeconds`: wait for the agent to take a request; `busySeconds`: when it is still on an earlier one; `answerSeconds`:
    /// time to answer.
    public init(takeSeconds: Double = 20, busySeconds: Double = 120, answerSeconds: Double = 300) {
        self.takeSeconds = takeSeconds; self.busySeconds = busySeconds; self.answerSeconds = answerSeconds
    }

    /// Called after who is linked changes, with no lock held.
    public var changed: (@Sendable () -> Void)?
    /// Who is linked, as the person knows them ("Claude Code"); nil when no one is.
    public var linkedName: String? { lock.withLock { agents[nil]?.name ?? agents.values.first?.name } }
    /// Who answers `note`.
    public func linkedName(note: String?) -> String? { lock.withLock { agents[reach(of: note)]?.name } }

    /// Someone is waiting for requests now.
    public var isAwaited: Bool { lock.withLock { !waiters.isEmpty } }
    /// The agent that answers `note` is waiting, and takes its next request.
    public func isAwaited(note: String?) -> Bool {
        lock.withLock {
            let reach = reach(of: note)
            return agents[reach].map { agent in waiters.contains { $0.connection == agent.connection && $0.reach == reach } } ?? false
        }
    }
    /// What the next request of `note` is for, when an agent starts it: it goes with that request, whoever takes it.
    public func expect(_ about: String?, note: String? = nil) { lock.withLock { expected[note] = about } }

    // MARK: The agent's side

    /// `connection` is the newest to ask for requests in this reach (`note`, nil for every note): it answers there from now on,
    /// and an older one's waiting calls end. `once`: only until the request it starts is over.
    public func attach(connection: String, name: String, note: String? = nil, once: Bool = false) {
        var out: [() -> Void] = []
        lock.lock()
        let old = agents[note]
        if let old, old.connection != connection {
            for waiter in waiters where waiter.connection == old.connection && waiter.reach == note { out.append(finish(waiter, .tookOver)) }
            // What the old agent had taken but not answered goes to the new one.
            for pending in taken.values.filter({ $0.connection == old.connection && $0.reach == note }).sorted(by: { $0.request.id < $1.request.id }) { requeue(pending) }
        }
        // A start takes nothing from the wait its own connection already holds here.
        agents[note] = Agent(connection: connection, name: name, once: once && !(old?.connection == connection && old?.once == false))
        pump(&out)
        lock.unlock()
        out.forEach { $0() }
        if old?.connection != connection || old?.name != name { changed?() }
    }

    /// A `start` that came to no request leaves nobody attached.
    public func release(connection: String, note: String) {
        var out: [() -> Void] = []
        lock.lock()
        if agents[note]?.connection == connection { dropOnce(note, &out) }
        lock.unlock()
        out.forEach { $0() }
    }

    /// This connection answers `note` no longer: its waits there end. What it has already taken it may still answer.
    public func leave(connection: String, note: String) {
        var out: [() -> Void] = [], was = false
        lock.lock()
        for waiter in waiters where waiter.connection == connection && waiter.reach == note { out.append(finish(waiter, .moved)) }
        if agents[note]?.connection == connection {
            agents[note] = nil; was = true
            failUncovered(&out)
            pump(&out)
        }
        lock.unlock()
        out.forEach { $0() }
        if was { changed?() }
    }

    /// The connection ended. What it had taken goes to another agent that covers the note, and otherwise fails.
    public func detach(connection: String) {
        var out: [() -> Void] = []
        lock.lock()
        for waiter in waiters where waiter.connection == connection { out.append(finish(waiter, .nothing)) }
        let gone = agents.filter { $0.value.connection == connection }.keys
        for reach in gone { agents[reach] = nil }
        for pending in taken.values.filter({ $0.connection == connection }).sorted(by: { $0.request.id < $1.request.id }) {
            if agents[reach(of: pending.note)] != nil { requeue(pending); continue }
            let relink = pending.name == "Claude Code" ? "Run /syncr:link again." : "Link it again."
            settle(pending, .failure(CompanionError.unavailable("Your agent closed before it answered. \(relink)")), &out)
        }
        failUncovered(&out)
        pump(&out)
        lock.unlock()
        out.forEach { $0() }
        if !gone.isEmpty { changed?() }
    }

    /// Nothing is linked and everything waiting ends: Syncr stops listening for an agent.
    public func close() {
        var out: [() -> Void] = []
        lock.lock()
        agents = [:]; expected = [:]
        for waiter in waiters { out.append(finish(waiter, .closed)) }
        for pending in queue + Array(taken.values) { settle(pending, .failure(CompanionError.unavailable(Self.noAgent)), &out) }
        lock.unlock()
        out.forEach { $0() }
        changed?()
    }

    /// The next request of this reach, or `.nothing` after `seconds`; cancelling the task ends the wait. `goesOn`: continues a
    /// wait already begun.
    public func wait(connection: String, note: String? = nil, seconds: Double, goesOn: Bool = false) async -> AgentWait {
        let waiter = Waiter(connection, note)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<AgentWait, Never>) in
                var out: [() -> Void] = []
                lock.lock()
                /// Under the lock: taken here, or by this connection's own `start`.
                func mine(_ pending: Pending) -> Bool { pending.connection == connection && (pending.reach == note || note == nil && agents[pending.reach]?.once == true) }
                if waiter.done { out.append { continuation.resume(returning: .nothing) } }
                else if agents[note]?.connection != connection { waiter.done = true; out.append { continuation.resume(returning: .tookOver) } }
                else if !goesOn, let open = taken.values.first(where: mine), !missed(open, &out) {
                    // Its reply was lost, or another helper of the same program goes on for the one that had it.
                    waiter.done = true; out.append { continuation.resume(returning: .request(open.request)) }
                }
                else {
                    agents[note]?.away = false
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

    /// Answer to a taken request. The reply goes back to the agent verbatim: accepted, or why not. `over` is called unless the
    /// reply asks for the answer again: there is nothing more to say about this id.
    public func answer(connection: String, id: String, text: String, over: () -> Void = {}) -> String {
        /// Under the lock: the request this answers, or why there is none.
        func asked() -> (Pending?, String) {
            if let pending = taken[id], pending.connection == connection { agents[pending.reach]?.away = false; return (pending, "") }
            if let late = withdrawn.first(where: { $0.id == id && ($0.connection ?? connection) == connection }) {
                agents[late.reach]?.away = false
                return (nil, "That request was cancelled. Call wait_for_request.")
            }
            return (nil, agents.values.contains { $0.connection == connection } ? "No request is waiting with that id. Call wait_for_request." : Self.tookOver)
        }
        let (first, why) = lock.withLock { asked() }
        guard let first else { over(); return why }
        // Reading a whole drawing takes a moment: not under the lock.
        let problem = first.check(text)
        var out: [() -> Void] = [], said = Self.taken, again = false
        lock.lock()
        let (pending, late) = asked()
        if let pending, let problem { again = !missed(pending, &out); said = "Syncr refused that answer: \(problem). " + (again ? "Send the whole answer again." : "The person was told that no answer came. Call wait_for_request.") }
        else if let pending { settle(pending, .success(text), &out) }
        else { said = late }
        lock.unlock()
        out.forEach { $0() }
        if !again { over() }
        return said
    }

    // MARK: The engine's side

    /// Offers `request` of `note` and waits for the answer. Fails at once with no agent for it, or if none takes or answers in
    /// time. `check` returns nil to accept, else the problem sent back.
    func offer(_ request: AgentRequest, note: String? = nil, check: @escaping @Sendable (String) -> String?) async throws -> String {
        let pending = Pending(request, note, check)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                var out: [() -> Void] = []
                lock.lock()
                if pending.done { out.append { continuation.resume(throwing: CancellationError()) } }
                else if let agent = agents[reach(of: note)] {
                    pending.request.about = expected.removeValue(forKey: note)
                    pending.continuation = continuation; queue.append(pending)
                    pending.timer = timer(agent.away ? busySeconds : takeSeconds) { [self] in expire(pending, taken: false) }
                    pump(&out)
                }
                else { pending.done = true; out.append { continuation.resume(throwing: CompanionError.unavailable(Self.noAgent)) } }
                lock.unlock()
                out.forEach { $0() }
            }
        } onCancel: {
            var out: [() -> Void] = []
            lock.lock()
            if !pending.done { withdrawn = Array((withdrawn + [(request.id, pending.connection, pending.reach)]).suffix(64)); settle(pending, .failure(CancellationError()), &out) }
            lock.unlock()
            out.forEach { $0() }
        }
    }

    // MARK: Under the lock

    /// The reach that answers `note`: its own agent's, else every note's.
    private func reach(of note: String?) -> String? { agents[note] != nil ? note : nil }
    /// Gives waiting requests to the waiting calls of their agents.
    private func pump(_ out: inout [() -> Void]) {
        var index = 0
        while index < queue.count {
            let pending = queue[index], reach = reach(of: pending.note)
            guard let agent = agents[reach], let waiter = waiters.first(where: { $0.connection == agent.connection && $0.reach == reach }) else { index += 1; continue }
            queue.remove(at: index); agents[reach]?.away = true
            pending.connection = waiter.connection; pending.reach = reach; pending.name = agent.name; taken[pending.request.id] = pending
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
        dropOnce(pending.note, &out)
    }
    private func dropOnce(_ note: String?, _ out: inout [() -> Void]) {
        guard agents[note]?.once == true, !queue.contains(where: { $0.note == note }), !taken.values.contains(where: { $0.note == note }) else { return }
        agents[note] = nil
        out.append { [self] in changed?() }
    }
    private func requeue(_ pending: Pending) {
        taken[pending.request.id] = nil; pending.connection = nil; pending.reach = nil; queue.insert(pending, at: 0)
        pending.timer?.cancel(); pending.timer = timer(takeSeconds) { [self] in expire(pending, taken: false) }
    }
    /// What waits to be taken and no agent covers any more.
    private func failUncovered(_ out: inout [() -> Void]) {
        for pending in queue where agents[reach(of: pending.note)] == nil { settle(pending, .failure(CompanionError.unavailable(Self.noAgent)), &out) }
    }
    /// The agent did not answer `pending` properly; the second time the request ends. True when it did.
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
                : agents[reach(of: pending.note)].map {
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

/// The person's own agent as companion: it answers each request of `note` whole. Prompts, parser, pen, budgets, Stop and undo
/// stay the engine's.
public final class LinkedAgentProvider: CompanionProvider, @unchecked Sendable {
    private let link: AgentLink, note: String?
    public init(link: AgentLink, note: String? = nil) { self.link = link; self.note = note }

    public func signInState() async -> String { (note.map { link.linkedName(note: $0) } ?? link.linkedName).map { "\($0) is linked" } ?? "No agent is linked yet" }
    public func models() async throws -> [ProviderModel] { [ProviderModel(id: "agent", name: "Your agent")] }
    public let supportsConcurrentStreams = false
    /// An agent answers whole, not in tokens: no backup request, and no limit shorter than the time it has to answer.
    public func inkDeadlines(model: String) -> InkDeadlines? { InkDeadlines(hedge: 1e6, firstByte: 330, stall: 330, attempts: 1) }

    public func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        // Reading along is never sent: the person's agent must not be woken every 20 seconds.
        if request.purpose == .gate {
            return AsyncThrowingStream { stream in
                stream.yield(.text(#"{"decision":"quiet","reason":"Your own agent is not asked to read along.","kind":"question"}"#))
                stream.yield(.usage(Usage())); stream.finish()
            }
        }
        let asked = AgentRequest(id: UUID().uuidString.lowercased(), kind: request.purpose == .ink ? "drawing" : "answer", instructions: request.system, content: request.prompt,
                                 images: request.images)
        return AsyncThrowingStream { stream in
            let task = Task { [note] in
                do {
                    let text = try await link.offer(asked, note: note) { $0.utf8.count > 262_144 ? "it is over 256 KiB" : request.check?($0) }
                    // The agent's use is its own: nothing is counted against the day's budget.
                    stream.yield(.text(text)); stream.yield(.usage(Usage())); stream.finish()
                } catch { stream.finish(throwing: error) }
            }
            stream.onTermination = { _ in task.cancel() }
        }
    }
}
