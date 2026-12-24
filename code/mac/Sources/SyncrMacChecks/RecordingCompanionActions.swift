import AppKit
import SyncrCore
import SyncrMacKit

/// What the note view's cards are given to ask the companion through (`CompanionCardActions`) in the checks, which run no companion
/// engine: it records the calls.
@MainActor final class RecordingCompanionActions: CompanionCardActions {
    private(set) var calls: [String] = []
    func reply(_ id: String, text: String, restore: @escaping (String) -> Void) -> Bool { calls.append("reply \(id) \(text)"); return true }
    func stopWriting() { calls.append("stop") }
    func askAgain() { calls.append("again") }
    func stand(_ anchor: String, _ to: StandTo) { calls.append("stand \(anchor) \(to)") }
    func stand(_ anchor: String, by to: @escaping @Sendable (TextBlockView?) -> StandTo) { stand(anchor, to(nil)) }
    func onlyWhenAsked() { calls.append("only when asked") }
    func removeAnswer(_ anchor: String) { calls.append("remove \(anchor)") }
    func readAloud(_ body: CompanionBody) { calls.append("read") }
    func storedImage(_ id: String) -> NSImage? { nil }
    func replaySketch(_ id: String) { calls.append("replay \(id)") }
}
