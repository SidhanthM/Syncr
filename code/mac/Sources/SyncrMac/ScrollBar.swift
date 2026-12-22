import AppKit

/// How far down a Note's view is, in canvas units: `maxTop` is as far as it may scroll, `content` where its text and ink really end.
package struct NoteScroll: Equatable {
    package var top: CGFloat, maxTop: CGFloat, visible: CGFloat, content: CGFloat
    package init(top: CGFloat, maxTop: CGFloat, visible: CGFloat, content: CGFloat) {
        self.top = top; self.maxTop = maxTop; self.visible = visible; self.content = content
    }
}

/// The Whisper bar's numbers (scrollbar v1, card 6a), in points.
package enum ScrollBarGeometry {
    package static let idleWidth: CGFloat = 2, openWidth: CGFloat = 7, minLength: CGFloat = 36
    /// The track, which is also the hit area: 12 wide, in from the right edge and from the top and bottom.
    package static let trackWidth: CGFloat = 12, rightInset: CGFloat = 8, endInset: CGFloat = 10
    package static let idleOpacity: Float = 0.38
    /// The hatching's slant up to the right from horizontal, and its spacing measured across the lines.
    static let hatchDegrees: CGFloat = 50, hatchPeriod: CGFloat = 3.5

    /// The bar along a track `track` long; nil when the note fits the view.
    package static func thumb(_ s: NoteScroll, track: CGFloat) -> (y: CGFloat, length: CGFloat)? {
        guard s.content > s.visible, s.maxTop > 0, track > 0 else { return nil }
        let length = min(track, max(minLength, track * s.visible / (s.maxTop + s.visible)))
        return ((track - length) * min(1, max(0, s.top / s.maxTop)), length)
    }
    /// Where the view's top goes when the bar, `length` long, was dragged `points` down from where the top was `start`.
    package static func top(from start: CGFloat, dragged points: CGFloat, _ s: NoteScroll, track: CGFloat, length: CGFloat) -> CGFloat {
        min(s.maxTop, max(0, start + points * s.maxTop / max(1, track - length)))
    }
}

/// When the bar is open (opaque and wide): from any move of the view until `quiet` after the last one, or while held. The clock is passed in.
package struct ScrollBarState {
    package static let quiet = 1.0
    package private(set) var open = false
    private var held = false
    private var movedAt = 0.0
    private var seen: (note: String, top: Float, zoom: Float, size: CGSize)?
    package init() {}

    /// The view as it is now. Another note, or a resize that leaves the top where it was, is not a move.
    package mutating func view(note: String, top: Float, zoom: Float, size: CGSize, at now: Double) {
        defer { seen = (note, top, zoom, size) }
        guard let seen, seen.note == note else { open = false; held = false; return }
        guard abs(seen.top - top) > 0.5 || (seen.size == size && abs(seen.zoom - zoom) > 0.001 * zoom) else { return }
        open = true; movedAt = now
    }
    package mutating func hold(_ on: Bool, at now: Double) { held = on; open = true; movedAt = now }
    package mutating func tick(at now: Double) { if !held, now - movedAt >= Self.quiet - 0.001 { open = false } }
    /// How long until it may settle; nil when there is nothing to wait for.
    package func wake(at now: Double) -> Double? { open && !held ? max(0, Self.quiet - (now - movedAt)) : nil }
}

