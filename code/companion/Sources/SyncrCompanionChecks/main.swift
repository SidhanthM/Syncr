import Foundation
import SyncrCompanion
import SyncrCheckKit

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
func check(_ value: Bool, _ label: String) throws { if !value { throw CheckFailure(label) } }
/// Fails unless `action` throws an error that `matching` takes. A failed check inside `action` is never the expected error.
func expectError(_ label: String, matching: (any Error) -> Bool = { _ in true }, _ action: () async throws -> Void) async throws {
    do { try await action() } catch let failure as CheckFailure { throw failure } catch {
        if matching(error) { return }
        throw error
    }
    throw CheckFailure(label)
}
func isOff(_ error: any Error) -> Bool { if case CompanionError.off = error { return true }; return false }
func isBudget(_ error: any Error) -> Bool { if case CompanionError.budget = error { return true }; return false }
func rejects(_ data: Data, _ label: String) throws {
    do { _ = try ToolValidator.validate(data) } catch { return }
    throw CheckFailure("accepted \(label)")
}
/// Runs `body` with a folder of its own, removed afterwards.
func withTempFolder(_ body: (URL) async throws -> Void) async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-companion-checks-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    try await body(tmp)
}
struct CaptureHTTP: HTTPTransport {
    let capture: Capture
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        await capture.record(request)
        return (Data("{\"content\":[{\"type\":\"tool_use\",\"name\":\"stay_quiet\",\"input\":{}}],\"usage\":{\"input_tokens\":8,\"output_tokens\":2,\"cache_read_input_tokens\":3,\"cache_creation_input_tokens\":1},\"stop_reason\":\"tool_use\"}".utf8), 200)
    }
}
actor Capture {
    var requests: [URLRequest] = []
    func record(_ r: URLRequest) { requests.append(r) }
    func count() -> Int { requests.count }
}
actor PausedProvider: CompanionProvider {
    let recorded: RecordedProvider
    var entered = false
    var continuation: CheckedContinuation<Void,Never>?
    init(_ fixture: Data) { recorded = RecordedProvider(responses:[fixture]) }
    func signInState() async -> String { "recorded" }
    func models() async throws -> [ProviderModel] { [] }
    func send(_ request: CompanionRequest) async throws -> ProviderResponse {
        await withCheckedContinuation { continuation = $0; entered = true }
        return try await recorded.send(request)
    }
    func release() { continuation?.resume(); continuation = nil }
}

private func recordedFixture() throws -> Data {
    try Data(contentsOf: Bundle.module.url(forResource: "responses", withExtension: "json", subdirectory: "Fixtures")!)
}
private func recordedRequest() throws -> CompanionRequest {
    try CompanionRequest(model: "recorded", input: RequestInput(markdown: "A cache is always fresh.", changed: ByteSpan(start: 2, end: 7), selection: ByteSpan(start: 0, end: 23)))
}
private let drawCall: [String: Any] = ["quote": "cache", "title": "Flow", "width": 500, "height": 300, "steps": [["caption": "Connect", "primitives": [["type": "line", "points": [["x": -5, "y": 20], ["x": 9999, "y": 25]]], ["type": "label", "x": 30, "y": 30, "text": "Cache", "size": 999]]]]]
private func recordedDrawing() throws -> Drawing {
    let tools = try ToolValidator.validate(try ToolValidator.envelope(nativeCalls: [["name": "draw", "arguments": drawCall]]))
    guard case .draw(let drawing) = tools[0] else { throw CheckFailure("the draw call is not a drawing") }
    return drawing
}

private func recordedToolsChecks() async throws {
    let provider = RecordedProvider(responses: Array(repeating: try recordedFixture(), count: 8))
    let request = try recordedRequest()
    try check(request.user.contains("<changed>cache</changed>"), "changed span markers")
    try check(request.user.contains("<selection>"), "selection markers")
    let result = try await provider.send(request)
    try check(result.tools.count == 1 && result.usage.total == 150, "recorded tool and usage")
}

private func passageAnchorChecks() async throws {
    try check(PassageFinder.find("cache is", in: "é cache is fresh") == ByteSpan(start: 3, end: 11), "UTF8 exact anchor")
    try check(PassageFinder.find("cache is fresh", in: "cache \n is\t fresh") == ByteSpan(start: 0, end: 17), "whitespace matching")
    try check(PassageFinder.find("not present", in: "cache") == nil, "no-match drop")
    try check(PassageFinder.find(" \n ", in: "cache") == nil, "empty quote drop")
}

