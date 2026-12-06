import AppKit
import SyncrCore
import SyncrMacKit

/// A view that is only numbers: what `NoteViewportController` asks, and what it was told.
@MainActor private final class FakeViewportHost: NoteViewportHost {
    var geometry: NoteGeometry
    var viewSize = CGSize(width: 1200, height: 800)
    var drawableSize: CGSize { CGSize(width: viewSize.width * 2, height: viewSize.height * 2) }
    var documentColumn: NoteDocumentColumn?
    var documentPointsPerUnit: CGFloat?
    var lowestInk: Float = 0
    var inkAcross: ClosedRange<Float> = 0...0
    var hasWindow = false
    var scrollIsMomentum = false
    var shownNote: String? = "note"
    var kept: NoteGeometry.View?
    var viewportChanges = 0, redraws = 0, sheetChanges = 0
    init(_ geometry: NoteGeometry) { self.geometry = geometry }
    func keepPageView(_ view: NoteGeometry.View, for note: String) { kept = view; geometry.view = view }
    func viewportChanged() { viewportChanges += 1 }
    func requestRedraw() { redraws += 1 }
    func currentSheetChanged() { sheetChanges += 1 }
}

/// Lets timers and queued work run for `seconds`.
@MainActor private func settle(_ seconds: Double = 0.4) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
}

private func pagedGeometry(flip: Bool = false) -> NoteGeometry {
    let pages = (0..<3).map { i in
        NoteGeometry.Page(sheetId: "p\(i + 1)", rect: flip ? CGRect(x: i * 2000, y: 0, width: 1600, height: 2300) : CGRect(x: 0, y: i * 2400, width: 1600, height: 2300),
                          row: i, autoHeight: false)
    }
    return NoteGeometry(pages: pages, view: NoteGeometry.View(flip: flip))
}

