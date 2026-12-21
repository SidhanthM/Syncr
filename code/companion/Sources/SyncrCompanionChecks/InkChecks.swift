import Foundation
import SyncrCompanion
import SyncrCheckKit

/// A reader that stands in for the core's: one object per item, `done` when its braces close, refused when it has no nodes,
/// and the payload is the number of the event.
final class FakeReader: InkReader, @unchecked Sendable {
    private var text = "", depth = 0, closed = false, sent = 0
    let log: ReaderLog
    init(_ log: ReaderLog) { self.log = log }
    func feed(_ bytes: Data) -> [InkEvent] {
        var out: [InkEvent] = []
        for byte in bytes where !closed {
            text.append(Character(UnicodeScalar(byte))); log.append(byte)
            if byte == UInt8(ascii: "{") { depth += 1 }
            if byte == UInt8(ascii: "}") { depth -= 1; closed = depth == 0; if closed { out.append(event(.done)) } }
            if text.hasSuffix("\"nodes\":[]") { closed = true; return [InkEvent(.refused("Nothing to draw: answer in words"))] }
            if text.hasSuffix("\"edges\":[]},") { out.append(event(.skeletonReady)) }
        }
        return out
    }
    func finish() -> [InkEvent] { if closed { return [] }; closed = true; return [InkEvent(.refused("The item was cut off"))] }
    private func event(_ kind: InkEvent.Kind) -> InkEvent { sent += 1; return InkEvent(kind, payload: sent) }
}
/// Every byte any reader was fed, and how many readers were made.
final class ReaderLog: @unchecked Sendable {
    private let lock = NSLock(); private var bytes = Data(); private var made = 0
    func append(_ byte: UInt8) { lock.withLock { bytes.append(byte) } }
    func reader() -> FakeReader { lock.withLock { made += 1 }; return FakeReader(self) }
    var fed: String { lock.withLock { String(decoding: bytes, as: UTF8.self) } }
    var readers: Int { lock.withLock { made } }
}
/// Bytes a re-encoder would change: keys out of order, odd spacing, a trailing newline.
let fakeSchema = "{\"z\": 1,\"a\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"minItems\":2,\"maxItems\":9}}\n"
func fakeInk(_ log: ReaderLog = ReaderLog()) -> InkSupport {
    InkSupport(prompt: Data("INK RULES − exactly\n".utf8), schema: Data(fakeSchema.utf8)) { _ in log.reader() }
}
let fakeItem = "{\"frame\":\"graph\",\"skeleton\":{\"shape\":\"chain\",\"nodes\":[\"a\"],\"edges\":[]},\"steps\":[],\"callouts\":[]}"
private let emptyItem = "{\"frame\":\"graph\",\"skeleton\":{\"shape\":\"chain\",\"nodes\":[],\"edges\":[]},\"steps\":[],\"callouts\":[]}"
private let note = "Other secret paragraph.\n\nThe cache is read first. Then the database.\n\nLast words."
private let sketchInput = RequestInput(markdown: note, selection: PassageFinder.find("Then the database.", in: note), instruction: "")
private let wordsLine = "{\"type\":\"margin\",\"quote\":\"cache\",\"kind\":\"explanation\",\"text\":\"The cache answers before the database.\"}\n"

private func outputs(_ engine: CompanionEngine, _ event: EngineEvent, ink: InkSupport?, at: Double = 3) async throws -> [EngineOutput] {
    var result: [EngineOutput] = []
    for await value in try await engine.events(for: event, at: at, ink: ink) { result.append(value) }
    return result
}
func inkKinds(_ out: [EngineOutput]) -> [InkEvent.Kind] { out.compactMap { if case .ink(_, let e) = $0 { return e.kind }; return nil } }
private func has(_ out: [EngineOutput], _ test: (EngineOutput) -> Bool) -> Bool { out.contains(where: test) }
private func finished(_ out: [EngineOutput]) -> Bool { has(out) { if case .finished = $0 { return true }; return false } && !has(out) { if case .failed = $0 { return true }; return false } }
private func margins(_ out: [EngineOutput]) -> Int { out.filter { if case .item(.margin) = $0 { return true }; return false }.count }
private func chunks(_ text: String) -> RecordedStreamPass { RecordedStreamPass(frames: text.map { RecordedStreamFrame(.text(String($0))) }) }
private let models = ModelSettings(gate: "gate", answer: "big", ink: "fast")

private func sketchPassChecks(tmp: URL) async throws {
    let log = ReaderLog(), provider = RecordedStreamProvider(passes: [chunks(fakeItem + "\nanything after")])
    let traceFile = tmp.appendingPathComponent("trace.jsonl")
    let engine = CompanionEngine(provider: provider, models: models, trace: .file(traceFile))
    let out = try await outputs(engine, .sketch(sketchInput), ink: fakeInk(log))
    try check(inkKinds(out) == [.skeletonReady, .done] && finished(out) && margins(out) == 0, "events forwarded in order: \(inkKinds(out))")
    try check(out.compactMap { if case .ink(0, let e) = $0 { return e.payload as? Int }; return nil } == [1, 2], "the payload arrives untouched")
    try check(provider.requestedModels == ["fast"] && log.readers == 1 && log.fed == fakeItem, "one call, on the ink model, bytes to the reader")
    let sent = await engine.lastRequest ?? ""
    try check(sent.contains("system:\nINK RULES − exactly\n\n"), "the frozen prompt is the instructions, unchanged")
    try check(sent.contains("The cache is read first. Then the database.") && sent.contains("Passage (data):\nThen the database.") && !sent.contains("secret") && !sent.contains("Last words") && !sent.contains("User request"), "the passage and its paragraph only")
    let line = try String(contentsOf: traceFile, encoding: .utf8)
    for key in ["ink_skeleton", "ink_strokes", "ink_done", "\"ink_fallback\":\"0\""] { try check(line.contains(key), "trace lacks \(key)") }
    try await expectError("a sketch without ink support") { _ = try await outputs(engine, .sketch(sketchInput), ink: nil, at: 30) }
}

private func sketchWordsChecks(tmp: URL) async throws {
    // Refused as "answer in words", cut off, or not an item at all: the same pass answers on the asking model and says nothing of it.
    for answer in [emptyItem, String(fakeItem.dropLast(20)), ""] {
        let provider = RecordedStreamProvider(passes: [chunks(answer), RecordedStreamPass(text: wordsLine)])
        let traceFile = tmp.appendingPathComponent(UUID().uuidString)
        let engine = CompanionEngine(provider: provider, models: models, trace: .file(traceFile))
        var asked = sketchInput; asked.instruction = "Show the order."
        let out = try await outputs(engine, .sketch(asked), ink: fakeInk())
        let kinds = inkKinds(out)
        try check(finished(out) && margins(out) == 1 && provider.requestedModels == ["fast", "big"], "words after \(answer.prefix(20)): \(provider.requestedModels)")
        try check(kinds.last.map { if case .refused = $0 { return true }; return false } == true, "the host is told to drop its strokes")
        let sent = await engine.lastRequest ?? ""
        try check(sent.contains("Asked directly: answer in margin items") && sent.contains("Explain the selected passage. Show the order. Words only: no drawing made of characters.") && !sent.contains("INK RULES") && !sent.contains(StreamRequest.sketchBrief), "an ordinary explain ask, in words")
        try check(try String(contentsOf: traceFile, encoding: .utf8).contains("\"ink_fallback\":\"1\""), "trace says it fell back")
    }
    // A route that may not draw goes straight to words.
    var web = sketchInput; web.web = true
    let codex = CodexProvider(executable: "/nonexistent/pi")
    try check(!codex.carriesInk(try StreamRequest(model: "m", input: web, purpose: .ink, ink: fakeInk())), "ink never uses native Codex")
    // With pi there, a Web ask may still end with a brief: the sketch itself goes to pi, without Web.
    try check(CodexProvider(executable: "/bin/sh").carriesInk(try StreamRequest(model: "m", input: web, ink: fakeInk())), "Web asks keep their sketch briefs")
}