private func toolValidationChecks() async throws {
    let draw = drawCall
    try rejects(Data("{\"calls\":[{\"name\":\"write_file\",\"arguments\":{}}]}".utf8), "unknown tool")
    try rejects(Data("{\"calls\":[{\"name\":\"stay_quiet\",\"arguments\":{\"extra\":1}}]}".utf8), "unknown field")
    try rejects(Data(repeating: 32, count: 65537), "oversized")
    try rejects(Data("```json\n{}\n```".utf8), "markdown output")
    try rejects(Data("{\"calls\":[],\"calls\":[{\"name\":\"stay_quiet\",\"arguments\":{}}]}".utf8), "duplicate JSON key")
    let drawingData = try ToolValidator.envelope(nativeCalls: [["name": "draw", "arguments": draw]])
    let drawingTools = try ToolValidator.validate(drawingData)
    guard case .draw(let drawing) = drawingTools[0] else { throw CheckFailure("the draw call is not a drawing") }
    try check(drawing.steps[0].primitives[0].points?.first?.x == 0 && drawing.steps[0].primitives[0].points?.last?.x == 500, "coordinate clamping")
    try check(drawing.steps[0].primitives[1].size == 40, "font clamping")
    var bad = draw; bad["steps"] = Array(repeating: ["caption": "", "primitives": []] as [String: Any], count: 13)
    try rejects(try ToolValidator.envelope(nativeCalls: [["name": "draw", "arguments": bad]]), "step count")
    bad = draw; bad["width"] = true
    try rejects(try ToolValidator.envelope(nativeCalls: [["name": "draw", "arguments": bad]]), "boolean number")
}

private func canvasRegionChecks() async throws {
    let inkData = try ToolValidator.envelope(nativeCalls:[["name":"margin_note","arguments":["region":["x":0.5,"y":0.2,"width":0.25,"height":0.3],"kind":"question","text":"What connects these ink boxes?","sources":[]]]])
    let inkTools = try ToolValidator.validate(inkData)
    try check(ResponsePlan.additions(inkTools,markdown:"",threadIDs:[],drawingsEnabled:false).isEmpty,"no image means no canvas anchor")
    let inkPlan = ResponsePlan.additions(inkTools,markdown:"",threadIDs:[],drawingsEnabled:false,pageRegion:CanvasRegion(x:0,y:100,width:3200,height:1800))
    if case .canvasMargin(let region,_,_,_) = inkPlan.first { try check(region.x == 1600 && region.y == 460 && region.width == 800,"normalized image region maps to canvas") } else { throw CheckFailure("canvas margin dropped") }
    try rejects(try ToolValidator.envelope(nativeCalls:[["name":"margin_note","arguments":["quote":"cache","region":["x":0,"y":0,"width":1,"height":1],"kind":"flag","text":"both forbidden","sources":[]]]]),"ambiguous quote plus region")
}

private func responsePlanChecks() async throws {
    let request = try recordedRequest(); let drawing = try recordedDrawing()
    let result = try await RecordedProvider(responses: [try recordedFixture()]).send(request)
    let dropped = ResponsePlan.additions([.marginNote(quote: "invented", kind: "flag", text: "No", sources: []), .reply(threadID: "invented", text: "No", sources: []), .draw(drawing)], markdown: "cache", threadIDs: [], drawingsEnabled: false)
    try check(dropped.isEmpty, "unmatched passages, unknown threads and experimental drawings dropped")
    let capped = ResponsePlan.additions(result.tools + result.tools, markdown: request.input.markdown, threadIDs: [], drawingsEnabled: false, readingAlong: true, unpinnedNotes: 2)
    try check(capped.count == 1, "one margin per reading pass")
    let blocked = ResponsePlan.additions(result.tools, markdown: request.input.markdown, threadIDs: [], drawingsEnabled: false, readingAlong: true, unpinnedNotes: 3)
    try check(blocked.isEmpty, "read along screen cap at application boundary")
}

private func marginLayoutChecks() async throws {
    let positions = MarginLayout.positions(anchors: [("a", ByteSpan(start: 0, end: 3), 100), ("b", ByteSpan(start: 0, end: 3), 100), ("c", nil, 80)], lines: [MarginLine(span: ByteSpan(start: 0, end: 10), top: 260)])
    try check(positions[0].top == 260 && positions[1].top == 378 && positions[2].detached, "margin passage and collision layout")
}

