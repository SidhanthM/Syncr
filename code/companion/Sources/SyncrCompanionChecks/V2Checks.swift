import Foundation
import SyncrCompanion
import SyncrJudgment
import SyncrCheckKit

// What several of these checks replay.
private let input = RequestInput(markdown: "cache", changed: ByteSpan(start: 0, end: 5), instruction: "Explain cache")
private let margin = "{\"type\":\"margin\",\"quote\":\"cache\",\"kind\":\"question\",\"text\":\"When is it invalidated?\"}\n"
private let longMargin = "{\"type\":\"margin\",\"quote\":\"cache\",\"kind\":\"explanation\",\"text\":\"" + Array(repeating: "word", count: 100).joined(separator: " ") + "\"}\n"
/// A model that draws although there is no picture item: the old header, and SVG.
private let drawingHeader = "{\"type\":\"picture\",\"quote\":\"cache\",\"title\":\"Flow\"}\n"
private let drawing = "<svg viewBox=\"0 0 320 80\">\n<g data-step=\"1\"><rect width=\"80\" height=\"40\"/></g>\n</svg>\n"
private func collect(_ engine: CompanionEngine, _ event: EngineEvent, at: Double = 3) async throws -> [EngineOutput] {
    var result: [EngineOutput] = []
    for await value in try await engine.events(for:event,at:at) { result.append(value) }; return result
}
private func replyLine(_ id: String, _ text: String) throws -> String {
    // Header order as the prompt gives it (type, threadID, text); previews depend on text coming last.
    func j(_ v: String) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed]), as: UTF8.self) }
    return "{\"type\":\"reply\",\"threadID\":\(try j(id)),\"text\":\(try j(text))}\n"
}
private func stepNames(_ out: [EngineOutput]) -> [String] { out.compactMap { if case .step(let s) = $0 { return s.rawValue }; return nil } }
private let askID = "ask-thread-1"
private let askThread = Conversation(id: askID, quote: "cache", kind: "question", text: "Run me through caching", reader: "r", state: "open", messages: [ConversationMessage(who: "You", text: "Run me through caching")])
private let askInput: RequestInput = { var asked = input; asked.threads = [askThread]; asked.askThreadID = askID; return asked }()

private func streamParserChecks() async throws {
    let oldInput=try JSONDecoder().decode(RequestInput.self,from:Data("{\"markdown\":\"cache\"}".utf8))
    try check(oldInput.images.isEmpty && oldInput.pagePNG == nil,"old request JSON remains decodable")
    var parser = ItemStreamParser(input: input); var parsed: [ParsedStreamEvent] = []
    for char in margin { try parser.append(String(char)) { parsed.append($0) } }; try parser.finish()
    try check(parsed.filter { if case .item = $0 { return true }; return false }.count == 1, "incremental item one character at a time")
    try check(parsed.contains { if case .textPreview(let p) = $0 { return p?.text == "When" }; return false }, "margin text previews before complete JSON")
    try check(parsed.contains { if case .textPreview(nil) = $0 { return true }; return false }, "complete item clears preview")
    var eofParser = ItemStreamParser(input: input); var eofItems: [ParsedStreamEvent] = []
    try eofParser.append(String(margin.dropLast())) { eofItems.append($0) }
    try eofParser.finish { eofItems.append($0) }
    try check(eofItems.contains { if case .item(.margin) = $0 { return true }; return false }, "successful provider EOF delimits final complete header")
    var askParser = ItemStreamParser(input: input, marginWords: 150); var askItems: [ParsedStreamEvent] = []
    try askParser.append(longMargin) { askItems.append($0) }
    try check(askItems.contains { if case .item(.margin) = $0 { return true }; return false }, "direct ask accepts a 100-word margin")
    try await expectError("read-along accepted a 100-word margin") { var strict = ItemStreamParser(input: input); try strict.append(longMargin) { _ in } }
    // Asking for a longer reply lifts the length limit only; the thread must still exist.
    var longAsk = input; longAsk.instruction = "Reply with more than 150 words"
    try await expectError("reply to an unknown thread accepted") { var p = ItemStreamParser(input: longAsk); try p.append("{\"type\":\"reply\",\"threadID\":\"invented\",\"text\":\"No\"}\n") { _ in } }
    var items: [ParsedStreamEvent] = []; parser = ItemStreamParser(input: input)
    try await expectError("malformed stream accepted") { try parser.append(margin + "{\"type\":\"evil\"}\n") { items.append($0) } }
    try check(items.count == 1, "complete valid item preserved in malformed chunk")
    for text in ["{\"type\":\"quiet\",\"type\":\"quiet\"}\n", "{\"type\":\"quiet\"}\n" + margin, margin.replacingOccurrences(of: "cache", with: "invented"), margin.replacingOccurrences(of: "question", with: "evil")] {
        var parser = ItemStreamParser(input: input)
        try await expectError("invalid v2 stream accepted") { try parser.append(text) { _ in }; try parser.finish() }
    }
}

