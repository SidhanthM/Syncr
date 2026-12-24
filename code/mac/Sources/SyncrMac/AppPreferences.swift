import AppKit
import SyncrCore

/// Presentation only: never serialized into a note or shared with the phone.
package struct AppPreferenceValues: Codable, Equatable {
    package enum Appearance: String, Codable, CaseIterable { case system, light, dark
        var title: String { rawValue.capitalized }
    }
    /// When Syncr answers in a note made on this Mac; each note keeps its own from then on.
    package enum NewNoteAnswers: String, Codable, CaseIterable { case whenAsked, whenPaused, never
        package var title: String { switch self { case .whenAsked: "When I ask"; case .whenPaused: "When I pause"; case .never: "Never" } }
        package var mode: SyncrCore.CompanionMode { switch self { case .whenAsked: .whenAsked; case .whenPaused: .thinksWithYou; case .never: .off } }
    }
    package enum TextSize: Int, Codable, CaseIterable { case small = 85, standard = 100, large = 115, extraLarge = 130
        var title: String { switch self { case .small: "Small"; case .standard: "Normal"; case .large: "Large"; case .extraLarge: "Larger" } }
    }
    package enum LineSpacing: String, Codable, CaseIterable { case compact, standard, relaxed
        var title: String { self == .standard ? "Normal" : rawValue.capitalized }
        var multiplier: CGFloat { switch self { case .compact: 0.2; case .standard: 1.0 / 3.0; case .relaxed: 0.6 } }
    }
    package var appearance: Appearance = .system
    package var newNoteAnswers: NewNoteAnswers = .whenAsked
    /// The chosen theme of each kind, by ID (`ThemeStore`); one that is gone falls back to the first of its kind.
    package var darkTheme = "syncr-dark"
    package var lightTheme = "syncr-light"
    package var textSize: TextSize = .standard
    package var lineSpacing: LineSpacing = .standard
    package var reduceMotion = false
    package var spellCheck = true
    package var restoreSession = true
    package var naturalScroll = true
    /// "Keep lines short" (`DocumentLayout.columnWidth`).
    package var readableLineLength = true
    /// New ink may go beside the edges of a one-page note; off holds it to the page's width. Ink already out there always shows.
    package var inkInMargins = true
    /// The title bar's pin: the main window floats above other apps' windows.
    package var keepOnTop = false
    /// Where Settings was left (`SettingsWindow.show`); nil before the first opening.
    package var settingsPage: String?
    /// Notes shown in Reading view, by id. Presentation only, like the rest: nothing about it is in a note.

    package init() {}
    private enum CodingKeys: CodingKey { case appearance, darkTheme, lightTheme, textSize, lineSpacing, reduceMotion, spellCheck, restoreSession, naturalScroll, readableLineLength, inkInMargins, keepOnTop, settingsPage, newNoteAnswers }
    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        appearance = (try? c.decode(Appearance.self, forKey: .appearance)) ?? .system
        newNoteAnswers = (try? c.decode(NewNoteAnswers.self, forKey: .newNoteAnswers)) ?? .whenAsked
        darkTheme = (try? c.decode(String.self, forKey: .darkTheme)) ?? "syncr-dark"
        lightTheme = (try? c.decode(String.self, forKey: .lightTheme)) ?? "syncr-light"
        textSize = (try? c.decode(TextSize.self, forKey: .textSize)) ?? .standard
        lineSpacing = (try? c.decode(LineSpacing.self, forKey: .lineSpacing)) ?? .standard
        reduceMotion = (try? c.decode(Bool.self, forKey: .reduceMotion)) ?? false
        spellCheck = (try? c.decode(Bool.self, forKey: .spellCheck)) ?? true
        restoreSession = (try? c.decode(Bool.self, forKey: .restoreSession)) ?? true
        naturalScroll = (try? c.decode(Bool.self, forKey: .naturalScroll)) ?? true
        readableLineLength = (try? c.decode(Bool.self, forKey: .readableLineLength)) ?? true
        inkInMargins = (try? c.decode(Bool.self, forKey: .inkInMargins)) ?? true
        keepOnTop = (try? c.decode(Bool.self, forKey: .keepOnTop)) ?? false
        settingsPage = try? c.decodeIfPresent(String.self, forKey: .settingsPage)
    }
}

@MainActor package final class AppPreferences {
    package static let shared = AppPreferences()
    static let didChange = Notification.Name("SyncrPresentationPreferencesChanged")
    private struct File: Codable { var version = 1; var values: AppPreferenceValues }
    private let url: URL
    /// Where the preferences file is; custom themes are kept beside it.
    var folder: URL { url.deletingLastPathComponent() }
    package private(set) var values = AppPreferenceValues()
    package private(set) var loadWarning: String?
    private var unsupportedVersion = false

    package init(url: URL? = nil) {
        let folder = ProcessInfo.processInfo.environment["SYNCR_MAC_SETTINGS_FOLDER"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Syncr")
        self.url = url ?? folder.appendingPathComponent("preferences.json")
        guard FileManager.default.fileExists(atPath: self.url.path) else { return }
        do {
            let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: self.url))
            guard file.version == 1 else {
                unsupportedVersion = true
                loadWarning = "A newer Syncr saved your settings, so the usual ones are in use. Update Syncr to get yours back."
                return
            }
            values = file.values
        } catch { loadWarning = "Your settings could not be read, so the usual ones are in use. Changing one saves them afresh." }
    }
    var textScale: CGFloat { CGFloat(values.textSize.rawValue) / 100 }
    // Canvas coordinates grow downwards; normalize the OS scroll direction so this
    // preference behaves the same regardless of the Mac's system scroll setting.
    package static func scrollMultiplier(natural: Bool, systemInverted: Bool) -> Float {
        (natural == systemInverted) ? -1 : 1
    }
    func canvasScroll(_ event: NSEvent) -> (Float, Float) {
        let factor = Self.scrollMultiplier(natural: values.naturalScroll, systemInverted: event.isDirectionInvertedFromDevice)
        return (Float(event.scrollingDeltaX) * factor, Float(event.scrollingDeltaY) * factor)
    }
    /// The system's setting, which checks of moving things replace.
    package var systemReducedMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    package var reducedMotion: Bool { values.reduceMotion || systemReducedMotion() }

    /// `quietly`: saved without telling the editors, for what changes nothing they show.
    package func update(quietly: Bool = false, _ change: (inout AppPreferenceValues) -> Void) throws {
        guard !unsupportedVersion else { throw NSError(domain: "SyncrPreferences", code: 1, userInfo: [NSLocalizedDescriptionKey: loadWarning!]) }
        var next = values; change(&next)
        guard next != values else { return }
        let data = try JSONEncoder().encode(File(values: next))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        values = next; loadWarning = nil
        if !quietly { NotificationCenter.default.post(name: Self.didChange, object: self) }
    }
    package func applyAppearance() {
        NSApp?.appearance = switch values.appearance {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}