private func rendererAndReaderChecks(tmp: URL) async throws {
    let drawing = try recordedDrawing()
    try check(SketchRenderer.image(drawing, through: drawing.steps.count) != nil, "renderer")
    let readers = try Reader.load(at: tmp.appendingPathComponent("readers.json"))
    try check(readers.count == 4 && Reader.tellPresets.count == 4, "starters and presets")
    let reloaded = try Reader.load(at: tmp.appendingPathComponent("readers.json"))
    try check(reloaded == readers, "reader round trip")
}

private func triggerChecks() async throws {
    var trigger = TriggerMachine(); trigger.mode = .thinksWithYou
    trigger.activity(at: 0); try check(!trigger.tick(at: 2.99), "idle minimum"); try check(trigger.tick(at: 3), "idle pass")
    trigger.activity(at: 4); try check(!trigger.tick(at: 25), "in flight")
    trigger.finish(); try check(trigger.tick(at: 25), "edits during flight kept")
    trigger.finish(); trigger.activity(at: 26); try check(!trigger.tick(at: 30), "20 seconds minimum")
    trigger.undismissedUnpinned = 3; try check(!trigger.tick(at: 46), "screen cap")
    trigger.undismissedUnpinned = 2; trigger.budgetReached = true; try check(!trigger.tick(at: 46), "budget stops reading")
}

private func budgetMeterChecks() async throws {
    let result = try await RecordedProvider(responses: [try recordedFixture()]).send(try recordedRequest())
    var meter = BudgetMeter(day: "2026-11-14", tokenLimit: 150)
    meter.record(result.usage, day: "2026-11-14"); try check(meter.tokens == 150 && meter.reached, "exact usage")
    meter.rollover(day: "2026-11-15"); try check(!meter.reached && meter.tokens == 0, "day reset")
}

private func claudeCaptureChecks() async throws {
    let request = try recordedRequest()
    // Acceptance 1: injected transport records EVERY attempt, with 10 minutes of typing.
    let capture = Capture(); let claude = ClaudeProvider(transport: CaptureHTTP(capture: capture), key: { "test-placeholder-not-a-credential" })
    let session = CompanionSession(budget: BudgetMeter(day: BudgetMeter.dayKey()))
    await session.configure(mode: .off, notes: 0)
    for tick in 0...600 {
        await session.activity(at: Double(tick))
        _ = try await session.send(provider: claude, request: request, at: Double(tick), readingAlong: true)
        try await expectError("Off ask accepted", matching: isOff) { _ = try await session.send(provider: claude, request: request, at: Double(tick)) }
    }
    let offCount = await capture.count(); try check(offCount == 0, "Off: zero injected transport attempts in 600 seconds")
    await session.configure(mode: .whenAsked, notes: 0)
    let asked = try await session.send(provider: claude, request: request, at: 601)
    try check(asked?.usage.total == 14, "Claude reported all token categories")
    let onCount = await capture.count(); try check(onCount == 1, "transport capture actually records enabled attempts")
}

