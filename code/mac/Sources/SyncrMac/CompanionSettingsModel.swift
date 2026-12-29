import Foundation
import SyncrCompanion

package struct CompanionPreferences: Codable, Equatable {
    /// Your own agent answers in place of the models below.
    package var linkedAgent = false
    /// The Claude Code CLI's models are offered beside those of the providers connected to.
    package var claudeCode = false
    /// The model for each job: reading along (the gate), answering, and drawing, which is the answering one while empty.
    package var readingModel = ""
    package var askingModel = ""
    package var drawingModel = ""
    /// How hard each is told to think (`ProviderModel.levels`).
    package var readingEffort = "off"
    package var askingEffort = "low"
    package var drawingEffort = "low"
    package var tokenLimit = 100000
    package var requestLimit = 100
    /// No daily limit: the two above are kept for when this is switched off again.
    package var unlimited = false
    enum CodingKeys: String, CodingKey {
        case linkedAgent, claudeCode, readingModel, askingModel, drawingModel, readingEffort, askingEffort, drawingEffort, tokenLimit, requestLimit, unlimited
    }
    private enum OldKeys: String, CodingKey { case provider }
    package init() {}
    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys, _ usual: String) throws -> String { try c.decodeIfPresent(String.self, forKey: key) ?? usual }
        readingModel = try text(.readingModel, ""); askingModel = try text(.askingModel, ""); drawingModel = try text(.drawingModel, "")
        readingEffort = try text(.readingEffort, readingEffort); askingEffort = try text(.askingEffort, askingEffort); drawingEffort = try text(.drawingEffort, drawingEffort)
        linkedAgent = try c.decodeIfPresent(Bool.self, forKey: .linkedAgent) ?? false
        claudeCode = try c.decodeIfPresent(Bool.self, forKey: .claudeCode) ?? false
        // One provider used to be chosen for everything; only pi-ai's model names still mean something.
        if let old = try decoder.container(keyedBy: OldKeys.self).decodeIfPresent(String.self, forKey: .provider) {
            linkedAgent = old == "agent"
            if old != "pi-ai" { readingModel = ""; askingModel = ""; drawingModel = "" }
        }
        tokenLimit = try c.decodeIfPresent(Int.self, forKey: .tokenLimit) ?? tokenLimit
        requestLimit = try c.decodeIfPresent(Int.self, forKey: .requestLimit) ?? requestLimit
        unlimited = try c.decodeIfPresent(Bool.self, forKey: .unlimited) ?? false
        // Saved with both on, which can no longer be: Claude Code answers, and the models already picked stay.
        if claudeCode && linkedAgent {
            setClaudeCode(true, connected: Set([readingModel, askingModel, drawingModel].compactMap { $0.split(separator: "/").first.map(String.init) }))
        }
    }

    private var hasBothModels: Bool { !readingModel.isEmpty && !askingModel.isEmpty }
    /// There is something to ask: your own agent, or a model for reading along and one for answering.
    package var ready: Bool { linkedAgent || hasBothModels }
    package var models: ModelSettings {
        if linkedAgent { return ModelSettings(gate: "agent", answer: "agent") }
        return ModelSettings(gate: readingModel, answer: askingModel, ink: drawingModel.isEmpty ? nil : drawingModel,
                             gateEffort: readingEffort, answerEffort: askingEffort, inkEffort: drawingEffort)
    }
    package func makeProvider() -> any CompanionProvider {
        CompanionRouter(piAI: PiAIProvider(), claudeCode: claudeCode ? ClaudeCodeProvider() : nil)
    }

    /// Claude Code on or off, which is all it takes: on, it answers in place of a linked agent and does every job whose model is
    /// not from a provider in `connected`; off, its jobs are free for what else is connected.
    package mutating func setClaudeCode(_ on: Bool, connected: Set<String>) {
        claudeCode = on
        if on { linkedAgent = false }
        func works(_ id: String) -> Bool {
            id.hasPrefix(ClaudeCodeProvider.prefix) ? on : id.split(separator: "/").first.map { connected.contains(String($0)) } ?? false
        }
        let usual = on ? try? ModelSettings.defaults(from: ClaudeCodeProvider.offered) : nil
        if !works(readingModel) { readingModel = usual?.gate ?? "" }
        if !works(askingModel) { askingModel = usual?.answer ?? "" }
        if !works(drawingModel) { drawingModel = "" }
    }
    /// Your own agent on or off. Only one of it and Claude Code is ever on, so a switch that is on is what answers.
    package mutating func setLinkedAgent(_ on: Bool) {
        linkedAgent = on
        if on { claudeCode = false }
    }
    /// Fills an unchosen model from the list, and replaces a no-longer-offered reading model, which would fail with nobody asking.
    /// Returns whether changed.
    package mutating func chooseDefaults(from offered: [ProviderModel]) -> Bool {
        let gone = !offered.contains { $0.id == readingModel }
        guard !hasBothModels || gone, let defaults = try? ModelSettings.defaults(from: offered) else { return false }
        let before = self
        if gone { readingModel = defaults.gate }
        if askingModel.isEmpty { askingModel = defaults.answer }
        return self != before
    }

    /// What a save changed, which decides how much of the running companion is thrown away.
    package struct Change: Equatable, Sendable {
        package let provider, models: Bool
        package init(from old: CompanionPreferences, to new: CompanionPreferences) {
            provider = new.linkedAgent != old.linkedAgent || new.claudeCode != old.claudeCode
            models = new.models != old.models
        }
    }
}

