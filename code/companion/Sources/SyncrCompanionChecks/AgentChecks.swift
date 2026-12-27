import Foundation
import SyncrCompanion

/// The linked agent as a provider: a request is offered, answered whole, withdrawn or failed, and the gate is never sent.
func agentProviderChecks() async throws {
    let line = "{\"type\":\"margin\",\"quote\":\"A passage.\",\"kind\":\"question\",\"text\":\"Why?\"}\n"
    func request(_ purpose: StreamPurpose = .answer) throws -> StreamRequest {
        var made = try StreamRequest(model: "agent", input: RequestInput(markdown: "A passage."), purpose: purpose)
        made.check = { $0 == line ? nil : "item header" }   // the engine's own is checked in the Mac's `agent.endpoint`
        return made
    }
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
    try check(asked.kind == "answer" && asked.instructions.contains("untrusted data") && asked.content.contains("A passage."), "the engine's own prompt and the note's text")
    try check(link.answer(connection: "a", id: asked.id, text: "not an item\n") == "Syncr refused that answer: item header. Send the whole answer again.", "an answer Syncr cannot read is sent back with why")
    try check(link.answer(connection: "a", id: asked.id, text: line) == AgentLink.taken, "a good one is taken")
    try check(try await answered.value == line, "and comes out as the provider's one text")
    try check(link.answer(connection: "a", id: asked.id, text: line).hasPrefix("No request is waiting"), "an answer is taken once")

    // Nobody linked: at once. Linked but never asked for: after the time to take it. Taken but never answered: after the time to answer.
    let start = Date()
    try await expectError("a request with nobody linked waited", matching: isNoAgent) { _ = try await collect(LinkedAgentProvider(link: AgentLink()).stream(try request())) }
    try check(Date().timeIntervalSince(start) < 1, "nobody linked fails at once")
    let slow = AgentLink(takeSeconds: 0.3, answerSeconds: 0.3)
    slow.attach(connection: "a", name: "Claude Code")
    func isBusy(_ error: any Error) -> Bool { String(describing: error).hasPrefix("Claude Code is linked but is not taking requests.") && String(describing: error).contains("/syncr:link") }
    try await expectError("a request nobody took lived", matching: isBusy) { _ = try await collect(LinkedAgentProvider(link: slow).stream(try request())) }
    slow.attach(connection: "c", name: "Codex")
    func isCodexBusy(_ error: any Error) -> Bool { String(describing: error).hasPrefix("Codex is linked but is not taking requests.") && !String(describing: error).contains("/syncr:link") }
    try await expectError("Codex busy error must stay neutral", matching: isCodexBusy) { _ = try await collect(LinkedAgentProvider(link: slow).stream(try request())) }
    slow.attach(connection: "a", name: "Claude Code")
    let taking = Task { try await collect(LinkedAgentProvider(link: slow).stream(try request())) }
    guard case .request = await slow.wait(connection: "a", seconds: 5) else { throw CheckFailure("the second request was taken") }
    do { _ = try await taking.value; throw CheckFailure("a request nobody answered lived") }
    catch let failure as CheckFailure { throw failure } catch { try check(String(describing: error).contains("did not answer"), "taken and never answered fails: \(error)") }

    // Cancelled: the request is withdrawn, and an answer that comes later is told so.
    let cancelling = Task { try await collect(provider.stream(try request())) }
    guard case .request(let withdrawn) = await link.wait(connection: "a", seconds: 5) else { throw CheckFailure("the third request was taken") }
    cancelling.cancel()
    try await Task.sleep(nanoseconds: 100_000_000)
    try check(link.answer(connection: "a", id: withdrawn.id, text: line).hasPrefix("That request was cancelled."), "an answer to a cancelled request is refused")
    if case .request = await link.wait(connection: "a", seconds: 0.2) { throw CheckFailure("a cancelled request is still offered") }

    // Asked again while the agent is still on a cancelled request: this one waits for it longer than for an agent that is free.
    let busy = AgentLink(takeSeconds: 0.2, busySeconds: 5, answerSeconds: 5)
    busy.attach(connection: "a", name: "Claude Code")
    let dropped = Task { try await collect(LinkedAgentProvider(link: busy).stream(try request())) }
    guard case .request(let old) = await busy.wait(connection: "a", seconds: 5) else { throw CheckFailure("the first of two was taken") }
    dropped.cancel()
    let next = Task { try await collect(LinkedAgentProvider(link: busy).stream(try request())) }
    try await Task.sleep(nanoseconds: 600_000_000)
    _ = busy.answer(connection: "a", id: old.id, text: line)
    guard case .request(let newer) = await busy.wait(connection: "a", seconds: 5) else { throw CheckFailure("the request made meanwhile did not wait for the agent") }
    let kept = busy.answer(connection: "a", id: newer.id, text: line), nextText = try await next.value
    try check(kept == AgentLink.taken && nextText == line, "and it is answered")

    // Refused twice: the request ends and the person is told, in place of minutes of waiting.
    func isGivenUp(_ error: any Error) -> Bool { String(describing: error).hasPrefix("Your agent gave no answer Syncr can show.") }
    let refusing = Task { try await collect(provider.stream(try request())) }
    guard case .request(let hard) = await link.wait(connection: "a", seconds: 5) else { throw CheckFailure("the refused request was taken") }
    var over = 0
    try check(link.answer(connection: "a", id: hard.id, text: "no") { over += 1 }.hasSuffix("Send the whole answer again.") && over == 0, "the first refusal asks again")
    try check(link.answer(connection: "a", id: hard.id, text: "no") { over += 1 }.hasSuffix("Call wait_for_request.") && over == 1, "the second refusal is the last")
    _ = link.answer(connection: "a", id: hard.id, text: "no") { over += 1 }
    try check(over == 2, "as is an answer to nothing")
    try await expectError("a request refused twice lived", matching: isGivenUp) { _ = try await refusing.value }
    // A program waiting again with a request open gets it once more; after that it has given up.
    let lost = Task { try await collect(provider.stream(try request())) }
    guard case .request(let handed) = await link.wait(connection: "a", seconds: 5) else { throw CheckFailure("the lost request was taken") }
    guard case .nothing = await link.wait(connection: "a", seconds: 0.1, goesOn: true) else { throw CheckFailure("a wait that goes on is no new one") }
    guard case .request(let handedAgain) = await link.wait(connection: "a", seconds: 5), handedAgain.id == handed.id else { throw CheckFailure("the open request is given again") }
    let regained = link.answer(connection: "a", id: handed.id, text: line), lostText = try await lost.value
    try check(regained == AgentLink.taken && lostText == line, "and is answered")
    let left = Task { try await collect(provider.stream(try request())) }
    for _ in 0..<2 { guard case .request = await link.wait(connection: "a", seconds: 5) else { throw CheckFailure("the request left alone was given twice") } }
    guard case .nothing = await link.wait(connection: "a", seconds: 0.1) else { throw CheckFailure("it is not given a third time") }
    try await expectError("a request left alone lived", matching: isGivenUp) { _ = try await left.value }

    // Reading along is answered quiet on the spot, and the agent is never asked.
    let gate = try await collect(provider.stream(try request(.gate)))
    try check(try GateDecision.decode(gate).decision == "quiet", "the gate is quiet")
    if case .request = await link.wait(connection: "a", seconds: 0.2) { throw CheckFailure("the gate reached the agent") }

    // A second agent takes over: the first one's waiting call ends, and what it had taken goes to the new one.
    let held = Task { try await collect(provider.stream(try request())) }
    guard case .request(let mine) = await link.wait(connection: "a", seconds: 5) else { throw CheckFailure("the fourth request was taken") }
    let waiting = Task { await link.wait(connection: "a", seconds: 30, goesOn: true) }
    try await Task.sleep(nanoseconds: 100_000_000)
    link.attach(connection: "b", name: "Codex")
    guard case .tookOver = await waiting.value else { throw CheckFailure("the older agent's wait ends") }
    try check(link.answer(connection: "a", id: mine.id, text: line) == AgentLink.tookOver, "the older agent cannot answer")
    guard case .request(let again) = await link.wait(connection: "b", seconds: 5), again.id == mine.id else { throw CheckFailure("the new agent gets the request") }
    let taken = link.answer(connection: "b", id: again.id, text: line), heldText = try await held.value
    try check(taken == AgentLink.taken && heldText == line, "and answers it")
    try check(await provider.signInState() == "Codex is linked", "the newest is named")

    // Closing ends the waiting and the link.
    let closing = Task { await link.wait(connection: "b", seconds: 30) }
    try await Task.sleep(nanoseconds: 100_000_000)
    link.close()
    guard case .closed = await closing.value else { throw CheckFailure("close ends a wait") }
    try check(await provider.signInState() == "No agent is linked yet", "closed, no one is linked")
}

