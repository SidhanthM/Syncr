import Foundation
import SyncrCore

/// The sections of Settings, in the sidebar's order. The raw values are what a preferences file and the debug control hold.
package enum SettingsCategory: String, CaseIterable, Identifiable {
    case providers, agent, connection, appearance, editor, hotkeys, library
    package var id: String { rawValue }
    package var title: String {
        switch self {
        case .providers: "Providers"
        case .agent: "Agent"
        case .connection: "Phone"
        case .appearance: "Appearance"
        case .editor: "Writing"
        case .hotkeys: "Shortcuts"
        case .library: "Library"
        }
    }
    var art: PenArtData.Art {
        switch self {
        case .providers: PenArtData.plug
        case .agent: PenArtData.companion
        case .connection: PenArtData.phone
        case .appearance: PenArtData.palette
        case .editor: PenArtData.mode_draw
        case .hotkeys: PenArtData.keyboard
        case .library: PenArtData.book
        }
    }
}

/// A row of Settings.
package struct SettingItem: Identifiable {
    package enum ID: String {
        case apiKeys, subscriptions, claudeCode, model, drawingModel, readingModel, modelCatalog, newNotes, linkedAgent, limits, unlimited, readers
        case phone, phoneLink, bluetoothInk, trackpadAccess, pairPhone
        case appearance, lightTheme, darkTheme, reduceMotion
        case textSize, lineSpacing, readableLineLength, inkInMargins, spellCheck, naturalScroll
        case hotkeys, restoreSession, libraryFolder, importNote
        /// The small heading the row stands under. Rows of one group are next to each other in `items`.
        package var group: String {
            switch self {
            case .apiKeys: "Model API keys"
            case .subscriptions: "Subscriptions"
            case .claudeCode: "External CLI"
            case .model, .drawingModel, .readingModel, .modelCatalog: "Models"
            case .newNotes, .linkedAgent: "Answers"
            case .limits, .unlimited: "Daily limit"
            case .readers: "Readers"
            case .phone, .phoneLink, .bluetoothInk: "Connection"
            case .trackpadAccess: "Trackpad"
            case .pairPhone: "Pairing"
            case .appearance, .lightTheme, .darkTheme: "Colour"
            case .reduceMotion: "Motion"
            case .textSize, .lineSpacing, .readableLineLength, .spellCheck: "Text"
            case .inkInMargins, .naturalScroll: "Page and canvas"
            case .hotkeys: "Shortcuts"
            case .restoreSession: "Start"
            case .libraryFolder, .importNote: "Files"
            }
        }
    }
    package let id: ID
    package let category: SettingsCategory
    let title: String
    /// The line under the title; some rows say their own.
    let detail: String
    let keywords: String
    func matches(_ query: String) -> Bool {
        SettingsCatalog.matches(query, in: "\(category.title) \(category.rawValue) \(title) \(detail) \(keywords)")
    }
}