private func requestShapeChecks() async throws {
    let style = try StreamRequest(model: "test", input: input)
    try check(style.context.contains("Unchanged") && style.changed.contains("cache"), "cache order")
    try check(!style.wirePreview.lowercased().contains("svg") && !style.system.contains("picture"), "no picture is asked for")
    let modelDefaults = try ModelSettings.defaults(from: [ProviderModel(id:"gpt-6.1-terra",name:""),ProviderModel(id:"gpt-6.1-sol",name:"")])
    try check(modelDefaults.gate == "gpt-6.1-terra" && modelDefaults.answer == "gpt-6.1-sol", "defaults only from catalog")
}

private func imagePreviewChecks() async throws {
    var imageInput = input; imageInput.images = [NoteImage(id: "fixture", data: Data([1, 2, 3]))]
    for provider in [PiAIProvider(helper: PiAIHelper(store: PiAIMemoryStore())), ClaudeCodeProvider()] as [any CompanionProvider] {
        let preview = try provider.streamPreview(try StreamRequest(model: "claude-code/opus", input: imageInput))
        try check(preview.contains("sha256=") && !preview.contains("AQID"), "a preview has a picture's hash, not its bytes")
    }
}

private func engineDeathAndCancelChecks(tmp: URL) async throws {
    let recorded = RecordedStreamProvider(passes:[RecordedStreamPass(frames:[RecordedStreamFrame(.text(String(margin.prefix(15)))),RecordedStreamFrame(.text(String(margin.dropFirst(15))),afterNanoseconds:5_000_000),RecordedStreamFrame(.text("{\"type\":")),],fails:true),RecordedStreamPass(text:margin)])
    let engine = CompanionEngine(provider:recorded,models:ModelSettings(gate:"small",answer:"large"),stateFolder:tmp)
    let died = try await collect(engine,.ask(input))
    try check(died.contains { if case .item(.margin) = $0 { return true }; return false } && died.contains { if case .failed = $0 { return true }; return false }, "provider death preserves complete margin only")
    let restarted = try await collect(engine,.ask(input),at:30)
    try check(restarted.contains { if case .finished = $0 { return true }; return false }, "next pass after provider death")
    let stagedProvider=RecordedStreamProvider(passes:[RecordedStreamPass(frames:[RecordedStreamFrame(.text(margin)),RecordedStreamFrame(.text("{\"type\":")),RecordedStreamFrame(.text("unfinished"),afterNanoseconds:300_000_000)])])
    let stagedEngine=CompanionEngine(provider:stagedProvider,models:ModelSettings(gate:"s",answer:"a"))
    let stagedEvents=try await stagedEngine.events(for:.ask(input),at:0)
    let stagingHost=Task { var staged:[StreamItem]=[]; var stored:[StreamItem]=[]
        for await value in stagedEvents { switch value { case .item(let item):staged.append(item);await stagedEngine.cancel();case .cancelled:staged=[];case .finished:stored+=staged;default:break } }; return stored
    }
    try check(await stagingHost.value == [],"host staging discards even complete pass items on cancellation")
    let slow = RecordedStreamProvider(passes:[RecordedStreamPass(frames:[RecordedStreamFrame(.text("{\"type\":\"margin\"")),RecordedStreamFrame(.text(margin),afterNanoseconds:300_000_000)])])
    let slowEngine = CompanionEngine(provider:slow,models:ModelSettings(gate:"s",answer:"a"))
    let stream = try await slowEngine.events(for:.ask(input),at:0)
    let reader = Task { var result:[EngineOutput]=[]; for await value in stream { result.append(value) }; return result }
    try await Task.sleep(nanoseconds:20_000_000)
    try await expectError("overlapping engine pass") { _ = try await slowEngine.events(for:.ask(input),at:1) }
    await slowEngine.cancel()
    let cancelled = await reader.value
    try check(cancelled.contains { if case .cancelled = $0 { return true }; return false } && !cancelled.contains { if case .item = $0 { return true }; return false }, "cancel mid-item applies nothing")
}

