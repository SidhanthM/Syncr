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

    let pages = layoutPages(pages: (1...3).map { PageExtent(sheetId: "p\($0)", width: 1600, height: 2263) }, mode: .double, gap: 20.6)
    let two = NoteGeometry(pages: pages.map { NoteGeometry.Page(sheetId: $0.sheetId, rect: CGRect(x: CGFloat($0.x), y: CGFloat($0.y), width: CGFloat($0.width), height: CGFloat($0.height)), row: Int($0.row), autoHeight: false) })
    try check(two.page(forSheet: "p3")?.row == 1 && !two.hasLegacyPage, "double layout puts page 3 on the second row")
    try check(!two.isBarePage && !NoteGeometry.canvas.isBarePage, "paged notes and canvases keep their drawing")
    let sheet = NoteGeometry(pages: [NoteGeometry.Page(sheetId: "s", rect: CGRect(x: 0, y: 0, width: 4800, height: 3000), row: 0, autoHeight: true)])
    let open = sheet.penPaper(inkInMargins: true)!
    try check(open.minX < -100_000 && open.maxX > 100_000 && open.minY == 0, "the pen frame has no sides on a bare page, and keeps its top")
    try check(sheet.penPaper(inkInMargins: false) == nil, "with ink in margins off the frame keeps the old 0...4800")
    try check(two.penPaper(inkInMargins: true) == two.bounds && two.penPaper(inkInMargins: false) == two.bounds && NoteGeometry.canvas.penPaper(inkInMargins: false) == nil,
              "paged notes keep their paper either way; a canvas has none")
    try check(PadFrame.usable(CGRect(x: -2000, y: -300, width: 3000, height: 2000), paper: open) == CGRect(x: -2000, y: 0, width: 3000, height: 1700),
              "so the frame follows the view into the left margin")
    try check(two.page(at: CGPoint(x: 1700, y: 100))?.sheetId == "p2" && two.page(at: CGPoint(x: -500, y: 9000))?.sheetId == "p3", "the page under a point, else the nearest")
    try check(abs(two.bounds.width - 3220.6) < 0.1, "bounds are the union of the rows")

    let view = CGSize(width: 1000, height: 600)
    let zoom = NoteGeometry.zoom(percent: 100, view: view)
    try check(abs(NoteGeometry.percent(zoom: zoom, view: view) - 100) < 0.01, "zoom percent round-trips")
    let range = NoteGeometry.canvas.zoomRange(view: view)
    try check(abs(NoteGeometry.percent(zoom: range.lowerBound, view: view) - 2) < 0.01 && abs(NoteGeometry.percent(zoom: range.upperBound, view: view) - 6400) < 0.5, "canvas zoom is 2% to 6400%")
    let notes = legacy.zoomRange(view: view)
    try check(abs(NoteGeometry.percent(zoom: notes.lowerBound, view: view) - 12) < 0.01 && abs(NoteGeometry.percent(zoom: notes.upperBound, view: view) - 1600) < 1, "a note is 12% to 1600%")
    try check(CanvasCamera.clamp(1e9) == 64.0 && CanvasCamera.clamp(1e-9) == 0.02, "the canvas camera stops at exactly 64 and 0.02")
    // A ruling is 1.5 xnotes px thick and a dot 2.0 px in radius, at 1600 / 1240.157 note units to the px; lines sit at whole spacings.
    let lines = PagePaper.ruling(pattern: 1, width: 200, height: 100, spacing: 40)!
    try check(lines.positions.count == 8, "two rulings inside a page 100 high, spaced 40")
    try check(abs(lines.positions[0].y - (40 - 0.96765)) < 0.001 && abs(lines.positions[2].y - (40 + 0.96765)) < 0.001 && abs(lines.positions[4].y - (80 - 0.96765)) < 0.001,
              "a ruling is 1.9353 units thick (\(lines.positions[0].y), \(lines.positions[2].y))")
    let dots = PagePaper.ruling(pattern: 2, width: 100, height: 60, spacing: 40)!
    try check(dots.positions.count == 2 * 9 && abs(dots.positions[1].x - (40 + 2.5804)) < 0.001 && dots.positions[0] == SIMD2<Float>(40, 40),
              "a dot's radius is 2.5804 units (\(dots.positions.count), \(dots.positions[1].x))")
    let exact = PagePaper.ruling(pattern: 1, width: 200, height: 80, spacing: 40)!
    try check(exact.positions.count == 4, "a ruling that would sit on the bottom edge is not drawn")
    let fitted = two.fitting(two.pages[0], .width, view: view)
    try check(abs(fitted.visibleSize(view).x - Float(1600 + 2 * NoteGeometry.sideMargin)) < 0.1, "fit width shows the page and its side margins")
    try check(two.currentPage(in: CGRect(x: 1700, y: 0, width: 800, height: 600))?.sheetId == "p2", "the current page is the one most in view")

    var inside = Viewport(left: -900, top: -900, zoom: 2)
    inside.clamp(pixels: view, geometry: two, scrollBottom: 0)
    try check(inside.top == Float(-NoteGeometry.verticalMargin) && inside.left > -900, "a page view stops a margin above the first row")
    let flat = NoteGeometry(pages: [NoteGeometry.Page(sheetId: "a", rect: CGRect(x: 0, y: 0, width: 1600, height: 2263), row: 0, autoHeight: false)])
    var wide = Viewport(left: 5, top: 0, zoom: 0.2)
    wide.clamp(pixels: view, geometry: flat, scrollBottom: 0)
    try check(abs((wide.left + wide.visibleSize(view).x / 2) - 800) < 0.1, "a page narrower than the view is centred")

    var options = NewNoteOptions()
    try check(abs((options.extent?.width ?? 0) - 1600) < 0.1 && abs((options.extent?.height ?? 0) - 2262.9) < 0.2, "the New note sheet defaults to A4 portrait")
    options.landscape = true
    try check(abs((options.extent?.width ?? 0) - 2262.9) < 0.2, "landscape swaps the sides")
    options.size = "Custom"; options.customWidthMM = 5
    try check(options.extent == nil, "a custom side under 10 mm is refused")
}