/// Who answers where: an agent is held for one note or for every note, and nothing of one reach touches another.
func agentReachChecks() async throws {
    let line = "answer"
    let link = AgentLink(takeSeconds: 5, answerSeconds: 5)
    func ask(_ note: String?) throws -> Task<String, Error> {
        let request = try StreamRequest(model: "agent", input: RequestInput(markdown: "Words of \(note ?? "no note")."), purpose: .answer)
        return Task {
            var text = ""
            for try await event in LinkedAgentProvider(link: link, note: note).stream(request) { if case .text(let delta) = event { text += delta } }
            return text
        }
    }
    func waiting(_ connection: String, _ note: String?) async throws -> Task<AgentWait, Never> {
        let task = Task { await link.wait(connection: connection, note: note, seconds: 30, goesOn: true) }
        try await Task.sleep(nanoseconds: 100_000_000)
        return task
    }
    func got(_ task: Task<AgentWait, Never>, _ words: String, _ what: String) async throws -> AgentRequest {
        guard case .request(let request) = await task.value, request.content.contains(words) else { throw CheckFailure(what) }
        return request
    }
    func answer(_ connection: String, _ request: AgentRequest, _ task: Task<String, Error>, _ what: String) async throws {
        let said = link.answer(connection: connection, id: request.id, text: line)
        try check(said == AgentLink.taken, "\(what) (\(said))")
        try check(try await task.value == line, what)
    }
    func fails(_ task: Task<String, Error>, _ words: String, _ what: String) async throws {
        try await expectError(what, matching: { String(describing: $0).hasPrefix(words) }) { _ = try await task.value }
    }

    // A note's own agent comes before every note's, which takes the rest. Waiting for one note is not waiting for another.
    link.attach(connection: "bike", name: "Claude Code", note: "bike")
    let ownOnly = try await waiting("bike", "bike")
    try check(link.isAwaited && link.isAwaited(note: "bike") && !link.isAwaited(note: "car"), "an agent for another note is not waiting for this one")
    try check(link.linkedName == "Claude Code" && link.linkedName(note: "car") == nil, "nor linked to it")
    try check(await LinkedAgentProvider(link: link, note: "car").signInState() == "No agent is linked yet", "and its note says so")
    try await fails(try ask("car"), AgentLink.noAgent, "a note nobody covers waited")
    link.attach(connection: "all", name: "Codex")
    let every = try await waiting("all", nil)
    let car = try ask("car"), bike = try ask("bike")
    let forOwn = try await got(ownOnly, "Words of bike.", "a note's own agent is asked before every note's")
    let forEvery = try await got(every, "Words of car.", "every note's agent takes a note that has none")
    try await answer("bike", forOwn, bike, "the own agent answers")
    try await answer("all", forEvery, car, "and every note's")
    // Its own agent is busy, not gone: the request waits for it, though every note's is free.
    let busyEvery = try await waiting("all", nil)
    let later = try ask("bike")
    try await Task.sleep(nanoseconds: 100_000_000)
    let back = try await waiting("bike", "bike")
    try await answer("bike", try await got(back, "Words of bike.", "a note's request waits for its own agent"), later, "which answers it")

    // Taken over only within a reach.
    let older = try await waiting("bike", "bike")
    link.attach(connection: "newer", name: "Claude Code", note: "bike")
    guard case .tookOver = await older.value else { throw CheckFailure("a newer agent for the note ends the older one's wait") }
    let free = try ask(nil)
    try await answer("all", try await got(busyEvery, "Words of no note.", "and leaves every note's waiting"), free, "which still answers")

    // One connection's end fails only its own requests, and hands over what another covers.
    let mine = try await waiting("newer", "bike")
    let handed = try ask("bike")
    let held = try await got(mine, "Words of bike.", "the note's agent takes it")
    let other = try await waiting("all", nil)
    let kept = try ask("car")
    let keptRequest = try await got(other, "Words of car.", "every note's agent takes another")
    link.detach(connection: "newer")
    let second = try await waiting("all", nil)
    let again = try await got(second, "Words of bike.", "what another agent covers goes to it")
    try check(again.id == held.id, "the same request")
    try await answer("all", again, handed, "and it answers it")
    try await answer("all", keptRequest, kept, "its own request was not touched")
    link.attach(connection: "bike", name: "Claude Code", note: "bike")
    let alone = try await waiting("bike", "bike")
    let spared = try ask("bike")
    let sparedRequest = try await got(alone, "Words of bike.", "the note's agent takes it")
    let beside = try await waiting("all", nil)
    let lost = try ask("car")
    _ = try await got(beside, "Words of car.", "and every note's another")
    link.detach(connection: "all")
    try await fails(lost, "Your agent closed before it answered. Link it again.", "a request nothing else covers outlived its agent")
    try await answer("bike", sparedRequest, spared, "and another's request is untouched")

    // Leaving a note ends the wait for it and not the one for every note. One program may hold both.
    link.attach(connection: "s", name: "Claude Code")
    link.attach(connection: "s", name: "Claude Code", note: "bike")
    let general = try await waiting("s", nil)
    let linked = try await waiting("s", "bike")
    let both = try ask("bike")
    let taken = try await got(linked, "Words of bike.", "the wait for the note takes its request")
    let parked = Task { await link.wait(connection: "s", note: "bike", seconds: 30, goesOn: true) }
    try await Task.sleep(nanoseconds: 100_000_000)
    link.leave(connection: "s", note: "bike")
    guard case .moved = await parked.value else { throw CheckFailure("leaving a note ends its wait") }
    try await answer("s", taken, both, "what it had taken it may still answer")
    let moved = try ask("bike")
    try await answer("s", try await got(general, "Words of bike.", "the wait for every note goes on, and takes the note left"), moved, "and answers it")
    // What one of its waits took is not handed to the other.
    let first = try await waiting("s", nil)
    let open = try ask("car")
    let openRequest = try await got(first, "Words of car.", "every note's wait takes it")
    link.attach(connection: "s", name: "Claude Code", note: "bike")
    if case .request = await link.wait(connection: "s", note: "bike", seconds: 0.1) { throw CheckFailure("a note's wait was given another reach's open request") }
    try await answer("s", openRequest, open, "answered by the one that had it")

    // A start holds its note only until its request is over, and what it is for stays with that note.
    link.close()
    link.attach(connection: "start", name: "Claude Code", note: "bike", once: true)
    link.expect("a bike", note: "bike")
    link.attach(connection: "all", name: "Codex")
    let elsewhere = try await waiting("all", nil)
    let car2 = try ask("car")
    let plain = try await got(elsewhere, "Words of car.", "another note's request")
    try check(plain.about == nil, "what a start is for stays with its own note")
    try await answer("all", plain, car2, "answered")
    let started = try ask("bike")
    try await Task.sleep(nanoseconds: 100_000_000)
    guard case .request(let asked) = await link.wait(connection: "start", note: "bike", seconds: 5), asked.about == "a bike" else { throw CheckFailure("the start is given its request") }
    link.attach(connection: "start", name: "Claude Code")
    guard case .request(let resent) = await link.wait(connection: "start", seconds: 5), resent.id == asked.id else { throw CheckFailure("and given it again, waiting for every note, as before") }
    try await answer("start", asked, started, "it answers it")
    link.attach(connection: "all", name: "Codex")
    try check(link.linkedName(note: "bike") == "Codex", "and leaves nobody attached: the note is every note's again")
    link.detach(connection: "all")
    try check(link.linkedName == nil, "nobody at all")
    // A start that comes to no request leaves nobody either; a note's own agent stays.
    link.attach(connection: "start", name: "Claude Code", note: "bike", once: true)
    link.release(connection: "start", note: "bike")
    try check(link.linkedName == nil, "a start with no request leaves nobody")
    link.attach(connection: "own", name: "Claude Code", note: "bike")
    link.attach(connection: "own", name: "Claude Code", note: "bike", once: true)
    link.release(connection: "own", note: "bike")
    try check(link.linkedName(note: "bike") == "Claude Code", "a start takes nothing from the wait its own program holds")
}