private func scriptedHourChecks(tmp: URL) async throws {
    // A scripted hour: changed each ten seconds, pause eligibility still at least twenty seconds apart.
    var scripts: [RecordedStreamPass] = []
    for i in 0..<180 { scripts.append(RecordedStreamPass(text:"{\"decision\":\"\(i % 3 == 0 ? "speak":"quiet")\",\"reason\":\"recorded\",\"kind\":\"question\"}\n")); if i % 3 == 0 { scripts.append(RecordedStreamPass(text:margin)) } }
    let hourProvider = RecordedStreamProvider(passes:scripts)
    let hour = CompanionEngine(provider:hourProvider,models:ModelSettings(gate:"small",answer:"strong"),stateFolder:tmp)
    await hour.configure(mode:.thinksWithYou,unpinnedNotes:0)
    var times:[Int]=[]; var answers=0
    for t in 0..<3600 {
        if t % 10 == 0 { await hour.activity(at:Double(t)) }
        let values = try await collect(hour,.pause(input),at:Double(t))
        if values.contains(where:{ if case .gate = $0 { return true }; return false }) { times.append(t) }
        answers += values.filter { if case .item(.margin) = $0 { return true }; return false }.count
    }
    try check(times.count == 180 && zip(times,times.dropFirst()).allSatisfy { $1-$0 >= 20 } && times.allSatisfy { $0 % 10 >= 3 }, "hour gate timing")
    try check(answers == 60 && hourProvider.attempts == 240 && hourProvider.requestedModels.filter { $0 == "strong" }.count == 60, "hour answers only on speak")
    await hour.configure(mode:.off,unpinnedNotes:0)
    _ = try await collect(hour,.pause(input),at:3700)
    try await expectError("Off accepted", matching: isOff) { _ = try await collect(hour,.ask(input),at:3700) }
    try check(hourProvider.attempts == 240,"Off zero further attempts")
    let feedback = LocalDecisionLog(stateFolder:tmp)
    for action in [FeedbackAction.dismiss] { try await feedback.recordFeedback(action:action,passage:"cache",itemID:"fixture") }
    let log = try String(contentsOf:tmp.appendingPathComponent("companion-decisions.jsonl"))
    // A line for each of the 180 gates, and the one feedback.
    try check(log.split(separator:"\n").count == 181 && log.contains("\"dismiss\""),"local decisions and feedback JSONL")
}

