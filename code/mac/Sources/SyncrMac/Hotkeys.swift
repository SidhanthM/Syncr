import AppKit

/// Layout-aware character plus explicit modifiers. Caps Lock, Fn and numeric-pad flags are not part
/// of a binding. Events use the layout's unmodified character, keeping Shift explicit.
package struct KeyBinding: Codable, Hashable, Sendable {
    package let key: String
    let modifiers: UInt
    static let allowedModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
    package var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    package init(_ key: String, _ flags: NSEvent.ModifierFlags = .command) {
        self.key = key.lowercased()
        modifiers = flags.intersection(Self.allowedModifiers).rawValue
    }

    package init?(event: NSEvent) {
        guard event.type == .keyDown,
              let key = event.charactersIgnoringModifiers, !key.isEmpty else { return nil }
        // Applying no modifiers handles Option-generated characters and Control control codes.
        let base = event.characters(byApplyingModifiers: []) ?? key
        self.init(base, event.modifierFlags)
    }

    package static func function(_ number: Int) -> String { String(UnicodeScalar(NSF1FunctionKey + number - 1)!) }
    var functionNumber: Int? {
        guard let value = key.unicodeScalars.first?.value, key.unicodeScalars.count == 1,
              value >= NSF1FunctionKey, value <= NSF35FunctionKey else { return nil }
        return Int(value) - NSF1FunctionKey + 1
    }
    package var keycap: String {
        if let number = functionNumber { return "F\(number)" }
        switch key {
        case "\r", "\n": return "Return"
        case "\t": return "Tab"
        case " ": return "Space"
        case "\u{7f}", "\u{8}": return "Delete"
        case "\u{1b}": return "Esc"
        case String(UnicodeScalar(NSLeftArrowFunctionKey)!): return "←"
        case String(UnicodeScalar(NSRightArrowFunctionKey)!): return "→"
        case String(UnicodeScalar(NSUpArrowFunctionKey)!): return "↑"
        case String(UnicodeScalar(NSDownArrowFunctionKey)!): return "↓"
        case String(UnicodeScalar(NSHomeFunctionKey)!): return "Home"
        case String(UnicodeScalar(NSEndFunctionKey)!): return "End"
        case String(UnicodeScalar(NSPageUpFunctionKey)!): return "PgUp"
        case String(UnicodeScalar(NSPageDownFunctionKey)!): return "PgDn"
        case String(UnicodeScalar(NSDeleteFunctionKey)!): return "Del ⌦"
        case String(UnicodeScalar(NSHelpFunctionKey)!): return "Help"
        default: return key.uppercased()
        }
    }
    package var keycaps: [String] {
        var result: [String] = []
        if flags.contains(.control) { result.append("Ctrl") }
        if flags.contains(.option) { result.append("Opt") }
        if flags.contains(.shift) { result.append("Shift") }
        if flags.contains(.command) { result.append("⌘") }
        return result + [keycap]
    }
    package var display: String { keycaps.joined(separator: " + ") }
    package var compact: String {
        (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "") +
        (flags.contains(.shift) ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "") + keycap
    }

    package var validationError: String? { validationError(for: nil) }

    /// Permit modifier chords and bare F-keys, not letters or navigation keys that steal typing. The pad's tool commands may also
    /// take a bare letter or digit: they act only while the tool bar is showing and no text is being edited.
    package func validationError(for command: AppCommand?) -> String? {
        guard key.count == 1, key == key.lowercased(), modifiers & ~Self.allowedModifiers.rawValue == 0 else { return "Use one key, with Ctrl, Option or Command." }
        if key == "\u{1b}" { return "Escape is reserved for cancelling." }
        if command?.padTool != nil, modifiers == 0, key.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) { return nil }
        if functionNumber == nil && flags.intersection([.command, .control, .option]).isEmpty {
            return "Include Ctrl, Option or Command so typing and navigation keep working."
        }
        if flags.contains(.command) && key == "q" { return "This shortcut is reserved for quitting, logging out or locking your Mac." }
        if flags == .command && ["h", "m", "x", "c", "v", "a", "\t", " "].contains(key) {
            return "This shortcut is reserved for macOS or standard text editing."
        }
        if flags == [.command, .option] && ["h", "m", "\u{1b}"].contains(key) { return "This shortcut is reserved for macOS." }
        if flags.contains(.command) && ["\t", " "].contains(key) { return "This shortcut is reserved for macOS." }
        if flags == [.command, .shift] && ["3", "4", "5"].contains(key) { return "This shortcut is reserved for screenshots." }
        return nil
    }

    package static func defaultBinding(for command: AppCommand) -> KeyBinding? {
        switch command {
        case .settings: KeyBinding(",")
        case .commandPalette: KeyBinding("p")
        case .askSyncr: KeyBinding("j")
        case .choosePassage: KeyBinding("j", [.command, .shift])
        case .aiLasso: KeyBinding("l", [.command, .shift])
        case .undo: KeyBinding("z")
        case .redo: KeyBinding("z", [.command, .shift])
        case .toggleDrawType: KeyBinding("e")
        case .bold: KeyBinding("b")
        case .italic: KeyBinding("i")
        case .insertLink: KeyBinding("k")
        case .toggleTask: KeyBinding("\r")
        case .findInNote: KeyBinding("f")
        case .searchNotes: KeyBinding("f", [.command, .shift])
        case .documentView: KeyBinding("0", [.command, .option])
        case .newNote: KeyBinding("n")
        case .newCanvas: KeyBinding("n", [.command, .shift])
        case .newNotebook: KeyBinding("n", [.command, .option])
        case .quickSwitcher: KeyBinding("o")
        case .renameNote: KeyBinding(function(2), [])
        case .deleteNote: KeyBinding("\u{7f}")
        case .goBack: KeyBinding("[")
        case .goForward: KeyBinding("]")
        case .toggleSidebar: KeyBinding("\\")
        case .zoomIn: KeyBinding("=", [.command, .shift])
        case .zoomOut: KeyBinding("-")
        case .fit: KeyBinding("0")
        case .toolPen: KeyBinding("p", [])
        case .toolHighlighter: KeyBinding("h", [])
        case .toolEraser: KeyBinding("e", [])
        case .toolLasso: KeyBinding("l", [])
        case .toolTyping: KeyBinding("t", [])
        case .importExport: KeyBinding("i", [.command, .shift])
        case .chooseFolder: KeyBinding("o", [.command, .shift])
        default: nil
        }
    }
}