/// The salmon scrollbar on a Note's right edge. A layer over the canvas: moving it never redraws the ink.
/// It takes a click only on the bar itself.
@MainActor package final class ScrollBarView: NSView {
    /// The bar was dragged: the view's top should be this, in canvas units.
    package var onDrag: ((CGFloat) -> Void)?
    var onScrollWheel: ((NSEvent) -> Void)?
    /// Settings covers the window.
    var covered = false { didSet { place() } }
    private var state = ScrollBarState()
    private var scroll: NoteScroll?
    private let thumb = CALayer()
    private let hatch = CAShapeLayer()
    private var shownOpen = false
    private var timer: Timer?
    private var drag: (y: CGFloat, top: CGFloat)?

    package override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        hatch.lineWidth = 1; hatch.fillColor = nil
        thumb.masksToBounds = true
        thumb.addSublayer(hatch)
        layer?.addSublayer(thumb)
        isHidden = true
        setAccessibilityElement(true); setAccessibilityRole(.scrollBar); setAccessibilityLabel("Scroll note")
        style()
    }
    package required init?(coder: NSCoder) { fatalError("not used") }
    package override var isFlipped: Bool { true }
    package override func layout() { super.layout(); place() }
    package override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); style() }

    /// The bar's rectangle at its widest hit area; nil while there is no bar.
    package var thumbRect: CGRect? {
        guard !isHidden, let scroll, let at = ScrollBarGeometry.thumb(scroll, track: bounds.height) else { return nil }
        return CGRect(x: 0, y: at.y, width: bounds.width, height: at.length)
    }
    package var isOpen: Bool { state.open }

    /// `scroll` is nil where there is no bar at all: a canvas, no note.
    package func update(_ scroll: NoteScroll?, note: String?, viewport: Viewport, size: CGSize, at now: Double = CACurrentMediaTime()) {
        self.scroll = scroll
        if let scroll, let note { state.view(note: note, top: Float(scroll.top), zoom: viewport.zoom, size: size, at: now) }
        else { state = ScrollBarState(); drag = nil }
        place()
        schedule()
    }

    private func place() {
        let at = covered ? nil : scroll.flatMap { ScrollBarGeometry.thumb($0, track: bounds.height) }
        isHidden = at == nil
        guard let at, let scroll else { return }
        setAccessibilityValue(NSNumber(value: Double(min(1, max(0, scroll.top / scroll.maxTop)))))
        let open = state.open, width = open ? ScrollBarGeometry.openWidth : ScrollBarGeometry.idleWidth
        let opacity: Float = open ? 1 : ScrollBarGeometry.idleOpacity
        let changed = open != shownOpen
        let from = thumb.presentation() ?? thumb
        let was = (opacity: from.opacity, width: from.bounds.width, radius: from.cornerRadius)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if hatch.bounds.height != at.length { hatch.path = Self.hatching(length: at.length) }
        hatch.frame = CGRect(x: 0, y: 0, width: ScrollBarGeometry.openWidth, height: at.length)
        hatch.isHidden = !open
        thumb.bounds = CGRect(x: 0, y: 0, width: width, height: at.length)
        thumb.position = CGPoint(x: bounds.midX, y: at.y + at.length / 2)
        thumb.cornerRadius = width / 2
        thumb.borderWidth = open ? 1 : 0
        thumb.opacity = opacity
        shownOpen = open
        style()
        guard changed, !AppPreferences.shared.reducedMotion else {
            if changed { thumb.removeAllAnimations() }
            return
        }
        func ease(_ key: String, from: Any, _ duration: Double) {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = from; animation.duration = duration; animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            thumb.add(animation, forKey: key)
        }
        ease("opacity", from: was.opacity, open ? 0.12 : 0.52)
        ease("bounds.size.width", from: was.width, 0.16)
        ease("cornerRadius", from: was.radius, 0.16)
    }

    private func style() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            thumb.backgroundColor = shownOpen ? nil : Paper.accent.cgColor
            thumb.borderColor = Paper.accent.withAlphaComponent(0.8).cgColor
            hatch.strokeColor = Paper.accent.withAlphaComponent(0.55).cgColor
            CATransaction.commit()
        }
    }

    private static func hatching(length: CGFloat) -> CGPath {
        let angle = ScrollBarGeometry.hatchDegrees * .pi / 180, width = ScrollBarGeometry.openWidth
        let rise = width * tan(angle), path = CGMutablePath()
        for y in stride(from: 0, through: length + rise, by: ScrollBarGeometry.hatchPeriod / cos(angle)) {
            path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: width, y: y - rise))
        }
        return path
    }

    /// One timer at a time: a later move only makes it fire early, and it then waits for what is left.
    private func schedule() {
        guard timer == nil, let wait = state.wake(at: CACurrentMediaTime()) else { return }
        let made = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timer = nil
                self.state.tick(at: CACurrentMediaTime()); self.place(); self.schedule()
            }
        }
        RunLoop.main.add(made, forMode: .common); timer = made
    }

    // MARK: The mouse

    package override func hitTest(_ point: NSPoint) -> NSView? {
        thumbRect?.contains(convert(point, from: superview)) == true ? self : nil
    }
    /// Whether a click belongs to the bar (so it must not end an ink selection).
    func owns(_ event: NSEvent) -> Bool { event.window === window && thumbRect?.contains(convert(event.locationInWindow, from: nil)) == true }
    package override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    package override func scrollWheel(with event: NSEvent) { onScrollWheel?(event) }
    package override func mouseDown(with event: NSEvent) {
        guard let scroll else { return }
        drag = (convert(event.locationInWindow, from: nil).y, scroll.top)
        state.hold(true, at: CACurrentMediaTime()); place()
    }
    package override func mouseDragged(with event: NSEvent) {
        guard let drag, let scroll, let rect = thumbRect else { return }
        let points = convert(event.locationInWindow, from: nil).y - drag.y
        onDrag?(ScrollBarGeometry.top(from: drag.top, dragged: points, scroll, track: bounds.height, length: rect.height))
    }
    package override func mouseUp(with event: NSEvent) {
        guard drag != nil else { return }
        drag = nil
        state.hold(false, at: CACurrentMediaTime()); schedule()
    }
}
