import AppKit
import SyncrCompanion
import SyncrCore
import SyncrMacKit

@MainActor private final class SettingsCompanionSource: CompanionSettingsSource {
    var preferences = CompanionPreferences()
    var readers = Reader.starters
    var voicePreferences = VoicePreferences()
    var settingsModels: [ProviderModel] = []
    var settingsProviderState = "Recorded account · no network"
    var settingsAgentSocket = "/tmp/syncr-check/agent.sock"
    var settingsMeter = BudgetMeter(day: BudgetMeter.dayKey())
    var refreshes = 0, preferenceSaves = 0, readerSaves = 0, voiceSaves = 0
    var failReaders = false
    func refreshModels() { refreshes += 1 }
    func savePreferences(_ value: CompanionPreferences) {
        let changed = preferences.provider != value.provider
        preferences = value; preferenceSaves += 1
        if changed { preferences.readingModel = ""; preferences.askingModel = ""; settingsModels = []; refreshModels() }
    }
    func saveReaders(_ value: [Reader]) throws {
        if failReaders { throw CocoaError(.fileWriteNoPermission) }
        try Reader.validate(value); readers = value; readerSaves += 1
    }
    func saveVoice(_ value: VoicePreferences) { voicePreferences = value; voiceSaves += 1 }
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
    func act(_ control: NSControl) throws {
        guard let action = control.action, control.sendAction(action, to: control.target) else {
            throw NSError(domain: "InlineSettings", code: 3, userInfo: [NSLocalizedDescriptionKey: "Control action failed"])
        }
    }
    let source = SettingsCompanionSource()
    source.preferences.readingModel = "saved-reading-model"
    source.preferences.askingModel = "saved-answer-model"
    // Fake sign-ins too: choosing pi-ai must not reach the helper or the Keychain.
    let signIns = PiAISignInModel(accounts: FakeAccounts(), open: { _ in })
    let view = CompanionSettingsView(source: source, pi: signIns)
    view.present(sections: [.provider, .models, .limits, .voice, .readers])
    try check(source.refreshes == 1 && view.window == nil, "inline form refreshes once without creating its own window")
    let reading = try find(SettingsPicker.self, "Reading along model", in: view)
    let asking = try find(SettingsPicker.self, "Answering model", in: view)
    func says(_ words: String) -> Bool { descendants(view).contains { !$0.isHiddenOrHasHiddenAncestor && ($0 as? NSTextField)?.stringValue == words } }
    try check(reading.isHiddenOrHasHiddenAncestor && says("Sign in to choose the models."), "no models yet: one line and no pickers")
    try check(reading.selectedID == "saved-reading-model" && reading.selectedTitle == "saved-reading-model · not offered now",
              "unavailable saved model keeps its underlying ID")
    let chatGPT = try find(NSButton.self, "Sign in with ChatGPT…", in: view)
    view.update(models: [], state: "Signed in")
    try check(chatGPT.isHiddenOrHasHiddenAncestor && says("No models yet. Press Refresh."), "signed in: nothing left to sign in to")
    view.update(models: [], state: "Not signed in")
    try check(!chatGPT.isHiddenOrHasHiddenAncestor, "signed out: the button is back")