private func gateBudgetChecks() async throws {
    let cappedProvider=RecordedStreamProvider(passes:[RecordedStreamPass(text:"{\"decision\":\"speak\",\"reason\":\"test\",\"kind\":\"question\"}\n")])
    let cappedEngine=CompanionEngine(provider:cappedProvider,models:ModelSettings(gate:"s",answer:"a"),budget:BudgetMeter(day:BudgetMeter.dayKey(),tokenLimit:1))
    await cappedEngine.configure(mode:.thinksWithYou,unpinnedNotes:3); await cappedEngine.activity(at:0)
    _ = try await collect(cappedEngine,.pause(input),at:3); try check(cappedProvider.attempts == 0,"engine screen cap prevents even gate construction")
    await cappedEngine.configure(mode:.thinksWithYou,unpinnedNotes:0)
    _ = try await collect(cappedEngine,.pause(input),at:3); try check(cappedProvider.attempts == 1,"gate budget cannot silently launch answer")
    // A pause is silent once half of the day is its own; asking goes on.
    let halfProvider=RecordedStreamProvider(passes:[RecordedStreamPass(text:"{\"decision\":\"speak\",\"reason\":\"test\",\"kind\":\"question\"}\n"),RecordedStreamPass(text:margin)])
    let halfEngine=CompanionEngine(provider:halfProvider,models:ModelSettings(gate:"s",answer:"a"),budget:BudgetMeter(day:BudgetMeter.dayKey(),tokenLimit:30))
    await halfEngine.configure(mode:.thinksWithYou,unpinnedNotes:0); await halfEngine.activity(at:0)
    let stopped=try await collect(halfEngine,.pause(input),at:3)
    try check(halfProvider.attempts == 1 && stopped.contains { if case .failed = $0 { return true }; return false }, "the half is checked between the read and the answer")
    await halfEngine.activity(at:30); _ = try await collect(halfEngine,.pause(input),at:40); try check(halfProvider.attempts == 1, "and before the read")
    _ = try await collect(halfEngine,.ask(input),at:41); try check(halfProvider.attempts == 2, "what is asked for still goes")
    await halfEngine.setLimits(tokens:1,requests:1,unlimited:true)
    let meter=await halfEngine.meter(); try check(meter.unlimited && !meter.reached, "unlimited is passed on")
    let invalidGate=RecordedStreamProvider(passes:[RecordedStreamPass(text:"{\"decision\":\"maybe\",\"reason\":\"test\",\"kind\":\"question\"}\n")])
    let invalidEngine=CompanionEngine(provider:invalidGate,models:ModelSettings(gate:"s",answer:"a"))
    await invalidEngine.configure(mode:.thinksWithYou,unpinnedNotes:0); await invalidEngine.activity(at:0)
    _ = try await collect(invalidEngine,.pause(input),at:3); try check(invalidGate.attempts == 1,"invalid gate never launches strong answer")
}

/// There is no picture item. A model that draws anyway leaves its words, or nothing: never an error, and never a second call.
private func drawnAnywayChecks() async throws {
    let cases: [(answer: String, notes: Int)] = [
        (drawingHeader + drawing + margin, 1),
        (margin + "```svg\n" + drawing + "```\n", 1),
        ("<?xml version=\"1.0\"?>\n<svg/>\n" + margin, 1),
        (drawingHeader + drawing, 0),
        (drawing, 0),
        ("<svg viewBox=\"0 0 320 80\">\n<rect", 0),
    ]
    for (answer, notes) in cases {
        let provider = RecordedStreamProvider(passes: [RecordedStreamPass(frames: answer.map { RecordedStreamFrame(.text(String($0))) })])
        let out = try await collect(CompanionEngine(provider: provider, models: ModelSettings(gate: "s", answer: "a")), .ask(input))
        let found = out.filter { if case .item(.margin) = $0 { return true }; return false }.count
        let ended = out.contains { if case .finished = $0 { return true }; return false }
        let failed = out.contains { if case .failed = $0 { return true }; return false }
        let leaked = out.contains { if case .textPreview(let p?) = $0 { return p.text.contains("<") }; return false }
        try check(found == notes && ended && !failed && !leaked && provider.attempts == 1, "drawn anyway: \(answer.debugDescription) gave \(found) notes, ended \(ended), failed \(failed)")
    }
    // The gate may still say picture; the answer is asked for in words.
    let gate = RecordedStreamPass(text: "{\"decision\":\"speak\",\"reason\":\"r\",\"kind\":\"picture\"}\n")
    let engine = CompanionEngine(provider: RecordedStreamProvider(passes: [gate, RecordedStreamPass(text: margin)]), models: ModelSettings(gate: "s", answer: "a"))
    await engine.configure(mode: .thinksWithYou, unpinnedNotes: 0); await engine.activity(at: 0)
    _ = try await collect(engine, .pause(input))
    let sent = await engine.lastRequest ?? ""
    try check(sent.contains("explanation about this passage") && !sent.contains("picture"), "a gate's picture becomes an explanation")
}