package enum SettingsCatalog {
    private static let themeNames = presetThemes().map(\.name).joined(separator: " ")
    package static let items: [SettingItem] = [
        .init(id: .apiKeys, category: .providers, title: "API keys", detail: "", keywords: "& AI provider authentication account keychain credentials claude anthropic openai gemini google openrouter pi-ai add key"),
        .init(id: .subscriptions, category: .providers, title: "Subscriptions", detail: "", keywords: "& AI provider sign-in signin connect account keychain credentials plan codex chatgpt github copilot grok xai"),
        .init(id: .claudeCode, category: .providers, title: "Claude Code", detail: "", keywords: "& AI provider external cli terminal claude plan subscription anthropic"),
        .init(id: .model, category: .agent, title: "Answering", detail: "Writes what you ask for", keywords: "& AI model models asking inference thinking effort companion"),
        .init(id: .drawingModel, category: .agent, title: "Drawing", detail: "Sketches, and marks on your handwriting", keywords: "& AI model models sketching inference draw thinking effort companion"),
        .init(id: .readingModel, category: .agent, title: "Reading along", detail: "Decides, when you pause, whether to say something", keywords: "& AI model models gate pause inference thinking effort companion"),
        .init(id: .modelCatalog, category: .agent, title: "Model list", detail: "Ask your providers for new models", keywords: "AI models catalog refresh check update companion"),
        .init(id: .newNotes, category: .agent, title: "In new notes, answer", detail: "", keywords: "AI when I ask pause never automatically reading along companion off"),
        .init(id: .linkedAgent, category: .agent, title: "Your own agent", detail: "A terminal session you link yourself answers in place of the models", keywords: "& AI link claude code codex mcp plugin socket companion"),
        .init(id: .limits, category: .agent, title: "Daily limit", detail: "", keywords: "companion AI usage budget daily tokens unmetered requests limits answers"),
        .init(id: .unlimited, category: .agent, title: "Unlimited", detail: "Never stops to ask. Every answer uses your own account.", keywords: "AI daily limit budget usage no limit"),
        .init(id: .readers, category: .agent, title: "Readers", detail: "Points of view to choose from in a note", keywords: "AI reader personas descriptions instructions name"),
        .init(id: .phone, category: .connection, title: "Your phone", detail: "", keywords: "status connected wifi wi-fi bluetooth phone link"),
        .init(id: .phoneLink, category: .connection, title: "Phone link", detail: "", keywords: "status connected wifi wi-fi on off"),
        .init(id: .bluetoothInk, category: .connection, title: "Bluetooth", detail: "Keeps ink moving when Wi-Fi stalls", keywords: "for live ink ble radio hitch gap lag stall wifi wireless offline no network pen phone"),
        .init(id: .trackpadAccess, category: .connection, title: "Let your phone move the pointer", detail: "", keywords: "trackpad permission accessibility mouse cursor privacy security allow macOS"),
        .init(id: .pairPhone, category: .connection, title: "Another phone", detail: "", keywords: "pair a phone link qr code scan connect android wifi"),
        .init(id: .appearance, category: .appearance, title: "Colour mode", detail: "", keywords: "theme appearance system light dark color follow mac"),
        .init(id: .lightTheme, category: .appearance, title: "Light theme", detail: "", keywords: "themes colour color palette accent button custom edit copy paste hex window \(themeNames)"),
        .init(id: .darkTheme, category: .appearance, title: "Dark theme", detail: "", keywords: "themes colour color palette accent button custom edit copy paste hex window \(themeNames)"),
        .init(id: .reduceMotion, category: .appearance, title: "Reduce motion", detail: "", keywords: "animation accessibility pulse movement sidebar transitions"),
        .init(id: .textSize, category: .editor, title: "Text size", detail: "", keywords: "font typography zoom size reading editor"),
        .init(id: .lineSpacing, category: .editor, title: "Line spacing", detail: "", keywords: "line height paragraph leading density compact relaxed"),
        .init(id: .readableLineLength, category: .editor, title: "Keep lines short", detail: "", keywords: "readable line length maximum width column wide"),
        .init(id: .spellCheck, category: .editor, title: "Check spelling as you type", detail: "", keywords: "spellcheck spelling language proofread"),
        .init(id: .inkInMargins, category: .editor, title: "Write past the edges", detail: "", keywords: "ink in margins margin bounded page edge sides"),
        .init(id: .naturalScroll, category: .editor, title: "Natural scrolling on a canvas", detail: "", keywords: "trackpad gestures scroll direction invert pan zoom"),
        .init(id: .hotkeys, category: .hotkeys, title: "Commands", detail: "", keywords: "change customize hotkeys keyboard bindings keys shortcuts"),
        .init(id: .restoreSession, category: .library, title: "Open the last note at start", detail: "", keywords: "general startup launch restore session reopen remember"),
        .init(id: .libraryFolder, category: .library, title: "Library folder", detail: "", keywords: "storage location directory files path choose change show reveal in finder"),
        .init(id: .importNote, category: .library, title: "Notes from elsewhere", detail: "A Syncr note or canvas, or Markdown files", keywords: "import file snote scanvas md obsidian vault backup saved snapshot phone"),
    ]
    package static func matches(_ query: String, in text: String) -> Bool {
        let normalized = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split(whereSeparator: { $0.isWhitespace }).allSatisfy { normalized.contains($0) }
    }
    package static func results(_ query: String) -> [SettingItem] { items.filter { $0.matches(query) } }
}
