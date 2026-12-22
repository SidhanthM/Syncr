import Foundation
import SyncrCore

/// The core's page numbers (gaps, margins, zoom limits, the legacy page, the pull rules), read once like `wireLimits()`.
package enum PageNumbers { package static let rules = pageRules() }

/// Where the paper is, in note units. A Note is one auto-height page 4800 wide with its corner at the origin (a note with fixed pages
/// is refused, never laid out); a Canvas has none and is unbounded. Everything that asks where the paper is asks this:
/// `Viewport.clamp`, the zoom limits and the extent of the overlays.
package struct NoteGeometry: Equatable, Sendable {
    package var isCanvas: Bool
    /// The background the note asks for, drawn behind its ink; `spacing` is in canvas units.
    package var pattern: PagePattern = .none
    package var spacing: CGFloat = 0
    /// The live page's sheet; empty for a Canvas and for the `.legacy` placeholder (a drawing with no snapshot behind it).
    package var sheetId: String
    /// The page, from the origin; `.zero` for a Canvas.
    package var bounds: CGRect
    /// Sheets whose content is not drawn: the pages that were deleted.
    var hidden: Set<String> = []

    package init(isCanvas: Bool = false, sheetId: String = "", bounds: CGRect = .zero, hidden: Set<String> = []) {
        self.isCanvas = isCanvas; self.sheetId = sheetId; self.bounds = bounds; self.hidden = hidden
    }

    /// One auto-height page 4800 wide, like a note that was never given pages.
    package static let legacy = NoteGeometry(bounds: CGRect(x: 0, y: 0, width: CGFloat(PageNumbers.rules.legacyWidth), height: CGFloat(PageNumbers.rules.legacyViewHeight)))
    package static let canvas = NoteGeometry(isCanvas: true)

    /// The geometry of a snapshot: its page laid out by the core, or none for a Canvas.
    package init(snapshot: NoteSnapshot) {
        self.init(kind: snapshot.kind, pages: snapshot.pages)
    }

    package init(kind: NoteKind, pages all: [PageView]) {
        if kind == .canvas { self.init(isCanvas: true); return }
        guard let page = all.first(where: { !$0.tombstone }) else { self = .legacy; return }
        self.init(sheetId: page.sheetId, bounds: CGRect(x: 0, y: 0, width: CGFloat(page.width), height: CGFloat(page.height)),
                  hidden: Set(all.filter(\.tombstone).map(\.sheetId)))
    }

    /// The old page is as tall as its content (plus the core's 1000 units of room), never less than 3000.
    mutating func setLegacyHeight(_ contentBottom: CGFloat) {
        guard isBarePage else { return }
        bounds.size.height = max(CGFloat(PageNumbers.rules.legacyViewHeight), contentBottom + 1000)
    }

    /// Whether anything is drawn for the page. The `.legacy` placeholder is not.
    package var drawsPaper: Bool { !isCanvas && !sheetId.isEmpty }

    /// The note is one page and nothing more: no sheet is drawn on a desk for it, the whole view is its paper, and the document column
    /// lives on it.
    package var isBarePage: Bool { !isCanvas }

    /// What the pad's pen frame must stay on, sent to the phone as `paper`; nil is the old 0...4800 across and 0 down. A bare
    /// page with ink in its margins has no sides (its margins are paper too), said as a rectangle too wide to meet. A canvas has no paper at all.
    /// `across` is the width the view is held to (`NoteViewportController.sidewaysSpan`); without it the margins have no limit.
    package func penPaper(inkInMargins: Bool, across: ClosedRange<Float>? = nil) -> CGRect? {
        guard !isCanvas, inkInMargins else { return nil }
        let sides = across.map { CGFloat($0.lowerBound)...CGFloat($0.upperBound) } ?? -Self.noSides...Self.noSides
        return CGRect(x: sides.lowerBound, y: bounds.minY, width: sides.upperBound - sides.lowerBound, height: bounds.height)
    }
    /// Within what the link's rectangles may hold.
    private static let noSides: CGFloat = 1_000_000

    // MARK: Zoom

    /// The reference the view's `zoom` is relative to: zoom 1 fits the 4800 by 3000 window in the view (what the link and
    /// the pen's view-relative units are defined against, so it does not change with the kind).
    static func fit(_ view: CGSize) -> Float {
        let reference = referenceCanvas
        return min(Float(view.width) / reference.width, Float(view.height) / reference.viewHeight)
    }
    /// xnotes' zoom percent (100% is one xnotes px, 1/1.2902 note units, per point) of a viewport zoom, and back.
    static var unitsPerXnotesPixel: Float { PageNumbers.rules.unitsPerXnotesPx }
    package static func percent(zoom: Float, view: CGSize) -> Float { zoom * fit(view) * unitsPerXnotesPixel * 100 }
    package static func zoom(percent: Float, view: CGSize) -> Float { percent / 100 / max(0.0001, fit(view) * unitsPerXnotesPixel) }

    /// The viewport zoom the view must have to show `units` of the note across its width (or height), and the view's size in
    /// units at a zoom. Used by the fit commands and the fit-width snap.
    package static func zoom(visibleWidth units: Float, view: CGSize) -> Float { Float(view.width) / max(0.0001, fit(view) * units) }
    package static func zoom(visibleHeight units: Float, view: CGSize) -> Float { Float(view.height) / max(0.0001, fit(view) * units) }

    /// The viewport zoom limits for a view of this size: a Note is 12% to 1600% (P2), a Canvas 2% to 6400% (P3).
    package func zoomRange(view: CGSize) -> ClosedRange<Float> {
        guard view.width > 0, view.height > 0 else { return 1...8 }
        let rules = PageNumbers.rules
        return isCanvas ? Self.zoom(percent: rules.canvasMinZoom * 100, view: view)...Self.zoom(percent: rules.canvasMaxZoom * 100, view: view)
                        : Self.zoom(percent: rules.minZoom * 100, view: view)...Self.zoom(percent: rules.maxZoom * 100, view: view)
    }
    static var zoomStep: Float { PageNumbers.rules.zoomStep }
}

