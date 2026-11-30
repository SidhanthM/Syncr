import Foundation
import SyncrCore
import SyncrMacKit

/// Look-and-ink v1: the Mac's colour for a custom ink. The core runs the shared OKLCH vectors and tests that strokes keep the
/// look they were drawn with.
@MainActor func inkChecks() throws {
    // The Mac draws a custom ink as chosen in both themes; near-black and near-white greys take the window's ink.
    let teal = Oklch(l: 0.7, c: 0.12, h: 200)
    for dark in [false, true] {
        let want = NotePalette.rgba(oklchToSrgb(ink: teal))
        try check(MeshRenderer.colour(.ink, custom: teal, dark: dark, highlighter: false) == want, "custom ink as chosen (dark \(dark))")
        let grey = Oklch(l: 0.15, c: 0, h: 0)
        try check(MeshRenderer.colour(.ink, custom: grey, dark: dark, highlighter: false) == MeshRenderer.colour(.ink, dark: dark, highlighter: false),
                  "near-black takes the window ink (dark \(dark))")
        let marker = MeshRenderer.colour(.ink, custom: teal, dark: dark, highlighter: true)
        try check(marker.w == Float(NotePalette.highlighterAlpha) / 255 && marker.x == want.x, "highlighter keeps the custom ink at marker alpha")
    }
    try check(MeshRenderer.colour(.red, dark: false, highlighter: false) == NotePalette.colour(.red, dark: false, highlighter: false), "named inks unchanged")
    print("Ink checks: OK (custom ink colour)")
}