/// The pinch, the pull, the flip and the centring, driven as numbers: no view, no window, no event.
@MainActor func noteViewportControllerChecks() throws {
    let host = FakeViewportHost(pagedGeometry())
    let mover = NoteViewportController(canvasSession: CanvasSession())
    mover.host = host
    var added = 0
    mover.onAddPageAtEnd = { added += 1 }
    func close(_ a: Float, _ b: Float, _ tolerance: Float = 0.05) -> Bool { abs(a - b) <= tolerance }
    mover.reset(opening: true)
    mover.pagesKnown(host.geometry)
    let fitWidth = NoteGeometry.zoom(visibleWidth: Float(1600 + 2 * NoteGeometry.sideMargin), view: host.viewSize)
    try check(close(mover.viewport.zoom, fitWidth, 0.001) && mover.currentSheet == "p1", "viewport: a note just opened is fitted to its first page's width")
    let opened = mover.viewport
    mover.pagesKnown(host.geometry)
    try check(mover.viewport == opened && host.viewportChanges > 0 && host.sheetChanges == 1, "viewport: fitted once, and the host was told")

    // A pinch keeps the point under it where it was, and one let go near the page's width settles on it.
    mover.move(0, 500)
    let size = host.viewSize, point = CGPoint(x: 900, y: 200)
    func under(_ v: Viewport) -> (Float, Float) {
        let visible = v.visibleSize(size)
        return (v.left + Float(point.x / size.width) * visible.x, v.top + Float(1 - point.y / size.height) * visible.y)
    }
    let anchor = under(mover.viewport), from = mover.viewport.zoom
    mover.pinchBegan(at: point); mover.pinchChanged(magnification: 0.5)
    try check(close(mover.viewport.zoom, from * 1.5, 0.001) && close(under(mover.viewport).0, anchor.0, 0.5) && close(under(mover.viewport).1, anchor.1, 0.5),
              "viewport: a pinch zooms about the point under the fingers")
    mover.pinchChanged(magnification: 0.03); mover.pinchEnded()
    try check(close(mover.viewport.zoom, from, 0.001), "viewport: a pinch let go near the page's width snaps to it")
    let still = mover.viewport
    mover.pinchBegan(at: CGPoint(x: -5, y: 200)); mover.pinchChanged(magnification: 1); mover.pinchEnded()
    try check(mover.viewport == still, "viewport: a pinch that begins outside the page area does nothing")

    // The pull past the end: coasting does not pull, a short pull asks for nothing, a long one for one page.
    mover.move(0, 100_000)
    host.scrollIsMomentum = true
    for _ in 0..<20 { mover.scroll(x: 0, y: 100) }
    mover.scrollEnded()
    try check(added == 0, "viewport: the trackpad's coasting pulls nothing")
    host.scrollIsMomentum = false
    mover.scroll(x: 0, y: 30); mover.scrollEnded()
    try check(added == 0, "viewport: a short pull asks for no page")
    for _ in 0..<20 { mover.scroll(x: 0, y: 100) }
    mover.scrollEnded()
    try spinMainLoop("spring back", timeout: 2) { added == 1 }
    settle()   // the spring back

    // Page navigation, the layout and the flip.
    mover.goToPage("p1"); try check(mover.currentSheet == "p1", "viewport: go to a page")
    mover.stepPage(1); try check(mover.currentSheet == "p2", "viewport: step a page")
    mover.stepPage(10); try check(mover.currentSheet == "p3", "viewport: stepping stops at the last page")
    host.geometry = pagedGeometry(flip: true)
    mover.goToPage("p1")
    try check(mover.currentSheet == "p1", "viewport: a flipped note shows the first row")
    // A row fitted whole is against both of its sides, so a sideways gesture on it is a pull from the first movement.
    func pullSideways(_ dx: Float) {
        for _ in 0..<14 { mover.scroll(x: dx, y: 0) }
        mover.scrollEnded()
        settle()
    }
    pullSideways(80); try check(mover.currentSheet == "p2" && added == 1, "viewport: a pull sideways turns to the next row (\(mover.currentSheet ?? "-"), \(added))")
    pullSideways(-80); try check(mover.currentSheet == "p1", "viewport: and back")
    pullSideways(80); pullSideways(80); pullSideways(80)
    try check(mover.currentSheet == "p3" && added == 2, "viewport: past the last row a pull asks for a page (\(added))")
    mover.setPageView(NoteGeometry.View(mode: .double, flip: false))
    try check(host.kept == NoteGeometry.View(mode: .double, flip: false), "viewport: the layout is kept for the note")
    settle(0.1)

    // The centred document view follows the view's size until the reader pans.
    host.geometry = .legacy
    host.documentColumn = NoteDocumentColumn(left: 100, right: 1500, textBottom: 4000)
    mover.documentView()
    func centred(_ zoom: Float) -> Float {
        Float(CompanionMarginLayout.centeredLeft(columnLeft: 100, columnRight: 1500, visibleWidth: CGFloat(Viewport(zoom: zoom).visibleSize(host.viewSize).x)))
    }
    try check(mover.viewport.zoom == 1.5 && close(mover.viewport.left, centred(1.5)) && mover.viewport.left < 0, "viewport: the document view centres the column")
    host.viewSize = CGSize(width: 1600, height: 800); mover.recentre()
    try check(close(mover.viewport.left, centred(1.5)), "viewport: a wider view keeps it centred")
    mover.zoomIn()
    try check(close(mover.viewport.left, centred(mover.viewport.zoom)), "viewport: so does a zoom")
    mover.scroll(x: 0, y: 100)
    let panned = mover.viewport.left
    host.viewSize = CGSize(width: 1200, height: 800); mover.recentre()
    try check(mover.viewport.left == panned, "viewport: once the reader has scrolled, the view stops following")
    // A column nearly as wide as the page (readable line length off): the view still reaches its right-hand cards.
    host.documentColumn = NoteDocumentColumn(left: 100, right: 4708, textBottom: 4000)
    mover.move(100_000, 0)
    let reach = mover.viewport.left + mover.viewport.visibleSize(host.drawableSize).x
    try check(reach >= Float(4708 + 140 + MarginCard.width + 20) - 1, "viewport: the right-hand cards of a wide column can be panned to (\(reach))")
    // A bare page's margins: one view past either edge of the page, or of the ink out there.
    host.geometry = .legacy
    func across() -> (Float, Float, Float) {
        mover.move(-1_000_000, 0); let lo = mover.viewport.left
        mover.move(1_000_000, 0); return (lo, mover.viewport.left, mover.viewport.visibleSize(host.drawableSize).x)
    }
    var (lo, hi, width) = across()
    try check(abs(lo - min(-width, 100 - 140 - Float(MarginCard.width) - 20)) < 1 && abs(hi - 4800) < 1, "viewport: a bare page pans into both margins (\(lo), \(hi), \(width))")
    host.inkAcross = -9000...12_000
    (lo, hi, width) = across()
    try check(abs(lo - (-9000 - width)) < 1 && abs(hi - 12_000) < 1, "viewport: and a view past the ink out there (\(lo), \(hi))")
    host.inkAcross = 0...0
    // Ink in margins off: only as far as the page, and the ink already beyond it.
    try AppPreferences.shared.update { $0.inkInMargins = false }
    (lo, hi, width) = across()
    try check(abs(lo - (100 - 140 - Float(MarginCard.width) - 20)) < 1 && hi + width <= max(4800, 4708 + 140 + Float(MarginCard.width) + 20) + 1, "viewport: margins closed (\(lo), \(hi))")
    host.inkAcross = -9000...12_000
    (lo, hi, width) = across()
    try check(abs(lo - -9000) < 1 && abs(hi + width - 12_000) < 1, "viewport: but the ink already out there can still be reached (\(lo), \(hi))")
    host.inkAcross = 0...0
    try AppPreferences.shared.update { $0.inkInMargins = true }
    // Readable line length off: the document view shows text at its normal size, and a resize keeps it there.
    host.documentPointsPerUnit = DocumentLayout.normalPointsPerUnit
    host.viewSize = CGSize(width: 1200, height: 800); mover.documentView()
    func onScreen() -> CGFloat { host.viewSize.width / CGFloat(mover.viewport.visibleSize(host.viewSize).x) }
    try check(abs(onScreen() - DocumentLayout.normalPointsPerUnit) < 0.0005, "viewport: the document view holds the text at normal size (\(onScreen()))")
    for next in [CGSize(width: 700, height: 800), CGSize(width: 1900, height: 700)] {
        let old = host.viewSize; host.viewSize = next; mover.viewResized(from: old); mover.recentre()
        try check(abs(onScreen() - DocumentLayout.normalPointsPerUnit) < 0.0005, "viewport: and keeps it at \(next.width) wide (\(onScreen()))")
    }
    mover.zoomIn()
    let zoomed = onScreen()
    let old = host.viewSize; host.viewSize = CGSize(width: 1000, height: 800); mover.viewResized(from: old)
    try check(abs(onScreen() - zoomed) < 0.0005, "viewport: a size the reader zoomed to is kept through a resize too")
    host.documentPointsPerUnit = nil; host.viewSize = CGSize(width: 1200, height: 800)
    host.documentColumn = nil; mover.documentClosed()
    try check(mover.viewport.left >= 0, "viewport: with the document gone no space is shown left of the paper")
    // The line the caret is on is brought in only when it is within 30 units of an edge or past it.
    mover.viewport = Viewport(left: 0, top: 1000, zoom: 1)
    mover.keepVisible(CGRect(x: 0, y: 1100, width: 10, height: 50), visibleHeight: 600)
    try check(mover.viewport.top == 1000, "viewport: a line well inside the view moves nothing")
    mover.keepVisible(CGRect(x: 0, y: 2000, width: 10, height: 50), visibleHeight: 600)
    try check(mover.viewport.top == 1510, "viewport: a line below is brought up to 60 units from the bottom")
    mover.keepVisible(CGRect(x: 0, y: 1520, width: 10, height: 50), visibleHeight: 600)
    try check(mover.viewport.top == 1460, "viewport: a line at the top gets 60 units above it")
}
