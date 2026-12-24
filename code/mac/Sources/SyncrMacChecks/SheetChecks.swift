import AppKit
import Foundation
import SyncrMacKit
import SyncrCheckKit

/// Every themed sheet in light and dark, written as PNGs (`--sheet-shots <folder>`). Nothing goes on screen.
@MainActor func sheetScreenshots(into folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let shots: [(String, () -> NSView?)] = [
        ("prompt-rename", { SheetDialog.debugSurface(title: "Rename note", detail: nil, field: "Basic note", ok: "Rename", destructive: false) }),
        ("confirm-delete", { SheetDialog.debugSurface(title: "Delete notebook “Daily”?", detail: "Its notes move to the Inbox.", field: nil, ok: "Delete Notebook", destructive: true) }),
        ("confirm-delete-note", { SheetDialog.debugSurface(title: "Delete “Hashing” for good?", detail: "It goes from this Mac and from Galaxy S23. Nothing can bring it back.", field: nil, ok: "Delete for good", destructive: true, keeps: true) }),
        ("buttons", { SheetKit.debugButtons() }),
    ]
    for (name, make) in shots {
        for dark in [false, true] {
            guard let view = make(), let rep = SheetKit.snapshot(view, dark: dark), let png = rep.representation(using: .png, properties: [:]) else { continue }
            try png.write(to: folder.appendingPathComponent("\(name)\(dark ? "-dark" : "").png"))
        }
    }
    print("sheet screenshots written to \(folder.path)")
}
