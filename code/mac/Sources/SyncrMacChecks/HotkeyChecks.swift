import AppKit
import SyncrMacKit

/// Cmd-Delete while typing deletes back to the start of the line. The menu's Delete Note has the same keys, and menus are asked first.
@MainActor func textKeyChecks() throws {
    let library = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-text-keys-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: library) }
    let model = LibraryModel(folder: library), workspace = Workspace(model: model)
    let controller = MainWindowController(model: model, workspace: workspace) { _ in NSMenu() }
    defer { controller.quit(); controller.window.close() }
    let id = try workspace.newNote(), text = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
    controller.window.contentView?.addSubview(text)
    text.string = "first line\nsecond line"
    text.setSelectedRange(NSRange(location: 17, length: 0))
    try check(controller.window.makeFirstResponder(text), "the text is being edited")
    guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: controller.window.windowNumber, context: nil,
                                       characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51) else { throw CheckFailure(description: "no key event") }
    try check(controller.take(key: event, in: controller.window), "the key goes no further")
    try check(text.string == "first line\n line", "the line is deleted up to the caret (\(text.string.debugDescription))")
    try check(workspace.active == id && model.notes.contains { $0.id == id }, "and the note is still there")
    // Delete Note has other keys: those are not the text's, and Cmd-Delete still is.
    try controller.hotkeys.set(KeyBinding("d", [.command, .shift]), for: .deleteNote)
    guard let own = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: controller.window.windowNumber, context: nil,
                                     characters: "D", charactersIgnoringModifiers: "D", isARepeat: false, keyCode: 2) else { throw CheckFailure(description: "no key event") }
    try check(!controller.take(key: own, in: controller.window), "the text does not swallow Delete Note's own keys")
    text.setSelectedRange(NSRange(location: 16, length: 0))
    try check(controller.take(key: event, in: controller.window) && text.string == "first line\n", "Cmd-Delete goes on deleting text (\(text.string.debugDescription))")
    try controller.hotkeys.reset(.deleteNote)
}