private let picture = Data([1, 2, 3])
/// A sketch over handwriting carries the tagged crop and the cluster line, and nothing else of the note.
private func taggedSketchChecks(tmp: URL) async throws {
    var tagged = RequestInput(markdown: "", instruction: "", pagePNG: picture, images: [NoteImage(id: "stored", data: Data([9]))])
    tagged.clusters = [1, 2, 3]
    let request = try StreamRequest(model: "m", input: tagged, purpose: .ink, ink: fakeInk())
    try check(request.prompt == "Tagged clusters: m1, m2, m3" && request.images.map(\.data) == [picture], "the cluster line and one picture: \(request.prompt)")
    var beside = sketchInput; beside.pagePNG = picture; beside.clusters = [4]
    let both = try StreamRequest(model: "m", input: beside, purpose: .ink, ink: fakeInk())
    try check(both.changed == "Passage (data):\nThen the database.\nTagged clusters: m4" && !both.prompt.contains("secret"), "a looped passage goes with the marks: \(both.changed)")
    var untagged = sketchInput; untagged.pagePNG = picture
    try check(try StreamRequest(model: "m", input: untagged, purpose: .ink, ink: fakeInk()).images.isEmpty, "an untagged page picture is never sketched from")
    var bare = RequestInput(markdown: note); bare.clusters = [1]
    try await expectError("clusters without their picture") { try bare.validate() }
    let decoded = try JSONDecoder().decode(RequestInput.self, from: JSONEncoder().encode(tagged))
    try check(decoded.clusters == [1, 2, 3], "clusters survive coding")
    // Both key routes send it as an image part.
    let open = try JSONSerialization.jsonObject(with: OpenAIProvider.streamingBody(request)) as? [String: Any]
    let user = (open?["input"] as? [[String: Any]])?.last?["content"] as? [[String: Any]]
    try check(user?.map { $0["type"] as? String } == ["input_text", "input_image"] && user?.last?["image_url"] as? String == "data:image/png;base64,AQID", "OpenAI image part")
    let claude = try JSONSerialization.jsonObject(with: ClaudeProvider.streamingBody(request)) as? [String: Any]
    let parts = (claude?["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]]
    try check(parts?.map { $0["type"] as? String } == ["text", "image"] && (parts?.last?["source"] as? [String: Any])?["data"] as? String == "AQID", "Claude image block")
    // The engine draws it though there is no typed text, and traces the frame.
    let traceFile = tmp.appendingPathComponent("trace.jsonl"), item = fakeItem.replacingOccurrences(of: "\"graph\"", with: "\"canvas_anchor\"")
    let provider = RecordedStreamProvider(passes: [chunks(item)])
    let out = try await outputs(CompanionEngine(provider: provider, models: models, trace: .file(traceFile)), .sketch(tagged), ink: fakeInk())
    try check(finished(out) && inkKinds(out).last == .done && provider.requestedModels == ["fast"], "handwriting is sketched: \(inkKinds(out))")
    try check(try String(contentsOf: traceFile, encoding: .utf8).contains("\"ink_frame\":\"canvas_anchor\""), "the trace names the frame")
    // Refused, the words are about the handwriting.
    let words = RecordedStreamProvider(passes: [chunks(emptyItem), RecordedStreamPass(text: "{\"type\":\"quiet\"}\n")])
    let engine = CompanionEngine(provider: words, models: models)
    _ = try await outputs(engine, .sketch(tagged), ink: fakeInk())
    let sent = await engine.lastRequest ?? ""
    try check(words.requestedModels == ["fast", "big"] && sent.contains("Explain the handwriting in the picture") && !sent.contains("Explain the selected passage"), "words about the handwriting")
    // Split marks prompt/schema routing when clusters are non-empty vs. diagram prompt/schema when empty.
    let split = InkSupport(prompt: Data("DIAGRAM\n".utf8), schema: Data(fakeSchema.utf8),
        marksPrompt: Data("MARKS\n".utf8), marksSchema: Data("{\"m\":1}".utf8)) { _ in ReaderLog().reader() }
    let marksReq = try StreamRequest(model: "m", input: tagged, purpose: .ink, ink: split)
    let diagReq = try StreamRequest(model: "m", input: sketchInput, purpose: .ink, ink: split)
    try check(marksReq.system == "MARKS\n" && marksReq.schema == Data("{\"m\":1}".utf8), "tagged request uses marksPrompt/marksSchema")
    try check(diagReq.system == "DIAGRAM\n" && diagReq.schema == Data(fakeSchema.utf8), "diagram request uses diagram prompt/schema")
}

private func sketchCancelChecks() async throws {
    let slow = RecordedStreamProvider(passes: [RecordedStreamPass(frames: [RecordedStreamFrame(.text(String(fakeItem.prefix(75)))), RecordedStreamFrame(.text(String(fakeItem.dropFirst(75))), afterNanoseconds: 2_000_000_000)])])
    let engine = CompanionEngine(provider: slow, models: models)
    let stream = try await engine.events(for: .sketch(sketchInput), at: 0, ink: fakeInk())
    let reader = Task { var seen: [EngineOutput] = []; for await value in stream { seen.append(value); if case .ink = value { await engine.activity(at: 1) } }; return seen }
    let out = await reader.value
    try check(has(out) { if case .cancelled = $0 { return true }; return false } && inkKinds(out) == [.skeletonReady] && !finished(out) && slow.attempts == 1, "typing cancels a sketch, and no words follow")
}

/// pi is asked for its lowest level when it writes ink, and put back for words.
private func piInkLevelChecks(tmp: URL) async throws {
    let script = tmp.appendingPathComponent("pi-stream.py")
    try FileManager.default.copyItem(at: Bundle.module.url(forResource: "pi-stream", withExtension: "py", subdirectory: "Fixtures")!, to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let sent = ReaderLog()
    let pi = CodexProvider(executable: script.path) { line in
        if line.contains("set_thinking_level") && line.contains("stdin") { for byte in (line.contains("\"off\"") ? "o" : "l").utf8 { sent.append(byte) } }
    }
    for purpose in [StreamPurpose.ink, .ink, .answer] {
        for try await _ in pi.stream(try StreamRequest(model: "fixture", input: sketchInput, purpose: purpose, ink: fakeInk())) {}
    }
    await pi.shutdown()
    // Between passes the child is reset in the background, which sets the usual level; each ink pass must then set `off` again.
    try check(sent.fed.hasPrefix("o") && sent.fed.hasSuffix("l") && sent.fed.filter({ $0 == "o" }).count == 2, "levels sent: \(sent.fed)")
}

private func briefChecks() async throws {
    let brief = "{\"type\":\"sketch\",\"about\":\"The order of a read.\"}\n"
    let ask = RequestInput(markdown: note, selection: sketchInput.selection, instruction: "Explain.")
    // Words, then the drawing, in one pass; the brief may lack its LF.
    for line in [brief, String(brief.dropLast())] {
        let log = ReaderLog(), provider = RecordedStreamProvider(passes: [chunks(wordsLine + line), chunks(fakeItem)])
        let engine = CompanionEngine(provider: provider, models: models)
        let out = try await outputs(engine, .ask(ask), ink: fakeInk(log))
        let order = out.compactMap { value -> String? in switch value { case .item: "words"; case .ink(_, let e): "\(e.kind)"; case .firstToken: "token"; case .finished: "end"; default: nil } }
        try check(order == ["token", "words", "skeletonReady", "done", "end"] && finished(out), "one stream, words first: \(order)")
        try check(provider.requestedModels == ["big", "fast"] && log.readers == 1 && log.fed == fakeItem, "the ink model draws the brief")
        let sent = await engine.lastRequest ?? ""
        try check(sent.contains("system:\nINK RULES") && sent.contains("Passage (data):\nThen the database.\nUser request: Draw: The order of a read.") && !sent.contains("secret"), "the brief and the trimmed context")
    }
    // The text model gets one sentence and never the ink prompt.
    let asked = try StreamRequest(model: "m", input: ask, ink: fakeInk())
    try check(asked.system.hasSuffix(StreamRequest.sketchBrief) && !asked.system.contains("INK RULES"), "one sentence on an ordinary ask")
    // Without ink support, or with a brief that says nothing, the words stand alone.
    for (line, ink) in [(brief, nil), ("{\"type\":\"sketch\",\"about\":\" \"}\n", fakeInk()), ("{\"type\":\"sketch\"}\n", fakeInk())] as [(String, InkSupport?)] {
        let provider = RecordedStreamProvider(passes: [chunks(wordsLine + line)])
        let engine = CompanionEngine(provider: provider, models: models)
        let out = try await outputs(engine, .ask(ask), ink: ink)
        try check(inkKinds(out).isEmpty && margins(out) == 1 && finished(out) && provider.attempts == 1, "no drawing: \(line)")
        if ink == nil { try check(!(await engine.lastRequest ?? "sketch").contains(StreamRequest.sketchBrief), "nothing is said of drawing") }
    }
    // A refused drawing beside words costs nothing more; a brief that was the whole answer is asked again in words.
    for (answers, expected) in [([wordsLine + brief, emptyItem], ["big", "fast"]), ([brief, emptyItem, wordsLine], ["big", "fast", "big"])] {
        let provider = RecordedStreamProvider(passes: answers.map(chunks))
        let engine = CompanionEngine(provider: provider, models: models)
        let out = try await outputs(engine, .ask(ask), ink: fakeInk())
        try check(provider.requestedModels == expected && margins(out) == 1 && finished(out), "refused after a brief: \(provider.requestedModels)")
        if expected.count == 3 {
            let sent = await engine.lastRequest ?? ""
            try check(sent.contains("no drawing made of characters") && !sent.contains(StreamRequest.sketchBrief), "words only")
        }
    }
    // A provider error on an optional follow-up sketch after words already arrived still finishes cleanly with the words.
    do {
        let provider = RecordedStreamProvider(passes: [chunks(wordsLine + brief), RecordedStreamPass(frames: [RecordedStreamFrame(.text(String(fakeItem.prefix(40))))], fails: true)])
        let engine = CompanionEngine(provider: provider, models: models)
        let out = try await outputs(engine, .ask(ask), ink: fakeInk())
        try check(finished(out) && margins(out) == 1 && inkKinds(out).last.map { if case .refused = $0 { return true }; return false } == true, "failed optional sketch keeps the words and drops partial ink: \(inkKinds(out))")
    }
}

/// Counts what the engine asks to have warmed.
private final class WarmSpy: CompanionProvider, @unchecked Sendable {
    private let lock = NSLock(); private var models: [String] = []
    var warmed: [String] { lock.withLock { models } }
    func signInState() async -> String { "" }
    func models() async throws -> [ProviderModel] { [] }
    func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> { AsyncThrowingStream { $0.finish() } }
    func warmUp(model: String) { lock.withLock { models.append(model) } }
}
private func prepareSketchChecks() async throws {
    let spy = WarmSpy(), engine = CompanionEngine(provider: spy, models: models)
    await engine.configure(mode: .whenAsked, unpinnedNotes: 0); await engine.activity(at: 0)
    try check(!spy.warmed.contains("fast"), "no ink process is started by itself")
    await engine.prepareSketch()
    try check(spy.warmed.last == "fast", "started when a sketch looks likely")
    // An Ask that may end with a brief starts the ink process beside the words; without ink support it does not.
    for (ink, warms) in [(nil, false), (fakeInk(), true)] as [(InkSupport?, Bool)] {
        let asked = WarmSpy(), other = CompanionEngine(provider: asked, models: models)
        _ = try await outputs(other, .ask(sketchInput), ink: ink)
        try check(asked.warmed.contains("fast") == warms, "ink warm-up on an Ask: \(asked.warmed)")
    }
    await engine.configure(mode: .off, unpinnedNotes: 0)
    let before = spy.warmed.count; await engine.prepareSketch()
    try check(spy.warmed.count == before, "Off starts nothing")
}

private func gatePictureChecks() async throws {
    let gate = RecordedStreamPass(text: "{\"decision\":\"speak\",\"reason\":\"r\",\"kind\":\"picture\"}\n")
    let read = RequestInput(markdown: note, changed: sketchInput.selection, instruction: "Read along quietly.")
    for (item, expected) in [(fakeItem, ["gate", "fast"]), (emptyItem, ["gate", "fast", "big"])] {
        let provider = RecordedStreamProvider(passes: [gate, chunks(item), RecordedStreamPass(text: wordsLine)])
        let engine = CompanionEngine(provider: provider, models: models)
        await engine.configure(mode: .thinksWithYou, unpinnedNotes: 0); await engine.activity(at: 0)
        let out = try await outputs(engine, .pause(read), ink: fakeInk())
        try check(provider.requestedModels == expected && finished(out), "a gate's picture is a sketch: \(provider.requestedModels)")
        let sent = await engine.lastRequest ?? ""
        if item == emptyItem { try check(margins(out) == 1 && sent.contains("Read along: add at most one margin note. Give a explanation") && sent.contains("no drawing made of characters") && !sent.contains("INK RULES"), "refused, it is the read-along note") }
        else { try check(sent.contains("Passage (data):\nThen the database.") && !sent.contains("Read along"), "the sketch is of the changed passage") }
    }
}

/// The two key routes' bodies for a sketch. Neither route can be run here: this is the JSON structure only.
private func constrainedBodyChecks() async throws {
    var hostile = sketchInput; hostile.instruction = "\"schema\":\"@syncr-ink-schema\""
    let request = try StreamRequest(model: "m", input: hostile, purpose: .ink, ink: fakeInk())
    let open = try JSONSerialization.jsonObject(with: try OpenAIProvider.streamingBody(request)) as? [String: Any]
    let input = open?["input"] as? [[String: Any]], format = (open?["text"] as? [String: Any])?["format"] as? [String: Any]
    let openSchema = format?["schema"] as? [String: Any]
    try check(open?["instructions"] == nil && input?.map { $0["role"] as? String } == ["developer", "user"] && format?["strict"] as? Bool == true && format?["type"] as? String == "json_schema" && open?["reasoning"] == nil, "OpenAI ink body")
    try check((openSchema?["a"] as? [String: Any])?["maxItems"] as? Int == 9, "OpenAI keeps schema limits")
    let claude = try JSONSerialization.jsonObject(with: try ClaudeProvider.streamingBody(request)) as? [String: Any]
    let claudeSchema = ((claude?["output_config"] as? [String: Any])?["format"] as? [String: Any])?["schema"] as? [String: Any]
    let claudeA = claudeSchema?["a"] as? [String: Any]
    try check(claudeSchema?["z"] as? Int == 1 && claudeA?["type"] as? String == "array" && claudeA?["minItems"] == nil && claudeA?["maxItems"] == nil, "Claude strips minItems/maxItems cleanly")
    // Marks requests pick marksPrompt / marksSchema when provided.
    let splitInk = InkSupport(prompt: Data("DIAGRAM".utf8), schema: Data("{\"type\":\"object\"}".utf8),
                              marksPrompt: Data("MARKS ONLY".utf8), marksSchema: Data("{\"type\":\"object\",\"marks\":true}".utf8)) { _ in ReaderLog().reader() }
    var tagged = RequestInput(markdown: "", instruction: "", pagePNG: picture); tagged.clusters = [1, 2]
    let marksReq = try StreamRequest(model: "m", input: tagged, purpose: .ink, ink: splitInk)
    try check(marksReq.system == "MARKS ONLY" && String(decoding: marksReq.schema ?? Data(), as: UTF8.self).contains("\"marks\":true"), "tagged sketch uses marks prompt/schema")
    let diagReq = try StreamRequest(model: "m", input: sketchInput, purpose: .ink, ink: splitInk)
    try check(diagReq.system == "DIAGRAM", "diagram sketch uses diagram prompt")
    // A count limit goes wherever it sits in its object: first, middle, last or alone.
    var anywhere = request
    anywhere.schema = Data(#"{"a":{"minItems":2,"type":"array"},"b":{"minItems": 2, "maxItems": 9},"c":{"maxItems":1},"d":{"x":1,"minItems":2,"y":2}}"#.utf8)
    let cut = String(decoding: try ClaudeProvider.streamingBody(anywhere), as: UTF8.self)
    try check(cut.contains(#""schema":{"a":{"type":"array"},"b":{},"c":{},"d":{"x":1,"y":2}}"#), "Claude: limits cut from any position")
    // The core's own schema, version 2: whole and strict for OpenAI, and for Claude the same without the limits.
    func sent(_ data: Data, _ outer: String) throws -> NSDictionary? {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return ((root?[outer] as? [String: Any])?["format"] as? [String: Any])?["schema"] as? NSDictionary
    }
    func without(_ value: Any) -> Any {
        if let object = value as? [String: Any] { return object.filter { !["minItems", "maxItems"].contains($0.key) }.mapValues(without) }
        return (value as? [Any])?.map(without) ?? value
    }
    func closed(_ value: Any) -> Bool {
        if let list = value as? [Any] { return list.allSatisfy(closed) }
        guard let object = value as? [String: Any] else { return true }
        if let properties = object["properties"] as? [String: Any], object["additionalProperties"] as? Bool != false || Set(object["required"] as? [String] ?? []) != Set(properties.keys) { return false }
        return object.values.allSatisfy(closed)
    }
    for schemaFile in ["ink_schema.json", "ink_marks_schema.json"] {
        let core = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../core/src/ink_item/\(schemaFile)").standardized
        var real = request; real.schema = try Data(contentsOf: core)
        let source = try JSONSerialization.jsonObject(with: real.schema!) as! NSDictionary
        try check(try sent(OpenAIProvider.streamingBody(real), "text") == source && closed(source), "OpenAI: \(schemaFile) whole, every object closed and required")
        try check(try sent(ClaudeProvider.streamingBody(real), "output_config") == without(source) as? NSDictionary, "Claude: \(schemaFile) without the count limits")
        // The order, which the parsed comparisons above cannot see: a model writes properties as the schema lists them.
        let open = String(decoding: try OpenAIProvider.streamingBody(real), as: UTF8.self), own = String(decoding: real.schema!, as: UTF8.self)
        try check(open.contains(own), "OpenAI: \(schemaFile) is the core's bytes")
        for body in [open, String(decoding: try ClaudeProvider.streamingBody(real), as: UTF8.self)] {
            let keys = schemaFile == "ink_schema.json" ? ["frame", "skeleton", "steps", "callouts", "strokes"] : ["frame", "skeleton", "steps", "callouts"]
            let at = keys.compactMap { body.range(of: "\"\($0)\":{")?.lowerBound }
            try check(at.count == keys.count && at == at.sorted(), "\(schemaFile): \(keys.joined(separator: ", ")), in that order")
        }
    }
    try check(((claude?["output_config"] as? [String: Any])?["format"] as? [String: Any])?["type"] as? String == "json_schema" && claude?["thinking"] == nil, "Claude ink body")
    for plain in [try StreamRequest(model: "m", input: sketchInput), try StreamRequest(model: "m", input: sketchInput, ink: fakeInk())] {
        let both = String(decoding: try OpenAIProvider.streamingBody(plain) + ClaudeProvider.streamingBody(plain), as: UTF8.self)
        try check(!both.contains("json_schema"), "a text answer is never constrained")
    }
}

private func gateCapChecks() async throws {
    let gate = try StreamRequest(model: "m", input: sketchInput, purpose: .gate)
    let claude = try JSONSerialization.jsonObject(with: ClaudeProvider.streamingBody(gate)) as? [String: Any]
    let open = try JSONSerialization.jsonObject(with: OpenAIProvider.streamingBody(gate)) as? [String: Any]
    try check(claude?["max_tokens"] as? Int == 4096 && open?["max_output_tokens"] as? Int == 4096 && claude?["thinking"] == nil && claude?["output_config"] == nil && open?["reasoning"] == nil, "a thinking gate has room, and an unlisted model is told nothing of effort")
}

/// What each key route is told about effort, by model and purpose.
private func effortChecks() async throws {
    func body(_ data: Data) throws -> [String: Any] { try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:] }
    for purpose in [StreamPurpose.gate, .ink, .answer] {
        let words = purpose == .answer
        func request(_ model: String) throws -> StreamRequest { try StreamRequest(model: model, input: sketchInput, purpose: purpose, ink: fakeInk()) }
        for (model, effort, off) in [("claude-haiku-5-5", "low", "disabled"), ("claude-sonnet-5-5", "low", "between_tools"), ("claude-sonnet-5", "low", "disabled"),
                                     ("claude-opus-5-5", "low", nil), ("claude-fable-5-2", "low", nil), ("claude-haiku-4-5-20251001", nil, nil)] as [(String, String?, String?)] {
            let sent = try body(ClaudeProvider.streamingBody(request(model)))
            let output = sent["output_config"] as? [String: Any]
            try check(output?["effort"] as? String == effort && (sent["thinking"] as? [String: String])?["type"] == (words ? nil : off), "Claude \(model), \(purpose)")
            try check((output?["format"] != nil) == (purpose == .ink), "Claude \(model): effort leaves the schema where it was")
        }
        for (model, quiet, spoken) in [("gpt-6-luna", "none", "low"), ("gpt-6.1-terra", "none", "low"), ("gpt-6.2-sol", "low", "low"),
                                       ("gpt-4.1-nano", nil, nil), ("gpt-5-chat-latest", nil, nil), ("gpt-5.2-pro", nil, nil)] as [(String, String?, String?)] {
            let sent = try body(OpenAIProvider.streamingBody(request(model)))
            try check((sent["reasoning"] as? [String: String])?["effort"] == (words ? spoken : quiet), "OpenAI \(model), \(purpose)")
        }
    }
}

private final class ConcurrentBriefProvider: CompanionProvider, @unchecked Sendable {
    var supportsConcurrentStreams: Bool { true }
    let item: String
    private(set) var cancels = 0
    init(item: String = fakeItem) { self.item = item }
    /// As a real concurrent route's: it would end the answer too.
    func cancelStream() async { lock.withLock { cancels += 1 } }
    func signInState() async -> String { "ok" }
    func models() async throws -> [ProviderModel] { [] }
    private let lock = NSLock()
    private var inkStartedBeforeAskFinished = false
    private var askFinished = false
    private var inkStarted: CheckedContinuation<Void, Never>?

    var overlapped: Bool { lock.withLock { inkStartedBeforeAskFinished } }

    func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        AsyncThrowingStream { c in
            let task = Task {
                if request.purpose == .ink {
                    lock.withLock {
                        if !askFinished { inkStartedBeforeAskFinished = true }
                        inkStarted?.resume()
                        inkStarted = nil
                    }
                    c.yield(.text(item))
                    c.finish()
                    return
                }
                // Ask stream: emit line-1 sketch brief, wait until the ink stream actually begins, then emit words.
                c.yield(.text("{\"type\":\"sketch\",\"about\":\"Cache lookup flow\"}\n"))
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let already = lock.withLock {
                        if inkStartedBeforeAskFinished { return true }
                        inkStarted = cont
                        return false
                    }
                    if already { cont.resume() }
                }
                c.yield(.text(wordsLine))
                lock.withLock { askFinished = true }
                c.finish()
            }
            c.onTermination = { _ in task.cancel() }
        }
    }
}

private func parallelSketchChecks() async throws {
    let provider = ConcurrentBriefProvider()
    let engine = CompanionEngine(provider: provider, models: models)
    let out = try await outputs(engine, .ask(sketchInput), ink: fakeInk())
    try check(provider.overlapped, "line-1 sketch brief launched ink concurrently before Ask finished")
    try check(finished(out) && margins(out) == 1 && inkKinds(out) == [.skeletonReady, .done], "parallel Ask+Sketch delivered words and ink: \(inkKinds(out))")

    let refusing = ConcurrentBriefProvider(item: emptyItem)
    let second = try await outputs(CompanionEngine(provider: refusing, models: models), .ask(sketchInput), ink: fakeInk())
    try check(finished(second) && margins(second) == 1 && refusing.cancels == 0, "a refused parallel sketch leaves the answer alone")
}

/// What the builder was asked, call by call.
private final class Queries: @unchecked Sendable {
    private let lock = NSLock(); private var values: [SketchQueryRequest] = []
    var seen: [SketchQueryRequest] { lock.withLock { values } }
    func add(_ value: SketchQueryRequest) { lock.withLock { values.append(value) } }
}
private func built(_ queries: Queries, fails: Bool = false) -> InkSupport {
    var ink = fakeInk()
    ink.queryBuilder = { request in
        queries.add(request)
        if fails { throw CompanionError.invalid("core") }
        return ("BUILT CONTEXT", "BUILT REQUEST \(request.instruction)")
    }
    return ink
}

private func builderChecks() async throws {
    var input = sketchInput; input.noteTitle = "Storage"; input.preferredFrame = "axes"; input.instruction = RequestInput.defaultInstruction
    let queries = Queries()
    let request = try StreamRequest(model: "m", input: input, purpose: .ink, ink: built(queries))
    try check(request.context == "BUILT CONTEXT" && request.changed == "BUILT REQUEST ", "the built message is sent: \(request.prompt)")
    let seen = queries.seen[0]
    try check(seen.title == "Storage" && seen.markdown == note && seen.selection == input.selection && seen.preferredFrame == "axes" && seen.clusters.isEmpty && seen.instruction.isEmpty, "what the builder is told")
    input.instruction = "  Show the order. "
    _ = try StreamRequest(model: "m", input: input, purpose: .ink, ink: built(queries))
    try check(queries.seen[1].instruction == "Show the order.", "the user's words reach the builder")
    try await expectError("a builder that throws", matching: { String(describing: $0) == "Select some typed text to sketch." }) {
        _ = try StreamRequest(model: "m", input: input, purpose: .ink, ink: built(queries, fails: true))
    }
    let decoded = try JSONDecoder().decode(RequestInput.self, from: JSONEncoder().encode(input))
    let old = try JSONDecoder().decode(RequestInput.self, from: Data("{\"markdown\":\"a\"}".utf8))
    try check(decoded.noteTitle == "Storage" && decoded.preferredFrame == "axes" && old.noteTitle.isEmpty && old.preferredFrame.isEmpty, "title and frame code, and are optional")
}

/// A brief's sketch is asked `Draw: <about>` with its frame, and nothing of the request's own instruction, which is the host's
/// wording for the text model.
private func askThenSketchChecks() async throws {
    func brief(_ extra: String, about: String = "A\\nread.") -> String { "{\"type\":\"sketch\",\"about\":\"\(about)\"\(extra)}\n" }
    let wording = "Answer the owner's question in the selected passage on thread_id t, using reply."
    func drawn(_ line: String) async throws -> (query: SketchQueryRequest?, sent: String) {
        let queries = Queries(), provider = RecordedStreamProvider(passes: [chunks(wordsLine + line), chunks(fakeItem)])
        var ask = sketchInput; ask.instruction = wording; ask.askThreadID = "t"
        let engine = CompanionEngine(provider: provider, models: models)
        _ = try await outputs(engine, .ask(ask), ink: built(queries))
        return (queries.seen.first, await engine.lastRequest ?? "")
    }
    let asked = try await drawn(brief(",\"frame\":\"graph\""))
    try check(asked.query?.instruction == "Draw: A read." && asked.query?.preferredFrame == "graph", "brief and frame: \(String(describing: asked.query))")
    try check(asked.sent.contains("INK RULES") && asked.sent.contains("BUILT REQUEST Draw: A read.") && !asked.sent.contains("thread_id") && !asked.sent.contains("owner's question"), "nothing of the instruction reaches the ink request: \(asked.sent)")
    let bad = try await drawn(brief(",\"frame\":\"spiral\""))
    try check(bad.query?.instruction == "Draw: A read." && bad.query?.preferredFrame == "", "a bad frame is dropped and the brief kept: \(String(describing: bad.query))")
    let extra = try await drawn(brief(",\"size\":2"))
    try check(extra.query == nil, "a brief with any other key is passed over")
    let long = try await drawn(brief("", about: String(repeating: "a", count: 512)))
    try check(long.query?.instruction.count == 512 && long.query?.instruction.hasPrefix("Draw: aaa") == true, "capped at 512")
}

/// A side-by-side route whose `cancelStream` does nothing, as the key routes': the answer opens with a brief, the ink stream is
/// silent, and every stream still running is counted.
private final class Silent: CompanionProvider, @unchecked Sendable {
    enum Answer { case goesOn, ends, throwsLater }
    let answer: Answer
    private let lock = NSLock(); private var running = 0, inks = 0
    var live: Int { lock.withLock { running } }
    var sketches: Int { lock.withLock { inks } }
    var supportsConcurrentStreams: Bool { true }
    init(_ answer: Answer) { self.answer = answer }
    func signInState() async -> String { "" }
    func models() async throws -> [ProviderModel] { [] }
    func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        lock.withLock { running += 1; if request.purpose == .ink { inks += 1 } }
        return AsyncThrowingStream { continuation in
            let task = Task { [answer] in
                do {
                    if request.purpose != .ink {
                        continuation.yield(.text("{\"type\":\"sketch\",\"about\":\"A read.\"}\n"))
                        if answer == .ends { continuation.yield(.text(wordsLine)); return continuation.finish() }
                        if answer == .throwsLater { try await Task.sleep(nanoseconds: 300_000_000); throw CompanionError.unavailable("The answer died.") }
                    }
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { [weak self] _ in task.cancel(); self?.lock.withLock { self?.running -= 1 } }
        }
    }
}

/// A cancelled or failed Ask takes its sketch with it, at once: not at the next byte or deadline.
private func abandonedSketchChecks() async throws {
    for answer in [Silent.Answer.goesOn, .ends, .throwsLater] {
        let provider = Silent(answer), engine = CompanionEngine(provider: provider, models: models)
        let stream = try await engine.events(for: .ask(sketchInput), at: 0, ink: fakeInk())
        let reader = Task { var seen: [EngineOutput] = []; for await value in stream { seen.append(value) }; return seen }
        try await Task.sleep(nanoseconds: 500_000_000)
        try check(provider.sketches == 1, "\(answer): the sketch is running")
        if answer != .throwsLater { try check(provider.live > 0, "\(answer): still live"); await engine.cancel() }
        try await Task.sleep(nanoseconds: 200_000_000)
        try check(provider.live == 0 && provider.sketches == 1, "\(answer): \(provider.live) streams live, \(provider.sketches) sketches")
        let out = await reader.value
        if answer == .throwsLater { try check(has(out) { if case .failed = $0 { return true }; return false }, "the failure is reported") }
    }
}

/// A request still in flight is already in the budget when a hedge or a retry is decided.
private func inFlightBudgetChecks() async throws {
    for (sideBySide, confirmed) in [(true, false), (false, false), (true, true), (false, true)] {
        let provider = Stalling([silent(), silent(), RecordedStreamPass(text: wordsLine)], sideBySide: sideBySide)
        let engine = CompanionEngine(provider: provider, models: models, budget: BudgetMeter(day: BudgetMeter.dayKey(), requestLimit: 1))
        await engine.setInkDeadlines(InkDeadlines(hedge: 0.05, firstByte: 0.2, stall: 0.2))
        var out: [EngineOutput] = []
        for await value in try await engine.events(for: .sketch(sketchInput), at: 0, confirmedBudget: confirmed, ink: fakeInk()) { out.append(value) }
        try check(inkKinds(out).contains(.hedging) == (sideBySide && confirmed), "hedging said only when the second request starts: \(inkKinds(out))")
        let expected = confirmed ? ["fast", "gate", "big"] : ["fast"]
        try check(provider.inner.requestedModels == expected, "limit 1, side by side \(sideBySide), confirmed \(confirmed): \(provider.inner.requestedModels)")
    }
}

/// A provider whose passes are recorded, run one at a time or side by side, counting the times it is told to cancel everything.
private final class Stalling: CompanionProvider, @unchecked Sendable {
    let inner: RecordedStreamProvider; let supportsConcurrentStreams: Bool
    private let lock = NSLock(); private var cancelled = 0
    var cancels: Int { lock.withLock { cancelled } }
    init(_ passes: [RecordedStreamPass], sideBySide: Bool) { inner = RecordedStreamProvider(passes: passes); supportsConcurrentStreams = sideBySide }
    func signInState() async -> String { "" }
    func models() async throws -> [ProviderModel] { [] }
    func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> { inner.stream(request) }
    func cancelStream() async { lock.withLock { cancelled += 1 } }
}
/// `text` at once, then silence for longer than any deadline here.
private func silent(after text: String = "") -> RecordedStreamPass {
    RecordedStreamPass(frames: (text.isEmpty ? [] : [RecordedStreamFrame(.text(text))]) + [RecordedStreamFrame(.text(" "), afterNanoseconds: 30_000_000_000)])
}
private func late(_ text: String, _ seconds: Double) -> RecordedStreamPass { RecordedStreamPass(frames: [RecordedStreamFrame(.text(text), afterNanoseconds: UInt64(seconds * 1e9))]) }

private func stallChecks(tmp: URL) async throws {
    let fast = InkDeadlines(hedge: 0.1, firstByte: 0.4, stall: 0.4)
    let skeleton = String(fakeItem.prefix(75))
    func run(_ passes: [RecordedStreamPass], sideBySide: Bool, deadlines: InkDeadlines = fast) async throws -> (out: [EngineOutput], provider: Stalling, facts: [String: String], requests: Int) {
        let provider = Stalling(passes, sideBySide: sideBySide), lines = TraceLines()
        let engine = CompanionEngine(provider: provider, models: models, trace: lines.sink)
        await engine.setInkDeadlines(deadlines)
        let out = try await outputs(engine, .sketch(sketchInput), ink: fakeInk())
        let line = (try JSONSerialization.jsonObject(with: Data((lines.lines.first ?? "{}").utf8))) as? [String: Any]
        return (out, provider, line?["facts"] as? [String: String] ?? [:], await engine.meter().requests)
    }
    let drawn: [InkEvent.Kind] = [.skeletonReady, .done]

    var r = try await run([silent(), chunks(fakeItem)], sideBySide: true)
    try check(finished(r.out) && inkKinds(r.out) == [.hedging] + drawn && r.provider.inner.requestedModels == ["fast", "gate"], "hedge wins: \(inkKinds(r.out)) \(r.provider.inner.requestedModels)")
    try check(r.facts["ink_hedged"] == "1" && r.facts["ink_retry"] == "1" && r.facts["ink_stall"] == nil && r.requests == 2 && r.provider.cancels == 0, "hedge wins, traced and metered: \(r.facts) \(r.requests)")

    r = try await run([late(fakeItem, 0.2), silent()], sideBySide: true)
    try check(finished(r.out) && inkKinds(r.out) == [.hedging] + drawn && r.facts["ink_hedged"] == nil && r.facts["ink_retry"] == "1" && r.requests == 2, "hedge loses: \(r.facts)")

    r = try await run([silent(), chunks(fakeItem)], sideBySide: false)
    try check(finished(r.out) && inkKinds(r.out) == [.restart] + drawn && r.provider.inner.requestedModels == ["fast", "gate"] && r.provider.cancels == 1, "a serial route is cancelled, then asked again: \(r.provider.cancels)")
    try check(r.facts["ink_stall"] == "first_byte" && r.facts["ink_hedged"] == nil && r.facts["ink_retry"] == "1", "first-byte retry traced: \(r.facts)")

    // No byte from any attempt: two requests and no more, then words.
    for sideBySide in [true, false] {
        r = try await run([silent(), silent(), RecordedStreamPass(text: wordsLine)], sideBySide: sideBySide)
        try check(finished(r.out) && margins(r.out) == 1 && r.provider.inner.requestedModels == ["fast", "gate", "big"] && r.requests == 3, "attempts are capped: \(r.provider.inner.requestedModels)")
        try check(inkKinds(r.out) == [sideBySide ? .hedging : .restart, .refused("The drawing took too long.")] && r.facts["ink_stall"] == "first_byte", "given up: \(inkKinds(r.out))")
    }
    r = try await run([silent(), RecordedStreamPass(text: wordsLine)], sideBySide: true, deadlines: InkDeadlines(hedge: 0.1, firstByte: 0.2, stall: 0.2, attempts: 1))
    try check(finished(r.out) && r.provider.inner.requestedModels == ["fast", "big"] && r.facts["ink_retry"] == nil, "one attempt: \(r.provider.inner.requestedModels)")

    // A stall before anything reached the host: the host is still told it is asked again.
    r = try await run([silent(after: "{\"frame\""), chunks(fakeItem)], sideBySide: true)
    try check(finished(r.out) && inkKinds(r.out) == [.restart] + drawn && r.facts["ink_stall"] == "mid" && r.requests == 2, "mid-stream stall before strokes: \(inkKinds(r.out)) \(r.facts)")
    // After strokes: the host is told to start over.
    r = try await run([silent(after: skeleton), chunks(fakeItem)], sideBySide: false)
    try check(finished(r.out) && inkKinds(r.out) == [.skeletonReady, .restart, .skeletonReady, .done] && r.provider.cancels == 1, "mid-stream stall after strokes: \(inkKinds(r.out))")
    r = try await run([silent(after: skeleton), silent(after: skeleton), RecordedStreamPass(text: wordsLine)], sideBySide: true)
    try check(finished(r.out) && margins(r.out) == 1 && inkKinds(r.out) == [.skeletonReady, .restart, .skeletonReady, .refused("The drawing took too long.")], "no attempt left after strokes: \(inkKinds(r.out))")
    // A whole item whose stream never ends is kept.
    r = try await run([silent(after: fakeItem)], sideBySide: true)
    try check(finished(r.out) && inkKinds(r.out) == drawn && r.requests == 1, "a whole item is not asked for again: \(inkKinds(r.out))")

    // Words being written beside a sketch that stalls are left alone.
    let beside = Stalling([RecordedStreamPass(frames: [RecordedStreamFrame(.text("{\"type\":\"sketch\",\"about\":\"A read.\"}\n")), RecordedStreamFrame(.text(wordsLine), afterNanoseconds: 1_500_000_000)]), silent(), silent()], sideBySide: true)
    let engine = CompanionEngine(provider: beside, models: models)
    await engine.setInkDeadlines(fast)
    let out = try await outputs(engine, .ask(sketchInput), ink: fakeInk())
    try check(finished(out) && margins(out) == 1 && beside.cancels == 0 && beside.inner.requestedModels == ["big", "fast", "gate"], "words are not cancelled: \(beside.cancels) \(beside.inner.requestedModels)")

    // A host's own line in the same file, numbers and names only.
    let file = tmp.appendingPathComponent("trace.jsonl")
    TraceSink.file(file).note(purpose: "pen", ms: ["pen_done": 4200.04, "ink_done": 3100], facts: [:])
    try check(try String(contentsOf: file, encoding: .utf8) == "{\"facts\":{},\"ms\":{\"ink_done\":3100,\"pen_done\":4200},\"purpose\":\"pen\",\"v\":1}\n", "a host's trace line")
}

private func hedgingChecks() async throws {
    let limits = InkDeadlines(hedge: 0.3, firstByte: 2, stall: 2)
    let engine = CompanionEngine(provider: Stalling([silent(), chunks(fakeItem)], sideBySide: true), models: models)
    await engine.setInkDeadlines(limits)
    let start = Date(); var at: Double?
    for await value in try await engine.events(for: .sketch(sketchInput), at: 0, ink: fakeInk()) {
        if case .ink(_, let e) = value, e.kind == .hedging { at = Date().timeIntervalSince(start) }
    }
    try check((at ?? 0) >= 0.29 && (at ?? 9) < 1.5, "hedging at the hedge deadline: \(String(describing: at))")
    let prompt = CompanionEngine(provider: Stalling([late(fakeItem, 0.05)], sideBySide: true), models: models)
    await prompt.setInkDeadlines(limits)
    let out = try await outputs(prompt, .sketch(sketchInput), ink: fakeInk())
    try check(inkKinds(out) == [.skeletonReady, .done], "a byte before the deadline says nothing: \(inkKinds(out))")
}

/// Cancelled before any byte: `.cancelled` is the last word.
private func cancelWaitingChecks() async throws {
    let provider = Stalling([silent(), silent()], sideBySide: true), engine = CompanionEngine(provider: provider, models: models)
    await engine.setInkDeadlines(InkDeadlines(hedge: 0.3, firstByte: 0.6, stall: 0.6))
    let stream = try await engine.events(for: .sketch(sketchInput), at: 0, ink: fakeInk())
    let reader = Task { var seen: [EngineOutput] = []; for await value in stream { seen.append(value) }; return seen }
    try await Task.sleep(nanoseconds: 100_000_000)
    await engine.cancel()
    let out = await reader.value
    try check(out.last.map { if case .cancelled = $0 { return true }; return false } == true && inkKinds(out).isEmpty && provider.inner.attempts == 1, "cancelled mid-wait: \(inkKinds(out))")
}

/// Says what the item is in two steps before it draws.
private final class HeaderReader: InkReader {
    func feed(_ bytes: Data) -> [InkEvent] { [InkEvent(.header, payload: "graph"), InkEvent(.header, payload: "chain")] }
    func finish() -> [InkEvent] { [InkEvent(.done)] }
}

private func headerChecks(tmp: URL) async throws {
    let traceFile = tmp.appendingPathComponent("trace.jsonl")
    let engine = CompanionEngine(provider: RecordedStreamProvider(passes: [RecordedStreamPass(text: fakeItem)]), models: models, trace: .file(traceFile))
    let ink = InkSupport(prompt: Data("p".utf8), schema: Data(fakeSchema.utf8)) { _ in HeaderReader() }
    let out = try await outputs(engine, .sketch(sketchInput), ink: ink)
    try check(finished(out) && inkKinds(out) == [.header, .header, .done], "headers forwarded in order: \(inkKinds(out))")
    try check(out.compactMap { if case .ink(_, let e) = $0 { return e.payload as? String }; return nil } == ["graph", "chain"], "the header's payload arrives untouched")
    let line = try String(contentsOf: traceFile, encoding: .utf8)
    try check(!line.contains("ink_strokes") && !line.contains("ink_skeleton"), "a header is not strokes: \(line)")
}

/// The brief is said once, before any ink, whether the route draws beside the words or after them.
private func sketchBriefChecks() async throws {
    func order(_ out: [EngineOutput]) -> [String] {
        out.compactMap { value in switch value { case .sketchBrief(let about, let frame): "brief:\(about):\(frame)"; case .ink: "ink"; default: nil } }
    }
    let line = "{\"type\":\"sketch\",\"about\":\"A read.\",\"frame\":\"graph\"}\n"
    // The last: a brief that was the whole answer, refused, so words are asked for again.
    for answers in [[line + wordsLine, fakeItem], [line, emptyItem, wordsLine]] {
        let engine = CompanionEngine(provider: RecordedStreamProvider(passes: answers.map(chunks)), models: models)
        let said = order(try await outputs(engine, .ask(sketchInput), ink: fakeInk()))
        try check(said.first == "brief:A read.:graph" && said.dropFirst().allSatisfy { $0 == "ink" } && said.count > 1, "brief once, then ink: \(said)")
    }
    let out = try await outputs(CompanionEngine(provider: ConcurrentBriefProvider(), models: models), .ask(sketchInput), ink: fakeInk())
    try check(order(out) == ["brief:Cache lookup flow:", "ink", "ink"], "brief once beside the words: \(order(out))")
}

/// An Ask with a brief and two lines of words, and a drawing that starts (`head`) and then says nothing; counts the drawings
/// asked for and the ones ended by their reader.
private final class Dropped: CompanionProvider, @unchecked Sendable {
    let supportsConcurrentStreams: Bool, head: String
    private let lock = NSLock(); private var asked = 0, ended = 0
    var inks: Int { lock.withLock { asked } }
    var cancelledInks: Int { lock.withLock { ended } }
    init(sideBySide: Bool, head: String) { supportsConcurrentStreams = sideBySide; self.head = head }
    func signInState() async -> String { "" }
    func models() async throws -> [ProviderModel] { [] }
    func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error> {
        let ink = request.purpose == .ink
        if ink { lock.withLock { asked += 1 } }
        return AsyncThrowingStream { continuation in
            let task = Task { [head] in
                do {
                    if ink {
                        if !head.isEmpty { continuation.yield(.text(head)) }
                        try await Task.sleep(nanoseconds: 30_000_000_000)
                    } else {
                        continuation.yield(.text("{\"type\":\"sketch\",\"about\":\"A read.\"}\n"))
                        for _ in 0..<2 { try await Task.sleep(nanoseconds: 200_000_000); continuation.yield(.text(wordsLine)) }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { [weak self] reason in
                task.cancel()
                if ink, case .cancelled = reason { self?.lock.withLock { self?.ended += 1 } }
            }
        }
    }
}

/// `dropSketch`: the words all arrive and the pass finishes; the drawing is cancelled, or never asked for.
private func dropSketchChecks() async throws {
    for (sideBySide, midStream, afterWords) in [(true, false, false), (true, true, false), (false, false, false), (false, false, true), (false, true, true)] {
        let what = "drop: side by side \(sideBySide), mid-stream \(midStream), after the words \(afterWords)"
        let provider = Dropped(sideBySide: sideBySide, head: midStream ? String(fakeItem.prefix(75)) : "")
        let engine = CompanionEngine(provider: provider, models: models)
        await engine.dropSketch()   // nothing with no pass
        var out: [EngineOutput] = [], dropped: Int?, words = 0
        for await value in try await engine.events(for: .ask(sketchInput), at: 0, ink: fakeInk()) {
            out.append(value)
            if case .item = value { words += 1 }
            // Side by side the drawing is running by the brief; serial, it is asked once both lines are in.
            guard dropped == nil else { continue }
            var now = false
            if !afterWords, case .sketchBrief = value { now = true }
            if afterWords && words == 2 {
                while provider.inks == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
                now = true
            }
            guard now else { continue }
            try await Task.sleep(nanoseconds: 50_000_000)
            // What the engine has already said is still to be read: its ink came before the drop.
            await engine.dropSketch()
            dropped = out.count
        }
        guard let dropped else { try check(false, "\(what): never dropped"); continue }
        try check(finished(out) && margins(out) == 2, "\(what): the words and the end (\(margins(out)))")
        try check(inkKinds(out) == (midStream ? [.skeletonReady] : []), "\(what): no ink after the drop \(inkKinds(out)) (dropped at \(dropped))")
        let made = sideBySide || afterWords ? 1 : 0
        try check(provider.inks == made && provider.cancelledInks == made, "\(what): asked \(provider.inks), cancelled \(provider.cancelledInks)")
        let requests = await engine.meter().requests
        try check(requests == 1 + made, "\(what): metered \(requests)")
    }
}

let inkSuite: [AsyncCheck] = [
    AsyncCheck("ink.drop-sketch") { try await dropSketchChecks() },
    AsyncCheck("ink.hedging") { try await hedgingChecks() },
    AsyncCheck("ink.cancel-waiting") { try await cancelWaitingChecks() },
    AsyncCheck("ink.header") { try await withTempFolder { try await headerChecks(tmp: $0) } },
    AsyncCheck("ink.sketch-brief") { try await sketchBriefChecks() },
    AsyncCheck("ink.query-builder") { try await builderChecks() },
    AsyncCheck("ink.ask-then-sketch") { try await askThenSketchChecks() },
    AsyncCheck("ink.abandoned") { try await abandonedSketchChecks() },
    AsyncCheck("ink.budget-in-flight") { try await inFlightBudgetChecks() },
    AsyncCheck("ink.stalls") { try await withTempFolder { try await stallChecks(tmp: $0) } },
    AsyncCheck("ink.gate-cap") { try await gateCapChecks() },
    AsyncCheck("ink.effort") { try await effortChecks() },
    AsyncCheck("ink.constrained-output") { try await constrainedBodyChecks() },
    AsyncCheck("ink.brief") { try await briefChecks() },
    AsyncCheck("ink.parallel") { try await parallelSketchChecks() },
    AsyncCheck("ink.tagged") { try await withTempFolder { try await taggedSketchChecks(tmp: $0) } },
    AsyncCheck("ink.prepare") { try await prepareSketchChecks() },
    AsyncCheck("ink.gate-picture") { try await gatePictureChecks() },
    AsyncCheck("ink.sketch-pass") { try await withTempFolder { try await sketchPassChecks(tmp: $0) } },
    AsyncCheck("ink.words-instead") { try await withTempFolder { try await sketchWordsChecks(tmp: $0) } },
    AsyncCheck("ink.cancel") { try await sketchCancelChecks() },
    AsyncCheck("ink.pi-level") { try await withTempFolder { try await piInkLevelChecks(tmp: $0) } },
]
