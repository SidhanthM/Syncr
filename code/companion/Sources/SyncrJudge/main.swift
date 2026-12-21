import Foundation
import Darwin
import SyncrCompanion
import SyncrJudgment

struct RecordedJudgmentReply: Decodable {
    var id: String; var decision: String; var kind: String; var text: String?
}
final class LiveLedger: @unchecked Sendable {
    let url: URL; let prefix: String; let lock = NSLock(); let maximum: Int
    init(url: URL, prefix: String, maximum: Int) { self.url = url; self.prefix = prefix; self.maximum = maximum }
    /// The calls the ledger already holds under this prefix.
    private func used() -> Int {
        ((try? String(contentsOf: url)) ?? "").split(separator: "\n").filter { line in
            guard let data = String(line).data(using: .utf8), let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return row["agent"] as? String == "engine" && (row["purpose"] as? String ?? "").hasPrefix(prefix)
        }.count
    }
    func remaining() -> Int { max(0, maximum - used()) }
    func record(_ label: String, _ model: String) throws {
        lock.lock(); defer { lock.unlock() }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard used() < maximum else { throw CompanionError.unavailable("Live-call limit reached for \(prefix).") }
        let row = ["time": ISO8601DateFormatter().string(from:Date()),"agent":"engine","model":model,"purpose":prefix + "/" + label]
        var data = try JSONSerialization.data(withJSONObject:row,options:[.sortedKeys]); data.append(10)
        let fd = Darwin.open(url.path,O_WRONLY | O_CREAT | O_APPEND,0o600)
        guard fd >= 0 else { throw CompanionError.unavailable("Cannot append live-call ledger.") }; defer { Darwin.close(fd) }
        let written = data.withUnsafeBytes { Darwin.write(fd,$0.baseAddress,data.count) }
        guard written == data.count else { throw CompanionError.unavailable("Short ledger write.") }
    }
}
@main struct Judge {
    static func main() async {
        do { try await run() }
        catch { fputs("SyncrJudge: \(error)\n", stderr); exit(1) }
    }
    static func run() async throws {
        let args=Array(CommandLine.arguments.dropFirst())
        func value(_ flag: String) -> String? { guard let i=args.firstIndex(of:flag), i+1 < args.count else { return nil }; return args[i+1] }
        if args.contains("--help") {
            print("SyncrJudge [--route recorded|codex|claude|openai] [--live-manual] [--set folder] [--output file] [--gate-model id] [--answer-model id] [--replay result.json]\nLive runs are explicitly opted in, ledgered and bounded. Default is offline."); return
        }
        let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder=value("--set").map { URL(fileURLWithPath:$0) } ?? root.appendingPathComponent("Judgment")
        let route=value("--route") ?? "recorded"
        let ledgerURL=root.appendingPathComponent("Judgment/Results/live-calls.jsonl")
        let output=value("--output").map { URL(fileURLWithPath:$0) } ?? folder.appendingPathComponent("Results/\(ISO8601DateFormatter().string(from:Date()).replacingOccurrences(of:":",with:"-"))-\(route).json")
        guard !FileManager.default.fileExists(atPath:output.path) else { throw CompanionError.unavailable("Refusing to overwrite a judgment result.") }
        let cases=try JudgmentCase.load(folder:folder)
        let provider: CompanionProvider; let models: ModelSettings; var ledger: LiveLedger?
        if let replay=value("--replay") {
            let saved=try JSONDecoder().decode(JudgmentResult.self,from:Data(contentsOf:URL(fileURLWithPath:replay)))
            var passes:[RecordedStreamPass]=[]
            for c in cases {
                guard let row=saved.observations.first(where:{$0.id == c.id}) else { throw CompanionError.invalid("replay missing case") }
                passes.append(RecordedStreamPass(text:row.gateText))
                if row.gate?.speaks == true { passes.append(RecordedStreamPass(text:row.answerText)) }
            }
            provider=RecordedStreamProvider(passes:passes); models=saved.models
        } else if route == "recorded" {
            let replies=try JSONDecoder().decode([RecordedJudgmentReply].self,from:Data(contentsOf:folder.appendingPathComponent("recorded.json")))
            var passes:[RecordedStreamPass]=[]
            func json(_ obj:[String:Any]) throws -> String { String(decoding:try JSONSerialization.data(withJSONObject:obj,options:[.sortedKeys]),as:UTF8.self)+"\n" }
            for c in cases {
                guard let r=replies.first(where:{$0.id == c.id}) else { throw CompanionError.invalid("recorded missing case") }
                passes.append(RecordedStreamPass(text:try json(["decision":r.decision,"reason":"Recorded functional fixture, not a model judgment.","kind":r.kind])))
                if r.decision == "speak" {
                    let text = try json(["type":"margin","quote":c.passage,"kind":r.kind == "picture" ? "explanation":r.kind,"text":r.text ?? "Read it in order."])
                    passes.append(RecordedStreamPass(text:text))
                }
            }
            provider=RecordedStreamProvider(passes:passes); models=ModelSettings(gate:"recorded-gate",answer:"recorded-answer")
        } else {
            guard args.contains("--live-manual") else { throw CompanionError.unavailable("Live route requires --live-manual.") }
            switch route { case "codex": provider=CodexProvider(); case "claude":provider=ClaudeProvider(); case "openai":provider=OpenAIProvider(); default:throw CompanionError.invalid("judge route") }
            let defaults=try ModelSettings.defaults(from:await provider.models())
            models=ModelSettings(gate:value("--gate-model") ?? defaults.gate,answer:value("--answer-model") ?? defaults.answer)
            ledger=LiveLedger(url:ledgerURL,prefix:"J1-judge",maximum:60)
        }
        let runner=JudgmentRunner(provider:provider,models:models)
        let callLedger=ledger
        let result=await runner.run(cases:cases,route:value("--replay") == nil ? route:"replay") { label,model in try callLedger?.record(label,model) }
        await provider.shutdown()
        try result.write(to:output)
        print(result.summary); print("result: \(output.path)")
        if result.observations.contains(where:{!$0.errors.isEmpty}) { print("Some cases failed; inspect the result errors before claiming quality.") }
    }
}
