import AppKit
import SyncrCompanion
import SyncrCore
import SyncrMacKit

@MainActor private final class SettingsCompanionSource: CompanionSettingsSource {
    var preferences = CompanionPreferences()
    var readers = Reader.starters
    var settingsModels: [ProviderModel] = []
    var settingsProviderState = "Signed in · recorded, no network"
    var settingsAgentSocket = "/tmp/syncr-check/agent.sock"
    var settingsMeter = BudgetMeter(day: BudgetMeter.dayKey())
    var refreshes = 0, preferenceSaves = 0, readerSaves = 0
    var failReaders = false
    func refreshModels() { refreshes += 1 }
    func savePreferences(_ value: CompanionPreferences) {
        let changed = CompanionPreferences.Change(from: preferences, to: value).provider
        preferences = value; preferenceSaves += 1
        if changed { settingsModels = []; refreshModels() }
    }
    func saveReaders(_ value: [Reader]) throws {
        if failReaders { throw CocoaError(.fileWriteNoPermission) }
        try Reader.validate(value); readers = value; readerSaves += 1
    }
}

/// The rows of the open list under `picker`'s window or form.
@MainActor func pickerRows(_ picker: NSView) -> [NSView] {
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
    var root = picker
    while let up = root.superview { root = up }
    return descendants(root).filter { $0.accessibilityRole() == .menuItem }
}
/// Opens the picker and presses the row of `id`, as VoiceOver and a click do.
@MainActor func choose(_ picker: SettingsPicker, _ id: String) throws {
    guard picker.accessibilityPerformPress(), let index = picker.items.firstIndex(where: { $0.id == id }) else {
        throw CheckFailure(description: "\(picker.accessibilityLabel() ?? "picker") cannot choose \(id)")
    }
    let rows = pickerRows(picker)
    try check(rows.count == picker.items.count && rows[index].accessibilityLabel() == picker.items[index].title, "the list shows every item")
    _ = rows[index].accessibilityPerformPress()
    try check(pickerRows(picker).isEmpty && picker.selectedID == id, "a pick closes the list")
}
@MainActor func keyPress(_ code: UInt16, _ characters: String = "", shift: Bool = false, in window: NSWindow) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? .shift : [], timestamp: ProcessInfo.processInfo.systemUptime,
                     windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                     isARepeat: false, keyCode: code)!
}

