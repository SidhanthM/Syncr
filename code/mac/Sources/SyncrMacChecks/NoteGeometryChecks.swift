import Foundation
import SyncrCore
import SyncrMacKit

/// The page geometry the Mac view clamps to and zooms by.
@MainActor func noteGeometryChecks() throws {
    let legacy = NoteGeometry.legacy
    try check(legacy.isBarePage, "one auto-height page is drawn with no sheet on a desk")
    try check(legacy.hasLegacyPage && legacy.pages.count == 1 && legacy.bounds == CGRect(x: 0, y: 0, width: 4800, height: 3000), "legacy geometry is one 4800 page")
    try check(legacy.origin(ofSheet: "anything") == .zero, "a sheet that is no page is drawn inside the first page")
    try check(NoteGeometry.canvas.isCanvas && NoteGeometry.canvas.pages.isEmpty && NoteGeometry.canvas.bounds == .zero, "a canvas has no pages")

    try check(!NoteGeometry.canvas.isBarePage, "a canvas keeps its drawing")
    let sheet = NoteGeometry(pages: [NoteGeometry.Page(sheetId: "s", rect: CGRect(x: 0, y: 0, width: 4800, height: 3000), row: 0, autoHeight: true)])
    let open = sheet.penPaper(inkInMargins: true)!
    try check(open.minX < -100_000 && open.maxX > 100_000 && open.minY == 0, "the pen frame has no sides on a bare page, and keeps its top")
    let held = sheet.penPaper(inkInMargins: true, across: -450...2750)!
    try check(held.minX == -450 && held.maxX == 2750 && held.minY == 0, "held to a width, the pen frame has that width for sides")
    try check(sheet.penPaper(inkInMargins: false) == nil && NoteGeometry.canvas.penPaper(inkInMargins: true) == nil, "with ink in margins off the frame keeps the old 0...4800; a canvas has none")
    try check(PadFrame.usable(CGRect(x: -2000, y: -300, width: 3000, height: 2000), paper: open) == CGRect(x: -2000, y: 0, width: 3000, height: 1700),
              "so the frame follows the view into the left margin")
    try check(sheet.page(at: CGPoint(x: -500, y: 9000))?.sheetId == "s", "the page under a point, else the nearest")

    let view = CGSize(width: 1000, height: 600)
    let zoom = NoteGeometry.zoom(percent: 100, view: view)
    try check(abs(NoteGeometry.percent(zoom: zoom, view: view) - 100) < 0.01, "zoom percent round-trips")
    let range = NoteGeometry.canvas.zoomRange(view: view)
    try check(abs(NoteGeometry.percent(zoom: range.lowerBound, view: view) - 2) < 0.01 && abs(NoteGeometry.percent(zoom: range.upperBound, view: view) - 6400) < 0.5, "canvas zoom is 2% to 6400%")
    let notes = legacy.zoomRange(view: view)
    try check(abs(NoteGeometry.percent(zoom: notes.lowerBound, view: view) - 12) < 0.01 && abs(NoteGeometry.percent(zoom: notes.upperBound, view: view) - 1600) < 1, "a note is 12% to 1600%")
    try check(CanvasCamera.clamp(1e9) == 64.0 && CanvasCamera.clamp(1e-9) == 0.02, "the canvas camera stops at exactly 64 and 0.02")
}
