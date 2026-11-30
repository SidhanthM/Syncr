import AppKit
import SyncrCore
import SyncrMacKit

/// What the note view's cards are given to ask the companion through (`CompanionCardActions`) in the checks, which run no companion
/// engine: it records the calls.
@MainActor final class RecordingCompanionActions: CompanionCardActions {
    private(set) var calls: [String] = []
    func setState(_ id: String, _ state: MarginState) { calls.append("state \(id) \(state)") }
    func openThread(_ id: String) { calls.append("thread \(id)") }
    func addToNote(_ text: String) { calls.append("add \(text)") }
    func readAloud(_ body: CompanionBody) { calls.append("read") }
    func pinPicture(_ id: String) { calls.append("pin \(id)") }
    func storedImage(_ id: String) -> NSImage? { nil }
}