@MainActor func hotkeyChecks() throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-hotkeys-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let url = temp.appendingPathComponent("settings/hotkeys.json")
    let store = HotkeyStore(url: url)
    try check(store.loadWarning == nil, "missing hotkey file starts with defaults")
    try check(store.binding(for: .toggleSidebar) == KeyBinding("\\"), "left sidebar default")
    try check(store.binding(for: .settings) == KeyBinding(","), "settings default")
    try check(store.binding(for: .browseTags) == nil, "browse tags starts empty")
    try check(store.binding(for: .newNote) == KeyBinding("n"), "New Note keeps Cmd-N")
    try check(!HotkeyStore.commands.contains(where: \.isDebug), "debug commands excluded")
    var defaults: Set<KeyBinding> = []
    for command in HotkeyStore.commands {
        if let binding = store.binding(for: command) {
            try check(binding.validationError(for: command) == nil, "valid default for \(command.title)")
            try check(defaults.insert(binding).inserted, "unique defaults")
        }
    }
    let custom = KeyBinding("m", [.control, .shift])
    try check(custom.keycaps == ["Ctrl", "Shift", "M"], "individual modifier and key keycaps")
    var changes = 0
    store.onChange = { changes += 1 }
    try store.set(custom, for: .toggleSidebar)
    try check(changes == 1, "one notification after save")
    try check(store.binding(for: .toggleSidebar) == custom && store.isCustomized(.toggleSidebar), "custom binding effective")
    let reopened = HotkeyStore(url: url)
    try check(reopened.binding(for: .toggleSidebar) == custom, "binding survives restart")
    try check(reopened.loadWarning == nil, "valid settings reload")
    try expectError({ try store.set(custom, for: .newNote) }, "duplicate refused")
    try check(changes == 1 && store.binding(for: .newNote) == KeyBinding("n"), "conflict leaves existing bindings intact")
    try store.set(nil, for: .toggleSidebar)
    try check(store.binding(for: .toggleSidebar) == nil && store.isCustomized(.toggleSidebar), "cleared means disabled, not default")
    try check(HotkeyStore(url: url).binding(for: .toggleSidebar) == nil, "disabled survives restart")
    try store.reset(.toggleSidebar)
    try check(store.binding(for: .toggleSidebar) == KeyBinding("\\") && !store.isCustomized(.toggleSidebar), "per-command default restored")
    try store.set(nil, for: .toggleSidebar)
    try store.set(KeyBinding("\\"), for: .browseTags)
    try expectError({ try store.reset(.toggleSidebar) }, "reset must not steal another command's binding")
    try store.resetAll()
    try check(!store.isCustomized(.toggleSidebar) && !store.isCustomized(.browseTags), "restore all discards overrides atomically")
    for binding in [KeyBinding("a", []), KeyBinding("m", .shift), KeyBinding("\t", []), KeyBinding("\u{1b}", .control), KeyBinding("q"), KeyBinding("c"), KeyBinding("m"), KeyBinding(" "), KeyBinding("4", [.command, .shift])] {
        try check(binding.validationError != nil, "reserved/typing key rejected: \(binding.display)")
    }
    // The pad's tool commands (tablet-tools-v1 B.3): bare letters by default, accepted for these five only, rebindable, never in a menu.
    let tools: [(AppCommand, String)] = [(.toolPen, "p"), (.toolHighlighter, "h"), (.toolEraser, "e"), (.toolLasso, "l"), (.toolTyping, "t")]
    for (command, key) in tools {
        try check(store.binding(for: command) == KeyBinding(key, []) && command.padTool != nil, "\(command.title) defaults to bare \(key.uppercased())")
        try check(KeyBinding(key, []).validationError != nil && KeyBinding(key, []).validationError(for: command) == nil, "a bare \(key) is valid for \(command.title) only")
        try check(KeyBinding(key, []).validationError(for: .newNote) != nil, "a bare \(key) is refused for another command")
    }
    try check(KeyBinding("\r", []).validationError(for: .toolPen) != nil && KeyBinding("\u{1b}", []).validationError(for: .toolPen) != nil && KeyBinding(" ", []).validationError(for: .toolPen) != nil, "no bare Return, Escape or Space even for a tool")
    try store.set(KeyBinding("1", []), for: .toolPen)
    try check(HotkeyStore(url: url).binding(for: .toolPen) == KeyBinding("1", []), "a rebound tool key survives restart")
    try store.set(KeyBinding("p", .option), for: .toolPen)
    try check(HotkeyStore(url: url).binding(for: .toolPen)?.compact == "⌥P", "a tool rebound to a modified key")
    try expectError({ try store.set(KeyBinding("h", []), for: .toolEraser) }, "a tool key already taken is refused")
    try store.reset(.toolPen); try store.reset(.toolEraser)
    try check(store.binding(for: .toolPen) == KeyBinding("p", []), "tool key reset to its default")
    try check(KeyBinding("m", [.control, .shift, .capsLock, .function]) == custom, "irrelevant event flags ignored")
    try check(KeyBinding.defaultBinding(for: .zoomIn) == KeyBinding("=", [.command, .shift]), "zoom plus has explicit shift")
    try check(KeyBinding(KeyBinding.function(2), []).keycap == "F2", "function keys displayed")
    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .shift], timestamp: 0, windowNumber: 0, context: nil, characters: "M", charactersIgnoringModifiers: "M", isARepeat: false, keyCode: 46)!
    try check(KeyBinding(event: event) == custom, "record Ctrl Shift M")
    try store.set(custom, for: .toggleSidebar)
    try check(store.command(for: event) == .toggleSidebar, "recorded chord dispatches to assigned action")
    let old = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: "\\", charactersIgnoringModifiers: "\\", isARepeat: false, keyCode: 42)!
    try check(store.command(for: old) == nil, "old shortcut no longer dispatches")
    let shifted = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: 0, context: nil, characters: "}", charactersIgnoringModifiers: "}", isARepeat: false, keyCode: 30)!
    try check(store.command(for: shifted) == nil, "the retired tab shortcut does nothing")
    try check(store.binding(for: .goBack) == KeyBinding("[") && store.binding(for: .goForward) == KeyBinding("]"), "Back and Forward defaults")
    let plus = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: 0, context: nil, characters: "+", charactersIgnoringModifiers: "+", isARepeat: false, keyCode: 24)!
    try check(store.command(for: plus) == .zoomIn, "shifted plus event matches default")
    let obstacle = temp.appendingPathComponent("file")
    try Data().write(to: obstacle)
    let failing = HotkeyStore(url: obstacle.appendingPathComponent("hotkeys.json"))
    try expectError({ try failing.set(custom, for: .toggleSidebar) }, "failed save reported")
    try check(failing.binding(for: .toggleSidebar) == KeyBinding("\\"), "failed save keeps live defaults")
    try Data("not JSON".utf8).write(to: url)
    let corrupt = HotkeyStore(url: url)
    try check(corrupt.loadWarning != nil && corrupt.binding(for: .toggleSidebar) == KeyBinding("\\"), "corrupt settings recover with warning")
    let duplicates = HotkeyStore.File(overrides: [AppCommand.toggleSidebar.rawValue: [KeyBinding("n")]])
    try JSONEncoder().encode(duplicates).write(to: url)
    try check(HotkeyStore(url: url).loadWarning != nil, "hand-edited conflicting settings rejected")

    let retired = ["toggleBacklinks", "showRightSidebar", "hideRightSidebar", "showLeftSidebar", "hideLeftSidebar", "closeTab", "nextTab", "previousTab", "dailyNote",
                   "newPagedNote", "toggleThumbnails", "addPage", "fitPage", "fitPageWidth", "fitPageHeight", "layoutSingle", "layoutDouble", "layoutCover", "toggleFlip", "nextPage", "previousPage"]
    try check(retired.allSatisfy { AppCommand(rawValue: $0) == nil }, "retired sidebar commands removed from hotkey discovery")
    let legacyURL = temp.appendingPathComponent("legacy-hotkeys.json")
    let legacy = HotkeyStore.File(overrides: [
        "toggleBacklinks": [KeyBinding("b", [.command, .option])],
        "showRightSidebar": [custom], "hideRightSidebar": [],
        "showLeftSidebar": [KeyBinding("l", [.control, .shift])], "hideLeftSidebar": [],
        "closeTab": [KeyBinding("b", [.control, .shift])], "nextTab": [], "dailyNote": [KeyBinding("d")],
        "addPage": [KeyBinding("\r", [.command, .shift])], "toggleThumbnails": [KeyBinding("1", [.command, .option])], "newPagedNote": [KeyBinding("p", [.command, .shift])],
        AppCommand.bold.rawValue: [KeyBinding("b", [.control, .shift])]
    ])
    try JSONEncoder().encode(legacy).write(to: legacyURL)
    let upgraded = HotkeyStore(url: legacyURL)
    try check(upgraded.loadWarning == nil && upgraded.binding(for: .bold) == KeyBinding("b", [.control, .shift]),
              "old sidebar overrides do not invalidate other saved hotkeys")
    let removedShortcut = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
                                          windowNumber: 0, context: nil, characters: "b", charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11)!
    try check(upgraded.command(for: removedShortcut) == nil, "old right pane shortcut no longer dispatches")
    try check(upgraded.conflict(for: custom, excluding: .browseTags) == nil, "retired commands do not reserve their bindings")
    try upgraded.set(custom, for: .browseTags)
    try check(HotkeyStore(url: legacyURL).binding(for: .browseTags) == custom, "retired binding can be reassigned and persisted")
    print("Hotkey checks: OK (defaults, keycaps, recording, dispatch, conflicts, reserved keys, clear/reset, persistence, failed saves, retired commands)")
}