private func codexRecordedChecks(tmp: URL) async throws {
    let request = try recordedRequest()
    try check(CodexProvider.newestSol([ProviderModel(id: "gpt-6-sol", name: ""), ProviderModel(id: "gpt-6.1-sol", name: ""), ProviderModel(id: "gpt-5.6-sol", name: "")]) == "gpt-6.1-sol", "newest discovered Sol")
    let script = tmp.appendingPathComponent("pi-rpc.py")
    try FileManager.default.copyItem(at: Bundle.module.url(forResource: "pi-rpc", withExtension: "py", subdirectory: "Fixtures")!, to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let recordedRPC = CodexProvider(executable: script.path)
    let discovered = try await recordedRPC.models()
    try check(discovered.count == 1 && discovered[0].id == "gpt-6.1-sol", "RPC provider model filtering")
    let replay = try await recordedRPC.send(request)
    try check(replay.tools == [.stayQuiet] && replay.usage.total == 34, "recorded RPC lifecycle and usage")
    let wire = try recordedRPC.wirePreview(request)
    try check(wire.contains("additionalProperties") && wire.contains("set_auto_retry"), "strict schema and retry-free preview")
}

private func codexCLIDecodeChecks() async throws {
    let cli = Data("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"{\\\"calls\\\":[{\\\"name\\\":\\\"stay_quiet\\\",\\\"arguments\\\":{}}]}\"}}\n{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":30,\"cached_input_tokens\":10,\"output_tokens\":4}}\n".utf8)
    let cliResult = try CodexCLIProvider.decode(cli, web: false)
    try check(cliResult.tools == [.stayQuiet] && cliResult.usage.total == 34 && cliResult.usage.cacheRead == 10, "recorded Codex CLI fallback and non-double-counted cached usage")
}

private func sessionReadinessChecks() async throws {
    let fixture = try recordedFixture(); let request = try recordedRequest()
    // The host can poll eligibility without constructing prompts, images or consuming a pass.
    let scripted = CompanionSession(budget:BudgetMeter(day:BudgetMeter.dayKey(),tokenLimit:300))
    let scriptedProvider = RecordedProvider(responses:Array(repeating:fixture,count:4))
    await scripted.configure(mode:.thinksWithYou,notes:0)
    await scripted.activity(at:0)
    try check(!(await scripted.ready(at:2.99)), "readiness idle minimum")
    try check(await scripted.ready(at:3), "readiness does not consume pass")
    try check(await scripted.ready(at:3), "repeated readiness is pure")
    _ = try await scripted.send(provider:scriptedProvider,request:request,at:3,readingAlong:true)
    try check(!(await scripted.ready(at:24)), "unchanged document never rereads")
    await scripted.activity(at:10)
    try check(!(await scripted.ready(at:22.99)), "20-second gate after prior pass")
    await scripted.idleActivity(at:22)
    try check(!(await scripted.ready(at:24)), "ink activity postpones idle")
    _ = try await scripted.send(provider:scriptedProvider,request:request,at:25,readingAlong:true)
    await scripted.activity(at:26)
    try check(!(await scripted.ready(at:50)), "reported tokens stop reading exactly at limit")
    try await expectError("unconfirmed budget accepted", matching: isBudget) { _ = try await scripted.send(provider:scriptedProvider,request:request,at:50) }
    _ = try await scripted.send(provider:scriptedProvider,request:request,at:50,confirmedBudget:true)
    await scripted.setLimits(tokens:10000,requests:100)
    await scripted.reset(); await scripted.configure(mode:.thinksWithYou,notes:0)
    try check(!(await scripted.ready(at:100)), "switching notes does not reuse old dirty state")
}

private func inFlightChecks() async throws {
    let fixture = try recordedFixture(); let request = try recordedRequest()
    let delayed = PausedProvider(fixture)
    let flight = CompanionSession(budget:BudgetMeter(day:BudgetMeter.dayKey()))
    await flight.configure(mode:.whenAsked,notes:0)
    let work = Task { try await flight.send(provider:delayed,request:request,at:0) }
    while !(await delayed.entered) { await Task.yield() }
    try check(await flight.isInFlight(), "flight indicator tracks actual transport")
    await flight.configure(mode:.off,notes:0); await delayed.release()
    let late = try await work.value
    try check(late == nil, "turning Off drops in-flight response")
    try check((await flight.meter()).tokens == 150, "discarded in-flight response still meters reported cost")
    try check(!(await flight.isInFlight()), "flight completes after discard")
}

/// The first checks of the companion: tools, anchors, readers, triggers, budgets and the session.
private let companionSuite: [AsyncCheck] = [
    AsyncCheck("companion.recorded-tools") { try await recordedToolsChecks() },
    AsyncCheck("companion.passage-anchors") { try await passageAnchorChecks() },
    AsyncCheck("companion.tool-validation") { try await toolValidationChecks() },
    AsyncCheck("companion.canvas-regions") { try await canvasRegionChecks() },
    AsyncCheck("companion.response-plan") { try await responsePlanChecks() },
    AsyncCheck("companion.margin-layout") { try await marginLayoutChecks() },
    AsyncCheck("companion.renderer-and-readers") { try await withTempFolder { try await rendererAndReaderChecks(tmp: $0) } },
    AsyncCheck("companion.triggers") { try await triggerChecks() },
    AsyncCheck("companion.budget-meter") { try await budgetMeterChecks() },
    AsyncCheck("companion.claude-off") { try await claudeCaptureChecks() },
    AsyncCheck("companion.codex-recorded-rpc") { try await withTempFolder { try await codexRecordedChecks(tmp: $0) } },
    AsyncCheck("companion.codex-cli-decode") { try await codexCLIDecodeChecks() },
    AsyncCheck("companion.session-readiness") { try await sessionReadinessChecks() },
    AsyncCheck("companion.session-in-flight") { try await inFlightChecks() },
]

/// Every check, in the order a full run takes them. A group is the command-line flag that runs its checks.
private let allChecks: [AsyncCheck] = companionSuite + v2Suite + speedSuite + [
    AsyncCheck("codex-idle", "codex-idle") { try await withTempFolder { try await codexIdleChecks(tmp: $0) } },
]

@main struct Checks {
    static func main() async {
        exit(await AsyncCheck.runAll(allChecks, title: "Companion checks", arguments: Array(CommandLine.arguments.dropFirst())))
    }
}