/// The day's limit as answers, which is how Settings says it; the exact numbers are on the page behind the row.
package struct DailyAnswers: Equatable {
    package let limit: Int, used: Int
    /// What one answer is taken to cost until today has shown it. A guess.
    static let guessedTokens = 2_500

    package init(tokenLimit: Int, requestLimit: Int, meter: BudgetMeter) {
        let metered = meter.requests - meter.unmeteredRequests
        // shortcut: today's requests only, with the cheap reads averaged in; a kept history per answer when the figure is off.
        let cost = metered > 0 && meter.tokens > 0 ? max(1, meter.tokens / metered) : Self.guessedTokens
        let answers = Double(max(1, tokenLimit)) / Double(cost)
        limit = answers < 5 ? max(1, Int(answers.rounded())) : Int((answers / 5).rounded()) * 5
        let share = max(Double(meter.tokens) / Double(max(1, tokenLimit)), Double(meter.unmeteredRequests) / Double(max(1, requestLimit)))
        used = Int((Double(limit) * share).rounded())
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
        meter.unlimited = preferences.unlimited
        let readers = (try? Reader.load(at: readersFile(model))) ?? Reader.starters
        return (preferences, meter, readers)
    }
    package static func save(_ preferences: CompanionPreferences, in model: LibraryModel) { write(preferences, "companion.json", model) }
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
    package static let checking = "Checking…"
    package private(set) var models: [ProviderModel] = []
    package private(set) var state = ""
    /// Counts refreshes: only the latest one's answer is kept.
    private var generation = 0

    package init() {}

    /// Another library: nothing has been asked, and an answer still on its way is dropped.
    package func reset() { generation += 1; models = []; state = "" }
    /// Another provider: the old one's list no longer applies.
    package func clear() { models = [] }

    /// Asks the provider. `changed` follows every `models`/`state` change; `offered` runs first. Answers are dropped after a
    /// newer refresh, reset, or `current` false.
    package func refresh(_ provider: any CompanionProvider, current: @escaping @MainActor () -> Bool,
                         offered: @escaping @MainActor ([ProviderModel]) -> Void, changed: @escaping @MainActor () -> Void) {
        generation += 1
        let asked = generation
        state = Self.checking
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
                // Signed out, the next step is the whole story.
                state = signedIn.hasPrefix("Signed in") ? signedIn + ". " + error.localizedDescription : signedIn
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
    var settingsModels: [ProviderModel] { get }
    var settingsProviderState: String { get }
    /// Where the linked agent's socket is, for the setup lines.
    var settingsAgentSocket: String { get }
    var settingsMeter: BudgetMeter { get }
    func refreshModels()
    func savePreferences(_ value: CompanionPreferences)
    func saveReaders(_ value: [Reader]) throws
}

package extension CompanionSettingsSource { var settingsAgentSocket: String { "" } }
