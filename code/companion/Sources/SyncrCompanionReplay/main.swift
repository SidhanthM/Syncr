import Foundation
import SyncrCompanion

// Replay harness: the real engine and the real pi transport (PersistentCodexRPC) against a fake `pi` that replays
// recorded answers with recorded timing. It separates the engine's own time from the provider's:
//   engine time = (ask to first thing shown) - (recorded provider time on the way there).
// With --provider-scale 0 (default) the provider answers instantly, so the whole total is engine time.
// pi's own boot and session-reset costs are modelled from measurements of the real pi (see --pi-cold / --pi-session).
//
//   swift run SyncrCompanionReplay [--runs N] [--gaps 0,2] [--pi-cold S] [--pi-session S] [--provider-scale X]
//                                  [--only name] [--json out.json]
//   swift run SyncrCompanionReplay --live N --ledger <live-calls.jsonl>               (real provider, at most 20 calls; see Live.swift)
//   SYNCR_COMPANION_TRACE=<file> swift run SyncrCompanionReplay --asks --ledger <file> --max-calls N [--fake]
//                                  [--route antigravity|pi-ai] [--model id] [--only kinds or case ids, comma-separated]                          (the latency sheet; see Live.swift)
//                                  [--reader <ink_read> [--ink-model id] [--ink-only] [--as-ask]]    (adds the draw cases as Sketch, and lets asks draw)

//   swift run SyncrCompanionReplay --freehand-trial --arms <arms.json> --cases <cases.json> --out <dir> --model id --ledger <file>
//                                  --max-calls N [--only-arms a,b] [--only case ids] [--sheet]   (real Antigravity calls; see FreehandTrial.swift)
//                                  [--recorded <dir>]                                      (replays stored answers instead: no model, no ledger)

struct Scenario: Decodable { var name, kind, markdown, tell, response, gateText: String; var firstTokenSeconds, gateSeconds: Double }
struct Fixtures: Decodable { var charsPerSecond: Double; var chunkChars: Int; var scenarios: [Scenario] }
struct Options {
    var runs = 5, gaps = [0.0, 2.0]; var piCold = 1.26, piSession = 0.053, scale = 0.0; var only: String?; var json: String?; var live = 0; var ledger: String?; var asks = false, fake = false; var maxCalls = 0; var route = "codex"; var model: String?; var reader: String?; var inkModel: String?; var inkOnly = false, asAsk = false; var trial = false, sheet = false; var arms: String?, cases: String?, recorded: String?, onlyArms: String?; var out: String?
    init() {
        var it = CommandLine.arguments.dropFirst().makeIterator()
        while let a = it.next() {
            switch a {
            case "--runs": runs = Int(it.next() ?? "") ?? runs
            case "--gaps": gaps = (it.next() ?? "").split(separator: ",").compactMap { Double($0) }
            case "--pi-cold": piCold = Double(it.next() ?? "") ?? piCold
            case "--pi-session": piSession = Double(it.next() ?? "") ?? piSession
            case "--provider-scale": scale = Double(it.next() ?? "") ?? scale
            case "--only": only = it.next()
            case "--json": json = it.next()
            case "--live": live = Int(it.next() ?? "") ?? 0
            case "--ledger": ledger = it.next()
            case "--asks": asks = true
            case "--fake": fake = true
            case "--max-calls": maxCalls = Int(it.next() ?? "") ?? 0
            case "--route": route = it.next() ?? ""
            case "--model": model = it.next()
            case "--reader": reader = it.next()
            case "--ink-model": inkModel = it.next()
            case "--ink-only": inkOnly = true
            case "--as-ask": asAsk = true
            case "--freehand-trial": trial = true
            case "--arms": arms = it.next()
            case "--cases": cases = it.next()
            case "--only-arms": onlyArms = it.next()
            case "--recorded": recorded = it.next()
            case "--sheet": sheet = true
            case "--out": out = it.next()
            default: FileHandle.standardError.write(Data("unknown option \(a)\n".utf8)); exit(2)
            }
        }
    }
}
struct Event: Decodable { var t: Double; var ev: String; var i: Int?; var gate: Bool? }
struct Sample { var total, engine, before: Double?; var trace: [String: Double] }
func now() -> Double { Date().timeIntervalSince1970 }
func median(_ v: [Double]) -> Double? { v.isEmpty ? nil : v.sorted()[v.count / 2] }

