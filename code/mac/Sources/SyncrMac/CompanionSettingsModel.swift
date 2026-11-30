import Foundation
import SyncrCompanion

package struct CompanionPreferences: Codable {
    package var provider = "codex"
    /// The gate model (reading along) and the answer model (asking, replying, pictures).
    package var readingModel = ""
    package var askingModel = ""
    /// Pictures: on by default (owner, 2026-11-16, after the second sketch trial). Stored as `pictures`, so a `drawings`
    /// false saved while they were an off-by-default experiment does not keep them off.
    package var drawings = true
    package var tokenLimit = 100000
    package var requestLimit = 100
    /// Hand-drawn pen style for pictures (Excalidraw-like wobble); clean strokes when off.
    var handDrawn = true
    enum CodingKeys: String, CodingKey {
        case provider, readingModel, askingModel, tokenLimit, requestLimit, handDrawn
        case drawings = "pictures"
    }
    package init() {}
    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? provider
        readingModel = try c.decodeIfPresent(String.self, forKey: .readingModel) ?? ""
        askingModel = try c.decodeIfPresent(String.self, forKey: .askingModel) ?? ""
        drawings = try c.decodeIfPresent(Bool.self, forKey: .drawings) ?? true
        tokenLimit = try c.decodeIfPresent(Int.self, forKey: .tokenLimit) ?? tokenLimit
        requestLimit = try c.decodeIfPresent(Int.self, forKey: .requestLimit) ?? requestLimit
        handDrawn = try c.decodeIfPresent(Bool.self, forKey: .handDrawn) ?? true
    }

    /// A model is chosen for reading along and for asking: without both, nothing is sent.
    package var hasBothModels: Bool { !readingModel.isEmpty && !askingModel.isEmpty }
    package var models: ModelSettings { ModelSettings(gate: readingModel, answer: askingModel) }
    func makeProvider() -> any CompanionProvider {
        switch provider {
        case "claude": return ClaudeProvider()
        case "openai": return OpenAIProvider()
        default: return CodexProvider()
        }
    }

    /// The model choices belong to the provider that offered them.
    package mutating func forgetModels() { readingModel = ""; askingModel = "" }
    /// Fills a model that is not chosen from the provider's list. Whether anything changed.
    package mutating func chooseDefaults(from offered: [ProviderModel]) -> Bool {
        guard !hasBothModels, let defaults = try? ModelSettings.defaults(from: offered) else { return false }
        if readingModel.isEmpty { readingModel = defaults.gate }
        if askingModel.isEmpty { askingModel = defaults.answer }
        return true
    }

    /// What a save changed, which decides how much of the running companion is thrown away.
    package struct Change: Equatable, Sendable {
        package let provider, models, style: Bool
        package init(from old: CompanionPreferences, to new: CompanionPreferences) {
            provider = new.provider != old.provider
            models = new.readingModel != old.readingModel || new.askingModel != old.askingModel
            style = new.handDrawn != old.handDrawn || new.drawings != old.drawings
        }
    }
}

/// The companion's files in the library's `.mac/` folder.
@MainActor package enum CompanionLibraryFiles {
    /// Preferences, budget (under the preferences' limits) and readers.
    package static func state(_ model: LibraryModel) -> (preferences: CompanionPreferences, meter: BudgetMeter, readers: [Reader]) {
        let preferences = read("companion.json", model) ?? CompanionPreferences()
        var meter: BudgetMeter = read("companion-budget.json", model) ?? BudgetMeter(day: BudgetMeter.dayKey())
        meter.tokenLimit = max(1, preferences.tokenLimit)
        meter.requestLimit = max(1, preferences.requestLimit)
        let readers = (try? Reader.load(at: readersFile(model))) ?? Reader.starters
        return (preferences, meter, readers)
    }
    /// The notes whose answers are read aloud, and the voice that reads them.
    package static func voice(_ model: LibraryModel) -> (notes: Set<String>, preferences: VoicePreferences) {
        (read("companion-voice-notes.json", model) ?? [], read("companion-voice.json", model) ?? VoicePreferences())
    }
    package static func save(_ preferences: CompanionPreferences, in model: LibraryModel) { write(preferences, "companion.json", model) }
    package static func save(_ voice: VoicePreferences, in model: LibraryModel) { write(voice, "companion-voice.json", model) }
    package static func save(voiceNotes: Set<String>, in model: LibraryModel) { write(voiceNotes, "companion-voice-notes.json", model) }
    package static func save(_ readers: [Reader], in model: LibraryModel) throws { try Reader.save(readers, at: readersFile(model)) }

    private static func readersFile(_ model: LibraryModel) -> URL { model.folder.appendingPathComponent(".mac/readers.json") }
    private static func read<T: Decodable>(_ name: String, _ model: LibraryModel) -> T? {
        model.readState(name).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    private static func write(_ value: some Encodable, _ name: String, _ model: LibraryModel) {
        if let data = try? JSONEncoder().encode(value) { model.writeState(name, data) }
    }
}

/// The models the provider offers and what it says about sign-in.
@MainActor package final class CompanionModelCatalog {
    package private(set) var models: [ProviderModel] = []
    package private(set) var state = "Not checked"
    /// Counts refreshes: only the latest one's answer is kept.
    private var generation = 0

    package init() {}

    /// Another library: nothing has been asked, and an answer still on its way is dropped.
    package func reset() { generation += 1; models = []; state = "Not checked" }
    /// Another provider: the old one's list no longer applies.
    package func clear() { models = [] }

    /// Asks the provider. `changed` follows every change of `models` or `state`; `offered` gets a new list before `changed` does.
    /// An answer is dropped once a newer refresh or a reset has run, or `current` says the library is another one.
    package func refresh(_ provider: any CompanionProvider, current: @escaping @MainActor () -> Bool,
                         offered: @escaping @MainActor ([ProviderModel]) -> Void, changed: @escaping @MainActor () -> Void) {
        generation += 1
        let asked = generation
        state = "Checking connection…"
        changed()
        Task {
            let signedIn = await provider.signInState()
            do {
                let list = try await provider.models()
                guard generation == asked, current() else { return }
                models = list
                offered(list)
                state = signedIn
                changed()
            } catch {
                guard generation == asked, current() else { return }
                state = signedIn + " · " + error.localizedDescription
                models = []
                changed()
            }
        }
    }
}

/// The form owns presentation and drafts; the controller keeps library/engine persistence.
@MainActor package protocol CompanionSettingsSource: AnyObject {
    var preferences: CompanionPreferences { get }
    var readers: [Reader] { get }
    var voicePreferences: VoicePreferences { get }
    var settingsModels: [ProviderModel] { get }
    var settingsProviderState: String { get }
    var settingsMeter: BudgetMeter { get }
    func refreshModels()
    func savePreferences(_ value: CompanionPreferences)
    func saveReaders(_ value: [Reader]) throws
    func saveVoice(_ value: VoicePreferences)
}
