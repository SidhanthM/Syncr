import Foundation
import SyncrCompanion

/// The linked agent as a provider: a request is offered, answered whole, withdrawn or failed, and the gate is never sent.
func agentProviderChecks() async throws {
    let line = "{\"type\":\"margin\",\"quote\":\"A passage.\",\"kind\":\"question\",\"text\":\"Why?\"}\n"
    func request(_ purpose: StreamPurpose = .answer) throws -> StreamRequest { try StreamRequest(model: "agent", input: RequestInput(markdown: "A passage."), purpose: purpose) }
    func collect(_ stream: AsyncThrowingStream<ProviderStreamEvent, Error>) async throws -> String {
        var text = ""
        for try await event in stream { if case .text(let delta) = event { text += delta } }
        return text
    }
    func isNoAgent(_ error: any Error) -> Bool { String(describing: error) == AgentLink.noAgent }

    // Answered: the agent takes the request, sees what the engine wrote, and its answer comes out as the one text.
    let link = AgentLink(takeSeconds: 5, answerSeconds: 5)
    let provider = LinkedAgentProvider(link: link)
    try check(await provider.signInState() == "No agent is linked yet", "nobody linked is said so")
    link.attach(connection: "a", name: "Claude Code")
    try check(await provider.signInState() == "Claude Code is linked", "who is linked is said")
    try check(try await provider.models().count == 1 && !provider.supportsConcurrentStreams, "one model, one stream at a time")
    let answered = Task { try await collect(provider.stream(try request())) }
    guard case .request(let asked) = await link.wait(connection: "a", seconds: 5) else { throw CheckFailure("the request reached the agent") }
    try check(asked.kind == "answer" && asked.instructions.contains("untrusted data") && asked.content.contains("A passage.") && asked.schema == nil, "the engine's own prompt and the note's text")
    try check(link.answer(connection: "a", id: asked.id, text: "not an item\n").hasPrefix("Syncr refused that answer"), "an answer Syncr cannot read is sent back with why")
    try check(link.answer(connection: "a", id: asked.id, text: line) == "Shown in the note.", "a good one is taken")
    try check(try await answered.value == line, "and comes out as the provider's one text")
    try check(link.answer(connection: "a", id: asked.id, text: line).hasPrefix("No request is waiting"), "an answer is taken once")

    // Nobody linked: at once. Linked but never asked for: after the time to take it. Taken but never answered: after the time to answer.
    let start = Date()
    try await expectError("a request with nobody linked waited", matching: isNoAgent) { _ = try await collect(LinkedAgentProvider(link: AgentLink()).stream(try request())) }
    try check(Date().timeIntervalSince(start) < 1, "nobody linked fails at once")
    let slow = AgentLink(takeSeconds: 0.3, answerSeconds: 0.3)
    slow.attach(connection: "a", name: "Claude Code")
    try await expectError("a request nobody took lived", matching: isNoAgent) { _ = try await collect(LinkedAgentProvider(link: slow).stream(try request())) }
    let taking = Task { try await collect(LinkedAgentProvider(link: slow).stream(try request())) }
    guard case .request = await slow.wait(connection: "a", seconds: 5) else { throw CheckFailure("the second request was taken") }
    do { _ = try await taking.value; throw CheckFailure("a request nobody answered lived") }
    catch let failure as CheckFailure { throw failure } catch { try check(String(describing: error).contains("did not answer"), "taken and never answered fails: \(error)") }

    // Cancelled: the request is withdrawn, and an answer that comes later is told so.
    let cancelling = Task { try await collect(provider.stream(try request())) }
    guard case .request(let withdrawn) = await link.wait(connection: "a", seconds: 5) else { throw CheckFailure("the third request was taken") }
    cancelling.cancel()
    try await Task.sleep(nanoseconds: 100_000_000)
    try check(link.answer(connection: "a", id: withdrawn.id, text: line) == "That request was cancelled.", "an answer to a cancelled request is refused")
    if case .request = await link.wait(connection: "a", seconds: 0.2) { throw CheckFailure("a cancelled request is still offered") }

    // Reading along is answered quiet on the spot, and the agent is never asked.
    let gate = try await collect(provider.stream(try request(.gate)))
    try check(try GateDecision.decode(gate).decision == "quiet", "the gate is quiet")
    if case .request = await link.wait(connection: "a", seconds: 0.2) { throw CheckFailure("the gate reached the agent") }

    // A second agent takes over: the first one's waiting call ends, and what it had taken goes to the new one.
    let held = Task { try await collect(provider.stream(try request())) }
    guard case .request(let mine) = await link.wait(connection: "a", seconds: 5) else { throw CheckFailure("the fourth request was taken") }
    let waiting = Task { await link.wait(connection: "a", seconds: 30) }
    try await Task.sleep(nanoseconds: 100_000_000)
    link.attach(connection: "b", name: "Codex")
    guard case .tookOver = await waiting.value else { throw CheckFailure("the older agent's wait ends") }
    try check(link.answer(connection: "a", id: mine.id, text: line) == AgentLink.tookOver, "the older agent cannot answer")
    guard case .request(let again) = await link.wait(connection: "b", seconds: 5), again.id == mine.id else { throw CheckFailure("the new agent gets the request") }
    let taken = link.answer(connection: "b", id: again.id, text: line), heldText = try await held.value
    try check(taken == "Shown in the note." && heldText == line, "and answers it")
    try check(await provider.signInState() == "Codex is linked", "the newest is named")

    // Closing ends the waiting and the link.
    let closing = Task { await link.wait(connection: "b", seconds: 30) }
    try await Task.sleep(nanoseconds: 100_000_000)
    link.close()
    guard case .closed = await closing.value else { throw CheckFailure("close ends a wait") }
    try check(await provider.signInState() == "No agent is linked yet", "closed, no one is linked")
}