/// Which recorded chunk first makes text possible, by feeding the recording to the parser alone.
func triggerChunk(_ s: Scenario, chunk: Int) -> Int? {
    let reading = s.kind == "read"
    let input = RequestInput(markdown: s.markdown, instruction: "x")
    var parser = ItemStreamParser(input: input, marginWords: reading ? 60 : 150)
    var text: Int?; let chars = Array(s.response); var i = 0, index = 0
    while i < chars.count {
        let part = String(chars[i..<min(i + chunk, chars.count)]); i += chunk
        try? parser.append(part) { e in
            switch e {
            case .textPreview(let p?) where !p.text.isEmpty: if text == nil { text = index }
            case .item(.margin), .item(.reply): if text == nil { text = index }
            default: break
            }
        }
        index += 1
    }
    return text
}

func engineEvents(_ s: Scenario) -> EngineEvent {
    let input = RequestInput(tell: s.tell, markdown: s.markdown, instruction: s.kind == "read" ? "Say what you think about this passage." : "Asked directly: explain.", web: false)
    return s.kind == "read" ? .pause(input) : .ask(input)
}

actor Runner {
    let options: Options, fixtures: Fixtures, script: URL, work: URL
    var counter = 0, clock = 1000.0   // simulated seconds: a read-along needs 20 s between passes, which the replay should not wait for
    init(_ o: Options, _ f: Fixtures, _ script: URL, _ work: URL) { options = o; fixtures = f; self.script = script; self.work = work }

    var configFile: URL?; var traceFile: URL?
    /// Before an engine is made: its fake-pi config file and trace file (the engine reads the trace path when it is created).
    func beginEngine() {
        counter += 1
        configFile = work.appendingPathComponent("config-\(counter).json"); traceFile = work.appendingPathComponent("trace-\(counter).jsonl")
        setenv("FAKE_PI_CONFIG", configFile!.path, 1); setenv("SYNCR_COMPANION_TRACE", traceFile!.path, 1)
    }
    /// Per ask: point the fake pi at a fresh event log and this scenario's recording.
    func configure(_ s: Scenario) throws -> (log: URL, trace: URL) {
        counter += 1
        let log = work.appendingPathComponent("pi-\(counter).log"), scale = options.scale
        let config: [String: Any] = ["log": log.path, "coldSeconds": options.piCold, "sessionSeconds": options.piSession, "response": s.response, "gateText": s.gateText,
            "firstTokenSeconds": s.firstTokenSeconds * scale, "gateSeconds": s.gateSeconds * scale, "chunkChars": fixtures.chunkChars, "charsPerSecond": fixtures.charsPerSecond, "providerScale": scale]
        try JSONSerialization.data(withJSONObject: config).write(to: configFile!, options: .atomic)
        return (log, traceFile!)
    }

    /// One ask on `engine`. `cancelAtFirstText`: type (cancel) as soon as text shows, to leave the child dead for the next ask.
    func ask(_ s: Scenario, engine: CompanionEngine, cancelAtFirstText: Bool = false, trigger: Int?) async throws -> Sample {
        let (log, trace) = try configure(s)
        let event = engineEvents(s)
        clock += 40; let t = clock
        if s.kind == "read" { await engine.activity(at: t - 5) }
        let start = now()
        let stream = try await engine.events(for: event, at: t)
        var firstText: Double?
        for await out in stream {
            switch out {
            case .textPreview(let p?) where !p.text.isEmpty: if firstText == nil { firstText = now() }
            case .item(.margin), .item(.reply): if firstText == nil { firstText = now() }
            case .failed(let m): print("  pass failed: \(m)")
            default: break
            }
            if cancelAtFirstText, firstText != nil { await engine.activity(at: 0); break }
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let events = ((try? String(contentsOf: log)) ?? "").split(separator: "\n").compactMap { try? JSONDecoder().decode(Event.self, from: Data($0.utf8)) }
        let prompts = events.filter { $0.ev == "prompt_rx" && $0.gate == false }, gatePrompt = events.first { $0.ev == "prompt_rx" && $0.gate == true }
        let chunks = events.filter { $0.ev == "chunk" && $0.gate == false }
        let answerPrompt = prompts.first?.t
        // Provider time on the way to the measured thing: the gate's whole answer, plus the answer up to the triggering chunk.
        let gateProvider: Double = s.kind == "read" ? ((events.last { $0.ev == "chunk" && $0.gate == true }?.t ?? 0) - (gatePrompt?.t ?? 0)) : 0
        func sample(_ shown: Double?, _ k: Int?) -> (Double?, Double?, Double?) {
            guard let shown, let k, let answerPrompt, let c = chunks.first(where: { $0.i == k }) else { return (nil, nil, nil) }
            let total = shown - start
            return (total, total - gateProvider - (c.t - answerPrompt), answerPrompt - start)
        }
        let text = sample(firstText, trigger)
        var tr: [String: Double] = [:]
        if let line = ((try? String(contentsOf: trace)) ?? "").split(separator: "\n").last, let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let ms = o["ms"] as? [String: Double] { tr = ms }
        return Sample(total: text.0, engine: text.1, before: text.2, trace: tr)
    }
}
struct Row { var scenario, condition: String; var gap: Double; var text: [Sample] }
let options = Options()
if options.trial { await freehandTrial(options) }
guard let fixtureURL = Bundle.module.url(forResource: "scenarios", withExtension: "json", subdirectory: "Fixtures"),
      let scriptURL = Bundle.module.url(forResource: "fake-pi", withExtension: "py", subdirectory: "Fixtures") else { fatalError("fixtures missing") }
let fixtures = try JSONDecoder().decode(Fixtures.self, from: Data(contentsOf: fixtureURL))
let work = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-replay-" + UUID().uuidString)
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
defer { if ProcessInfo.processInfo.environment["REPLAY_KEEP"] == nil { try? FileManager.default.removeItem(at: work) } else { print("kept \(work.path)") } }
let script = work.appendingPathComponent("fake-pi.py"); try FileManager.default.copyItem(at: scriptURL, to: script)
try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
let runner = Runner(options, fixtures, script, work)
if options.live > 0 { await liveRun(options, fixtures) }
if options.asks {
    if options.fake {
        let config = work.appendingPathComponent("config-fake.json")
        try JSONSerialization.data(withJSONObject: ["log": work.appendingPathComponent("pi.log").path, "coldSeconds": 0, "sessionSeconds": 0, "response": "", "gateText": "",
            "firstTokenSeconds": 0.05, "gateSeconds": 0, "chunkChars": fixtures.chunkChars, "charsPerSecond": fixtures.charsPerSecond, "providerScale": 0]).write(to: config)
        setenv("FAKE_PI_CONFIG", config.path, 1)
    }
    guard ["codex", "antigravity", "pi-ai"].contains(options.route) else { print("--route is codex, antigravity or pi-ai"); exit(2) }
    var executable = options.fake ? script.path : CodexProvider.locatePi()
    if options.route == "antigravity" {
        let agy = work.appendingPathComponent("fake-agy.py")
        try FileManager.default.copyItem(at: Bundle.module.url(forResource: "fake-agy", withExtension: "py", subdirectory: "Fixtures")!, to: agy)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)
        executable = options.fake ? agy.path : AntigravityProvider.locateAgy()
    }
    await asksRun(options, executable: executable)
}
func makeEngine() -> CompanionEngine {
    CompanionEngine(provider: CodexProvider(executable: script.path), models: ModelSettings(gate: "gate-model", answer: "answer-model"), stateFolder: nil)
}
func ms(_ v: Double?) -> String { v.map { String(format: "%.0f", $0 * 1000) } ?? "-" }
func summary(_ v: [Double]) -> String { v.isEmpty ? "-" : "\(ms(median(v)))/\(ms(v.max()))" }

