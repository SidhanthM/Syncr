import AppKit

/// The typed column of a shown document, in canvas units: its edges and how far down its text goes.
package struct NoteDocumentColumn: Equatable {
    var left: CGFloat, right: CGFloat, textBottom: CGFloat
    package init(left: CGFloat, right: CGFloat, textBottom: CGFloat) { self.left = left; self.right = right; self.textBottom = textBottom }
}

/// What moving a note's view needs to know about the view, and what it tells it.
@MainActor package protocol NoteViewportHost: AnyObject {
    var geometry: NoteGeometry { get }
    /// The page area's size in points, and its drawable's in pixels.
    var viewSize: CGSize { get }
    var drawableSize: CGSize { get }
    /// Nil when no document is shown.
    var documentColumn: NoteDocumentColumn? { get }
    /// The size the document view holds the text at (readable line length off); nil for its usual zoom.
    var documentPointsPerUnit: CGFloat? { get }
    var lowestInk: Float { get }
    /// How far left and right the ink goes, 0 included.
    var inkAcross: ClosedRange<Float> { get }
    var hasWindow: Bool { get }
    /// The scroll being handled is the trackpad coasting after the fingers left.
    var scrollIsMomentum: Bool { get }
    var shownNote: String? { get }
    func keepPageView(_ view: NoteGeometry.View, for note: String)
    func viewportChanged()
    func requestRedraw()
    func currentSheetChanged()
}

