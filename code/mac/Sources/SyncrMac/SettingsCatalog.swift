import Foundation
import SyncrCore

/// The pages of Settings. The raw values are what a preferences file holds.
package enum SettingsCategory: String, CaseIterable, Identifiable {
    case connection, appearance, editor, hotkeys, companion, library
    package var id: String { rawValue }
    package var title: String {
        switch self {
        case .connection: "Phone"
        case .appearance: "Appearance"
        case .editor: "Writing"
        case .hotkeys: "Shortcuts"
        case .companion: "Companion"
        case .library: "Library"
        }
    }
    var art: PenArtData.Art {
        switch self {
        case .connection: PenArtData.tablet
        case .appearance: PenArtData.style
        case .editor: PenArtData.caret
        case .hotkeys: PenArtData.key
        case .companion: PenArtData.ailasso
        case .library: PenArtData.book
        }
    }
}

package struct SettingItem: Identifiable {
    package enum ID: String { case phoneLink, pairPhone, bluetoothInk, trackpadAccess, appearance, themes, reduceMotion, textSize, lineSpacing, readableLineLength, inkInMargins, spellCheck, naturalScroll, hotkeys, provider, models, readers, limits, voice, restoreSession, libraryFolder, importNote }
    package let id: ID
    package let category: SettingsCategory
    let title: String
    let detail: String
    let keywords: String
    func matches(_ query: String) -> Bool {
        SettingsCatalog.matches(query, in: "\(category.title) \(category.rawValue) \(title) \(detail) \(keywords)")
    }
}

package enum SettingsCatalog {
    package static let items: [SettingItem] = [
        .init(id: .phoneLink, category: .connection, title: "Phone link", detail: "Whether your phone is connected, and by which radios.", keywords: "status connected wifi wi-fi bluetooth on off"),
        .init(id: .pairPhone, category: .connection, title: "Pair a phone", detail: "Scan a code with your phone's camera.", keywords: "phone link qr code scan connect android wifi"),
        .init(id: .bluetoothInk, category: .connection, title: "Bluetooth", detail: "Keeps ink moving when Wi-Fi stalls, and lets your phone write here with no Wi-Fi at all.", keywords: "for live ink ble radio hitch gap lag stall wifi wireless offline no network pen"),
        .init(id: .trackpadAccess, category: .connection, title: "Let your phone move the pointer", detail: "macOS asks you to allow this once, for Trackpad.", keywords: "trackpad permission accessibility mouse cursor privacy security allow"),
        .init(id: .appearance, category: .appearance, title: "Colour mode", detail: "", keywords: "theme appearance system light dark color follow mac"),
        .init(id: .themes, category: .appearance, title: "Themes", detail: "One for dark, one for light. The page stays paper.",
              keywords: "theme colour color palette accent button dark light custom edit copy paste hex window \(presetThemes().map(\.name).joined(separator: " "))"),
        .init(id: .reduceMotion, category: .appearance, title: "Reduce motion", detail: "Things appear without moving.", keywords: "animation accessibility pulse movement sidebar transitions"),
        .init(id: .textSize, category: .editor, title: "Text size", detail: "How big typed text looks here. Your notes don't change.", keywords: "font typography zoom size reading editor"),
        .init(id: .lineSpacing, category: .editor, title: "Line spacing", detail: "", keywords: "line height paragraph leading density compact relaxed"),
        .init(id: .readableLineLength, category: .editor, title: "Keep lines short", detail: "Easier to read in a wide window.", keywords: "readable line length maximum width column wide"),
        .init(id: .inkInMargins, category: .editor, title: "Write past the edges", detail: "Ink may go beside the page of a note.", keywords: "ink in margins margin bounded page edge sides"),
        .init(id: .spellCheck, category: .editor, title: "Check spelling as you type", detail: "", keywords: "spellcheck spelling language proofread"),
        .init(id: .naturalScroll, category: .editor, title: "Natural scrolling on a canvas", detail: "The canvas moves with your fingers.", keywords: "trackpad gestures scroll direction invert pan zoom"),
        .init(id: .hotkeys, category: .hotkeys, title: "Shortcuts", detail: "Change the keys for any command.", keywords: "customize hotkeys keyboard bindings keys commands"),
        .init(id: .provider, category: .companion, title: "Who answers", detail: "ChatGPT, Claude, OpenAI, another sign-in or your own agent.", keywords: "& AI provider sign-in authentication account API keychain credentials subscription codex copilot chatgpt xai pi-ai"),
        .init(id: .models, category: .companion, title: "Models", detail: "Reading along, answering and drawing.", keywords: "& AI reading asking sketching inference model refresh"),
        .init(id: .readers, category: .companion, title: "Readers", detail: "Points of view to choose from in a note's reader menu.", keywords: "AI reader personas descriptions instructions name"),
        .init(id: .limits, category: .companion, title: "Daily limit", detail: "How much the companion may use in a day.", keywords: "AI usage budget daily tokens unmetered requests limits"),
        .init(id: .voice, category: .companion, title: "Voice", detail: "The voice that reads answers aloud, and how fast.", keywords: "speech audio dictation microphone speed slower faster rate"),
        .init(id: .restoreSession, category: .library, title: "Open the last note at start", detail: "", keywords: "general startup launch restore session reopen remember"),
        .init(id: .libraryFolder, category: .library, title: "Library folder", detail: "", keywords: "storage location directory files path choose change show reveal in finder"),
        .init(id: .importNote, category: .library, title: "Import", detail: "A Syncr note or canvas, or Markdown files.", keywords: "note canvas file snote scanvas md obsidian vault backup saved snapshot phone"),
    ]
    package static func matches(_ query: String, in text: String) -> Bool {
        let normalized = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split(whereSeparator: { $0.isWhitespace }).allSatisfy { normalized.contains($0) }
    }
    package static func results(_ query: String) -> [SettingItem] { items.filter { $0.matches(query) } }
}