@MainActor func inlineCompanionSettingsChecks() throws {
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
    func find<T: NSView>(_ type: T.Type, _ label: String, in root: NSView) throws -> T {
        guard let view = descendants(root).compactMap({ $0 as? T }).first(where: { $0.accessibilityLabel() == label }) else {
            throw NSError(domain: "InlineSettings", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing control: \(label)"])
        }
        return view
    }
    func button(_ title: String, in root: NSView) throws -> NSButton {
        guard let view = descendants(root).compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else {
            throw NSError(domain: "InlineSettings", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing button: \(title)"])
        }
        return view
    }
    /// The button at the end of the row `title`, whatever it says now.
    func rowButton(_ title: String, in root: NSView) throws -> NSButton {
        guard let view = descendants(root).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityLabel()?.hasPrefix("\(title): ") == true }) else {
            throw NSError(domain: "InlineSettings", code: 5, userInfo: [NSLocalizedDescriptionKey: "No row button: \(title)"])
        }
        return view
    }
    func act(_ control: NSControl) throws {
        guard let action = control.action, control.sendAction(action, to: control.target) else {
            throw NSError(domain: "InlineSettings", code: 3, userInfo: [NSLocalizedDescriptionKey: "Control action failed"])
        }
    }
    let source = SettingsCompanionSource()
    source.preferences.readingModel = "saved-reading-model"
    source.preferences.askingModel = "saved-answer-model"
    // Fake sign-ins too: Settings must not reach the helper, the Keychain or the Claude Code on this Mac.
    let signIns = PiAISignInModel(accounts: FakeAccounts(), open: { _ in })
    let view = CompanionSettingsView(source: source, pi: signIns, claudeCode: { .ready("2.1.357") })
    let model = view.model
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-inline-settings-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let preferences = AppPreferences(url: root.appendingPathComponent("preferences.json"))
    let store = HotkeyStore(url: root.appendingPathComponent("hotkeys.json"))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 848), styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let content = NSView(); window.contentView = content
    defer { window.close() }
    // A field of the window the panel covers, as the note is.
    let behind = NSTextField(); content.addSubview(behind)
    let settings = SettingsWindow(store: store, preferences: preferences, host: window)
    var created = 0
    settings.companionContent = { created += 1; return view }
    func says(_ words: String) -> Bool { descendants(settings.overlay).contains { !$0.isHiddenOrHasHiddenAncestor && [words, words.uppercased()].contains(($0 as? NSTextField)?.stringValue) } }
    func has(_ label: String) -> Bool { descendants(settings.overlay).contains { !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityLabel() == label } }
    func layout() { content.layoutSubtreeIfNeeded() }
    let windowsBefore = NSApp.windows.count
    settings.show(page: .agent); layout()
    try check(settings.isShown && model.window === window && created == 1 && NSApp.windows.count <= windowsBefore, "Settings is a panel in the window, not another window")
    let panel = settings.overlay.panelFrame
    try check(settings.overlay.frame == content.bounds && panel.minX >= 40 && panel.minY >= 28 && abs(panel.width - 980) < 1
              && abs(panel.midX - content.bounds.midX) < 1 && abs(panel.midY - content.bounds.midY) < 1, "the cover fills the window and the panel sits centred with a margin (\(panel))")
    window.makeFirstResponder(behind)
    try spinMainLoop("focus held", timeout: 5) { (window.firstResponder as? NSView)?.isDescendant(of: settings.overlay) == true }
    for name in ["Providers", "Agent", "Phone", "Appearance", "Writing", "Shortcuts", "Library"] { _ = try find(NSButton.self, name, in: settings.overlay) }
    for name in ["Models", "Answers", "Daily limit", "Readers"] { try check(says(name), "the section holds the group \(name)") }
    try check(!says("Colour mode"), "and no other section's rows")
    try check(source.refreshes == 1, "opening asks the provider once")

    // The companion's rows say what is set, and change it in place.
    try check(model.selectedID == "saved-answer-model" && model.selectedTitle == "saved-answer-model" && !model.isEnabled, "a saved model is named while no list has come")
    try check(view.readingModel.selectedTitle == "saved-reading-model" && view.drawingModel.selectedTitle == "Same as Answering", "each job names its model")
    try check(try rowButton("Daily limit", in: settings.overlay).title == "About 40 answers" && says("0 used today. After 40 it asks first."), "the limit is said as answers")
    try check(try rowButton("Readers", in: settings.overlay).title == "\(Reader.starters.count) readers", "the readers are counted")
    let answers = try find(SettingsSegments.self, "In new notes, answer", in: settings.overlay)
    window.makeFirstResponder(answers)
    answers.keyDown(with: keyPress(124, in: window))
    try check(preferences.values.newNoteAnswers == .whenPaused, "new notes answer as chosen")
    answers.keyDown(with: keyPress(123, in: window))
    let unlimited = try find(SettingsSwitch.self, "Unlimited", in: settings.overlay)
    window.makeFirstResponder(unlimited)
    unlimited.performClick(nil); layout()
    try check(source.preferences.unlimited && source.preferences.tokenLimit == 100_000, "Unlimited keeps the numbers")
    let off = try rowButton("Daily limit", in: settings.overlay)
    try check(off.title == "No limit" && !off.isEnabled && says("0 used today"), "and there is no limit to open")
    try check((window.firstResponder as? NSView)?.accessibilityLabel() == "Unlimited", "the rows redrawn, the keys stay on the switch")
    try find(SettingsSwitch.self, "Unlimited", in: settings.overlay).performClick(nil); layout()
    try check(!source.preferences.unlimited, "and back")

    // With nothing connected, the section is its first step, or your own agent.
    view.update(models: [], state: "Not signed in"); layout()
    let connect = try button("Open Providers", in: settings.overlay)
    try check(says("Syncr needs a provider before it can answer") && connect.keyEquivalent == "\r" && model.window == nil && has("Your own agent"), "nothing connected: the way to connect, and Return takes it")
    connect.performClick(nil); layout()
    try check(settings.category == .providers && settings.opened == nil && ["Model API keys", "Subscriptions", "External CLI", "ChatGPT", "GitHub Copilot", "Grok", "Claude Code"].allSatisfy(says), "it opens Providers")
    let cli = try find(SettingsSwitch.self, "Claude Code", in: settings.overlay)
    cli.performClick(nil); layout()
    try check(source.preferences.claudeCode && source.preferences.askingModel == "claude-code/sonnet" && source.preferences.readingModel == "claude-code/haiku", "Claude Code is switched on and answers, with nothing else to set")
    try spinMainLoop("the version", timeout: 5) { says("Version 2.1.357") }
    try find(SettingsSwitch.self, "Claude Code", in: settings.overlay).performClick(nil); layout()
    source.preferences.askingModel = "saved-answer-model"; source.preferences.readingModel = "saved-reading-model"
    view.reloadPreferences(); view.update(models: [], state: "Signed in")
    settings.show(page: .agent); layout()
    try check(model.window === window && !says("Syncr needs a provider before it can answer"), "connected: the models are there")

    // Fake catalogs only: never inspect real sign-in state, secrets, or provider models.
    let catalog = [ProviderModel(id: "small", name: "Small"), ProviderModel(id: "medium", name: "Medium"), ProviderModel(id: "large", name: "Large", levels: ["low", "medium", "high"])]
    source.settingsModels = Array(catalog.prefix(2))
    view.update(models: source.settingsModels, state: source.settingsProviderState); layout()
    try choose(model, "small")
    try check(source.preferences.askingModel == "small" && source.preferences.readingModel == "saved-reading-model", "Answering changes the model that answers")
    try choose(view.drawingModel, "medium"); try choose(view.readingModel, "small")
    try check(source.preferences.drawingModel == "medium" && source.preferences.readingModel == "small", "and each job has its own")
    try choose(view.drawingModel, "")
    try check(source.preferences.models.ink == "small", "Same as Answering follows it")
    source.preferences.readingModel = "saved-reading-model"
    // How hard each job thinks: only the levels its model has.
    view.update(models: catalog, state: source.settingsProviderState)
    try check(!view.effort.isEnabled, "a model with no levels has nothing to choose")
    try choose(model, "large")
    try check(view.effort.isEnabled && view.effort.items.map(\.title) == ["Low", "Medium", "High"] && view.effort.selectedID == "low" && view.drawingEffort.isEnabled, "its levels, and drawing follows the answering model's")
    try choose(view.effort, "high")
    try check(source.preferences.askingEffort == "high" && source.preferences.drawingEffort == "low", "each job thinks as hard as told")
    try choose(model, "small")
    source.settingsModels = Array(catalog.prefix(2)); view.update(models: source.settingsModels, state: source.settingsProviderState)

    // The search shows the rows that match, from every section.
    let search = try find(NSSearchField.self, "Search all settings", in: settings.overlay)
    search.stringValue = "inference"; try act(search); layout()
    try check(model.window === window && !says("Daily limit") && !says("Colour mode"), "the search keeps the rows that match")
    search.stringValue = "keychain"; try act(search); layout()
    try check(says("ChatGPT") && model.window == nil, "and reaches the sign-ins")
    search.stringValue = "nonexistent-giraffe"; try act(search); layout()
    try check(says("No settings found"), "nothing found is said")
    search.stringValue = ""; try act(search); layout()
    try check(settings.category == .agent && model.window === window, "emptied, the section is back")
    search.stringValue = "dark"; try act(search); layout()
    settings.close(); settings.show(); layout()
    try check(search.stringValue.isEmpty && says("Models"), "a search is not kept")

    // The keyboard: a picker opens with Space, arrows and typing move in its list, Return picks, Escape closes only the list.
    source.settingsModels = catalog
    view.update(models: source.settingsModels, state: source.settingsProviderState)
    settings.show(page: .agent); layout()
    @MainActor func send(_ code: UInt16, _ characters: String = "") {
        // An arrow comes with its function key's character, which is what a text field goes by.
        let characters = code == 125 ? "\u{F701}" : characters
        (window.firstResponder as? NSView)?.keyDown(with: keyPress(code, characters, in: window)) }
    window.makeFirstResponder(model)
    try check(window.firstResponder === model, "a picker takes the keyboard")
    send(49, " ")
    try check(pickerRows(model).count == 3 && (window.firstResponder as? NSView)?.isDescendant(of: settings.overlay) == true, "Space opens the list inside Settings")
    /// The open list's box, and its field, in window points.
    @MainActor func placed(_ picker: SettingsPicker) throws -> (list: NSRect, field: NSRect) {
        guard let box = pickerRows(picker).first?.enclosingScrollView?.superview else { throw CheckFailure(description: "no list") }
        return (box.convert(box.bounds, to: nil), picker.convert(picker.bounds, to: nil))
    }
    func against(_ at: (list: NSRect, field: NSRect)) -> Bool {
        abs(at.list.maxX - at.field.maxX) < 1 && (abs(at.list.maxY - (at.field.minY - 4)) < 1 || abs(at.list.minY - (at.field.maxY + 4)) < 1)
            && content.bounds.contains(at.list)
    }
    let under = try placed(model)
    try check(against(under) && under.list.maxY < under.field.minY, "the list opens under its row, ending where the words do (\(under))")
    send(125); send(36, "\r")
    try check(source.preferences.askingModel == "medium" && pickerRows(model).isEmpty && window.firstResponder === model,
              "arrows and Return pick, save and give the picker the focus back (\(source.preferences.askingModel))")
    send(36, "\r")
    let words = try find(NSSearchField.self, "Search models…", in: settings.overlay)
    (window.firstResponder as? NSTextView)?.insertText("lar", replacementRange: NSRange(location: 0, length: 0))
    try check(words.stringValue == "lar" && pickerRows(model).map { $0.accessibilityLabel() } == ["Large"], "typing keeps the models that match")
    send(36, "\r")
    try check(source.preferences.askingModel == "large" && window.firstResponder === model, "and Return picks the first (\(source.preferences.askingModel))")
    send(49, " ")
    try check(settings.handleKey(keyPress(53, "\u{1b}", in: window)) && pickerRows(model).isEmpty && settings.isShown, "Escape closes the open list only")
    try check(!settings.handleKey(keyPress(53, "\u{1b}", in: window)), "with no list, Escape is the window's, which closes Settings")
    send(49, " ")
    let cover = pickerRows(model).first.flatMap { row in sequence(first: row, next: \.superview).first { $0.superview === settings.overlay } }
    cover?.mouseDown(with: keyPress(0, in: window))
    try check(pickerRows(model).isEmpty && settings.isShown && source.preferences.askingModel == "large", "a click elsewhere closes the list only")
    send(49, " ")
    settings.open(.readers); layout()
    try check(pickerRows(model).isEmpty, "a page change closes the list")
    let twins = SettingsPicker(label: "Twins")
    twins.set([.init(id: "first", title: "Same"), .init(id: "second", title: "Same")], selected: "first")
    var picked = ""
    twins.onChange = { picked = $0 }
    settings.overlay.addSubview(twins)
    window.makeFirstResponder(twins); send(49, " "); send(125); send(36, "\r")
    try check(picked == "second" && twins.selectedID == "second", "two items with one title are told apart")
    twins.removeFromSuperview()
    // At the foot of the window a list has no room below: it opens upwards and stays inside.
    let foot = SettingsPicker(label: "Foot", plain: true)
    foot.set((1...8).map { .init(id: "\($0)", title: "Row \($0)") }, selected: "1")
    settings.overlay.addSubview(foot)
    NSLayoutConstraint.activate([foot.trailingAnchor.constraint(equalTo: settings.overlay.trailingAnchor, constant: -8),
                                 foot.bottomAnchor.constraint(equalTo: settings.overlay.bottomAnchor, constant: -8)])
    layout()
    _ = foot.accessibilityPerformPress()
    let over = try placed(foot)
    try check(against(over) && over.list.minY > over.field.maxY, "a list stays in the window (\(over))")
    _ = settings.handleKey(keyPress(53, "\u{1b}", in: window))
    foot.removeFromSuperview()

    // Readers: no Save, each field is kept as it is left.
    let name = try find(NSTextField.self, "Reader name staff-engineer", in: view)
    let instructions = try find(NSTextView.self, "Reader instructions staff-engineer", in: view)
    func type(_ text: String, into field: NSView) throws {
        window.makeFirstResponder(field)
        guard let editor = window.firstResponder as? NSTextView else { throw CheckFailure(description: "nothing to type into") }
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    }
    try type("My reader", into: name)
    view.update(models: catalog, state: source.settingsProviderState)
    try check(name.stringValue == "My reader" && source.readerSaves == 0, "a catalog that arrives leaves what is being typed")
    try type("Question the assumptions.", into: instructions)
    window.makeFirstResponder(nil)
    try check(source.readers[0].id == "staff-engineer" && source.readers[0].name == "My reader" && source.readers[0].description == "Question the assumptions.",
              "a field that is left is saved, under the reader's own ID")
    let saved = source.readerSaves
    try type(" ", into: name); window.makeFirstResponder(nil)
    try check(source.readerSaves == saved && says("Not saved. Give every reader a name, and make very long names or instructions shorter."), "empty reader names are rejected")
    source.failReaders = true
    try type("Unsaved draft", into: name); window.makeFirstResponder(nil)
    try check(source.readers[0].name == "My reader" && name.stringValue == "Unsaved draft", "failed reader write preserves existing data and draft")
    source.failReaders = false
    try button("Add reader", in: view).performClick(nil)
    try check(source.readers.count == Reader.starters.count + 1 && source.readers[0].name == "Unsaved draft", "a new reader is saved with the rest")
    try find(NSButton.self, "Remove reader \(source.readers.last!.id)", in: view).performClick(nil)
    try check(source.readers.count == Reader.starters.count && window.attachedSheet == nil, "reader removal saves at once, with no question for one not yet written")
    try button("Add reader", in: view).performClick(nil)
    let written = source.readers.last!.id
    try find(NSTextView.self, "Reader instructions \(written)", in: view).string = "Read for tone."
    for answer in ["Cancel", "Remove Reader"] {
        try find(NSButton.self, "Remove reader \(written)", in: view).performClick(nil)
        guard let sheet = window.attachedSheet?.contentView else { throw CheckFailure(description: "removing a reader with instructions asks first") }
        try check(source.readers.contains { $0.id == written }, "and nothing goes until it is answered")
        try find(NSButton.self, answer, in: sheet).performClick(nil)
        try spinMainLoop("the question goes", timeout: 5) { window.attachedSheet == nil }
        try check(source.readers.contains { $0.id == written } == (answer == "Cancel"), "\(answer) is obeyed")
    }
    // Leaving the page keeps the field that had the keys.
    try type("Kept on the way out", into: name)
    try find(NSButton.self, "Back", in: settings.overlay).performClick(nil); layout()
    try check(source.readers[0].name == "Kept on the way out" && settings.opened == nil, "Back keeps what was typed")

    // Your own agent: no models to choose, only the state and the setup to copy.
    try find(SettingsSwitch.self, "Your own agent", in: settings.overlay).performClick(nil); layout()
    try check(source.preferences.linkedAgent && model.window == nil && !says("Models"), "your own agent answers, so there are no Models")
    try rowButton("Your own agent", in: settings.overlay).performClick(nil); layout()
    for command in ["/plugin marketplace add SidhanthM/syncr-plugin", "/plugin install syncr@syncr", "/syncr:link", "/usr/bin/nc -U \"/tmp/syncr-check/agent.sock\""] {
        try check(!(try find(NSButton.self, "Copy \(command)", in: view)).isHiddenOrHasHiddenAncestor, "the setup line \(command) can be copied")
    }
    settings.open(nil); layout()
    try find(SettingsSwitch.self, "Your own agent", in: settings.overlay).performClick(nil); layout()
    view.update(models: [ProviderModel(id: "large", name: "Large", levels: ["low", "high"])], state: "Signed in"); layout()
    try check(!source.preferences.linkedAgent && model.window === window, "off brings the Models back")
    try rowButton("Daily limit", in: settings.overlay).performClick(nil); layout()
    let tokens = try find(NSTextField.self, "Daily token limit", in: view)
    let requests = try find(NSTextField.self, "Daily request limit", in: view)
    tokens.stringValue = "not a number"; try act(tokens)
    try check(source.preferences.tokenLimit == 100_000, "invalid limit does not silently overwrite saved values")
    tokens.stringValue = "42000"; requests.stringValue = "75"; try act(tokens)
    try check(source.preferences.tokenLimit == 42000 && source.preferences.requestLimit == 75, "valid limits save inline")
    settings.open(nil); layout()
    try check(try rowButton("Daily limit", in: settings.overlay).title == "About 15 answers", "the row follows the numbers")
    // Segments save, switches toggle with Space, Tab reaches every kind of control.
    defer { NSApp.appearance = nil }
    settings.show(page: .appearance); layout()
    let mode = try find(SettingsSegments.self, "Colour mode", in: settings.overlay)
    window.makeFirstResponder(mode); send(124)
    try check(preferences.values.appearance == .light && mode.selected == 1
              && AppPreferences(url: root.appendingPathComponent("preferences.json")).values.appearance == .light, "segments save the preference")
    send(123)
    try check(preferences.values.appearance == .system, "and back")
    let still = try find(SettingsSwitch.self, "Reduce motion", in: settings.overlay)
    window.makeFirstResponder(still); send(49, " ")
    try check(preferences.values.reduceMotion && still.state == .on, "Space toggles a switch")
    send(49, " ")
    try check(!preferences.values.reduceMotion, "and back")
    @MainActor func tabbed(_ presses: Int, shift: Bool = false) -> [NSResponder] {
        (0..<presses).compactMap { _ in
            _ = settings.handleKey(keyPress(48, "\t", shift: shift, in: window))
            let first = window.firstResponder
            return (first as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSResponder : nil } ?? first
        }
    }
    for (section, wanted) in [(SettingsCategory.providers, ["Add a provider", "Connect Grok", "Claude Code"]), (.agent, ["Search all settings", "Agent", "Library", "Close Settings", "Answering", "Answering thinking", "Drawing", "Reading along", "In new notes, answer", "Your own agent", "Unlimited", "Your own agent: ", "Daily limit: ", "Readers: "]),
                              (.connection, ["Phone link"]), (.appearance, ["Colour mode", "Reduce motion", "Light theme: ", "Dark theme: "]),
                              (.editor, ["Text size", "Keep lines short"]), (.library, ["Open the last note at start", "Import notes", "Library folder: "])] {
        settings.show(page: section); layout()
        let labels = tabbed(30).compactMap { ($0 as? NSView)?.accessibilityLabel() }
        for name in wanted { try check(labels.contains { name.hasSuffix(": ") ? $0.hasPrefix(name) : $0 == name }, "Tab reaches \(name): \(labels)") }
    }
    // A button on a page behind a row is pressed with Space.
    settings.open(.readers); layout()
    let form = tabbed(30).compactMap { ($0 as? NSView)?.accessibilityLabel() }
    for wanted in ["Back", "Close Settings", "Reader name staff-engineer", "Reader instructions staff-engineer", "Remove reader staff-engineer", "Add reader"] {
        try check(form.contains(wanted), "Tab reaches \(wanted): \(form)")
    }
    let readers = source.readers.count
    window.makeFirstResponder(try button("Add reader", in: view))
    _ = settings.handleKey(keyPress(49, " ", in: window))
    try check(source.readers.count == readers + 1, "Space presses a button")

    settings.show(page: .hotkeys); layout()
    try check(settings.opened == .hotkeys && settings.category == .hotkeys && !has("Back"), "Shortcuts is its page")
    let total = HotkeyStore.commands.count * 3 + 20
    let walked = tabbed(total).compactMap { ($0 as? NSView)?.accessibilityLabel() }
    try check(walked.filter { $0.hasPrefix("Usual shortcut for") || $0.hasPrefix("Remove the shortcut for") }.count > 0 && walked.contains("Restore all")
              && walked.contains("Which commands"), "Tab walks the hotkey page's controls")
    let lastTitle = HotkeyStore.commands.map(\.title).max { $0.localizedStandardCompare($1) == .orderedAscending }!
    let hotkeySearch = try find(NSSearchField.self, "Search shortcuts", in: settings.overlay)
    window.makeFirstResponder(hotkeySearch)
    let keys = tabbed(total).compactMap { $0 as? NSButton }.filter { $0.toolTip == "Click to change the shortcut" }
    try check(Set(keys.map(ObjectIdentifier.init)).count >= HotkeyStore.commands.count, "Tab reaches every command's keys, to \(lastTitle) (\(keys.count))")
    let back = tabbed(3, shift: true)
    try check(back.count == 3 && back.allSatisfy { ($0 as? NSView)?.isDescendant(of: settings.overlay) == true }, "Shift-Tab stays in Settings")

    // One header, at one place, on the page and on every page behind a row.
    var headers: [NSPoint] = []
    for page in [nil] + SettingsWindow.pages.sorted(by: { $0.rawValue < $1.rawValue }).map(Optional.some) {
        settings.open(page); layout()
        guard let title = descendants(settings.overlay).compactMap({ $0 as? NSTextField }).first(where: { !$0.isHiddenOrHasHiddenAncestor && $0.font?.pointSize == 13 && $0.stringValue == $0.stringValue.uppercased() && $0.stringValue.count > 3 }) else {
            throw CheckFailure(description: "no header on \(page?.rawValue ?? "the page")")
        }
        let frame = settings.overlay.convert(title.bounds, from: title)
        headers.append(NSPoint(x: frame.minX, y: frame.maxY))
    }
    try check(headers.allSatisfy { abs($0.x - headers[0].x) < 1 && abs($0.y - headers[0].y) < 1 }, "the same header on every page: \(headers)")
    settings.open(nil)
    settings.close()
    try check(!settings.isShown && settings.overlay.superview == nil && (content.hitTest(NSPoint(x: 5, y: 5)) === content || content.hitTest(NSPoint(x: 5, y: 5)) === behind),
              "closed at once; the picture fading out takes no clicks")

    // The Phone rows follow the link in place: a state that moves keeps the focus where it was.
    let none = ConnectionState(enabled: true, link: "Waiting for your phone on this Wi-Fi", bluetooth: .idle, trackpadAllowed: true)
    let waiting = ConnectionState(enabled: true, link: "Waiting for your phone on this Wi-Fi", bluetooth: .notAllowed, trackpadAllowed: false, phone: "Galaxy S23")
    let joined = ConnectionState(enabled: true, link: "Galaxy S23 is connected · Wi-Fi and Bluetooth", bluetooth: .connected, trackpadAllowed: true, wifi: true, bluetoothLive: true, phone: "Galaxy S23")
    settings.showConnection(none)
    settings.show(page: .connection); layout()
    try check(says("No phone yet") && has("Pair a phone") && !has("Bluetooth"), "with no phone paired, the group is the offer to pair")
    settings.showConnection(waiting); layout()
    let radio = try find(SettingsSwitch.self, "Bluetooth", in: content)
    let unblock = try find(NSButton.self, "Open System Settings for Bluetooth", in: content)
    try check(says("Galaxy S23") && has("Galaxy S23: Not connected") && !says("No phone yet"), "a paired phone is named, with what it is doing")
    try check(radio.state == .on && !unblock.isHiddenOrHasHiddenAncestor && says(LinkController.bluetoothText(.notAllowed)), "blocked by macOS: still on, with the way to System Settings")
    let pointer = try find(NSButton.self, "Open System Settings for Let your phone move the pointer", in: content)
    try check(!pointer.isHiddenOrHasHiddenAncestor && !says("Allowed in macOS"), "and the pointer asks for its permission")
    window.makeFirstResponder(radio)
    settings.showConnection(joined); layout()
    try check(unblock.isHiddenOrHasHiddenAncestor && window.firstResponder === radio && has("Galaxy S23: Connected"), "connected: said at once, the button gone, the focus kept")
    try check(pointer.isHiddenOrHasHiddenAncestor && says("Allowed in macOS"), "once macOS allows it, the row says so")
    try rowButton("Galaxy S23", in: settings.overlay).performClick(nil); layout()
    @MainActor func badges() -> [String] { descendants(content).compactMap { $0.accessibilityLabel() }.filter { $0.hasPrefix("Wi-Fi:") || $0.hasPrefix("Bluetooth:") } }
    try check(settings.opened == .phone && says(joined.link) && badges() == ["Wi-Fi: connected", "Bluetooth: connected"], "behind the phone's row, each radio that reaches it is lit \(badges())")
    settings.showConnection(waiting)
    try check(badges() == ["Wi-Fi: not connected", "Bluetooth: not connected"], "no link: both radios struck through \(badges())")
    settings.close(); settings.showConnection(nil)

    // A stored page that is no longer one opens the first section.
    try preferences.update { $0.settingsPage = "general" }
    let fresh = SettingsWindow(store: store, preferences: preferences, host: window)
    fresh.show()
    try check(fresh.opened == nil && fresh.category == .providers, "a stored page that is gone opens the first section")
    fresh.close()

    if let folder = ProcessInfo.processInfo.environment["SYNCR_SETTINGS_PREVIEW_FOLDER"] {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        // Pictures of where things come to rest, not of them on the way.
        let system = AppPreferences.shared.systemReducedMotion
        AppPreferences.shared.systemReducedMotion = { true }
        defer { AppPreferences.shared.systemReducedMotion = system }
        @MainActor func picture(_ name: String, of target: NSView? = nil) throws {
            layout(); window.displayIfNeeded()
            let target = target ?? content
            guard let bitmap = target.bitmapImageRepForCachingDisplay(in: target.bounds) else { throw CheckFailure(description: "no bitmap") }
            target.cacheDisplay(in: target.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
        }
        /// The whole of the one page, past what the window shows.
        @MainActor func whole(_ name: String) throws {
            guard let page = descendants(settings.overlay).compactMap({ $0 as? NSScrollView }).first(where: { !$0.isHiddenOrHasHiddenAncestor })?.documentView as? ThemedView else { return }
            page.fill = Theme.panel
            try picture(name, of: page)
            page.fill = nil
        }
        content.wantsLayer = true
        // The app names the library's folder; without one the row would be a bare arrow.
        settings.libraryFolder = { URL(fileURLWithPath: "/Users/someone/Documents") }
        source.preferences.tokenLimit = 100_000; source.preferences.requestLimit = 100; source.preferences.claudeCode = true
        source.preferences.askingModel = "claude-code/opus"; source.preferences.readingModel = "openai-codex/gpt-6-luna"
        let catalog = [ProviderModel(id: "openai-codex/gpt-6-luna", name: "GPT-6 Luna (OpenAI Codex)", levels: ["off", "low", "medium"]), ProviderModel(id: "openai-codex/gpt-6.1-sol", name: "GPT-6.1 Sol (OpenAI Codex)", levels: ["low", "medium", "high"])]
            + ["Opus", "Sonnet", "Haiku", "Fable"].map { ProviderModel(id: "claude-code/" + $0.lowercased(), name: "Claude \($0) (Claude Code)", levels: ["low", "medium", "high", "xhigh", "max"]) }
        signIns.refresh()
        view.reloadFromSource()
        view.update(models: catalog, state: "Signed in")
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            settings.showConnection(joined)
            settings.show(page: .agent); window.makeFirstResponder(nil)
            for section in SettingsCategory.allCases {
                settings.show(page: section); window.makeFirstResponder(nil)
                try picture("settings-\(section.rawValue)-\(name)")
            }
            settings.show(page: .agent); try whole("settings-whole-\(name)")
            source.preferences.unlimited = true; settings.open(nil); window.makeFirstResponder(nil)
            try picture("settings-unlimited-\(name)")
            source.preferences.unlimited = false
            settings.showConnection(none); view.update(models: [], state: "Not signed in"); window.makeFirstResponder(nil)
            try whole("settings-first-\(name)")
            view.update(models: catalog, state: "Signed in"); settings.showConnection(waiting); window.makeFirstResponder(nil)
            try whole("settings-blocked-\(name)")
            settings.showConnection(joined)
            for page in SettingsWindow.pages.sorted(by: { $0.rawValue < $1.rawValue }) {
                settings.open(page); window.makeFirstResponder(nil)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                try picture("page-\(page.rawValue)-\(name)")
            }
            settings.show(page: .agent); window.makeFirstResponder(model)
            _ = model.accessibilityPerformPress()
            try picture("settings-model-list-\(name)")
            _ = settings.handleKey(keyPress(53, "\u{1b}", in: window))
            let search = try find(NSSearchField.self, "Search all settings", in: settings.overlay)
            search.stringValue = "note"; try act(search); layout()
            try picture("settings-find-\(name)")
            settings.close()
        }
        // The editor of a theme of one's own (which leaves copies behind, so it comes last).
        window.appearance = NSAppearance(named: .aqua)
        settings.show(); settings.open(.lightTheme); layout()
        try check(descendants(content).contains { $0 is ThemeGrid }, "a theme row opens its grid")
        let themes = ThemeStore(preferences: preferences)
        try find(NSButton.self, "Edit the light theme, \(themes.chosen(dark: false).name)", in: content).performClick(nil)
        layout(); window.makeFirstResponder(nil)
        try picture("page-theme-editor-light")
        settings.close()
        NSApp.appearance = nil
        try preferences.update { $0 = AppPreferenceValues() }
        let presets = Dictionary(uniqueKeysWithValues: presetThemes().map { ($0.id, $0) })
        Theme.use(dark: themePalette(theme: presets["syncr-dark"]!), light: themePalette(theme: presets["syncr-light"]!))
        window.appearance = nil
    }
    view.reloadFromSource()
    settings.show(page: .agent); layout()
    settings.open(.readers); layout()
    source.readers = [Reader(id: "only-reader", name: "Only reader", description: "New library instructions")]
    view.reloadFromSource()
    let onlyReader = try find(NSTextField.self, "Reader name only-reader", in: view)
    let removeOnly = try find(NSButton.self, "Remove reader only-reader", in: view)
    try check(onlyReader.stringValue == "Only reader" && !removeOnly.isEnabled,
              "library reload discards old drafts and prevents removing the last reader")
    @MainActor func click(_ at: NSPoint) {
        let event = NSEvent.mouseEvent(with: .leftMouseDown, location: settings.overlay.convert(at, to: nil), modifierFlags: [], timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        settings.overlay.mouseDown(with: event)
    }
    click(NSPoint(x: settings.overlay.panelFrame.midX, y: settings.overlay.panelFrame.midY))
    try check(settings.isShown, "a click on the panel keeps it")
    click(NSPoint(x: 5, y: 5))
    try check(!settings.isShown && view.window == nil, "a click on the dimmed window closes it")
    settings.show(page: .library)
    try find(NSButton.self, "Close Settings", in: content).performClick(nil)
    try check(!settings.isShown, "and so does the close button")

    // Reopened where it was left.
    func scroller(_ root: NSView) throws -> NSScrollView {
        guard let found = descendants(root).compactMap({ $0 as? NSScrollView }).first(where: { !$0.isHiddenOrHasHiddenAncestor && $0.documentView != nil }) else {
            throw NSError(domain: "InlineSettings", code: 4, userInfo: [NSLocalizedDescriptionKey: "No page scroller"])
        }
        return found
    }
    window.setContentSize(NSSize(width: 900, height: 420))
    settings.show(page: .agent); layout()
    let page = try scroller(settings.overlay)
    page.contentView.scroll(to: NSPoint(x: 0, y: 90)); page.reflectScrolledClipView(page.contentView)
    settings.show(page: .editor); layout()
    try check(page.contentView.bounds.minY < 1 && settings.category == .editor, "a named section opens at its top")
    settings.show(page: .agent); layout()
    page.contentView.scroll(to: NSPoint(x: 0, y: 90)); page.reflectScrolledClipView(page.contentView)
    settings.close(); settings.show(); layout()
    try check(settings.opened == nil && settings.category == .agent && abs(page.contentView.bounds.minY - 90) < 1,
              "with no section named: the one left, scrolled as it was (\(page.contentView.bounds.minY))")
    settings.show(page: .library); settings.close()
    let library = SettingsWindow(store: store, preferences: AppPreferences(url: root.appendingPathComponent("preferences.json")), host: window)
    library.show(); try check(library.category == .library && library.opened == nil, "the section open last is kept across launches"); library.close()
    settings.show()
    settings.open(.readers); settings.close()
    try check(AppPreferences(url: root.appendingPathComponent("preferences.json")).values.settingsPage == "readers", "the page open last is kept across launches")
    let relaunched = SettingsWindow(store: store, preferences: AppPreferences(url: root.appendingPathComponent("preferences.json")), host: window)
    relaunched.companionContent = { view }
    relaunched.show()
    try check(relaunched.opened == .readers, "and the next launch opens there")
    relaunched.close()
    print("Inline Companion settings: OK (sections, groups, sign-in and phone first steps, search, a model for each job, pickers, keys, readers kept on leaving, phone rows)")
}