/// Where a Note's view is and every way it moves: scrolling, the pull past the end, zoom and pinch, the fits, page navigation and the
/// flip, the glides between them and the centred document view. A Canvas's own camera is the `CanvasSession`'s; what a gesture or a
/// command does to a canvas is handed to it from here. It draws nothing: it tells its host what changed.
@MainActor package final class NoteViewportController {
    package weak var host: NoteViewportHost?
    private let canvasSession: CanvasSession
    package init(canvasSession: CanvasSession) { self.canvasSession = canvasSession }

    // Input may advance while a Metal frame is in flight: this is where the view is going, not what the screen shows.
    package var viewport = Viewport() {
        didSet {
            host?.viewportChanged()
            notePage()
        }
    }
    private var geometry: NoteGeometry { host?.geometry ?? .legacy }
    private var isCanvas: Bool { geometry.isCanvas }
    private var viewSize: CGSize { host?.viewSize ?? .zero }
    private var column: NoteDocumentColumn? { host?.documentColumn }
    /// The lowest ink or text, which an old note's view may scroll to.
    private var contentBottom: Float { max(host?.lowestInk ?? 0, column.map { Float($0.textBottom) } ?? 0) }
    private func requestRedraw() { host?.requestRedraw() }

    /// A note was just opened: its first view is fitted to the page width as soon as its pages are known (old notes keep the
    /// centred document view instead).
    private var pendingFit = false
    /// The row a flipped (paginated) note shows.
    private var flipRow = 0
    /// The pull past the end that adds a page: how far the view is stretched (points), whether the trigger was passed.
    private var pullY: CGFloat = 0, pullX: CGFloat = 0
    private var pullArmed = false
    private var pullTimer: Timer?
    /// The numbers this pull is judged by, taken from the core when it starts and dropped when the fingers lift.
    private var pullNumbers: PagePull?
    private var pullRule: PagePull {
        if let pullNumbers { return pullNumbers }
        let made = PagePull(width: viewSize.width, zoomPercent: NoteGeometry.percent(zoom: viewport.zoom, view: viewSize))
        pullNumbers = made
        return made
    }
    /// Add a page after the last one (the pull past the end).
    package var onAddPageAtEnd: (() -> Void)?
    /// The page most in view, as the strip and the page commands see it.
    package private(set) var currentSheet: String? { didSet { if currentSheet != oldValue { host?.currentSheetChanged() } } }
    private var pinchStart: Viewport?
    private var pinchAnchor = SIMD2<Float>(0.5, 0.5)
    /// The document view keeps the text column in the middle of the window by showing space left of the canvas (a
    /// negative `left`): ink and text shift together, so nothing moves relative to anything else. The side notes keep
    /// their room on the right, so in a narrow view the column sits left of the middle rather than pushing them off.
    /// The view follows the window, the zoom and the column until the owner pans sideways.
    private var centred = false
    private var slide: Timer?
    /// The view is gliding somewhere.
    var animating: Bool { slide != nil }

    /// The view stops following the column and any glide stops where it is.
    func stopCentring() { centred = false; slide?.invalidate(); slide = nil }

    /// The page most in view.
    func notePage() {
        let g = geometry
        currentSheet = g.currentPage(in: visibleCanvasRect)?.sheetId
    }

    /// What the view shows, in canvas units.
    var visibleCanvasRect: CGRect {
        // A canvas's camera is the truth; the viewport copy of it can lag a note switch by a step.
        if isCanvas, canvasSession.viewSize.width > 0 { return canvasSession.camera.visibleRect(in: canvasSession.viewSize) }
        let size = viewport.visibleSize(viewSize)
        return CGRect(x: CGFloat(viewport.left), y: CGFloat(viewport.top), width: CGFloat(size.x), height: CGFloat(size.y))
    }

    // MARK: Opening

    /// `opening`: a note was just activated; once its pages are known the view fits the first page's width.
    package func reset(opening: Bool) {
        stopCentring(); viewport = Viewport(); flipRow = 0; pullY = 0; pullX = 0; pullNumbers = nil
        pendingFit = opening
        requestRedraw()
    }
    /// The note's pages are known (or changed): a note just opened is fitted to its first page's width.
    package func pagesKnown(_ pages: NoteGeometry) {
        guard pendingFit, pages.drawsPaper else { return }
        pendingFit = false
        if !pages.hasLegacyPage, let first = pages.pages.first {
            stopCentring()
            viewport = pages.fitting(first, .width, view: viewSize); move(0, 0)
        }
    }

    /// The camera moved: the viewport follows, the text and the ink with it.
    func apply(_ camera: CanvasCamera) {
        guard canvasSession.active else { return }
        stopCentring()
        viewport = camera.viewport(in: viewSize)
        requestRedraw()
    }

    // MARK: The centred document view

    package func documentView() {
        guard !isCanvas else { return }   // a canvas has no document to centre
        slide?.invalidate(); slide = nil
        centred = column != nil
        givenZoom = documentZoom
        viewport = Viewport(left: centredLeft(zoom: givenZoom), zoom: givenZoom); requestRedraw()
    }
    private static let readingZoom: Float = 1.5
    /// The zoom the document view was last given, so a changed setting moves a view still at it and no other.
    private var givenZoom = readingZoom
    /// The document view's zoom: 1.5 of the view's fit, or with readable line length off whatever shows the text at its normal size.
    private var documentZoom: Float {
        guard let size = host?.documentPointsPerUnit, viewSize.width > 0, viewSize.height > 0 else { return Self.readingZoom }
        return Float(size) / NoteGeometry.fit(viewSize)
    }
    /// The setting reshaped the column: a centred view still at the document view's zoom takes the one that suits it now.
    func columnChanged() {
        guard centred, viewport.zoom == givenZoom else { return }
        givenZoom = documentZoom
        var next = viewport
        next.zoom = givenZoom; next.left = centredLeft(zoom: givenZoom)
        if next != viewport { viewport = next; requestRedraw() }
    }
    /// With readable line length off, text keeps its size on screen through a resize: the zoom makes up for the view's own fit.
    package func viewResized(from old: CGSize) {
        guard !isCanvas, column != nil, host?.documentPointsPerUnit != nil, viewSize.width > 0, viewSize.height > 0 else { return }
        var next = viewport
        if old.width > 0, old.height > 0 {
            let kept = NoteGeometry.fit(old) / NoteGeometry.fit(viewSize)
            givenZoom *= kept; next.zoom *= kept
        } else if centred { givenZoom = documentZoom; next.zoom = givenZoom }
        if next != viewport { viewport = next; requestRedraw() }
    }
    /// Center the document itself, leaving equal usable annotation space on either side.
    private func centredLeft(zoom: Float) -> Float {
        guard let column, viewSize.width > 0, viewSize.height > 0 else { return 0 }
        let visible = CGFloat(Viewport(zoom: zoom).visibleSize(viewSize).x)
        return Float(CompanionMarginLayout.centeredLeft(columnLeft: column.left, columnRight: column.right, visibleWidth: visible))
    }
    /// The document was taken away: the centring goes with it, and the view shows no space left of the paper.
    package func documentClosed() {
        stopCentring()
        if viewport.left < 0 { viewport.left = 0 }
    }
    /// Puts a centred view back in the middle after the window, the zoom or the column changed.
    package func recentre(animated: Bool = false) {
        guard centred else { return }
        let target = centredLeft(zoom: viewport.zoom)
        guard abs(target - viewport.left) > 0.5 else { return }
        slide?.invalidate(); slide = nil
        guard animated, host?.hasWindow == true, !AppPreferences.shared.reducedMotion else { viewport.left = target; requestRedraw(); return }
        let from = viewport.left, start = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            let finished = MainActor.assumeIsolated {
                guard let self, self.centred else { return true }
                let t = min(1, (CACurrentMediaTime() - start) / 0.24), eased = Float(1 - pow(1 - t, 3))
                self.viewport.left = from + (target - from) * eased; self.requestRedraw()
                if t >= 1 { self.slide = nil }
                return t >= 1
            }
            if finished { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common); slide = timer
    }

    /// Brings the line of text at `rect` (canvas units) into view, when it is within 30 units of an edge or past it.
    package func keepVisible(_ rect: CGRect, visibleHeight height: CGFloat) {
        let top = CGFloat(viewport.top)
        if rect.minY < top + 30 { viewport.top = Float(max(0, rect.minY - 60)); requestRedraw() }
        else if rect.maxY > top + height - 30 { viewport.top = Float(max(0, rect.maxY - height + 60)); requestRedraw() }
    }

    // MARK: Scrolling

    /// Moves a Note's view by canvas units, held to its paper.
    package func move(_ x: Float, _ y: Float) {
        var next = viewport
        next.left += x
        next.top += y
        let minLeft = column.map { min(centredLeft(zoom: next.zoom), Float($0.left - 140 - MarginCard.width - 20)) } ?? 0
        let stretch = next.scrollOffset(x: Float(pullX), y: Float(pullY), viewSize: viewSize)
        // With the column near the page's full width (readable line length off) the right-hand cards lie past the old page.
        let maxRight = column.map { Float($0.right + 140 + MarginCard.width + 20) } ?? 0
        next.clamp(pixels: host?.drawableSize ?? .zero, geometry: geometry, scrollBottom: contentBottom,
                   minLeft: minLeft, maxRight: maxRight, inkAcross: host?.inkAcross ?? 0...0, inkInMargins: AppPreferences.shared.values.inkInMargins, region: flipRegion, stretch: stretch.y, stretchX: stretch.x)
        if next != viewport { viewport = next }
        requestRedraw()
    }
    /// The row a flipped note is on: the view stays inside it.
    private var flipRegion: CGRect? {
        guard geometry.view.flip, !geometry.isCanvas else { return nil }
        let rows = geometry.rows
        return rows.isEmpty ? nil : rows[min(flipRow, rows.count - 1)]
    }
    /// A scroll gesture's deltas, in points.
    package func scroll(x: Float, y: Float) {
        // A direct gesture owns both axes. Do not suppress diagonal deltas or let
        // an outstanding centring animation pull against a direction reversal.
        guard x != 0 || y != 0 else { return }
        if isCanvas { canvasSession.scroll(points: Double(x), Double(y)); return }
        stopCentring()
        if pull(x: x, y: y) { return }
        // NSEvent deltas are logical points, not backing pixels. Using drawableSize
        // here makes a Retina canvas travel at 1 / backingScaleFactor of the gesture.
        let offset = viewport.scrollOffset(x: x, y: y, viewSize: viewSize)
        move(offset.x, offset.y)
    }

    /// The pad's pen frame reached the edge of the view: the view follows it, by canvas units.
    func padScroll(dx: CGFloat, dy: CGFloat) {
        if isCanvas { let k = canvasSession.camera.pointsPerUnit; canvasSession.scroll(points: Double(dx) * k, Double(dy) * k); return }
        if dx != 0 { stopCentring() }
        move(Float(dx), Float(dy))
    }

    /// Read on the pad: the phone pinched; the view's zoom is multiplied about its middle.
    func padZoom(_ factor: CGFloat) {
        guard factor.isFinite, factor > 0 else { return }
        if isCanvas { canvasSession.zoom(to: canvasSession.camera.zoom * Double(factor)) } else { zoom(to: viewport.zoom * Float(factor)) }
    }

    // MARK: Pull past the end (adds a page) and the flip of a paginated note

    /// Whether the view is against the last bit of the document it may show, in each direction.
    private var edges: (right: Bool, left: Bool, bottom: Bool) {
        guard let r = geometry.scrollRange(size: viewport.visibleSize(viewSize), scrollBottom: contentBottom,
                                           minLeft: 0, region: flipRegion) else { return (false, false, false) }
        return (viewport.left >= r.left.upperBound - 0.5, viewport.left <= r.left.lowerBound + 0.5, viewport.top >= r.top.upperBound - 0.5)
    }

    /// A gesture that goes on past an edge stretches the view instead (resisting by half) until it is let go. Returns true when
    /// it took the movement. A scroll note adds a page after a long pull at its end; a flipped note flips (or adds a page at
    /// its last row) after a long pull sideways.
    private func pull(x: Float, y: Float) -> Bool {
        guard !geometry.isCanvas else { return false }
        let touching = host?.scrollIsMomentum != true
        let e = edges
        if geometry.view.flip {
            let towards = CGFloat(x)
            if pullX != 0 || (touching && ((towards > 0 && e.right) || (towards < 0 && e.left)) && abs(x) >= abs(y)) {
                guard touching || pullX != 0 else { return false }
                pullX = pullRule.sideways(pullX, by: towards)
                move(0, 0)
                return true
            }
            return false
        }
        guard y != 0 else { return false }
        if pullY > 0 || (touching && y > 0 && e.bottom && abs(y) >= abs(x)) {
            guard touching || pullY > 0 else { return false }
            pullY = pullRule.down(pullY, by: CGFloat(y))
            if pullRule.armed(down: pullY), !pullArmed {
                pullArmed = true
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            } else if !pullRule.armed(down: pullY) { pullArmed = false }
            move(0, 0)
            return true
        }
        return false
    }

    /// The fingers came off the trackpad: a pull that passed its trigger acts, and the view springs back either way.
    package func scrollEnded() {
        let y = pullY, x = pullX
        guard y != 0 || x != 0 else { return }
        pullArmed = false
        let outcome = pullRule.ending(x: x, y: y, row: flipRow, rows: geometry.rows.count)
        pullNumbers = nil
        if outcome.addPage { onAddPageAtEnd?() }
        if let row = outcome.showRow { showRow(row) }
        springBack()
    }
    private func springBack() {
        pullTimer?.invalidate()
        let fromY = pullY, fromX = pullX, start = CACurrentMediaTime()
        guard !AppPreferences.shared.reducedMotion else { pullY = 0; pullX = 0; move(0, 0); return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            let done = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return true }
                let t = min(1, (CACurrentMediaTime() - start) / 0.2), k = CGFloat(1 - (1 - t) * (1 - t) * (1 - t))
                self.pullY = fromY * (1 - k); self.pullX = fromX * (1 - k)
                if t >= 1 { self.pullY = 0; self.pullX = 0 }
                self.move(0, 0)
                return t >= 1
            }
            if done { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common); pullTimer = timer
    }

    // MARK: Pages: fit, go to, layout

    /// The page the view treats as current (the one most in view), or the first.
    var activePage: NoteGeometry.Page? { geometry.currentPage(in: visibleCanvasRect) ?? geometry.pages.first }

    /// Fit whole page, fit page width or fit page height, on the current page.
    func fitPage(_ fit: NoteGeometry.Fit) {
        guard let page = activePage, viewSize.width > 0 else { return }
        stopCentring()
        if geometry.hasLegacyPage, page.autoHeight, fit != .height { reset(opening: false); return }
        glide(to: geometry.fitting(page, fit, view: viewSize))
    }

    /// Brings a page into view at the current zoom (scrolling down to it, or flipping to its row).
    package func goToPage(_ sheet: String) {
        guard let page = geometry.page(forSheet: sheet) else { return }
        stopCentring()
        if geometry.view.flip { showRow(page.row, animated: true); return }
        var target = viewport
        let size = viewport.visibleSize(viewSize)
        target.top = Float(page.rect.minY - NoteGeometry.verticalMargin)
        target.left = Float(page.rect.midX) - size.x / 2
        if page.rect.height + 2 * NoteGeometry.verticalMargin < CGFloat(size.y) { target.top = Float(page.rect.midY) - size.y / 2 }
        glide(to: target)
    }
    package func stepPage(_ delta: Int) {
        guard let current = currentSheet, let i = geometry.index(ofSheet: current) else { return }
        let next = min(max(0, i + delta), geometry.pages.count - 1)
        goToPage(geometry.pages[next].sheetId)
    }
    /// A flipped note shows one row: fit to it.
    private func showRow(_ row: Int, animated: Bool = true) {
        let rows = geometry.rows
        guard !rows.isEmpty else { return }
        flipRow = min(max(0, row), rows.count - 1)
        let r = rows[flipRow]
        let probe = NoteGeometry.Page(sheetId: "", rect: r, row: flipRow, autoHeight: false)
        var target = geometry.fitting(probe, .whole, view: viewSize)
        // Keep the zoom the reader chose when it is closer than the fit; the row is centred.
        if viewport.zoom > target.zoom {
            target.zoom = viewport.zoom
            let size = target.visibleSize(viewSize)
            target.left = Float(r.midX) - size.x / 2; target.top = Float(r.minY - NoteGeometry.verticalMargin)
        }
        if animated { glide(to: target) } else { viewport = target; move(0, 0) }
    }

    /// Eases the view to `target` (or jumps with reduced motion).
    private func glide(to target: Viewport) {
        slide?.invalidate(); slide = nil
        let from = viewport, start = CACurrentMediaTime()
        guard host?.hasWindow == true, !AppPreferences.shared.reducedMotion else { viewport = target; move(0, 0); return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            let done = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return true }
                let t = min(1, (CACurrentMediaTime() - start) / 0.24), k = Float(1 - pow(1 - t, 3))
                var v = from
                v.left = from.left + (target.left - from.left) * k; v.top = from.top + (target.top - from.top) * k
                v.zoom = from.zoom + (target.zoom - from.zoom) * k
                self.viewport = v; self.move(0, 0)
                if t >= 1 { self.slide = nil }
                return t >= 1
            }
            if done { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common); slide = timer
    }

    /// The layout (single, double, cover) and the flip are per note, per device. The view stays on the current page.
    package func setPageView(_ view: NoteGeometry.View) {
        guard let id = host?.shownNote, let page = currentSheet else { return }
        host?.keepPageView(view, for: id)
        if let p = geometry.page(forSheet: page) { flipRow = p.row }
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.fitPage(.whole); self?.goToPage(page) } }
    }

    // MARK: Pinch and zoom

    /// A pinch began at `point`, in the page area's own coordinates (origin at the bottom left).
    package func pinchBegan(at point: CGPoint) {
        let size = viewSize
        if isCanvas {
            guard CGRect(origin: .zero, size: size).contains(point) else { return }
            canvasSession.viewSize = size
            canvasSession.pinchBegan(at: CGPoint(x: point.x, y: size.height - point.y))
            return
        }
        guard size.width > 0, size.height > 0, CGRect(origin: .zero, size: size).contains(point) else { return }
        stopCentring()
        pinchStart = viewport
        pinchAnchor = SIMD2(Float(point.x / size.width), Float(1 - point.y / size.height))
    }
    /// `magnification`: how much the fingers have spread since the pinch began, zero at the start.
    package func pinchChanged(magnification: CGFloat) {
        if isCanvas { canvasSession.pinchChanged(magnification: Double(magnification)); return }
        guard let start = pinchStart else { return }
        viewport = start.zoomed(to: start.zoom * Float(max(0.01, 1 + magnification)),
                                around: pinchAnchor, pixels: viewSize, limits: geometry.zoomRange(view: viewSize))
        move(0, 0)
    }
    package func pinchEnded() {
        if isCanvas { canvasSession.pinchEnded(); return }
        pinchStart = nil
        // Let go near the page width and the view settles on it.
        if !geometry.hasLegacyPage, !geometry.isCanvas {
            let snapped = limited(viewport.zoom)
            if snapped != viewport.zoom { viewport = viewport.zoomed(to: snapped, around: pinchAnchor, pixels: viewSize, limits: geometry.zoomRange(view: viewSize)); move(0, 0) }
        }
    }
    package func zoomIn() { if isCanvas { canvasSession.step(1) } else { zoom(to: viewport.zoom * NoteGeometry.zoomStep) } }
    func zoomOut() { if isCanvas { canvasSession.step(-1) } else { zoom(to: viewport.zoom / NoteGeometry.zoomStep) } }
    /// The zoom within the limits; within 5% of fitting the current page's width it snaps to the fit (not on the old page, whose
    /// width is the window's own zoom 1).
    private func limited(_ value: Float) -> Float {
        let range = geometry.zoomRange(view: viewSize)
        var zoom = min(range.upperBound, max(range.lowerBound, value))
        if !geometry.isCanvas, !geometry.hasLegacyPage, let page = activePage {
            let fit = NoteGeometry.zoom(visibleWidth: Float(page.rect.width + 2 * NoteGeometry.sideMargin), view: viewSize)
            if abs(zoom / fit - 1) < PageNumbers.rules.fitSnap { zoom = fit }
        }
        return zoom
    }
    private func zoom(to value: Float) {
        slide?.invalidate(); slide = nil
        let value = limited(value)
        if geometry.hasLegacyPage || geometry.isCanvas {
            var next = viewport
            next.zoom = value
            if centred { next.left = centredLeft(zoom: value) }
            viewport = next
        } else {
            // About the middle of the view, so the page stays where the reader is looking.
            viewport = viewport.zoomed(to: value, around: SIMD2(0.5, 0.5), pixels: viewSize, limits: geometry.zoomRange(view: viewSize))
        }
        move(0, 0)
    }
    /// Fit to window: the whole page of a Note (the old page keeps its zoom 1 view); a Canvas fits all its content.
    func fit() { if isCanvas { canvasSession.fitAll() } else { fitPage(.whole) } }
}
