import AppKit
import SyncrCore
import SyncrMacKit

// Themes (themes-v1): choosing one colours what surrounds a note and leaves the page alone, a repaint reaches a layer's colour,
// and one of a person's own is kept in its file.

private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
@MainActor private func find<T: NSView>(_ type: T.Type, _ label: String, in root: NSView) throws -> T {
    guard let found = descendants(root).compactMap({ $0 as? T }).first(where: { $0.accessibilityLabel() == label }) else {
        throw CheckFailure(description: "missing: \(label)")
    }
    return found
}
private func rgb(_ colour: NSColor?) -> UInt32 {
    guard let c = colour?.usingColorSpace(.sRGB) else { return 0 }
    return UInt32((c.redComponent * 255).rounded()) << 16 | UInt32((c.greenComponent * 255).rounded()) << 8 | UInt32((c.blueComponent * 255).rounded())
}
/// The colour drawn at `point` (from the top left) of `view`.
@MainActor private func drawn(_ view: NSView, _ point: NSPoint) throws -> UInt32 {
    view.layoutSubtreeIfNeeded(); view.window?.displayIfNeeded()
    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CheckFailure(description: "no bitmap") }
    view.cacheDisplay(in: view.bounds, to: bitmap)
    let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
    return rgb(bitmap.colorAt(x: Int(point.x * scale), y: Int(point.y * scale)))
}
private func preset(_ id: String) -> CoreTheme { presetThemes().first { $0.id == id }! }

@MainActor func themeChecks() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("syncr-theme-checks-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let preferences = AppPreferences(url: root.appendingPathComponent("preferences.json"))
    let store = ThemeStore(preferences: preferences)
    let folder = root.appendingPathComponent("themes")
    defer {
        Theme.use(dark: themePalette(theme: preset("syncr-dark")), light: themePalette(theme: preset("syncr-light")))
        NSApp.appearance = nil
    }
    try check(store.chosen(dark: true).id == "syncr-dark" && store.chosen(dark: false).id == "syncr-light", "Syncr's own two are the default")

    // A drawn sidebar follows the theme; the page does not. (The window keeps its own appearance whatever this Mac's is.)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.appearance = NSAppearance(named: .darkAqua)
    defer { window.close() }
    let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)); content.wantsLayer = true; window.contentView = content
    let sidebar = ThemedView(frame: NSRect(x: 0, y: 0, width: 100, height: 300)); sidebar.fill = Theme.well
    let page = ThemedView(frame: NSRect(x: 100, y: 0, width: 300, height: 300)); page.fill = Paper.page
    let strip = RaisedSurface(radius: 8); strip.frame = NSRect(x: 150, y: 20, width: 200, height: 80)
    content.addSubview(sidebar); content.addSubview(page); content.addSubview(strip)
    store.apply()
    let spot = NSPoint(x: 20, y: 150), paper = NSPoint(x: 300, y: 50)
    let before = (try drawn(content, spot), try drawn(content, paper))
    func floating() -> UInt32 { rgb(strip.layer?.backgroundColor.flatMap(NSColor.init(cgColor:))) }
    let was = floating()
    try check(was == themePalette(theme: preset("syncr-dark")).lifted & 0xffffff, "a floating surface's layer takes the theme (\(String(was, radix: 16)))")
    try store.choose(preset("gruvbox-dark"))
    let after = (try drawn(content, spot), try drawn(content, paper))
    // Against Gruvbox's sidebar colour drawn the same way: what a pixel reads as depends on the display's colour profile.
    sidebar.fill = NSColor(srgbRed: 0x1d / 255, green: 0x20 / 255, blue: 0x21 / 255, alpha: 1)
    let wanted = try drawn(content, spot)
    sidebar.fill = Theme.well
    try check(after.0 == wanted && after.0 != before.0, "choosing a theme changes a drawn sidebar pixel (\(String(before.0, radix: 16)) to \(String(after.0, radix: 16)))")
    try check(after.1 == before.1, "and leaves the page's pixels the same (\(String(after.1, radix: 16)))")
    try check(floating() == themePalette(theme: preset("gruvbox-dark")).lifted & 0xffffff && floating() != was,
              "a repaint reaches a layer-backed view (\(String(floating(), radix: 16)))")
    try check(preferences.values.darkTheme == "gruvbox-dark" && preferences.values.appearance == .system, "on System choosing leaves Colour mode alone")
    try preferences.update { $0.appearance = .dark }
    try store.choose(preset("catppuccin-latte"))
    try check(preferences.values.appearance == .light && NSApp.appearance?.name == .aqua, "with Colour mode fixed on the other kind it switches, so the choice is seen")

    // One's own: edit, save, reload, delete.
    let copy = try store.copy(of: preset("gruvbox-dark"))
    let file = folder.appendingPathComponent("\(copy.id).json")
    try check(copy.id.hasPrefix("custom-") && copy.name == "Gruvbox copy" && preset("gruvbox-dark").name == "Gruvbox", "Edit on a preset makes a copy")
    try check(try String(contentsOf: file, encoding: .utf8) == themeToText(theme: copy), "its file holds exactly the theme's text")
    let changed = try store.save(themeWithColour(theme: copy, colour: .accent, argb: 0xff11_2233))
    try Data("nope".utf8).write(to: folder.appendingPathComponent("custom-broken.json"))
    try Data(repeating: 65, count: 200_000).write(to: folder.appendingPathComponent("custom-huge.json"))
    try check(ThemeStore(preferences: preferences).own == [changed], "saved, read again, and a broken file is skipped")
    try check(fm.fileExists(atPath: folder.appendingPathComponent("custom-broken.json").path), "and left alone")
    var light = changed; light.dark = false
    try store.choose(try store.save(light))
    try check(store.chosen(dark: false).id == copy.id && store.themes(dark: false).contains { $0.id == copy.id } && store.chosen(dark: true).dark,
              "marked the other way it moves to that grid and stays chosen")
    try store.delete(copy.id)
    try check(!fm.fileExists(atPath: file.path) && store.own.isEmpty && store.chosen(dark: false).id == "syncr-light", "deleted: an ID that is gone falls back")
    do { try store.paste("hello"); throw CheckFailure(description: "pasted nonsense") }
    catch let failure as CheckFailure { throw failure }
    catch { try check(ThemeStore.message(error) == "This is not a Syncr theme.", "the core's own words: \(ThemeStore.message(error))") }
    let pasted = try store.paste(themeToText(theme: preset("nord")))
    try check(pasted.id.hasPrefix("custom-") && store.chosen(dark: true).id == pasted.id, "a pasted theme is kept under an ID of its own and chosen")
    try store.delete(pasted.id)

    try themeSettingsChecks(root: root.appendingPathComponent("window"))
    try mainWindowChecks(picturesInto: ProcessInfo.processInfo.environment["SYNCR_SETTINGS_PREVIEW_FOLDER"].map { URL(fileURLWithPath: $0) })
}

