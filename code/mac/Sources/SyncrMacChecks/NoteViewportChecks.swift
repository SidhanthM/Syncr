import AppKit
import SyncrCore
import SyncrMacKit

/// A view that is only numbers: what `NoteViewportController` asks, and what it was told.
@MainActor final class FakeViewportHost: NoteViewportHost {
    var geometry: NoteGeometry
    var viewSize = CGSize(width: 1200, height: 800)
    var drawableSize: CGSize { CGSize(width: viewSize.width * 2, height: viewSize.height * 2) }
    var documentColumn: NoteDocumentColumn?
    var documentPointsPerUnit: CGFloat?
    var lowestInk: Float = 0
    var inkAcross: ClosedRange<Float>?
    var cardsAcross: ClosedRange<Float>?
    var hasWindow = false
    var scrollIsMomentum = false
    var viewportChanges = 0, redraws = 0
    init(_ geometry: NoteGeometry) { self.geometry = geometry }
    func viewportChanged() { viewportChanges += 1 }
    func requestRedraw() { redraws += 1 }
}

/// The pinch and the centring, driven as numbers: no view, no window, no event.
@MainActor func noteViewportControllerChecks() throws {
    let host = FakeViewportHost(.legacy)
    let mover = NoteViewportController(canvasSession: CanvasSession())
    mover.host = host
    func close(_ a: Float, _ b: Float, _ tolerance: Float = 0.05) -> Bool { abs(a - b) <= tolerance }
    mover.reset()
    try check(mover.viewport == Viewport() && host.viewportChanges > 0, "viewport: a note just opened starts at its first view, and the host was told")

    // A pinch keeps the point under it where it was.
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
    mover.pinchEnded()
    let still = mover.viewport
    mover.pinchBegan(at: CGPoint(x: -5, y: 200)); mover.pinchChanged(magnification: 1); mover.pinchEnded()
    try check(mover.viewport == still, "viewport: a pinch that begins outside the page area does nothing")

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
    host.viewSize = CGSize(width: 1200, height: 800); mover.recentre()
    mover.scroll(x: 0, y: 100)
    let panned = mover.viewport.left
    host.viewSize = CGSize(width: 1000, height: 800); mover.recentre()
    try check(mover.viewport.left == panned, "viewport: once the reader has scrolled, the view stops following")
    // A column nearly as wide as the page (readable line length off): the view still reaches its right-hand cards.
    let fixed = NoteGeometry(pages: [.init(sheetId: "s", rect: CGRect(x: 0, y: 0, width: 4800, height: 3000), row: 0, autoHeight: false)])
    host.geometry = fixed
    host.viewSize = CGSize(width: 1200, height: 800)
    host.documentColumn = NoteDocumentColumn(left: 100, right: 4708, textBottom: 4000)
    mover.move(100_000, 0)
    let reach = mover.viewport.left + mover.viewport.visibleSize(host.drawableSize).x
    try check(reach >= Float(4708 + 140 + ThreadCard.marginWidth + 20) - 1, "viewport: the right-hand cards of a wide column can be panned to (\(reach))")
    // A fixed-size page's margins: one view past either edge of the page, or of the ink out there.
    host.geometry = fixed
    func across() -> (Float, Float, Float) {
        mover.move(-1_000_000, 0); let lo = mover.viewport.left
        mover.move(1_000_000, 0); return (lo, mover.viewport.left, mover.viewport.visibleSize(host.drawableSize).x)
    }
    var (lo, hi, width) = across()
    try check(abs(lo - min(-width, 100 - 140 - Float(ThreadCard.marginWidth) - 20)) < 1 && abs(hi - 4800) < 1, "viewport: a fixed-size page pans into both margins (\(lo), \(hi), \(width))")
    host.inkAcross = -9000...12_000
    (lo, hi, width) = across()
    try check(abs(lo - (-9000 - width)) < 1 && abs(hi - 12_000) < 1, "viewport: and a view past the ink out there (\(lo), \(hi))")
    host.inkAcross = nil
    // Ink in margins off: only as far as the page, and the ink already beyond it.
    try AppPreferences.shared.update { $0.inkInMargins = false }
    (lo, hi, width) = across()
    try check(abs(lo - (100 - 140 - Float(ThreadCard.marginWidth) - 20)) < 1 && hi + width <= max(4800, 4708 + 140 + Float(ThreadCard.marginWidth) + 20) + 1, "viewport: margins closed (\(lo), \(hi))")
    host.inkAcross = -9000...12_000
    (lo, hi, width) = across()
    try check(abs(lo - -9000) < 1 && abs(hi + width - 12_000) < 1, "viewport: but the ink already out there can still be reached (\(lo), \(hi))")
    host.inkAcross = nil
    try AppPreferences.shared.update { $0.inkInMargins = true }
    try sidewaysChecks(host: host, mover: mover)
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

/// L14: a bare page is as wide as the window shows at the document view's zoom, and no wider.
@MainActor private func sidewaysChecks(host: FakeViewportHost, mover: NoteViewportController) throws {
    func close(_ a: Float, _ b: Float, _ tolerance: Float = 0.5) -> Bool { abs(a - b) <= tolerance }
    host.geometry = .legacy; host.documentPointsPerUnit = nil
    host.viewSize = CGSize(width: 1200, height: 800)
    host.documentColumn = NoteDocumentColumn(left: 100, right: 2200, textBottom: 4000)
    mover.documentView()
    let home = mover.viewport.left, doc = mover.viewport.zoom
    try check(close(home, mover.sidewaysSpan!.lowerBound) && home < 0, "sideways: the width is what the window shows at the document view's zoom, centred on the column")
    // At that zoom nothing moves sideways, by scroll, pad or a push of any size.
    for dx: Float in [-500, 500, -100_000, 100_000] { mover.scroll(x: dx, y: 0) }
    mover.padScroll(dx: 4000, dy: 0); mover.padScroll(dx: -9000, dy: 0); mover.move(-1_000_000, 0); mover.move(1_000_000, 0)
    try check(close(mover.viewport.left, home) && mover.viewport.zoom == doc, "sideways: at the document view's zoom a sideways scroll does nothing (\(mover.viewport.left) for \(home))")
    mover.scroll(x: 0, y: 300)
    try check(mover.viewport.top > 0 && close(mover.viewport.left, home), "sideways: a vertical scroll still moves, and only it")
    // Zoomed in the view pans within the width, never past it.
    mover.zoomIn(); mover.zoomIn()
    let span = mover.sidewaysSpan!, size = mover.viewport.visibleSize(host.viewSize).x
    mover.move(-1_000_000, 0); let lo = mover.viewport.left
    mover.move(1_000_000, 0); let hi = mover.viewport.left
    try check(close(lo, span.lowerBound) && close(hi + size, span.upperBound) && hi > lo, "sideways: zoomed in it pans from edge to edge of the width (\(lo)...\(hi + size))")
    // Zoomed out it stays centred, with nothing to pan to.
    for _ in 0..<5 { mover.zoomOut() }
    let wide = mover.viewport.visibleSize(host.viewSize).x, centre = (span.lowerBound + span.upperBound) / 2
    mover.move(5000, 0)
    try check(wide > span.upperBound - span.lowerBound && close(mover.viewport.left + wide / 2, centre), "sideways: zoomed out it stays centred on the width")
    // A resize recomputes the width.
    mover.documentView()
    host.viewSize = CGSize(width: 1600, height: 800); mover.recentre()
    try check(close(mover.viewport.left, mover.sidewaysSpan!.lowerBound), "sideways: a window that grows takes the width with it")
    host.viewSize = CGSize(width: 1200, height: 800); mover.recentre()
    // Ink beyond the width stays reachable; ink inside it adds nothing.
    host.inkAcross = -3000...5000
    mover.documentView(); mover.zoomIn()
    mover.move(-1_000_000, 0); let farLeft = mover.viewport.left
    mover.move(1_000_000, 0); let farRight = mover.viewport.left + mover.viewport.visibleSize(host.viewSize).x
    try check(close(farLeft, -3000) && close(farRight, 5000), "sideways: ink beyond the width can still be reached (\(farLeft)...\(farRight))")
    host.inkAcross = 100...400
    try check(close(mover.sidewaysSpan!.lowerBound, home), "sideways: ink inside the width adds nothing to it")
    host.inkAcross = nil
    host.documentColumn = nil
    try check(mover.sidewaysSpan == nil, "sideways: with no document there is no such width")
    host.documentColumn = NoteDocumentColumn(left: 100, right: 4708, textBottom: 4000)
}
