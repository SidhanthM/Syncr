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
    /// How far left and right the ink goes; nil when there is none.
    var inkAcross: ClosedRange<Float>? { get }
    /// How far left and right the companion's margin cards go; nil with none.
    var cardsAcross: ClosedRange<Float>? { get }
    var hasWindow: Bool { get }
    /// The scroll being handled is the trackpad coasting after the fingers left.
    var scrollIsMomentum: Bool { get }
    func viewportChanged()
    func requestRedraw()
}

/// Where a Note's view is and every way it moves: scrolling, zoom and pinch, the fit, the glides between them and the centred document view. A Canvas's own camera is the `CanvasSession`'s; what a gesture or a
/// command does to a canvas is handed to it from here. It draws nothing: it tells its host what changed.
@MainActor package final class NoteViewportController {
    package weak var host: NoteViewportHost?
    private let canvasSession: CanvasSession
    package init(canvasSession: CanvasSession) { self.canvasSession = canvasSession }

    // Input may advance while a Metal frame is in flight: this is where the view is going, not what the screen shows.
    package var viewport = Viewport() {
        didSet {
            host?.viewportChanged()
        }
    }
    private var geometry: NoteGeometry { host?.geometry ?? .legacy }
    private var isCanvas: Bool { geometry.isCanvas }
    private var viewSize: CGSize { host?.viewSize ?? .zero }
    private var column: NoteDocumentColumn? { host?.documentColumn }
    /// The lowest ink or text, which an old note's view may scroll to.
    private var contentBottom: Float { max(host?.lowestInk ?? 0, column.map { Float($0.textBottom) } ?? 0) }
    private func requestRedraw() { host?.requestRedraw() }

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

    /// What the view shows, in canvas units.
    var visibleCanvasRect: CGRect {
        // A canvas's camera is the truth; the viewport copy of it can lag a note switch by a step.
        if isCanvas, canvasSession.viewSize.width > 0 { return canvasSession.camera.visibleRect(in: canvasSession.viewSize) }
        let size = viewport.visibleSize(viewSize)
        return CGRect(x: CGFloat(viewport.left), y: CGFloat(viewport.top), width: CGFloat(size.x), height: CGFloat(size.y))
    }

    /// How far down a Note's view is and may go, for its scrollbar; `content` is where its text and ink end. Nil for a canvas.
    package func verticalScroll(content: CGFloat) -> NoteScroll? {
        guard viewSize.width > 0, viewSize.height > 0,
              let range = geometry.scrollRange(size: viewport.visibleSize(host?.drawableSize ?? .zero), scrollBottom: contentBottom) else { return nil }
        return NoteScroll(top: CGFloat(viewport.top), maxTop: CGFloat(range.top.upperBound), visible: CGFloat(viewport.visibleSize(viewSize).y), content: content)
    }

    // MARK: Opening

    /// A note was just activated, or the view is put back: the first view of the page.
    package func reset() {
        stopCentring(); viewport = Viewport()
        requestRedraw()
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
        guard centred else {
            // The window or the sidebar changed the width: a view panned off it comes back.
            let next = held(viewport)
            if next != viewport { viewport = next; requestRedraw() }
            return
        }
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
        let minLeft = column.map { min(centredLeft(zoom: next.zoom), Float($0.left - 140 - ThreadCard.marginWidth - 20)) } ?? 0
        // With the column near the page's full width (readable line length off) the right-hand cards lie past the old page.
        let maxRight = column.map { Float($0.right + 140 + ThreadCard.marginWidth + 20) } ?? 0
        next.clamp(pixels: host?.drawableSize ?? .zero, geometry: geometry, scrollBottom: contentBottom,
                   minLeft: minLeft, maxRight: maxRight, inkAcross: host?.inkAcross ?? 0...0, inkInMargins: AppPreferences.shared.values.inkInMargins)
        next = held(next)
        if next != viewport { viewport = next }
        requestRedraw()
    }
    /// How far across a bare page's view may go, as Obsidian's note does: what the window shows at the document view's zoom, centred
    /// on the column, joined with any ink beyond it (written on the phone or in a wider window, so it stays reachable) and with the
    /// margin cards, for the same reason. Nil with no
    /// document, and for notes with fixed pages and canvases, which keep their own bounds.
    package var sidewaysSpan: ClosedRange<Float>? {
        guard column != nil, geometry.isBarePage, viewSize.width > 0, viewSize.height > 0 else { return nil }
        let zoom = documentZoom
        let lo = centredLeft(zoom: zoom), hi = lo + Viewport(zoom: zoom).visibleSize(viewSize).x
        return [host?.inkAcross, host?.cardsAcross].compactMap { $0 }.reduce(lo...hi) { min($0.lowerBound, $1.lowerBound)...max($0.upperBound, $1.upperBound) }
    }
    /// The view held inside `sidewaysSpan`: it pans within it when zoomed in, and stays centred on it when the zoom shows all of it or more.
    private func held(_ view: Viewport) -> Viewport {
        guard let span = sidewaysSpan else { return view }
        var view = view
        let size = view.visibleSize(viewSize).x
        view.left = size >= span.upperBound - span.lowerBound - 0.5
            ? (span.lowerBound + span.upperBound - size) / 2 : min(max(span.lowerBound, view.left), span.upperBound - size)
        return view
    }
    /// A scroll gesture's deltas, in points.
    package func scroll(x: Float, y: Float) {
        // A direct gesture owns both axes. Do not suppress diagonal deltas or let
        // an outstanding centring animation pull against a direction reversal.
        guard x != 0 || y != 0 else { return }
        if isCanvas { canvasSession.scroll(points: Double(x), Double(y)); return }
        stopCentring()
        // NSEvent deltas are logical points, not backing pixels. Using drawableSize
        // here makes a Retina canvas travel at 1 / backingScaleFactor of the gesture.
        let offset = viewport.scrollOffset(x: x, y: y, viewSize: viewSize)
        move(offset.x, offset.y)
    }

    /// Pans so `rect` (canvas units) is in view, its left and top edges first when it is bigger than the view. A rectangle already
    /// in view moves nothing.
    package func reveal(_ rect: CGRect) {
        guard !isCanvas else { return }
        let view = visibleCanvasRect, pad: CGFloat = 20
        func delta(_ low: CGFloat, _ high: CGFloat, _ from: CGFloat, _ to: CGFloat) -> CGFloat {
            if low < from + pad { return low - pad - from }
            return high > to - pad ? min(high + pad - to, low - pad - from) : 0
        }
        let dx = delta(rect.minX, rect.maxX, view.minX, view.maxX), dy = delta(rect.minY, rect.maxY, view.minY, view.maxY)
        if dx != 0 || dy != 0 { padScroll(dx: dx, dy: dy) }
    }

    /// The pad's pen frame reached the edge of the view: the view follows it, by canvas units.
    package func padScroll(dx: CGFloat, dy: CGFloat) {
        if isCanvas { let k = canvasSession.camera.pointsPerUnit; canvasSession.scroll(points: Double(dx) * k, Double(dy) * k); return }
        if dx != 0 { stopCentring() }
        move(Float(dx), Float(dy))
    }

    /// Read on the pad: the phone pinched; the view's zoom is multiplied about its middle.
    func padZoom(_ factor: CGFloat) {
        guard factor.isFinite, factor > 0 else { return }
        if isCanvas { canvasSession.zoom(to: canvasSession.camera.zoom * Double(factor)) } else { zoom(to: viewport.zoom * Float(factor)) }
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
    }
    package func zoomIn() { if isCanvas { canvasSession.step(1) } else { zoom(to: viewport.zoom * NoteGeometry.zoomStep) } }
    package func zoomOut() { if isCanvas { canvasSession.step(-1) } else { zoom(to: viewport.zoom / NoteGeometry.zoomStep) } }
    /// The zoom within the limits.
    private func limited(_ value: Float) -> Float {
        let range = geometry.zoomRange(view: viewSize)
        return min(range.upperBound, max(range.lowerBound, value))
    }
    private func zoom(to value: Float) {
        slide?.invalidate(); slide = nil
        let value = limited(value)
        var next = viewport
        next.zoom = value
        if centred { next.left = centredLeft(zoom: value) }
        viewport = next
        move(0, 0)
    }
    /// Fit to window: a Note goes back to its first view (the page's own zoom 1); a Canvas fits all its content.
    func fit() {
        if isCanvas { canvasSession.fitAll() } else if viewSize.width > 0 { stopCentring(); reset() }
    }
}
