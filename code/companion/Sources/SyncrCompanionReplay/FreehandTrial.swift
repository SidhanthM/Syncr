import Foundation
import SyncrCompanion

private struct Arm: Decodable { var name, prompt: String; var run: String? }
private struct Case: Decodable { var id, draw: String }
/// One case of one arm. The core's `sketch_trial` example draws `text`; times are seconds from the request.
private struct Record: Codable {
    var id: String?
    var model: String?
    var answer: String
    var text: String?
    var failure: String?
    var firstText: Double?, firstStroke: Double?, total: Double?
    var inputTokens: Int?, outputTokens: Int?, runnerMs: Int?
}
/// What the example's `times.json` says of one drawing.
private struct Drawn: Decodable { var strokes, pen_1_ms, pen_n_ms: Int; var refused: String? }
/// The first whole object in `strokes`; a stroke holds no object of its own.
private let firstWholeStroke = #""strokes"\s*:\s*\[\s*\{[^{}]*\}"#

/// The drawing format trial on the Antigravity sign-in. Each case goes once to each arm of `--arms`: a prompt file and, for a script
/// arm, the program that turns the answer into an ink item. Answers go to `<out>/<arm>/<case>.json`, then `<out>/report.md`.
/// `--recorded <dir>` replays a folder of that shape and calls nothing. Live calls are capped by the ledger.
func freehandTrial(_ options: Options) async -> Never {
    func stop(_ message: String, _ code: Int32) -> Never { print(message); exit(code) }
    func decode<T: Decodable>(_ type: T.Type, _ url: URL) -> T? { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(type, from: $0) } }
    guard let armsPath = options.arms, let casesPath = options.cases, let out = options.out
    else { stop("--freehand-trial needs --arms, --cases and --out", 2) }
    let armsFile = URL(fileURLWithPath: armsPath), folder = URL(fileURLWithPath: out)
    func beside(_ path: String) -> URL { URL(fileURLWithPath: path, relativeTo: armsFile.deletingLastPathComponent()).standardizedFileURL }
    guard let allArms = decode([Arm].self, armsFile), let allCases = decode([Case].self, URL(fileURLWithPath: casesPath))
    else { stop("cannot read the arms or the cases; no call made.", 3) }
    func pick<T>(_ all: [T], _ name: (T) -> String, _ list: String?) -> [T] {
        guard let list = list?.split(separator: ",").map(String.init) else { return all }
        let unknown = Set(list).subtracting(all.map(name))
        guard unknown.isEmpty else { stop("unknown: \(unknown.sorted().joined(separator: ", ")); no call made.", 2) }
        return all.filter { list.contains(name($0)) }
    }
    let arms = pick(allArms, \.name, options.onlyArms), cases = pick(allCases, \.id, options.only)
    var prompts: [String: Data] = [:]
    for arm in arms {
        guard let data = try? Data(contentsOf: beside(arm.prompt)) else { stop("no prompt for \(arm.name); no call made.", 3) }
        prompts[arm.name] = data
    }
    let recorded = options.recorded.map { URL(fileURLWithPath: $0) }
    var provider: AntigravityProvider?
    if recorded == nil {
        guard options.model != nil, options.ledger != nil, options.maxCalls > 0 else { stop("a live trial needs --model, --ledger and --max-calls", 2) }
        // A script arm that cannot run would spend its calls for nothing.
        for arm in arms {
            guard let run = arm.run else { continue }
            let check = scriptItem(beside(run), script: URL(fileURLWithPath: "/dev/null"))
            guard check.ms != nil else { stop("\(arm.name) cannot run (\(check.error)); no call made.", 3) }
        }
        let antigravity = AntigravityProvider()
        let state = await antigravity.signInState()
        guard state == "Signed in with Antigravity" else { stop("not signed in (\(state)); no call made.", 3) }
        provider = antigravity
    }

    var stopped = false
    // Case by case, so that a run cut short still compares the arms, and a slow hour falls on all of them.
    trial: for c in cases {
        for arm in arms {
            var r = Record(id: c.id, model: options.model, answer: "")
            func take(_ part: String, at seconds: Double) {
                if r.firstText == nil { r.firstText = seconds }
                r.answer += part
                if arm.run == nil && r.firstStroke == nil && r.answer.range(of: firstWholeStroke, options: .regularExpression) != nil { r.firstStroke = seconds }
            }
            if let recorded {
                guard let old = decode(Record.self, recorded.appendingPathComponent(arm.name).appendingPathComponent(c.id + ".json")) else { continue }
                // Fed in pieces, evenly over the recorded time, so the first stroke is found as it would be live.
                let chars = Array(old.answer), first = old.firstText ?? 0, total = old.total ?? first
                for start in stride(from: 0, to: chars.count, by: 32) {
                    let end = min(start + 32, chars.count)
                    take(String(chars[start..<end]), at: start == 0 ? first : first + (total - first) * Double(end) / Double(chars.count))
                }
                r.model = old.model ?? "recorded"; r.total = total; r.inputTokens = old.inputTokens; r.outputTokens = old.outputTokens
            } else if let provider, let model = options.model, let ledger = options.ledger {
                let made = ((try? String(contentsOfFile: ledger, encoding: .utf8)) ?? "").split(separator: "\n").count
                guard made < options.maxCalls else { print("ledger holds \(options.maxCalls) calls; stopping before \(arm.name) \(c.id)."); stopped = true; break trial }
                provider.warmUp(model: model)   // as the app does when a sketch looks likely, so the child's start is not in the time
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                do {
                    let ink = InkSupport(prompt: prompts[arm.name]!, schema: Data("{}".utf8)) { _ in throw CompanionError.invalid("the trial reads nothing") }
                    var request = try StreamRequest(model: model, input: RequestInput(markdown: c.draw), purpose: .ink, ink: ink)
                    request.context = ""; request.changed = c.draw
                    try appendLedger(ledger, model: model, purpose: "freehand/\(arm.name)/\(c.id)")
                    let start = Date()
                    do {
                        for try await event in provider.stream(request) {
                            switch event {
                            case .text(let part): take(part, at: Date().timeIntervalSince(start))
                            case .usage(let usage): if usage.reported { r.inputTokens = usage.input; r.outputTokens = usage.output }
                            }
                        }
                    } catch { r.failure = String(describing: error) }
                    r.total = Date().timeIntervalSince(start)
                } catch { print("\(arm.name) \(c.id): \(error); stopping."); stopped = true; break trial }
            }
            do {
                let armFolder = folder.appendingPathComponent(arm.name)
                try FileManager.default.createDirectory(at: armFolder, withIntermediateDirectories: true)
                r.text = r.answer
                if let run = arm.run {
                    // A code fence is forgiven here, as the core forgives one around an item.
                    let script = armFolder.appendingPathComponent(c.id + ".js")
                    let lines = r.answer.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("```") }
                    try Data(lines.joined(separator: "\n").utf8).write(to: script)
                    let result = scriptItem(beside(run), script: script)
                    r.text = result.item; r.runnerMs = result.ms
                    if result.item.isEmpty { r.failure = r.failure ?? result.error }
                    else if let total = r.total { r.firstStroke = total + Double(result.ms ?? 0) / 1000 }
                }
                let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(r).write(to: armFolder.appendingPathComponent(c.id + ".json"))
            } catch { print("\(arm.name) \(c.id): \(error); stopping."); stopped = true; break trial }
            print(String(format: "%@ %@: %@, first %.1f s, first stroke %.1f s, total %.1f s, output %d", arm.name, c.id, r.failure ?? "\(r.answer.utf8.count) bytes", r.firstText ?? -1, r.firstStroke ?? -1, r.total ?? -1, r.outputTokens ?? -1))
            if recorded == nil && r.failure != nil && r.answer.isEmpty { print("no text came back (sign-in, quota or provider); stopping."); stopped = true; break trial }
        }
    }
    await provider?.shutdown()

    // The sheet and the report cover every arm with answers in `out`, so a run of some arms adds to an earlier one.
    let drawnArms = allArms.map(\.name).filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    guard !drawnArms.isEmpty else { stop("no answers; no report.", 1) }
    let root = (1...5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
    let sheet = folder.appendingPathComponent("sheet")
    let command = ["cargo", "run", "--manifest-path", root.appendingPathComponent("code/core/Cargo.toml").path, "--example", "sketch_trial", "--"]
        + drawnArms.map { folder.appendingPathComponent($0).path } + ["--out", sheet.path]
    print("\nsheet and playback times:\n  \(command.joined(separator: " "))")
    var times: [String: [String: Drawn]]?
    if options.sheet {
        if runCommand(command) { times = decode([String: [String: Drawn]].self, sheet.appendingPathComponent("times.json")) }
        if times == nil { print("the sheet was not made."); stopped = true }
    }
    var report = "# Drawing format trial\n\n"
    if recorded != nil { report += "**Dry run: stored answers, no model. The times and tokens are made up.**\n\n" }
    report += "| Arm | Valid | First text, s | First stroke, s | Total, s | Output tokens | Playback 1 pen, s | Playback default pens, s |\n|---|---|---|---|---|---|---|---|\n"
    for arm in drawnArms {
        let all = allCases.compactMap { c in decode(Record.self, folder.appendingPathComponent(arm).appendingPathComponent(c.id + ".json")) }
        let valid = all.filter { r in r.failure == nil && (times.map { t in t[arm]?[r.id ?? ""].map { $0.refused == nil && $0.strokes > 0 } ?? false } ?? true) }
        func cell(_ values: [Double], _ format: String = "%.1f") -> String {
            let v = values.sorted()
            return v.isEmpty ? "-" : String(format: format, (v[(v.count - 1) / 2] + v[v.count / 2]) / 2)
        }
        let played = valid.compactMap { times?[arm]?[$0.id ?? ""] }
        report += "| \(arm) | \(times == nil ? "-" : "\(valid.count)")/\(all.count) | \(cell(valid.compactMap(\.firstText))) | \(cell(valid.compactMap(\.firstStroke))) | \(cell(valid.compactMap { r in r.total.map { $0 + Double(r.runnerMs ?? 0) / 1000 } })) | \(cell(valid.compactMap { $0.outputTokens.map(Double.init) }, "%.0f")) | \(cell(played.map { Double($0.pen_1_ms) / 1000 })) | \(cell(played.map { Double($0.pen_n_ms) / 1000 })) |\n"
    }
    report += """

    Medians are over valid drawings. A script arm's total includes its script's run, and its first stroke is when that run ends.

    **Win rule:** an arm wins only if it is preferred on at least half of the 12 objects, none of its drawings is unrecognisable, its total time is within 10% and its first stroke within 0.5 s.

    """
    do { try Data(report.utf8).write(to: folder.appendingPathComponent("report.md")) } catch { stop("cannot write the report: \(error)", 1) }
    print("report: \(folder.appendingPathComponent("report.md").path)")
    exit(stopped ? 1 : 0)
}

/// Runs a script arm's program with the answer as its input: the item it prints, and the line it reports with its `ms=`.
private func scriptItem(_ program: URL, script: URL) -> (item: String, ms: Int?, error: String) {
    let process = Process(), out = Pipe(), errors = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env"); process.arguments = ["node", program.path]
    do { process.standardInput = try FileHandle(forReadingFrom: script); process.standardOutput = out; process.standardError = errors; try process.run() }
    catch { return ("", nil, String(describing: error)) }
    // One item of a few KB and one short line: neither pipe can fill while the other is read.
    let item = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    let line = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let ms = line.range(of: "ms=", options: .backwards).flatMap { Int(line[$0.upperBound...]) }
    return (item.trimmingCharacters(in: .whitespacesAndNewlines), ms, line)
}

/// Started and waited for on one thread: waited for from another, a process can seem never to end.
private func runCommand(_ command: [String]) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env"); process.arguments = command
    guard (try? process.run()) != nil else { return false }
    process.waitUntilExit()
    return process.terminationStatus == 0
}