/// What can be clicked in `root`, hidden or not, and does not take the hand.
@MainActor private func withoutHand(_ root: NSView) -> [String] {
    let roles: Set<NSAccessibility.Role> = [.button, .radioButton, .checkBox, .popUpButton, .menuItem]
    return descendants(root).filter { view in
        guard let role = view.accessibilityRole(), roles.contains(role) else { return false }
        return !(view is HandButton) && !(view is HandView) && !(view is NSScroller) && !(view.superview is NSScroller)
            // The traffic lights are the system's.
            && !String(describing: type(of: view)).hasPrefix("_NSTheme")
    }.map { "\(type(of: $0)) \($0.accessibilityLabel() ?? "")" }
}

/// The main window with a sidebar, a title bar and a typed page: everything clickable has the hand, and, with a folder, its pictures
/// in three pairs of themes.
@MainActor private func mainWindowChecks(picturesInto folder: URL?) throws {
    let fm = FileManager.default
    let library = fm.temporaryDirectory.appendingPathComponent("syncr-theme-window-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: library) }
    let model = LibraryModel(folder: library), workspace = Workspace(model: model)
    let controller = MainWindowController(model: model, workspace: workspace) { _ in NSMenu() }
    defer { controller.quit(); controller.window.close(); NSApp.appearance = nil; try? AppPreferences.shared.update { $0 = AppPreferenceValues() } }
    _ = try workspace.newNote()
    let window = controller.window
    window.setContentSize(NSSize(width: 1100, height: 700))
    guard let content = window.contentView, let frame = content.superview else { throw CheckFailure(description: "no window frame") }
    content.layoutSubtreeIfNeeded()
    try check(withoutHand(frame).isEmpty, "the window: clickable without the hand: \(withoutHand(frame))")
    guard let folder else { return }
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    func editor() -> NSTextView? { descendants(content).compactMap { $0 as? NSTextView }.first { $0.isEditable && !$0.isFieldEditor && !$0.isHiddenOrHasHiddenAncestor } }
    controller.link?.tools.toggleTyping() // a new note opens in Draw, where nothing can be typed
    try spinMainLoop("the new note's page", timeout: 10) { content.layoutSubtreeIfNeeded(); return editor() != nil }
    editor()?.insertText("## A quiet page\nTyped on the paper, with a [link](https://example.com) and `code`.\n- [ ] a task\n> a quoted line\n", replacementRange: NSRange(location: 0, length: 0))
    for (dark, light) in [("syncr-dark", "syncr-light"), ("gruvbox-dark", "gruvbox-light"), ("catppuccin-mocha", "catppuccin-latte")] {
        for (id, appearance) in [(dark, NSAppearance.Name.darkAqua), (light, .aqua)] {
            try ThemeStore.shared.choose(preset(id))
            // After choosing: on System that hands the appearance back to the Mac.
            NSApp.appearance = NSAppearance(named: appearance)
            content.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
            guard let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { throw CheckFailure(description: "no bitmap") }
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("window-\(id).png"))
        }
    }
}