    // Fake catalogs only: never inspect real sign-in state, secrets, or provider models.
    source.settingsModels = [ProviderModel(id: "small", name: "Small"), ProviderModel(id: "large", name: "Large")]
    view.update(models: source.settingsModels, state: source.settingsProviderState)
    try choose(reading, "small"); try choose(asking, "large")
    try check(source.preferences.readingModel == "small" && source.preferences.askingModel == "large", "model changes save immediately")
    let key = try find(NSSecureTextField.self, "API key", in: view)
    key.stringValue = "unsaved-key-placeholder"
    let provider = try find(SettingsPicker.self, "Who answers", in: view)
    try choose(provider, "openai")
    try check(source.preferences.provider == "openai" && source.preferences.readingModel.isEmpty && source.preferences.askingModel.isEmpty, "provider change clears old model choices")
    try check(key.stringValue.isEmpty && !key.isHiddenOrHasHiddenAncestor, "switching provider clears any unsaved key and reveals secure input")
    view.update(models: [], state: "Signed in with your API key")
    try check(key.isHiddenOrHasHiddenAncestor && !(try button("Remove key", in: view)).isHiddenOrHasHiddenAncestor, "a saved key: only Remove key")
    view.update(models: [], state: "Not signed in. Paste your OpenAI API key.")
    try check(!key.isHiddenOrHasHiddenAncestor && (try button("Remove key", in: view)).isHiddenOrHasHiddenAncestor, "no key: the field to paste it in")
    try choose(provider, "pi-ai")
    try check(source.preferences.provider == "pi-ai" && key.isHiddenOrHasHiddenAncestor, "pi-ai signs in with its own controls, so no key field")
    let old = try JSONDecoder().decode(CompanionPreferences.self, from: Data(#"{"provider":"antigravity","readingModel":"a","askingModel":"b","tokenLimit":5}"#.utf8))
    try check(old.provider == "codex" && old.makeProvider() is CodexProvider && old.readingModel.isEmpty && old.askingModel.isEmpty && old.tokenLimit == 5,
              "a saved Antigravity route opens on the default, forgets its models and keeps the other settings")
    // Your own agent: no key, no sign-in and no models to choose, only the line, the state and the setup to copy.
    try choose(provider, "agent")
    try check(source.preferences.provider == "agent" && key.isHiddenOrHasHiddenAncestor && reading.isHiddenOrHasHiddenAncestor, "your own agent has no key and no models")
    for command in ["/plugin marketplace add SidhanthM/syncr-plugin", "/plugin install syncr@syncr", "/syncr:link", "/usr/bin/nc -U \"/tmp/syncr-check/agent.sock\""] {
        try check(!(try find(NSButton.self, "Copy \(command)", in: view)).isHiddenOrHasHiddenAncestor, "the setup line \(command) can be copied")
    }
    try choose(provider, "codex")
    view.update(models: [ProviderModel(id: "small", name: "Small")], state: "Signed in")
    try check(key.isHiddenOrHasHiddenAncestor && !reading.isHiddenOrHasHiddenAncestor, "Codex hides API key fields, and brings the models back")

    let tokens = try find(NSTextField.self, "Daily token limit", in: view)
    let requests = try find(NSTextField.self, "Daily request limit", in: view)
    tokens.stringValue = "not a number"; try act(tokens)
    try check(source.preferences.tokenLimit == 100_000, "invalid limit does not silently overwrite saved values")
    tokens.stringValue = "42000"; requests.stringValue = "75"; try act(tokens)
    try check(source.preferences.tokenLimit == 42000 && source.preferences.requestLimit == 75, "valid limits save inline")
    let speed = try find(NSSlider.self, "Speech speed", in: view)
    speed.floatValue = 0.4; try act(speed)
    try check(source.voiceSaves == 1 && abs(source.voicePreferences.rate - 0.4) < 0.001, "voice controls save inline")

    let name = try find(NSTextField.self, "Reader name staff-engineer", in: view)
    let instructions = try find(NSTextView.self, "Reader instructions staff-engineer", in: view)
    name.stringValue = "My reader"; instructions.string = "Question the assumptions."
    view.update(models: [], state: "Models unavailable")
    try check(name.stringValue == "My reader" && instructions.string == "Question the assumptions.", "async catalog updates preserve reader drafts")
    try button("Save readers", in: view).performClick(nil)
    try check(source.readers[0].id == "staff-engineer" && source.readers[0].name == "My reader", "structured reader edits keep stable IDs")
    let saved = source.readerSaves
    name.stringValue = " "; try button("Save readers", in: view).performClick(nil)
    try check(source.readerSaves == saved, "empty reader names are rejected")
    name.stringValue = "Unsaved draft"; source.failReaders = true
    try button("Save readers", in: view).performClick(nil)
    try check(source.readers[0].name == "My reader" && name.stringValue == "Unsaved draft", "failed reader write preserves existing data and draft")
    source.failReaders = false
    try button("Add reader", in: view).performClick(nil)
    try button("Save readers", in: view).performClick(nil)
    try check(source.readers.count == Reader.starters.count + 1, "reader creation works without JSON")
    let last = source.readers.last!.id
    try find(NSButton.self, "Remove reader \(last)", in: view).performClick(nil)
    try button("Save readers", in: view).performClick(nil)
    try check(source.readers.count == Reader.starters.count, "reader removal saves inline")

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
    let windowsBefore = NSApp.windows.count
    settings.show(page: .companion)
    content.layoutSubtreeIfNeeded()
    try check(settings.isShown && view.window === window && created == 1 && NSApp.windows.count <= windowsBefore, "Settings and its Companion page are a panel in the window, not another window")
    let panel = settings.overlay.panelFrame
    try check(settings.overlay.frame == content.bounds && panel.minX >= 40 && panel.minY >= 28 && panel.width > 900
              && abs(panel.midX - content.bounds.midX) < 1 && abs(panel.midY - content.bounds.midY) < 1, "the cover fills the window and the panel sits centred with a margin (\(panel))")
    window.makeFirstResponder(behind)
    try spinMainLoop("focus held", timeout: 5) { (window.firstResponder as? NSView)?.isDescendant(of: settings.overlay) == true || window.firstResponder === settings.overlay }
    try check(!descendants(content).compactMap { $0 as? NSButton }.contains { $0.title.contains("Configure") }, "no Configure launchers remain")
    let search = try find(NSSearchField.self, "Search all settings", in: content)
    search.stringValue = "voice"; try act(search)
    let voice = try find(SettingsPicker.self, "Voice", in: content)
    try check(!voice.isHiddenOrHasHiddenAncestor && provider.isHiddenOrHasHiddenAncestor, "global search shows matching inline sections, not another window")
    search.stringValue = "keychain"; try act(search)
    try check(!provider.isHiddenOrHasHiddenAncestor && voice.isHiddenOrHasHiddenAncestor, "provider search exposes the same inline form")
    settings.show(page: .library); settings.show(page: .companion)
    try check(created == 1 && name.stringValue == "Unsaved draft", "navigation reuses the form without resetting drafts")
    try check(source.refreshes == 5, "search and navigation do not repeatedly refresh provider catalogs")
    try check(SettingsCatalog.results("voice speed").map(\.id) == [.voice], "voice controls are searchable without credential values")

    // The keyboard: a picker opens with Space, arrows and typing move in its list, Return picks, Escape closes only the list.
    let catalog = [ProviderModel(id: "small", name: "Small"), ProviderModel(id: "medium", name: "Medium"), ProviderModel(id: "large", name: "Large")]
    source.settingsModels = catalog
    view.update(models: source.settingsModels, state: source.settingsProviderState)
    settings.show(page: .companion); content.layoutSubtreeIfNeeded()
    @MainActor func send(_ code: UInt16, _ characters: String = "") { (window.firstResponder as? NSView)?.keyDown(with: keyPress(code, characters, in: window)) }
    window.makeFirstResponder(reading)
    try check(window.firstResponder === reading, "a picker takes the keyboard")
    send(49, " ")
    try check(pickerRows(reading).count == 3 && (window.firstResponder as? NSView)?.isDescendant(of: settings.overlay) == true, "Space opens the list inside Settings")
    /// The open list's box, and its field, in window points.
    @MainActor func placed(_ picker: SettingsPicker) throws -> (list: NSRect, field: NSRect) {
        guard let box = pickerRows(picker).first?.enclosingScrollView?.superview else { throw CheckFailure(description: "no list") }
        return (box.convert(box.bounds, to: nil), picker.convert(picker.bounds, to: nil))
    }
    func against(_ at: (list: NSRect, field: NSRect)) -> Bool {
        abs(at.list.minX - at.field.minX) < 1 && (abs(at.list.maxY - (at.field.minY - 4)) < 1 || abs(at.list.minY - (at.field.maxY + 4)) < 1)
            && content.bounds.contains(at.list)
    }
    let under = try placed(reading)
    try check(against(under) && under.list.maxY < under.field.minY, "the list opens under its field (\(under))")
    send(125); send(36, "\r")
    try check(source.preferences.readingModel == "medium" && pickerRows(reading).isEmpty && window.firstResponder === reading,
              "arrows and Return pick, save and give the picker the focus back (\(source.preferences.readingModel))")
    send(36, "\r"); send(37, "l"); send(36, "\r")
    try check(source.preferences.readingModel == "large", "typing jumps to a row (\(source.preferences.readingModel))")
    send(49, " ")
    try check(settings.handleKey(keyPress(53, "\u{1b}", in: window)) && pickerRows(reading).isEmpty && settings.isShown, "Escape closes the open list only")
    try check(!settings.handleKey(keyPress(53, "\u{1b}", in: window)), "with no list, Escape is the window's, which closes Settings")
    send(49, " ")
    let cover = pickerRows(reading).first.flatMap { row in sequence(first: row, next: \.superview).first { $0.superview === settings.overlay } }
    cover?.mouseDown(with: keyPress(0, in: window))
    try check(pickerRows(reading).isEmpty && settings.isShown && source.preferences.readingModel == "large", "a click elsewhere closes the list only")
    send(49, " ")
    settings.show(page: .library)
    try check(pickerRows(reading).isEmpty, "a page change closes the list")
    let twins = SettingsPicker(label: "Twins")
    twins.set([.init(id: "first", title: "Same"), .init(id: "second", title: "Same")], selected: "first")
    var picked = ""
    twins.onChange = { picked = $0 }
    settings.overlay.addSubview(twins)
    window.makeFirstResponder(twins); send(49, " "); send(125); send(36, "\r")
    try check(picked == "second" && twins.selectedID == "second", "two items with one title are told apart")
    twins.removeFromSuperview()
    settings.show(page: .companion); content.layoutSubtreeIfNeeded()
    let speaking = try find(SettingsPicker.self, "Voice", in: view)
    _ = speaking.scrollToVisible(speaking.bounds); content.layoutSubtreeIfNeeded()
    if speaking.items.count > 3 {
        // Scrolled to the foot of the page, it has no room below.
        _ = speaking.accessibilityPerformPress()
        let over = try placed(speaking)
        try check(against(over) && over.list.minY > over.field.maxY, "with no room below, the list flips up (\(over))")
        _ = settings.handleKey(keyPress(53, "\u{1b}", in: window))
    }

    // Segments save, switches toggle with Space, Tab reaches every kind of control.
    defer { NSApp.appearance = nil }
    settings.show(page: .appearance); content.layoutSubtreeIfNeeded()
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
    let labels = tabbed(18).compactMap { ($0 as? NSView)?.accessibilityLabel() }
    for wanted in ["Search all settings", "Phone", "Library", "Close Settings", "Colour mode", "Reduce motion"] {
        try check(labels.contains(wanted), "Tab reaches \(wanted): \(labels)")
    }
    // The whole Companion form, and a button and a link pressed with Space.
    settings.show(page: .companion); content.layoutSubtreeIfNeeded()
    let form = tabbed(60).compactMap { ($0 as? NSView)?.accessibilityLabel() }
    for wanted in ["Who answers", "Refresh", "Sign in with ChatGPT…", "Reading along model", "Daily token limit", "Daily request limit",
                   "Voice", "Speech speed", "Reader name staff-engineer", "Reader instructions staff-engineer", "Remove reader staff-engineer",
                   "Add reader", "Save readers", "Phone"] {
        try check(form.contains(wanted), "Tab reaches \(wanted): \(form)")
    }
    let readers = descendants(view).filter { $0.accessibilityLabel()?.hasPrefix("Reader name ") == true }.count
    window.makeFirstResponder(try button("Add reader", in: view))
    _ = settings.handleKey(keyPress(49, " ", in: window))
    try check(descendants(view).filter { $0.accessibilityLabel()?.hasPrefix("Reader name ") == true }.count == readers + 1, "Space presses a link")
    let saves = source.readerSaves
    window.makeFirstResponder(try button("Save readers", in: view))
    _ = settings.handleKey(keyPress(49, " ", in: window))
    try check(source.readerSaves == saves + 1, "and a button")

    settings.show(page: .hotkeys); content.layoutSubtreeIfNeeded()
    let total = HotkeyStore.commands.count * 3 + 20
    let walked = tabbed(total).compactMap { ($0 as? NSView)?.accessibilityLabel() }
    try check(walked.filter { $0.hasPrefix("Usual shortcut for") || $0.hasPrefix("Remove the shortcut for") }.count > 0 && walked.contains("Restore all")
              && walked.contains("Changed"), "Tab walks the hotkey page's controls")
    let lastTitle = HotkeyStore.commands.map(\.title).max { $0.localizedStandardCompare($1) == .orderedAscending }!
    let hotkeySearch = try find(NSSearchField.self, "Search shortcuts", in: settings.overlay)
    window.makeFirstResponder(hotkeySearch)
    let keycaps = tabbed(total).compactMap { $0 as? NSButton }.filter { String(describing: type(of: $0)) == "BindingButton" }
    try check(Set(keycaps.map(ObjectIdentifier.init)).count >= HotkeyStore.commands.count, "Tab reaches every command's keycap, to \(lastTitle) (\(keycaps.count))")
    let back = tabbed(3, shift: true)
    try check(back.count == 3 && back.allSatisfy { ($0 as? NSView)?.isDescendant(of: settings.overlay) == true }, "Shift-Tab stays in Settings")

    // One header, at one place, on every page.
    var headers: [NSRect] = []
    for page in SettingsCategory.allCases {
        settings.show(page: page); content.layoutSubtreeIfNeeded()
        let title = descendants(settings.overlay).compactMap { $0 as? NSTextField }.first {
            !$0.isHiddenOrHasHiddenAncestor && $0.font?.pointSize == 28 && $0.stringValue == page.title
        }
        guard let title else { throw CheckFailure(description: "no header on \(page)") }
        let frame = settings.overlay.convert(title.bounds, from: title)
        headers.append(NSRect(x: frame.minX, y: frame.maxY, width: 0, height: frame.height))
    }
    try check(headers.allSatisfy { abs($0.minX - headers[0].minX) < 1 && abs($0.minY - headers[0].minY) < 1 && abs($0.height - headers[0].height) < 1 },
              "the same header on every page: \(headers)")
    settings.close()
    try check(!settings.isShown && settings.overlay.superview == nil && (content.hitTest(NSPoint(x: 5, y: 5)) === content || content.hitTest(NSPoint(x: 5, y: 5)) === behind),
              "closed at once; the picture fading out takes no clicks")

    // The Connection page follows the link in place: a state that moves keeps the focus where it was.
    let waiting = ConnectionState(enabled: true, link: "Galaxy S23 is connected · Wi-Fi only", bluetooth: .notAllowed, trackpadAllowed: false)
    let joined = ConnectionState(enabled: true, link: "Galaxy S23 is connected · Wi-Fi + Bluetooth", bluetooth: .connected, trackpadAllowed: true, wifi: true, bluetoothLive: true)
    settings.showConnection(waiting)
    settings.show(page: .connection); content.layoutSubtreeIfNeeded()
    let radio = try find(SettingsSwitch.self, "Bluetooth", in: content)
    let unblock = try find(NSButton.self, "Open System Settings for Bluetooth", in: content)
    let card = settings.overlay.panelFrame
    @MainActor func badges() -> [String] { descendants(content).compactMap { $0.accessibilityLabel() }.filter { $0.hasPrefix("Wi-Fi:") || $0.hasPrefix("Bluetooth:") } }
    try check(badges() == ["Wi-Fi: not connected", "Bluetooth: not connected"], "no phone: both radios struck through \(badges())")
    try check(radio.state == .on && !unblock.isHiddenOrHasHiddenAncestor, "blocked by macOS: still on, with the way to System Settings")
    try check(card.maxX - radio.convert(radio.bounds, to: settings.overlay).maxX < 60 && radio.frame.width == radio.intrinsicContentSize.width,
              "the switches keep their size at the right edge, as on every page")
    window.makeFirstResponder(radio)
    settings.showConnection(joined)
    try check(unblock.isHiddenOrHasHiddenAncestor && window.firstResponder === radio
              && descendants(content).contains { ($0 as? NSTextField)?.stringValue == joined.link }, "connected: said at once, the button gone, the focus kept")
    try check(badges() == ["Wi-Fi: connected", "Bluetooth: connected"], "each radio that reaches a phone is lit \(badges())")
    let pointer = try find(NSButton.self, "Open System Settings for Let your phone move the pointer", in: content)
    try check(pointer.isHiddenOrHasHiddenAncestor, "once macOS allows it, the permission row goes")
    settings.showConnection(waiting); content.layoutSubtreeIfNeeded()
    try check(!pointer.isHiddenOrHasHiddenAncestor && abs(card.maxX - pointer.convert(pointer.bounds, to: settings.overlay).maxX - (card.maxX - radio.convert(radio.bounds, to: settings.overlay).maxX)) < 1,
              "and comes back, as wide as the others")
    settings.showConnection(joined)
    let searching = try find(NSSearchField.self, "Search all settings", in: content)
    searching.stringValue = "accessibility pointer"; try act(searching)
    try check(descendants(content).contains { ($0 as? NSTextField)?.stringValue == "No settings found" }, "search does not offer a permission already given")
    settings.close(); settings.showConnection(nil)

    // Settings saved on a page that is gone open on the first one.
    try preferences.update { $0.settingsPage = "general" }
    settings.show()
    try check(try find(NSButton.self, "Phone", in: content).state == .on, "a stored General page opens Phone")
    settings.close()

    if let folder = ProcessInfo.processInfo.environment["SYNCR_SETTINGS_PREVIEW_FOLDER"] {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        // Pictures of where things come to rest, not of them on the way.
        let system = AppPreferences.shared.systemReducedMotion
        AppPreferences.shared.systemReducedMotion = { true }
        defer { AppPreferences.shared.systemReducedMotion = system }
        @MainActor func picture(_ name: String) throws {
            content.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { throw CheckFailure(description: "no bitmap") }
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
        }
        content.wantsLayer = true
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(NSSize(width: 1280, height: 848))
            for page in SettingsCategory.allCases {
                settings.show(page: page)
                window.makeFirstResponder(nil)
                try picture("\(page.rawValue)-\(name)")
            }
            settings.show(page: .connection)
            for (what, state) in [("blocked", waiting), ("connected", joined)] {
                settings.showConnection(state); try picture("connection-\(what)-\(name)")
            }
            settings.showConnection(nil)
            settings.show(page: .companion); content.layoutSubtreeIfNeeded()
            try choose(provider, "pi-ai")
            try spinMainLoop("the offered sign-ins", timeout: 5) { !signIns.choices.isEmpty }
            try picture("companion-pi-ai-\(name)")
            try choose(provider, "openai")
            window.makeFirstResponder(key); try picture("companion-key-focused-\(name)")
            try choose(provider, "codex")
            view.update(models: source.settingsModels.isEmpty ? catalog : source.settingsModels, state: source.settingsProviderState)
            try choose(reading, "medium")
            _ = reading.accessibilityPerformPress()
            try check(!pickerRows(reading).isEmpty, "the pictured list is open")
            try picture("companion-picker-open-\(name)")
            _ = settings.handleKey(keyPress(53, "\u{1b}", in: window))
            _ = voice.scrollToVisible(voice.bounds.insetBy(dx: 0, dy: -200))
            window.makeFirstResponder(speed)
            try picture("companion-voice-\(name)")
            _ = voice.accessibilityPerformPress()
            try picture("companion-voice-open-\(name)")
            _ = settings.handleKey(keyPress(53, "\u{1b}", in: window))
            let readerSave = try button("Save readers", in: view)
            _ = readerSave.scrollToVisible(readerSave.bounds)
            try picture("companion-readers-\(name)")
            settings.show(page: .appearance); content.layoutSubtreeIfNeeded()
            window.makeFirstResponder(try find(SettingsSegments.self, "Colour mode", in: settings.overlay))
            try picture("appearance-focused-\(name)")
            settings.close()
        }
        // Themes: the grids in three pairs, then the editor (which leaves copies behind, so it comes last).
        let themes = ThemeStore(preferences: preferences)
        let presets = Dictionary(uniqueKeysWithValues: presetThemes().map { ($0.id, $0) })
        @MainActor func appearancePage(_ id: String) throws {
            try themes.choose(presets[id]!)
            window.appearance = NSAppearance(named: presets[id]!.dark ? .darkAqua : .aqua)
            settings.show(page: .appearance); content.layoutSubtreeIfNeeded()
            window.makeFirstResponder(nil)
        }
        let pairs = ["syncr-dark", "syncr-light", "gruvbox-dark", "gruvbox-light", "catppuccin-mocha", "catppuccin-latte"]
        for id in pairs {
            try appearancePage(id)
            try picture("themes-grids-\(id)")
            settings.close()
        }
        for id in pairs.dropFirst() {
            try appearancePage(id)
            try find(NSButton.self, "Edit the \(presets[id]!.dark ? "dark" : "light") theme, \(presets[id]!.name)", in: content).performClick(nil)
            content.layoutSubtreeIfNeeded(); window.makeFirstResponder(nil)
            try picture("themes-editor-\(id)")
            // As it is while a colour is edited, in a narrow window, and at the end of the page.
            for colour in id == "gruvbox-dark" ? ["Accent", "Raised"] : id == "catppuccin-latte" ? ["Panels", "Buttons"] : [] {
                window.makeFirstResponder(try find(NSTextField.self, "\(colour) colour, hex code", in: content))
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                try picture("themes-editor-\(id)-\(colour.lowercased())")
            }
            if id == "gruvbox-dark" {
                window.setContentSize(NSSize(width: 820, height: 848)); content.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)); try picture("themes-editor-narrow")
                window.setContentSize(NSSize(width: 1280, height: 848)); content.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                let search = try find(NSSearchField.self, "Search all settings", in: content)
                window.makeFirstResponder(search); try picture("search-focused")
            }
            settings.close()
        }
        NSApp.appearance = nil
        try preferences.update { $0 = AppPreferenceValues() }
        Theme.use(dark: themePalette(theme: presets["syncr-dark"]!), light: themePalette(theme: presets["syncr-light"]!))
        window.appearance = nil
    }
    settings.show(page: .companion); content.layoutSubtreeIfNeeded()
    source.readers = [Reader(id: "only-reader", name: "Only reader", description: "New library instructions")]
    key.stringValue = "unsaved-key-placeholder"
    view.reloadFromSource()
    let onlyReader = try find(NSTextField.self, "Reader name only-reader", in: view)
    let removeOnly = try find(NSButton.self, "Remove reader only-reader", in: view)
    try check(onlyReader.stringValue == "Only reader" && key.stringValue.isEmpty && !removeOnly.isEnabled,
              "library reload discards old drafts, clears key input and prevents removing the last reader")
    @MainActor func click(_ at: NSPoint) {
        let event = NSEvent.mouseEvent(with: .leftMouseDown, location: settings.overlay.convert(at, to: nil), modifierFlags: [], timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        settings.overlay.mouseDown(with: event)
    }
    key.stringValue = "unsaved-key-placeholder"
    click(NSPoint(x: settings.overlay.panelFrame.midX, y: settings.overlay.panelFrame.midY))
    try check(settings.isShown, "a click on the panel keeps it")
    click(NSPoint(x: 5, y: 5))
    try check(!settings.isShown && view.window == nil, "a click on the dimmed window closes it")
    try check(key.stringValue.isEmpty, "closing Settings clears unsaved secure input")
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
    window.setContentSize(NSSize(width: 800, height: 420))
    settings.show(page: .editor)
    content.layoutSubtreeIfNeeded()
    let page = try scroller(settings.overlay)
    page.contentView.scroll(to: NSPoint(x: 0, y: 90)); page.reflectScrolledClipView(page.contentView)
    let query = try find(NSSearchField.self, "Search all settings", in: content)
    settings.close(); settings.show()
    content.layoutSubtreeIfNeeded()
    try check(try find(NSButton.self, "Writing", in: content).state == .on && abs(page.contentView.bounds.minY - 90) < 1 && query.stringValue.isEmpty,
              "with no page named: the last page, scrolled as it was left (\(page.contentView.bounds.minY)), search empty")
    settings.close(); settings.show(page: .editor)
    try check(page.contentView.bounds.minY < 1, "a named page opens at its top")
    query.stringValue = "voice"; try act(query)
    settings.close(); settings.show()
    try check(query.stringValue.isEmpty && (try find(NSButton.self, "Writing", in: content)).state == .on, "a search is not kept")
    settings.show(page: .hotkeys); settings.close()
    try check(AppPreferences(url: root.appendingPathComponent("preferences.json")).values.settingsPage == "hotkeys", "a named opening counts as the last page, kept across launches")
    let relaunched = SettingsWindow(store: store, preferences: AppPreferences(url: root.appendingPathComponent("preferences.json")), host: window)
    relaunched.show()
    try check(try find(NSButton.self, "Shortcuts", in: relaunched.overlay).state == .on, "and the next launch opens there")
    relaunched.close()
    print("Inline Companion settings: OK (panel in the window, models/provider, secure input, limits, voice, reader drafts/save/failure, search)")
}
