import AppKit
import SyncrCore
import SyncrMacKit

/// What the note view's cards are given to ask the companion through (`CompanionCardActions`) in the checks, which run no companion
/// engine: it records the calls.
@MainActor final class RecordingCompanionActions: CompanionCardActions {
    private(set) var calls: [String] = []
    func setState(_ id: String, _ state: MarginState) { calls.append("state \(id) \(state)") }
    func reply(_ id: String, text: String, restore: @escaping (String) -> Void) -> Bool { calls.append("reply \(id) \(text)"); return true }
    func stopWriting() { calls.append("stop") }
    func addToNote(_ text: String) { calls.append("add \(text)") }
    func readAloud(_ body: CompanionBody) { calls.append("read") }
    func storedImage(_ id: String) -> NSImage? { nil }
    func replaySketch(_ id: String) { calls.append("replay \(id)") }
    func removeSketch(_ id: String) { calls.append("remove \(id)") }
}
