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
        try check(sent.contains("system:\nINK RULES") && sent.contains("Passage (data):\nThen the database.\nUser request: The order of a read.") && !sent.contains("secret"), "the brief and the trimmed context")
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
    try check(claude?["max_tokens"] as? Int == 4096 && open?["max_output_tokens"] as? Int == 4096 && claude?["thinking"] == nil && claude?["output_config"] == nil && open?["reasoning"] == nil, "a thinking gate has room, and no effort is sent")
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

let inkSuite: [AsyncCheck] = [
    AsyncCheck("ink.gate-cap") { try await gateCapChecks() },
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
