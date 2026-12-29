import AppKit
import SyncrCore

/// Canvas-space layer for margin notes and drawings. Clicks that miss them fall through to the canvas.
@MainActor package final class CompanionOverlay: NSView {
    package static func colour(_ value: InkColour) -> NSColor {
        // Plain ink is the quiet default: a muted mark, since colour means state.
        if value == .ink { return Paper.muted }
        return NSColor(name: nil) { @Sendable appearance in
            let rgba = NotePalette.colour(value, dark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua, highlighter: false)
            return NSColor(srgbRed: CGFloat(rgba.x), green: CGFloat(rgba.y), blue: CGFloat(rgba.z), alpha: 1)
        }
    }
    package override var isFlipped: Bool { true }
    package override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}
