import AppKit
import SyncrCore

/// The chosen themes and a person's own (themes-v1): the chosen IDs in the preferences, and one file a theme of one's own in
/// `themes/` beside them, holding exactly `theme_to_text`. What a theme is, and whether text is one, is the core's to say.
@MainActor package final class ThemeStore {
    package static let shared = ThemeStore()
    package static let limit = 100
    private static let prefix = "custom-"
    private let preferences: AppPreferences
    private let folder: URL
    /// A person's own themes, in the order they were made.
    package private(set) var own: [CoreTheme] = []

    package init(preferences: AppPreferences = .shared) {
        self.preferences = preferences
        folder = preferences.folder.appendingPathComponent("themes", isDirectory: true)
        load()
    }

    /// A file that cannot be read is skipped and left alone.
    private func load() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])) ?? []
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where own.count < Self.limit {
            let id = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "json", id.hasPrefix(Self.prefix),
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true,
                  (values.fileSize ?? .max) <= 64 * 1024,
                  let text = try? String(contentsOf: file, encoding: .utf8), let theme = try? themeFromText(text: text, id: id) else { continue }
            own.append(theme)
        }
    }

    package func themes(dark: Bool) -> [CoreTheme] { (presetThemes() + own).filter { $0.dark == dark } }
    package func isOwn(_ id: String) -> Bool { own.contains { $0.id == id } }
    package func chosen(dark: Bool) -> CoreTheme {
        let id = dark ? preferences.values.darkTheme : preferences.values.lightTheme, all = themes(dark: dark)
        return all.first { $0.id == id } ?? all[0]
    }

    /// Draws the app in the chosen themes.
    package func apply() {
        Theme.use(dark: themePalette(theme: chosen(dark: true)), light: themePalette(theme: chosen(dark: false)))
        Theme.repaint()
    }

    /// Makes `theme` the one of its kind. With Colour mode fixed on the other kind it switches too, so a choice is always seen.
    package func choose(_ theme: CoreTheme) throws {
        try preferences.update {
            if theme.dark { $0.darkTheme = theme.id } else { $0.lightTheme = theme.id }
            if $0.appearance != .system { $0.appearance = theme.dark ? .dark : .light }
        }
        preferences.applyAppearance()
        apply()
    }

    /// Writes one of a person's own themes, new or changed, and returns it as kept.
    @discardableResult package func save(_ theme: CoreTheme) throws -> CoreTheme {
        let at = own.firstIndex { $0.id == theme.id }
        if at == nil, own.count >= Self.limit {
            throw NSError(domain: "SyncrThemes", code: 1, userInfo: [NSLocalizedDescriptionKey: "You have \(Self.limit) themes of your own. Delete one first."])
        }
        let text = try themeToText(theme: theme)
        let kept = try themeFromText(text: text, id: theme.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file(theme.id), options: .atomic)
        if let at { own[at] = kept } else { own.append(kept) }
        return kept
    }

    /// A copy of `theme` that can be changed.
    package func copy(of theme: CoreTheme) throws -> CoreTheme {
        var copy = theme
        copy.id = Self.prefix + newId(); copy.name = cleanThemeName(name: theme.name + " copy")
        return try save(copy)
    }

    /// A new theme of one's own, begun from Syncr's of that kind.
    package func new(dark: Bool) throws -> CoreTheme {
        var theme = presetThemes().first { $0.dark == dark }!
        theme.id = Self.prefix + newId(); theme.name = dark ? "My dark theme" : "My light theme"
        return try save(theme)
    }

    /// Keeps and chooses the theme `text` describes. The ID is never taken from the text.
    @discardableResult package func paste(_ text: String) throws -> CoreTheme {
        let theme = try save(themeFromText(text: text, id: Self.prefix + newId()))
        try choose(theme)
        return theme
    }

    package func delete(_ id: String) throws {
        guard isOwn(id) else { return }
        try FileManager.default.removeItem(at: file(id))
        own.removeAll { $0.id == id }
        apply()
    }

    private func file(_ id: String) -> URL { folder.appendingPathComponent("\(id).json") }

    /// What to tell a person about `error`: the core's own words where it has them.
    package static func message(_ error: Error) -> String {
        switch error {
        case CoreError.InvalidInput(let detail, _), CoreError.ResourceLimit(let detail, _), CoreError.UnsupportedVersion(let detail, _): detail
        default: error.localizedDescription
        }
    }
}