private func askThreadChecks() async throws {
    try check(try JSONDecoder().decode(RequestInput.self, from: JSONEncoder().encode(askInput)).askThreadID == askID, "askThreadID round-trips")
    let answer = "Two sum asks for two indices whose values add to the target.\n\n1. Walk the array once.\n2. Keep a dictionary from value to index.\n3. If target minus the current value is in it, return both indices.\n\n```python\ndef two_sum(nums, target):\n    seen = {}\n    for i, n in enumerate(nums):\n        if target - n in seen:\n            return [seen[target - n], i]\n        seen[n] = i\n```\n\nUse `seen` for O(1) lookups; the whole pass is O(n)."
    let answerLine = try replyLine(askID, answer)
    let answerProvider = RecordedStreamProvider(passes: [RecordedStreamPass(frames: stride(from: 0, to: answerLine.count, by: 40).map { RecordedStreamFrame(.text(String(answerLine.dropFirst($0).prefix(40)))) } + [RecordedStreamFrame(.usage(Usage(input: 10, output: 5)))])])
    let answerEngine = CompanionEngine(provider: answerProvider, models: ModelSettings(gate: "s", answer: "a"))
    let answerOut = try await collect(answerEngine, .ask(askInput))
    let replies: [String] = answerOut.compactMap { if case .item(.reply(let id, let t)) = $0, id == askID { return t }; return nil }
    try check(replies == [answer] && replies[0].contains("```python") && replies[0].contains("1. Walk"), "ask thread answer with list and code block arrives intact")
    try check(!answerOut.contains { if case .item(.margin) = $0 { return true }; return false } && answerOut.contains { if case .finished = $0 { return true }; return false }, "ask thread answer is reply items, no margin")
    let growing: [String] = answerOut.compactMap { if case .textPreview(let p?) = $0, p.threadID == askID, p.kind == "reply" { return p.text }; return nil }
    try check(growing.count > 3 && growing.first!.count < growing.last!.count && zip(growing, growing.dropFirst()).allSatisfy { $1.hasPrefix($0) } && answer.hasPrefix(growing.last!), "reply text previews grow while streaming")
    try check(stepNames(answerOut) == ["thinking", "writing"], "steps for a text-only ask: \(stepNames(answerOut))")
    let sent = await answerEngine.lastRequest ?? ""
    try check(sent.contains("Asked directly in thread \(askID)") && sent.contains("at most about 400 words"), "ask thread instruction in the request")
    // Hard bound: 600 and 700 words are kept, 701 is not, and what came before survives.
    for (n, kept) in [(600, true), (700, true), (701, false)] {
        let provider = RecordedStreamProvider(passes: [RecordedStreamPass(text: try replyLine(askID, "First part.") + (try replyLine(askID, Array(repeating: "word", count: n).joined(separator: " "))))])
        let out = try await collect(CompanionEngine(provider: provider, models: ModelSettings(gate: "s", answer: "a")), .ask(askInput))
        let got = out.compactMap { if case .item(.reply(_, let t)) = $0 { return t }; return nil }
        try check(kept ? got.count == 2 : got == ["First part."] && out.contains { if case .failed = $0 { return true }; return false }, "ask reply bound at \(n) words")
    }
    var tooBig = ItemStreamParser(input: askInput)
    try await expectError("oversized reply accepted") { try tooBig.append(try replyLine(askID, String(repeating: "a", count: ItemStreamParser.askReplyByteLimit + 1))) { _ in } }
    var otherThread = ItemStreamParser(input: askInput)
    try await expectError("reply to unknown thread accepted") { try otherThread.append(try replyLine("elsewhere", "No.")) { _ in } }
    var unthreaded = ItemStreamParser(input: input)
    try await expectError("reply on a thread the request lacks accepted") { try unthreaded.append(try replyLine(askID, "No.")) { _ in } }
    // An ask without a thread keeps today's behaviour.
    let plainEngine = CompanionEngine(provider: RecordedStreamProvider(passes: [RecordedStreamPass(text: longMargin)]), models: ModelSettings(gate: "s", answer: "a"))
    let plainOut = try await collect(plainEngine, .ask(input))
    let plainSent = await plainEngine.lastRequest ?? ""
    try check(plainOut.contains { if case .item(.margin) = $0 { return true }; return false } && plainSent.contains("Asked directly: answer in margin items"), "ask without a thread unchanged")
    // Steps for an ask whose answer drew anyway, and for a read-along pass.
    let stepProvider2 = RecordedStreamProvider(passes: [RecordedStreamPass(text: try replyLine(askID, "Here is the board.") + drawingHeader + drawing)])
    let stepOut = try await collect(CompanionEngine(provider: stepProvider2, models: ModelSettings(gate: "s", answer: "a")), .ask(askInput))
    try check(stepNames(stepOut) == ["thinking", "writing"] && stepOut.contains { if case .item(.reply) = $0 { return true }; return false }, "an ask whose answer drew: the reply, and its steps \(stepNames(stepOut))")
    let readProvider = RecordedStreamProvider(passes: [RecordedStreamPass(text: "{\"decision\":\"speak\",\"reason\":\"r\",\"kind\":\"question\"}\n"), RecordedStreamPass(text: margin)])
    let readEngine = CompanionEngine(provider: readProvider, models: ModelSettings(gate: "s", answer: "a"))
    await readEngine.configure(mode: .thinksWithYou, unpinnedNotes: 0); await readEngine.activity(at: 0)
    let readOut = try await collect(readEngine, .pause(askInput), at: 3)
    try check(stepNames(readOut) == ["deciding", "thinking", "writing"] && readOut.contains { if case .item(.margin) = $0 { return true }; return false }, "read-along steps: \(stepNames(readOut))")
    let readSent = await readEngine.lastRequest ?? ""
    try check(!readSent.contains("Asked directly") && !readSent.contains("Asked directly in thread"), "read-along ignores askThreadID")
    var readLong = ItemStreamParser(input: askInput)
    try await expectError("margin over 60 words accepted next to an ask thread") { try readLong.append(longMargin) { _ in } }
}