extension NoteGeometry {
    /// The space left and above and right and below the pages that the view may show: 20.6 units (16 xnotes px) at the sides
    /// and 62 units (48 px) above and below, as xnotes.
    package static var sideMargin: CGFloat { CGFloat(PageNumbers.rules.sideMargin) }
    package static var verticalMargin: CGFloat { CGFloat(PageNumbers.rules.verticalMargin) }

    /// What the view's `left` and `top` may be for a view `size` units across. `scrollBottom` is the page's bottom (the lowest ink or
    /// text). Nil for a Canvas: no limits.
    func scrollRange(size: SIMD2<Float>, scrollBottom: Float, minLeft: Float = 0, maxRight: Float = 0, inkAcross: ClosedRange<Float> = 0...0, inkInMargins: Bool = true) -> (left: ClosedRange<Float>, top: ClosedRange<Float>)? {
        guard !isCanvas else { return nil }
        // The view stops with the lowest content at its top, except that the end of the page can always be brought into view.
        let end = Float(bounds.maxY + Self.verticalMargin) - size.y
        let right = max(Float(bounds.maxX), maxRight)
        // The page has margins to write in: the view goes one view past either edge of the page, or of the ink beyond it, as it goes
        // one view below the lowest. With ink in margins off it only reaches the ink already out there.
        let lower = min(minLeft, min(0, inkAcross.lowerBound) - (inkInMargins ? size.x : 0))
        let upper = inkInMargins ? max(Float(bounds.maxX), inkAcross.upperBound, right - size.x) : max(right, inkAcross.upperBound) - size.x
        return (lower...max(lower, upper), 0...max(0, scrollBottom, end))
    }
}

extension Viewport {
    /// Keeps the view on the paper. A Canvas has no edge. A Note's right edge is the page's (4800), the bottom is `scrollBottom` (the
    /// lowest ink or text), and `minLeft` below zero lets the view show space left of the page (the centred document view) and
    /// `maxRight` past the page's right edge (a wide column's cards).
    package mutating func clamp(pixels: CGSize, geometry: NoteGeometry, scrollBottom: Float, minLeft: Float = 0, maxRight: Float = 0, inkAcross: ClosedRange<Float> = 0...0, inkInMargins: Bool = true) {
        guard let range = geometry.scrollRange(size: visibleSize(pixels), scrollBottom: scrollBottom, minLeft: minLeft, maxRight: maxRight, inkAcross: inkAcross, inkInMargins: inkInMargins) else { return }
        left = min(max(range.left.lowerBound, left), range.left.upperBound)
        top = min(max(range.top.lowerBound, top), range.top.upperBound)
    }
}