print("replay: runs=\(options.runs) pi-cold=\(options.piCold)s pi-session=\(options.piSession)s provider-scale=\(options.scale)")
print("columns are p50/max in ms. total = ask to first thing shown; engine = total minus recorded provider time; before = ask to prompt on the wire")
var rows: [Row] = []; var providers: [String: [String: Double]] = [:]
let conditions = ["cold", "warm", "after-cancel"]
for scenario in fixtures.scenarios where options.only == nil || options.only == scenario.name {
    let trig = triggerChunk(scenario, chunk: fixtures.chunkChars)
    // Recorded provider time to the same moment: first-token (or gate) time plus the synthetic pace up to the triggering chunk.
    let pace = Double(fixtures.chunkChars) / fixtures.charsPerSecond, lead = scenario.firstTokenSeconds + (scenario.kind == "read" ? scenario.gateSeconds + Double(scenario.gateText.count / fixtures.chunkChars) * pace : 0)
    let providerText = trig.map { lead + Double($0) * pace }
    print("\(scenario.name): recorded provider time to first text \(ms(providerText)) ms (first token \(ms(scenario.firstTokenSeconds)) ms)")
    providers[scenario.name] = ["text": providerText ?? -1]
    for gap in options.gaps {
        for condition in conditions {
            var texts: [Sample] = []
            for _ in 0..<options.runs {
                await runner.beginEngine(); _ = try? await runner.configure(scenario)
                let engine = makeEngine()
                await engine.configure(mode: scenario.kind == "read" ? .thinksWithYou : .whenAsked, unpinnedNotes: 0)
                await engine.activity(at: 0)      // the host reports typing before an ask
                let sample: Sample
                do {
                    if gap > 0 { try await Task.sleep(nanoseconds: UInt64(gap * 1e9)) }
                    switch condition {
                    case "cold": sample = try await runner.ask(scenario, engine: engine, trigger: trig)
                    case "warm":
                        _ = try await runner.ask(scenario, engine: engine, trigger: trig)
                        await engine.idleActivity(at: 0)
                        if gap > 0 { try await Task.sleep(nanoseconds: UInt64(gap * 1e9)) }
                        sample = try await runner.ask(scenario, engine: engine, trigger: trig)
                    default:
                        _ = try await runner.ask(scenario, engine: engine, cancelAtFirstText: true, trigger: trig)
                        if gap > 0 { try await Task.sleep(nanoseconds: UInt64(gap * 1e9)) }
                        sample = try await runner.ask(scenario, engine: engine, trigger: trig)
                    }
                    texts.append(sample)
                } catch { print("  run failed: \(error)") }
                await engine.shutdown()
            }
            rows.append(Row(scenario: scenario.name, condition: condition, gap: gap, text: texts))
            let tt = texts.compactMap(\.total), te = texts.compactMap(\.engine), tb = texts.compactMap(\.before)
            print(String(format: "%-12@ %-13@ gap %.0fs  text total %@  engine %@  before %@  (n=%d)", scenario.name as NSString, condition as NSString, gap, summary(tt), summary(te), summary(tb), texts.count))
        }
    }
}
if let path = options.json {
    let out = rows.map { r -> [String: Any] in
        ["scenario": r.scenario, "condition": r.condition, "gap": r.gap, "textTotal": r.text.compactMap(\.total), "textEngine": r.text.compactMap(\.engine), "before": r.text.compactMap(\.before),
         "traceMedianMs": Dictionary(uniqueKeysWithValues: Set(r.text.flatMap { $0.trace.keys }.map { $0 }).compactMap { k in median(r.text.compactMap { $0.trace[k] }).map { (k, $0) } })]
    }
    try JSONSerialization.data(withJSONObject: ["options": ["runs": options.runs, "piCold": options.piCold, "piSession": options.piSession, "providerScale": options.scale], "providerSeconds": providers, "rows": out], options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path))
}