private func judgmentChecks(tmp: URL) async throws {
    let setFolder=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Judgment")
    let cases=try JudgmentCase.load(folder:setFolder); try check(cases.count == 24,"authored judgment set")
    var judgePasses:[RecordedStreamPass]=[]; var seededFalseAlarm=false
    for c in cases {
        let falseAlarm=c.expected == "quiet" && !seededFalseAlarm
        if falseAlarm { seededFalseAlarm=true }
        let speak=c.expected != "quiet" || falseAlarm
        let kind=["ask":"question","explain":"explanation","draw":"picture"][c.expected] ?? "question"
        let gate=["decision":speak ? "speak":"quiet","reason":"scripted scoring fixture","kind":kind]
        judgePasses.append(RecordedStreamPass(text:String(decoding:try JSONSerialization.data(withJSONObject:gate),as:UTF8.self)))
        if speak {
            let obj:[String:Any]=["type":"margin","quote":c.passage,"kind":kind == "picture" ? "explanation":kind,"text":"The table shows the cases. Read each row in order."]
            let margin=String(decoding:try JSONSerialization.data(withJSONObject:obj),as:UTF8.self)+"\n"
            judgePasses.append(RecordedStreamPass(text:margin))
        }
    }
    let scored=await JudgmentRunner(provider:RecordedStreamProvider(passes:judgePasses),models:ModelSettings(gate:"s",answer:"a")).run(cases:cases,route:"scorer-test")
    try check(scored.quietWhenExpected.correct == 11 && scored.quietWhenExpected.total == 12 && scored.spokeWhenExpected.correct == 12 && scored.rightKind.correct == 12 && scored.rightPassage.correct == 12,"judgment measures including a seeded false alarm")
    try scored.write(to:tmp.appendingPathComponent("score.json"))
}

let v2Suite: [AsyncCheck] = [
    AsyncCheck("v2.parser") { try await streamParserChecks() },
    AsyncCheck("v2.request-shape") { try await requestShapeChecks() },
    AsyncCheck("v2.image-previews") { try await imagePreviewChecks() },
    AsyncCheck("v2.engine-death-and-cancel") { try await withTempFolder { try await engineDeathAndCancelChecks(tmp: $0) } },
    AsyncCheck("v2.scripted-hour") { try await withTempFolder { try await scriptedHourChecks(tmp: $0) } },
    AsyncCheck("v2.gate-budget") { try await gateBudgetChecks() },
    AsyncCheck("v2.drawn-anyway") { try await drawnAnywayChecks() },
    AsyncCheck("v2.ask-thread") { try await askThreadChecks() },
    AsyncCheck("v2.judgment") { try await withTempFolder { try await judgmentChecks(tmp: $0) } },
]
