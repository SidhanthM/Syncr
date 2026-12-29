import AppKit
import Foundation
import SyncrCompanion
import SyncrCore
import SyncrMacKit
import SyncrCheckKit

@MainActor private final class SettingsTestDocument: TextDocument {
    var text = "# A heading\nA quiet paragraph."
    var writable = true
    var writes = 0
    var onAdopt: ((String) -> Bool)?
    func replace(with text: String) { writes += 1; self.text = text }
    func flush() { writes += 1 }
    func history(redo: Bool) { writes += 1 }
}

@MainActor func settingsChecks() throws {
    for width: CGFloat in [1000, 3000, 5000] {
        let left = CompanionMarginLayout.centeredLeft(columnLeft: 100, columnRight: 1500, visibleWidth: width)
        try check(abs((800 - left) - width / 2) < 0.001, "Text stays centered at every viewport width")
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("syncr-settings-checks-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let url = root.appendingPathComponent("prefs.json")
    let preferences = AppPreferences(url: url)
    try check(preferences.values == AppPreferenceValues(), "missing preferences use safe defaults")
    try check(preferences.values.naturalScroll, "natural canvas scrolling is the default")
    try check(AppPreferences.scrollMultiplier(natural: true, systemInverted: true) == -1 &&
              AppPreferences.scrollMultiplier(natural: true, systemInverted: false) == 1 &&
              AppPreferences.scrollMultiplier(natural: false, systemInverted: true) == 1 &&
              AppPreferences.scrollMultiplier(natural: false, systemInverted: false) == -1,
              "canvas scrolling direction is independent of the Mac system setting")
    let viewport = Viewport(left: 500, top: 500, zoom: 2)
    let pixels = CGSize(width: 960, height: 600)
    let visible = viewport.visibleSize(pixels)
    for natural in [false, true] {
        for systemInverted in [false, true] {
            // The same physical gesture arrives with opposite OS deltas depending
            // on the system setting. Natural mode must move content with it on BOTH axes.
            let raw: Float = systemInverted ? 12 : -12
            let factor = AppPreferences.scrollMultiplier(natural: natural, systemInverted: systemInverted)
            let offset = viewport.scrollOffset(x: raw * factor, y: raw * factor, viewSize: pixels)
            let contentMotion = -offset * SIMD2(Float(pixels.width), Float(pixels.height)) / visible
            let expected: Float = natural ? 12 : -12
            try check(abs(contentMotion.x - expected) < 0.001 && abs(contentMotion.y - expected) < 0.001,
                      "horizontal and vertical scrolling follow the same preference for both system directions")
        }
    }
    let horizontal = viewport.scrollOffset(x: 12, y: 0, viewSize: pixels)
    let vertical = viewport.scrollOffset(x: 0, y: 12, viewSize: pixels)
    try check(horizontal.x > 0 && horizontal.y == 0 && vertical.x == 0 && vertical.y > 0,
              "single-axis scrolling does not move the other axis")
    let zoomed = Viewport(left: 500, top: 500, zoom: 4).scrollOffset(x: 12, y: 0, viewSize: pixels)
    try check(abs(zoomed.x - horizontal.x / 2) < 0.001, "scroll distance scales with zoom without changing direction")
    // Through the backing-pixel viewport: a 12-point gesture moves text and ink 12 points at 1× and 2×.
    for backingScale in [Float(1), Float(2)] {
        let drawable = CGSize(width: pixels.width * CGFloat(backingScale), height: pixels.height * CGFloat(backingScale))
        let visible = viewport.visibleSize(drawable)
        let travelled = horizontal.x * Float(drawable.width) / visible.x / backingScale
        try check(abs(travelled - 12) < 0.001, "scroll tracks logical points independently of display backing scale")
    }
    try check(!fm.fileExists(atPath: url.path), "reading defaults does not write preferences")
    try preferences.update {
        $0.appearance = .dark; $0.reduceMotion = true; $0.textSize = .large
        $0.lineSpacing = .relaxed; $0.spellCheck = false; $0.restoreSession = false; $0.naturalScroll = false
    }
    try check(AppPreferences(url: url).values == preferences.values, "all preferences survive restart")
    try check(preferences.reducedMotion, "explicit reduce motion is always respected")

    try Data(#"{"version":1,"values":{"appearance":"cosmic","textSize":999,"lineSpacing":"wild","spellCheck":"wrong"}}"#.utf8).write(to: url)
    try check(AppPreferences(url: url).values == AppPreferenceValues(), "unknown values and missing fields fall back safely")
    try Data("not json".utf8).write(to: url)
    let corrupt = AppPreferences(url: url)
    try check(corrupt.loadWarning != nil && corrupt.values == AppPreferenceValues(), "corrupt preferences show warning, not crash")
    let futureData = Data(#"{"version":99,"values":{}}"#.utf8)
    try futureData.write(to: url)
    let future = AppPreferences(url: url)
    try expectError({ try future.update { $0.appearance = .light } }, "newer preference version refuses downgrade write")
    try check(try Data(contentsOf: url) == futureData, "future-version file preserved")

    let blocker = root.appendingPathComponent("blocker")
    try Data([0]).write(to: blocker)
    let blocked = AppPreferences(url: blocker.appendingPathComponent("prefs.json"))
    try expectError({ try blocked.update { $0.spellCheck = false } }, "failed atomic write surfaces an error")
    try check(blocked.values.spellCheck, "failed write does not change effective preferences")

    try check(Set(SettingsCatalog.items.map(\.id)).count == SettingsCatalog.items.count, "setting IDs are unique")
    for category in SettingsCategory.allCases {
        try check(SettingsCatalog.items.contains { $0.category == category }, "every category has searchable settings")
    }
    var groups: [String] = []
    for item in SettingsCatalog.items { let name = "\(item.category) \(item.id.group)"; if groups.last != name { groups.append(name) } }
    try check(Set(groups).count == groups.count, "the rows of a group are next to each other: \(groups)")
    try check(SettingsCatalog.results("dark theme").contains { $0.id == .darkTheme } && !SettingsCatalog.results("dark theme").contains { $0.id == .textSize }, "multiword theme aliases")
    try check(SettingsCatalog.results("FONT size").map(\.id) == [.textSize], "case-insensitive font alias")
    try check(SettingsCatalog.results("natural scroll").map(\.id) == [.naturalScroll], "canvas scroll option is searchable")
    try check(SettingsCatalog.results("daily tokens").map(\.id) == [.limits], "nested companion settings are discoverable")
    try check(SettingsCatalog.results("keychain").map(\.id) == [.apiKeys, .subscriptions], "keychain finds the keys and the sign-ins")
    try check(SettingsCatalog.results("\n \t").count == SettingsCatalog.items.count, "whitespace query shows all settings")
    try check(SettingsCatalog.results("nonexistent-giraffe").isEmpty, "unknown query is empty")
    try check(SettingsCatalog.matches("resume café", in: "Résumé CAFÉ"), "search folds diacritics")
    for (old, id) in [("restore session", SettingItem.ID.restoreSession), ("trackpad permission", .trackpadAccess), ("readable line length", .readableLineLength),
                      ("ink in margins", .inkInMargins), ("show library in finder", .libraryFolder), ("import markdown", .importNote), ("hotkeys", .hotkeys), ("drawing model", .drawingModel), ("answering model", .model), ("gate model", .readingModel),
                      ("unmetered", .limits), ("general", .restoreSession)] {
        try check(SettingsCatalog.results(old).contains { $0.id == id }, "the old words “\(old)” still find it")
    }
    var jobs = CompanionPreferences()
    jobs.askingModel = "a"; jobs.readingModel = "r"
    try check(jobs.models == ModelSettings(gate: "r", answer: "a", ink: "a"), "with no drawing model, the answering one draws")
    let undrawn = jobs
    jobs.drawingModel = "d"
    try check(jobs.models.ink == "d" && CompanionPreferences.Change(from: undrawn, to: jobs).models, "its own drawing model, and a change of it is one")
    try check(try JSONDecoder().decode(CompanionPreferences.self, from: JSONEncoder().encode(jobs)) == jobs, "the three models are kept")
    jobs.askingEffort = "high"
    try check(jobs.models.answerEffort == "high" && jobs.models.inkEffort == "low" && jobs.models.gateEffort == "off" && CompanionPreferences.Change(from: undrawn, to: jobs).models, "how hard each thinks is its own")
    jobs.claudeCode = true
    try check(CompanionPreferences.Change(from: undrawn, to: jobs).provider && jobs.askingModel == "a", "Claude Code on: the same models, asked through another route")
    jobs.linkedAgent = true
    try check(jobs.models.answer == "agent" && jobs.ready && !CompanionPreferences().ready, "your own agent needs no model")
    var switched = CompanionPreferences(); switched.linkedAgent = true
    switched.setClaudeCode(true, connected: [])
    try check(!switched.linkedAgent && switched.ready && switched.models == ModelSettings(gate: "claude-code/haiku", answer: "claude-code/sonnet"), "Claude Code on is all it takes, with no agent to link: \(switched)")
    switched.askingModel = "xai/grok"; switched.setClaudeCode(false, connected: ["xai"])
    try check(switched.askingModel == "xai/grok" && switched.readingModel.isEmpty, "off frees its own jobs only")
    switched.setClaudeCode(true, connected: ["xai"])
    try check(switched.askingModel == "xai/grok" && switched.readingModel == "claude-code/haiku", "on leaves a model that works alone")
    func saved(_ json: String) throws -> CompanionPreferences { try JSONDecoder().decode(CompanionPreferences.self, from: Data(json.utf8)) }
    let both = try saved(#"{"linkedAgent":true,"claudeCode":true,"askingModel":"","drawingModel":"","readingModel":""}"#)
    try check(!both.linkedAgent && both.claudeCode && both.ready && both.models.answer == "claude-code/sonnet", "saved with both on: Claude Code answers, and no agent is waited for")
    var own = both; own.setLinkedAgent(true)
    try check(own.linkedAgent && !own.claudeCode, "your own agent on switches Claude Code off")
    let codex = try saved(#"{"provider":"codex","readingModel":"gpt-6-luna","askingModel":"gpt-6.1-sol","tokenLimit":5}"#)
    try check(!codex.linkedAgent && codex.askingModel.isEmpty && codex.readingModel.isEmpty && codex.tokenLimit == 5, "an old provider's model names go, the limits stay")
    let plan = try saved(#"{"provider":"pi-ai","askingModel":"xai/grok"}"#), agent = try saved(#"{"provider":"agent","askingModel":"agent"}"#)
    try check(plan.askingModel == "xai/grok" && agent.linkedAgent && agent.askingModel.isEmpty, "pi-ai's names and your own agent are kept")
    let day = BudgetMeter.dayKey()
    var meter = BudgetMeter(day: day, tokenLimit: 1000, requestLimit: 10)
    meter.record(Usage(input: 499, output: 0), day: day)
    try check(CompanionController.budgetLine(meter).isEmpty, "the status bar says nothing under half of the limit")
    meter.record(Usage(input: 121, output: 0), day: day)
    try check(CompanionController.budgetLine(meter) == "Syncr has used 62% of today’s limit", "and says the share from half on")
    var unmetered = BudgetMeter(day: day, tokenLimit: 1000, requestLimit: 10)
    for _ in 0..<5 { unmetered.record(Usage(input: 0, output: 0, reported: false), day: day) }
    try check(CompanionController.budgetLine(unmetered) == "Syncr has used 50% of today’s limit", "requests count when tokens are not reported")

    // The limit as Settings says it: answers at 2,500 tokens until today has shown what one costs.
    let fresh = DailyAnswers(tokenLimit: 100_000, requestLimit: 100, meter: BudgetMeter(day: day))
    try check(fresh.limit == 40 && fresh.used == 0, "no history: about 40 answers (\(fresh.limit))")
    var spent = BudgetMeter(day: day)
    for _ in 0..<6 { spent.record(Usage(input: 2_500, output: 0), day: day) }
    let after = DailyAnswers(tokenLimit: 100_000, requestLimit: 100, meter: spent)
    try check(after.limit == 40 && after.used == 6, "today's answers set the cost (\(after.used) of \(after.limit))")
    var dear = BudgetMeter(day: day)
    dear.record(Usage(input: 20_000, output: 0), day: day)
    try check(DailyAnswers(tokenLimit: 100_000, requestLimit: 100, meter: dear).limit == 5, "a dear answer, fewer of them")

    // What a note made here begins with is the chosen answering.
    let was = AppPreferences.shared.values
    if ProcessInfo.processInfo.environment["SYNCR_MAC_SETTINGS_FOLDER"] != nil {
        defer { try? AppPreferences.shared.update { $0 = was } }
        let library = LibraryModel(folder: root.appendingPathComponent("library"))
        for choice in AppPreferenceValues.NewNoteAnswers.allCases {
            try AppPreferences.shared.update { $0.newNoteAnswers = choice }
            let id = try library.createNote(title: "Answers \(choice.title)", notebook: nil)
            guard let note = try library.library?.openNote(noteId: id) else { throw CheckFailure(description: "no library") }
            let mode = CompanionStore.settings(try note.snapshot()).mode
            try note.closeNote()
            try check(mode == choice.mode, "a new note answers as chosen: \(choice.title), not \(mode)")
        }
    }

    let states: [BluetoothInk.State?] = [nil, .idle, .waiting, .connected, .notAllowed, .radioOff, .unavailable]
    try check(states.filter { LinkController.path($0) == "Wi-Fi and Bluetooth" } == [.connected], "only a phone that is there by Bluetooth counts as Bluetooth")
    try check(states.allSatisfy { LinkController.path($0, only: true) == "Bluetooth only" }, "a phone with no Wi-Fi link is on Bluetooth only")
    try check(Set(states.map(LinkController.bluetoothText)).count == states.count, "each Bluetooth state says something of its own")
    let refused = ConnectionState(enabled: true, link: "", bluetooth: .notAllowed, trackpadAllowed: false)
    let fine = ConnectionState(enabled: true, link: "", bluetooth: .connected, trackpadAllowed: true)
    try check(refused.blocked(.bluetoothInk) && refused.blocked(.trackpadAccess) && !fine.blocked(.bluetoothInk) && !fine.blocked(.trackpadAccess),
              "System Settings is offered only where macOS is what blocks")
    let paired = ConnectionState(enabled: true, link: "", bluetooth: nil, trackpadAllowed: true, wifi: true, phone: "Galaxy S23")
    let off = ConnectionState(enabled: false, link: "Off", bluetooth: nil, trackpadAllowed: true)
    try check(paired.status == "Connected" && !paired.needsPairing && refused.needsPairing && off.status == "Off" && !off.needsPairing,
              "the phone's row says where it stands, and offers to pair only when there is none to name")
    try check(SettingsCatalog.results("bluetooth").contains { $0.id == .bluetoothInk } && SettingsCatalog.results("accessibility pointer").map(\.id) == [.trackpadAccess],
              "the connection settings are searchable")

    // Never mutate the user's settings when checks run without an isolated folder.
    if ProcessInfo.processInfo.environment["SYNCR_MAC_SETTINGS_FOLDER"] != nil {
        let shared = AppPreferences.shared
        let before = shared.values
        defer { try? shared.update { $0 = before } }
        try shared.update { $0 = AppPreferenceValues() }
        defer { NSApp.appearance = nil }
        try shared.update { $0.appearance = .light }; shared.applyAppearance()
        try check(NSApp.appearance?.name == .aqua, "Light overrides system appearance")
        try shared.update { $0.appearance = .dark }; shared.applyAppearance()
        try check(NSApp.appearance?.name == .darkAqua, "Dark overrides system appearance")
        try shared.update { $0.appearance = .system }; shared.applyAppearance()
        try check(NSApp.appearance == nil, "System clears the application override")
        let document = SettingsTestDocument(), editor = DocumentEditor()
        editor.show(document: document, title: "Unchanged", width: 1600)
        let selection = NSRange(location: 4, length: 3)
        editor.textView.setSelectedRange(selection)
        let original = document.text
        try shared.update { $0.textSize = .large; $0.lineSpacing = .relaxed; $0.spellCheck = false }
        let font = editor.textView.textStorage?.attribute(.font, at: editor.textView.string.utf16.count - 2, effectiveRange: nil) as? NSFont
        try check(abs((font?.pointSize ?? 0) - 55.2) < 0.001, "open editor receives text-size change immediately")
        let paragraph = editor.textView.textStorage?.attribute(.paragraphStyle, at: editor.textView.string.utf16.count - 2, effectiveRange: nil) as? NSParagraphStyle
        try check(abs((paragraph?.lineSpacing ?? 0) - 33.12) < 0.001, "open editor receives line-spacing change")
        try check(!editor.textView.isContinuousSpellCheckingEnabled, "spellcheck change applied")
        try check(editor.textView.selectedRange() == selection, "preference change preserves selection")
        try check(document.text == original && document.writes == 0, "presentation changes do not write note content or operations")
    }
    print("Settings checks: OK (persistence, fallback, failed writes, search, two-axis natural scrolling, live editor presentation)")
}

/// `SheetButton.main` is Return's button: one has it, the safe one where delete is final.
@MainActor func returnKeyChecks() throws {
    for (destructive, keeps, expected) in [(false, false, "OK"), (true, false, "OK"), (true, true, "Keep it")] {
        guard let view = SheetDialog.debugSurface(title: "Delete?", detail: nil, field: nil, ok: "OK", destructive: destructive, keeps: keeps) else {
            throw CheckFailure(description: "no dialog")
        }
        var queue = [view], main: [String] = []
        while let next = queue.popLast() {
            queue += next.subviews
            if let button = next as? NSButton, button.keyEquivalent == "\r" { main.append(button.title) }
        }
        try check(main == [expected], "Return is on \(expected) alone, not \(main)")
    }
    print("Return key: OK (the filled button, and the safe one where a delete is final)")
}
