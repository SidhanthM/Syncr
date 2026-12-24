import Foundation
import SyncrCore

/// The groups of the one page of Settings, in its order. The raw values are what a preferences file and the debug control hold.
package enum SettingsCategory: String, CaseIterable, Identifiable {
    case companion, connection, appearance, editor, hotkeys, library
    package var id: String { rawValue }
    package var title: String {
        switch self {
        case .companion: "Companion"
        case .connection: "Phone"
        case .appearance: "Appearance"
        case .editor: "Writing"
        case .hotkeys: "Shortcuts"
        case .library: "Library"
        }
    }
}

/// A row of Settings.
package struct SettingItem: Identifiable {
    package enum ID: String {
        case provider, model, newNotes, limits, unlimited, readers, voice, speed
        case phone, phoneLink, bluetoothInk, trackpadAccess, pairPhone
        case appearance, lightTheme, darkTheme, reduceMotion
        case textSize, lineSpacing, readableLineLength, inkInMargins, spellCheck, naturalScroll
        case hotkeys, restoreSession, libraryFolder, importNote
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
        .init(id: .provider, category: .companion, title: "Who answers", detail: "", keywords: "& AI provider sign-in authentication account API keychain credentials subscription codex copilot chatgpt claude openai xai pi-ai agent"),
        .init(id: .model, category: .companion, title: "Model", detail: "Answers and draws", keywords: "& AI models answering asking drawing sketching inference"),
        .init(id: .newNotes, category: .companion, title: "In new notes, answer", detail: "", keywords: "AI when I ask pause never automatically reading along companion off"),
        .init(id: .limits, category: .companion, title: "Daily limit", detail: "", keywords: "AI usage budget daily tokens unmetered requests limits answers"),
        .init(id: .unlimited, category: .companion, title: "Unlimited", detail: "Never stops to ask. Every answer uses your own account.", keywords: "AI daily limit budget usage no limit"),
        .init(id: .readers, category: .companion, title: "Readers", detail: "Points of view to choose from in a note", keywords: "AI reader personas descriptions instructions name"),
        .init(id: .voice, category: .companion, title: "Voice", detail: "", keywords: "speech audio read aloud dictation microphone"),
        .init(id: .speed, category: .companion, title: "Speech speed", detail: "", keywords: "voice speech slower faster rate read aloud"),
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
        .init(id: .inkInMargins, category: .editor, title: "Write past the edges", detail: "", keywords: "ink in margins margin bounded page edge sides"),
        .init(id: .spellCheck, category: .editor, title: "Check spelling as you type", detail: "", keywords: "spellcheck spelling language proofread"),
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