extension AppCommand {
    /// Cmd-Delete deletes to the start of the line while text is being edited (the note, the title, a filter); the note goes only otherwise.
    package func yieldsToText(_ responder: NSResponder?) -> Bool { self == .deleteNote && (responder as? NSTextView)?.isEditable == true }
}

@MainActor package final class HotkeyStore {
    package struct File: Codable {
        var version = 1; var overrides: [String: [KeyBinding]]
        package init(version: Int = 1, overrides: [String: [KeyBinding]]) { self.version = version; self.overrides = overrides }
    }
    private let url: URL
    private var overrides: [String: [KeyBinding]] = [:]
    package private(set) var loadWarning: String?
    package var onChange: (() -> Void)?
    package static var commands: [AppCommand] { AppCommand.allCases.filter { !$0.isDebug } }

    package init(url: URL? = nil) {
        let folder = ProcessInfo.processInfo.environment["SYNCR_MAC_SETTINGS_FOLDER"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Syncr")
        self.url = url ?? folder.appendingPathComponent("hotkeys.json")
        guard FileManager.default.fileExists(atPath: self.url.path) else { return }
        do {
            let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: self.url))
            guard file.version == 1 else { throw BindingError.message("A newer Syncr saved your shortcuts. Update Syncr to use them.") }
            // Unknown future commands can be retained. Validate known commands as a single transaction.
            for (raw, values) in file.overrides {
                guard let command = AppCommand(rawValue: raw), !command.isDebug else { continue }
                guard values.count <= 1, values.allSatisfy({ $0.validationError(for: command) == nil }) else {
                    throw BindingError.message("The saved shortcut for \(command.title) does not work.")
                }
            }
            overrides = file.overrides
            var seen: Set<KeyBinding> = []
            for command in Self.commands {
                if let value = binding(for: command), !seen.insert(value).inserted {
                    throw BindingError.message("Two saved shortcuts use the same keys.")
                }
            }
        } catch {
            overrides = [:]
            loadWarning = "Your shortcuts could not be read, so the usual ones are in use. \(error.localizedDescription)"
        }
    }
    enum BindingError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
    }
    package func binding(for command: AppCommand) -> KeyBinding? {
        if let values = overrides[command.rawValue] { return values.first }
        return KeyBinding.defaultBinding(for: command)
    }
    package func isCustomized(_ command: AppCommand) -> Bool { overrides[command.rawValue] != nil }
    package func conflict(for binding: KeyBinding, excluding command: AppCommand) -> AppCommand? {
        Self.commands.first { $0 != command && self.binding(for: $0) == binding }
    }
    package func command(for event: NSEvent) -> AppCommand? {
        guard let binding = KeyBinding(event: event) else { return nil }
        return Self.commands.first { self.binding(for: $0) == binding }
    }
    package func set(_ binding: KeyBinding?, for command: AppCommand) throws {
        if let binding {
            if let error = binding.validationError(for: command) { throw BindingError.message(error) }
            if let other = conflict(for: binding, excluding: command) {
                throw BindingError.message("“\(other.title)” already uses these keys. Remove them there first.")
            }
        }
        var next = overrides
        next[command.rawValue] = binding.map { [$0] } ?? []
        try save(next)
    }
    package func reset(_ command: AppCommand) throws {
        if let binding = KeyBinding.defaultBinding(for: command), let other = conflict(for: binding, excluding: command) {
            throw BindingError.message("“\(other.title)” uses the usual keys now. Remove them there first.")
        }
        var next = overrides
        next.removeValue(forKey: command.rawValue)
        try save(next)
    }
    package func resetAll() throws { try save([:]) }
    private func save(_ next: [String: [KeyBinding]]) throws {
        let data = try JSONEncoder().encode(File(overrides: next))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        overrides = next
        loadWarning = nil
        onChange?()
    }
    func hint(_ command: AppCommand, title: String? = nil) -> String {
        let title = title ?? command.title
        return binding(for: command).map { "\(title) (\($0.compact))" } ?? title
    }
}
