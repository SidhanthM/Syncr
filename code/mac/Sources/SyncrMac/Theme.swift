import AppKit
import os
import SyncrCore

/// The core's theme record; `Theme` here is the window's colours.
package typealias CoreTheme = SyncrCore.Theme

private func startingPalette(dark: Bool) -> ThemePalette { themePalette(theme: presetThemes().first { $0.dark == dark }!) }
/// The chosen dark and light themes' colours. A lock, because AppKit resolves a dynamic colour on whichever thread draws.
private let chosenPalettes = OSAllocatedUnfairLock(uncheckedState: (dark: startingPalette(dark: true), light: startingPalette(dark: false)))
private func isDark(_ appearance: NSAppearance) -> Bool { appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

/// What surrounds a note, in the chosen themes (themes-v1): the dark one in dark appearance, the light one in light. The page and
/// what is written on it are `Paper`; a surface that floats over the page is themed, ground and words both.
@MainActor package enum Theme {
    private static func dynamic(_ pick: @escaping @Sendable (ThemePalette) -> UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let dark = isDark(appearance)
            return NSColor(argb: chosenPalettes.withLockUnchecked { pick(dark ? $0.dark : $0.light) })
        }
    }
    package static func use(dark: ThemePalette, light: ThemePalette) { chosenPalettes.withLockUnchecked { $0 = (dark, light) } }
    /// Draws every window again after the chosen colours changed. A dynamic colour resolves afresh on each draw; what keeps a
    /// resolved one (a layer's `cgColor`, a tinted picture, styled text) is redone by the hook that handles light and dark.
    package static func repaint(_ windows: [NSWindow]? = nil) {
        func redo(_ view: NSView) {
            view.viewDidChangeEffectiveAppearance()
            view.needsDisplay = true
            view.subviews.forEach(redo)
        }
        for window in windows ?? NSApp?.windows ?? [] {
            let ground = window.backgroundColor
            window.backgroundColor = .clear; window.backgroundColor = ground
            if let root = window.contentView?.superview ?? window.contentView { redo(root) }
        }
    }

    /// Panels, Settings, sheets' grounds and the bottom bar.
    package static let panel = dynamic { $0.panel }
    /// The file tree, and wells sunk into a panel.
    package static let well = dynamic { $0.sidebar }
    /// What sits on a panel, like keycaps.
    static let raised = dynamic { $0.raised }
    /// Floating chrome and the chosen part of a strip.
    package static let lifted = dynamic { $0.lifted }
    /// Menus and dialogs.
    package static let highest = dynamic { $0.highest }
    /// The selected row.
    package static let selected = dynamic { $0.selected }
    package static let ink = dynamic { $0.text }
    static let soft = dynamic { $0.soft }
    /// Labels, hints, inactive controls.
    static let muted = dynamic { $0.quiet }
    static let hairline = dynamic { $0.hairline }
    static let hairlineStrong = dynamic { $0.hairlineStrong }
    static let hover = dynamic { $0.hover }
    static let pressed = dynamic { $0.pressed }
    /// What dims the window behind the Settings panel.
    static let scrim = dynamic { $0.scrim }
    /// The button that goes ahead and a switch that is on, and the words or knob on it.
    package static let button = dynamic { $0.button }
    static let buttonText = dynamic { $0.buttonText }
    package static let connected = dynamic { $0.connected }
    /// Errors, a pairing code wanted.
    static let needsYou = dynamic { $0.needsYou }
    /// What is chosen or focused. A mark, never text.
    package static let accent = dynamic { $0.accent }
    static let accentSoft = dynamic { $0.accentSoft }
    /// The link is down, and actions that delete.
    static let disconnected = dynamic { $0.disconnected }

    static let font = NSFont.systemFont(ofSize: 12.5)
    static let smallFont = NSFont.systemFont(ofSize: 11.5)
    /// The companion's voice: the system serif (New York).
    static func serif(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        return base.fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: size) } ?? base
    }
    /// Group labels in the tree and the right pane: small, uppercase, tracked.
    static func groupLabel(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text.uppercased(), attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .kern: 0.9, .foregroundColor: muted])
    }
}

/// The page and what is drawn straight on it (`PaperColours`), the same on the phone. Dark or light with the appearance; no theme
/// changes it.
@MainActor package enum Paper {
    private static func dynamic(_ argb: @escaping @Sendable (Bool) -> UInt32) -> NSColor {
        NSColor(name: nil) { appearance in NSColor(argb: argb(isDark(appearance))) }
    }
    package static let page = dynamic { PaperColours.page($0) }
    package static let ink = dynamic { PaperColours.ink($0) }
    static let soft = dynamic { PaperColours.soft($0) }
    static let muted = dynamic { PaperColours.muted($0) }
    static let hairline = dynamic { PaperColours.hairline($0) }
    static let hairlineStrong = dynamic { PaperColours.hairlineStrong($0) }
    static let hover = dynamic { PaperColours.hover($0) }
    static let wash = dynamic { PaperColours.wash($0) }
    static let accent = dynamic { PaperColours.accent($0) }
    static let accentSoft = dynamic { PaperColours.accentSoft($0) }
    /// Behind `==marked==` words.
    static let highlight = dynamic { PaperColours.highlight($0) }
    static let needsYou = dynamic { PaperColours.needsYou($0) }
    static let connected = dynamic { PaperColours.connected($0) }
    static let disconnected = dynamic { PaperColours.disconnected($0) }
}

extension NSTextField {
    /// The page's caret and selection in place of the system's, once this field has the field editor.
    func dressPageEditor() {
        guard let editor = currentEditor() as? NSTextView else { return }
        editor.insertionPointColor = Paper.ink
        editor.selectedTextAttributes = [.backgroundColor: Paper.accent.withAlphaComponent(0.34)]
    }
}

extension NSColor {
    convenience init(argb: UInt32) {
        self.init(srgbRed: CGFloat((argb >> 16) & 255) / 255, green: CGFloat((argb >> 8) & 255) / 255,
                  blue: CGFloat(argb & 255) / 255, alpha: CGFloat(argb >> 24) / 255)
    }
}

/// A view that paints a themed fill and optional hairlines, refreshed on appearance change.
package class ThemedView: NSView {
    package var fill: NSColor? { didSet { needsDisplay = true } }
    var bottomLine = false
    var topLine = false
    var rightLine = false
    var radius: CGFloat = 0
    /// A hairline round the whole view, drawn (a layer's border would keep an old theme's colour).
    var edge: NSColor?
    package override var isFlipped: Bool { true }
    package override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance(); needsDisplay = true
    }
    package override func draw(_ dirtyRect: NSRect) {
        if let fill { fill.setFill(); NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill() }
        if let edge { edge.setStroke(); NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius).stroke() }
        Theme.hairline.setFill()
        if bottomLine { NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill() }
        if topLine { NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill() }
        if rightLine { NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill() }
    }
}