/// The grids by keyboard, and the editor's hex fields.
@MainActor private func themeSettingsChecks(root: URL) throws {
    let preferences = AppPreferences(url: root.appendingPathComponent("preferences.json"))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 848), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let content = NSView(); window.contentView = content
    let settings = SettingsWindow(store: HotkeyStore(url: root.appendingPathComponent("hotkeys.json")), preferences: preferences, host: window)
    let board = NSPasteboard(name: .init("dev.syncr.theme-checks-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    settings.pasteboard = board
    settings.show(page: .appearance); settings.open(.darkTheme); content.layoutSubtreeIfNeeded()

    let dark = try find(ThemeGrid.self, "Dark themes", in: content)
    try check(dark.tiles.count == presetThemes().filter(\.dark).count && dark.tiles[0].accessibilityRole() == .radioButton
              && dark.tiles[0].accessibilityValue() as? NSNumber == 1, "each theme is a radio button, the chosen one on")
    window.makeFirstResponder(dark.tiles[0])
    dark.tiles[0].keyDown(with: keyPress(124, in: window))
    try check(window.firstResponder === dark.tiles[1], "Right moves along the grid")
    dark.tiles[1].keyDown(with: keyPress(125, in: window))
    guard let below = window.firstResponder as? ThemeTile, below !== dark.tiles[1], below.frame.minX == dark.tiles[1].frame.minX else {
        throw CheckFailure(description: "Down goes to the row below")
    }
    below.keyDown(with: keyPress(36, "\r", in: window))
    try check(preferences.values.darkTheme == below.theme.id, "Enter chooses")
    try check((window.firstResponder as? ThemeTile)?.theme.id == below.theme.id, "and the keys stay on it")
    _ = settings.handleKey(keyPress(48, "\t", in: window))
    try check(!(window.firstResponder is ThemeTile) || (window.firstResponder as? ThemeTile)?.theme.dark == false, "Tab leaves the grid at once")

    let name = below.theme.name
    try find(NSButton.self, "Edit the dark theme, \(name)", in: content).performClick(nil)
    content.layoutSubtreeIfNeeded()
    let id = preferences.values.darkTheme
    try check(id.hasPrefix("custom-"), "Edit on a preset opens its copy")
    let file = root.appendingPathComponent("themes/\(id).json")
    let accent = try find(NSTextField.self, "Accent colour, hex code", in: content)
    let kept = try Data(contentsOf: file)
    func type(_ text: String) {
        accent.stringValue = text
        (accent.delegate as? ThemeEditor)?.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: accent))
    }
    for bad in ["", "#12", "salmon"] {
        type(bad)
        try check(try Data(contentsOf: file) == kept && accent.accessibilityHelp() != nil, "\"\(bad)\" changes nothing and marks the field")
    }
    // The preview: each colour somewhere in it, the smallest part under the pointer, and the one being edited stands out.
    let editor = descendants(content).compactMap { $0 as? ThemeEditor }.first!, preview = editor.preview
    content.layoutSubtreeIfNeeded()
    try check(preview.frame.width > 400 && preview.frame.height > 300, "the preview has room beside the colours (\(preview.frame.size))")
    let parts = preview.parts()
    try check(Set(parts.map(\.colour)).count == themeColourRows().count && parts.allSatisfy { preview.bounds.contains($0.rect) }, "every colour is shown in the preview, and whole")
    for part in parts where part.colour != .sidebar && part.colour != .panel {
        try check(preview.part(at: NSPoint(x: part.rect.midX, y: part.rect.midY))?.colour == part.colour, "a click on a part is for its own colour (\(part.colour))")
    }
    window.makeFirstResponder(accent)
    try spinMainLoop("the edited colour lit", timeout: 5) { preview.lit == .accent }
    if let button = parts.first(where: { $0.colour == .button }) {
        let at = preview.convert(NSPoint(x: button.rect.midX, y: button.rect.midY), to: nil)
        preview.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: at, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)!)
    }
    let buttons = try find(NSTextField.self, "Buttons colour, hex code", in: content)
    try check(preview.lit == .button && (window.firstResponder as? NSTextView)?.delegate === buttons, "a click on the button's part goes to its hex code")
    // In a narrow window the preview goes above the colours, and nothing lies over anything.
    window.setContentSize(NSSize(width: 760, height: 848)); content.layoutSubtreeIfNeeded()
    func inEditor(_ view: NSView) -> NSRect { view.convert(view.bounds, to: editor) }
    try spinMainLoop("the narrow form", timeout: 5) { content.layoutSubtreeIfNeeded(); return abs(preview.frame.width - editor.frame.width) < 1 }
    let pieces = editor.arrangedSubviews.filter { !$0.isHidden }.map(inEditor)
    try check(zip(pieces, pieces.dropFirst()).allSatisfy { abs($0.intersection($1).height) < 1 } && !inEditor(preview).intersects(inEditor(buttons)), "narrow: one above the other (\(pieces))")
    window.setContentSize(NSSize(width: 1280, height: 848)); content.layoutSubtreeIfNeeded()
    try spinMainLoop("the wide form again", timeout: 5) { content.layoutSubtreeIfNeeded(); return preview.frame.width < editor.frame.width - 250 }
    type("#112233")
    try check(themeColour(theme: preview.theme, colour: .accent) == 0xff11_2233, "and the preview shows a valid code at once")
    try check(try String(contentsOf: file, encoding: .utf8).contains("\"accent\": \"#112233\"") && (accent.accessibilityHelp() ?? "").isEmpty,
              "a valid code applies and saves at once")
    try check(rgb(resolved(Theme.accent, dark: true)) == 0x112233, "and the app draws with it")
    try find(NSButton.self, "Copy theme", in: content).performClick(nil)
    try check(board.string(forType: .string) == (try String(contentsOf: file, encoding: .utf8)), "Copy theme puts its text on the clipboard")
    try find(NSButton.self, "Back", in: content).performClick(nil)
    content.layoutSubtreeIfNeeded()
    // A new one of one's own, begun from Syncr's.
    settings.open(.lightTheme); content.layoutSubtreeIfNeeded()
    try find(NSButton.self, "Add custom light theme", in: content).performClick(nil)
    content.layoutSubtreeIfNeeded()
    let mine = preferences.values.lightTheme
    try check(mine.hasPrefix("custom-") && preferences.values.darkTheme == id && descendants(content).contains { ($0 as? ThemeEditor)?.theme.name == "My light theme" },
              "Add makes a light theme, chooses it and opens it")
    try find(NSButton.self, "Back", in: content).performClick(nil)
    content.layoutSubtreeIfNeeded()
    board.clearContents(); board.setString("nothing", forType: .string)
    try find(NSButton.self, "Paste a theme", in: content).performClick(nil)
    try check(descendants(content).contains { ($0 as? NSTextField)?.stringValue == "This is not a Syncr theme." }, "a refused paste says why")
    try check(SettingsCatalog.results("colour").contains { $0.id == .lightTheme } && SettingsCatalog.results("gruvbox").map(\.id) == [.lightTheme, .darkTheme]
              && SettingsCatalog.results("theme").contains { $0.id == .darkTheme }, "search finds the themes by name and word")
    // Everything that can be clicked has the hand: on every page, whatever is added later.
    for page in [nil] + SettingsWindow.pages.map(Optional.some) {
        settings.open(page); content.layoutSubtreeIfNeeded()
        try check(withoutHand(settings.overlay).isEmpty, "\(page?.rawValue ?? "settings"): clickable without the hand: \(withoutHand(settings.overlay))")
    }
    // The words of a search field begin beside its glass, also while it is edited.
    settings.open(nil); content.layoutSubtreeIfNeeded()
    try find(NSButton.self, "Find", in: content).performClick(nil); content.layoutSubtreeIfNeeded()
    let search = try find(NSSearchField.self, "Search all settings", in: content)
    window.makeFirstResponder(search); content.layoutSubtreeIfNeeded()
    guard let words = search.currentEditor(), let glass = search.superview?.subviews.first(where: { $0 is NSImageView }) else { throw CheckFailure(description: "no search editor or glass") }
    let begin = words.convert(words.bounds, to: search.superview).minX
    try check(begin >= glass.frame.maxX, "the words begin after the glass (\(begin) after \(glass.frame.maxX))")
    settings.close()
}

@MainActor private func resolved(_ colour: NSColor, dark: Bool) -> NSColor? {
    var out: NSColor?
    NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance { out = colour.usingColorSpace(.sRGB) }
    return out
}
