import AppKit
import Foundation
import SyncrMacKit
import SyncrCheckKit

/// The size controls the New note and Page size sheets share: a named size fills the fields, typing makes it Custom, the
/// orientation turns a named size or swaps typed sides, and an out-of-range side is marked.
@MainActor private func pageSizeControlChecks() throws {
    var start = NewNoteOptions(); start.size = "A4"
    let controls = PageSizeControls(options: start)
    try check(controls.debugFields.0 == "210" && controls.debugFields.1 == "297" && !controls.debugFields.2, "A4 portrait shows 210 × 297")
    controls.debugTurn(landscape: true)
    try check(controls.options.landscape && controls.debugFields.0 == "297" && controls.debugFields.1 == "210", "landscape turns the named size")
    controls.debugType("300", "200")
    try check(controls.options.size == "Custom" && controls.options.customWidthMM == 300 && controls.options.customHeightMM == 200, "typing makes the size Custom")
    try check(controls.debugFields.2, "a wider custom page reads as landscape")
    controls.debugTurn(landscape: false)
    try check(controls.options.customWidthMM == 200 && controls.options.customHeightMM == 300, "turning a custom page swaps its sides")
    controls.debugType("5", "300")
    try check(controls.debugFields.3 && controls.options.extent == nil, "a side under 10 mm is marked and has no extent")
    controls.debugType("148", "210")
    controls.debugPick("Letter")
    try check(controls.options.size == "Letter" && !controls.options.landscape && controls.debugFields.0 == "215.9", "leaving Custom keeps its orientation and fills the named sides")
}

/// Every themed sheet in light and dark, written as PNGs (`--sheet-shots <folder>`). Nothing goes on screen.
@MainActor func sheetScreenshots(into folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var plain = NewNoteOptions()
    var lined = NewNoteOptions(); lined.template = "lines"; lined.paper = [252, 247, 232]; lined.patternColour = [70, 120, 190]; lined.patternOpacity = 0.45
    var custom = NewNoteOptions(); custom.size = "Custom"; custom.customWidthMM = 5; custom.template = "dots"
    plain.title = "Untitled"
    let shots: [(String, () -> NSView?)] = [
        ("new-note-blank", { NewNoteSheet(options: plain, notebook: "Daily").debugSurface }),
        ("new-note-lined", { NewNoteSheet(options: lined, notebook: nil).debugSurface }),
        ("new-note-custom-invalid", { NewNoteSheet(options: custom, notebook: "Stanford").debugSurface }),
        ("page-size", { PageSizeSheet().debugSurface }),
        ("prompt-rename", { SheetDialog.debugSurface(title: "Rename note", detail: nil, field: "Basic note", ok: "Rename", destructive: false) }),
        ("confirm-delete", { SheetDialog.debugSurface(title: "Delete notebook “Daily”?", detail: "Its notes move to the Inbox.", field: nil, ok: "Delete Notebook", destructive: true) }),
    ]
    for (name, make) in shots {
        for dark in [false, true] {
            guard let view = make(), let rep = SheetKit.snapshot(view, dark: dark), let png = rep.representation(using: .png, properties: [:]) else { continue }
            try png.write(to: folder.appendingPathComponent("\(name)\(dark ? "-dark" : "").png"))
        }
    }
    print("sheet screenshots written to \(folder.path)")
}

@MainActor let sheetSuite: [Check] = [
    Check("sheets.page-size-controls", "sheets") { try pageSizeControlChecks() },
]
