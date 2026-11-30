import AppKit
import SyncrCore

/// The checks build the note view without the companion engine: this stands where the app's controller stands, with only what the view's
/// cards call, and records the calls.
@MainActor final class CompanionController: CompanionCardActions {
    private(set) var calls: [String] = []
    func setState(_ id: String, _ state: MarginState) { calls.append("state \(id) \(state)") }
    func openThread(_ id: String) { calls.append("thread \(id)") }
    func addToNote(_ text: String) { calls.append("add \(text)") }
    func readAloud(_ body: CompanionBody) { calls.append("read") }
    func pinPicture(_ id: String) { calls.append("pin \(id)") }
    func storedImage(_ id: String) -> NSImage? { nil }
}
