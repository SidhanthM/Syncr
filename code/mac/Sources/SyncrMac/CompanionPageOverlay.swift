import AppKit

/// Handwriting chosen by the AI Lasso or the ring: its box in canvas units, the strokes taken, and the typed text caught with it.
package struct CompanionInkChoice: Equatable {
    package let box: CGRect
    package let strokes: Set<String>
    package let text: NSRange?
}

/// What summons the companion on the page: Ask Syncr in the note's corner, the ring in the gutter beside the paragraph under the
/// pointer, and the AI Lasso's loop. Typed text ends as a selection of the note's text, handwriting as a choice outlined on the page;
/// Ask Syncr asks about either, else the paragraph of the caret. It lies over the note in view points and takes a mouse only on the
/// button, the ring, or while the lasso is out.
@MainActor package final class CompanionPageOverlay: NSView {
    private let editor: DocumentEditor
    /// Whether the companion may be asked about the shown note now.
    var available: () -> Bool = { false }
    var ask: () -> Void = {}
    /// The owner's strokes, and between canvas units and this view's points.
    package var strokes: () -> [PageStroke] = { [] }
    /// The blocks of writing, kept until the strokes change: a mouse move only looks them up.
    private var blocks: [CGRect]?
    func strokesChanged() { blocks = nil }
    package var toView: (CGRect) -> CGRect = { $0 }
    var toCanvas: (CGPoint) -> CGPoint = { $0 }
    /// Handwriting was chosen, or the choice was put away: its crop is made ahead of the tap, or thrown away.
    var onInkChoice: (CompanionInkChoice?) -> Void = { _ in }
    package private(set) var ink: CompanionInkChoice? { didSet { if ink != oldValue { needsDisplay = true; watchClicks(); onInkChoice(ink) } } }
    /// The text selection when the handwriting was chosen: another one puts the choice away.
    private var inkSelection = NSRange(location: 0, length: 0)
    private var clicks: Any?
    private var block: CGRect?
    package let button: NSButton
    package let ring = GutterRing()
    private var hovered: NSRange?
    package private(set) var lassoArmed = false { didSet { if lassoArmed != oldValue { loop = []; window?.invalidateCursorRects(for: self) } } }
    private var loop: [CGPoint] = [] { didSet { needsDisplay = true } }
    package override var isFlipped: Bool { true }

    package init(editor: DocumentEditor) {
        self.editor = editor
        let button = SheetButton("Ask Syncr")
        button.marked = true
        self.button = button
        super.init(frame: .zero)
        button.run = { [weak self] in
            guard let self else { return }
            self.lassoArmed = false
            self.ask()
            self.ink = nil
            self.refresh()
        }
        button.isHidden = true; ring.isHidden = true
        ring.run = { [weak self] in
            guard let self else { return }
            if let hovered = self.hovered { self.choose(paragraph: hovered) }
            else if let block = self.block { self.choose(handwriting: block, strokes: self.strokes().filter { block.contains($0.box) }.map(\.id), text: nil) }
        }
        addSubview(ring); addSubview(button)
        NSLayoutConstraint.activate([button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -26),
                                     button.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16)])
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func watchClicks() {
        if ink == nil { if let clicks { NSEvent.removeMonitor(clicks) }; clicks = nil; return }
        guard clicks == nil else { return }
        clicks = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window, !self.lassoArmed else { return }
                let at = self.convert(event.locationInWindow, from: nil)
                if !([self.button, self.ring] as [NSView]).contains(where: { !$0.isHidden && $0.frame.contains(at) }) { self.ink = nil; self.refresh() }
            }
            return event
        }
    }
    /// Another note is shown.
    func reset() { ink = nil; block = nil; blocks = nil; hovered = nil; lassoArmed = false; ring.isHidden = true }

    private var usable: Bool { window != nil && !editor.isHidden && available() }

    /// A rectangle of the text view's own units, here.
    private func here(_ rect: CGRect) -> CGRect { convert(rect, from: editor.textView) }
    private func box(of range: NSRange) -> CGRect? {
        let box = lines(of: range).reduce(CGRect.null) { $0.union($1) }
        return box.isNull ? nil : box
    }
    /// The range's rectangle on each of its lines, in the text view's units.
    private func lines(of range: NSRange) -> [CGRect] {
        let view = editor.textView
        guard let layout = view.layoutManager, let container = view.textContainer, NSMaxRange(range) <= view.string.utf16.count else { return [] }
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var rects: [CGRect] = []
        layout.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
            rects.append(rect.offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y))
        }
        return rects
    }

    /// Shows the button, and puts the ring where the text is now.
    package func refresh() {
        guard usable else { ink = nil; button.isHidden = true; ring.isHidden = true; lassoArmed = false; return }
        button.isHidden = false
        if ink != nil, editor.textView.selectedRange() != inkSelection { ink = nil }
        if ink != nil { needsDisplay = true }
        if hovered == nil, let block {
            let at = toView(block)
            ring.setFrameOrigin(CGPoint(x: at.minX - ring.frame.width - 2, y: at.minY - 4))
            ring.isHidden = false
        } else if let hovered, let line = box(of: NSRange(location: hovered.location, length: min(1, hovered.length))) {
            let first = here(line), left = here(CGRect(x: 0, y: line.minY, width: 1, height: line.height)).minX
            ring.setFrameOrigin(CGPoint(x: left - ring.frame.width - 2, y: first.midY - ring.frame.height / 2))
            ring.isHidden = false
        } else { ring.isHidden = true }
    }

    /// By the selection and never over it. In order: above it, where the room between a card and the paragraph will do; below the
    /// last line of its paragraph, so the paragraph's own words stay readable; beside it; and only then over text, below the
    // MARK: The gutter ring

    /// The paragraph with words at `point` (here), reaching into the gutter on its left; nil between and beyond paragraphs.
    package func paragraph(at point: CGPoint) -> NSRange? {
        let view = editor.textView
        guard let layout = view.layoutManager, let container = view.textContainer, layout.numberOfGlyphs > 0 else { return nil }
        let q = view.convert(point, from: self)
        let left = convert(CGPoint(x: 0, y: q.y), from: view).x
        guard point.x >= left - ring.frame.width - 16, q.x <= view.bounds.width else { return nil }
        let inside = CGPoint(x: max(1, q.x) - view.textContainerOrigin.x, y: q.y - view.textContainerOrigin.y)
        let glyph = layout.glyphIndex(for: inside, in: container)
        let used = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
        guard inside.y >= used.minY, inside.y <= used.maxY else { return nil }
        return Self.words(of: view.string as NSString, at: layout.characterIndexForGlyph(at: glyph))
    }
    /// The paragraph holding `offset` without its line break; nil when it is blank.
    package static func words(of text: NSString, at offset: Int) -> NSRange? {
        guard offset >= 0, offset <= text.length else { return nil }
        var range = text.paragraphRange(for: NSRange(location: offset, length: 0))
        while range.length > 0, let c = Unicode.Scalar(text.character(at: NSMaxRange(range) - 1)), CharacterSet.newlines.contains(c) { range.length -= 1 }
        return text.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : range
    }
    /// The pointer is at `point` here, or has left the note.
    package func pointer(at point: CGPoint?) {
        if let point, ring.frame.contains(point), !ring.isHidden { return }
        let next = point.flatMap { usable ? paragraph(at: $0) : nil }
        // With no typed paragraph there: the block of handwriting under the pointer, or just right of the gutter it is over.
        let writing = next != nil ? nil : point.flatMap { point -> CGRect? in
            guard usable else { return nil }
            let known = blocks ?? Handwriting.blocks(strokes().map(\.box))
            blocks = known
            return known.first { toView($0).insetBy(dx: -(ring.frame.width + 16), dy: -4).contains(point) }
        }
        if next != hovered || writing != block { hovered = next; block = writing; refresh() }
    }
    /// The ring, or the keyboard's command: the whole paragraph is chosen.
    package func choose(paragraph range: NSRange) {
        guard usable else { return }
        ink = nil
        window?.makeFirstResponder(editor.textView)
        editor.textView.setSelectedRange(range)
        refresh()
    }
    func chooseCaretParagraph() {
        if let range = Self.words(of: editor.textView.string as NSString, at: editor.textView.selectedRange().location) { choose(paragraph: range) }
    }

    // MARK: AI Lasso

    func toggleLasso() { lassoArmed = !lassoArmed && usable; if lassoArmed { ink = nil } }
    /// Escape: whether there was a lasso or a handwriting choice to put away.
    package func leaveLasso() -> Bool {
        defer { lassoArmed = false; if ink != nil { ink = nil; refresh() } }
        return lassoArmed || ink != nil
    }
    /// Handwriting (these strokes, in this box in canvas units) is chosen, with any typed text caught with it.
    private func choose(handwriting box: CGRect, strokes: [String], text: NSRange?) {
        guard usable else { return }
        window?.makeFirstResponder(editor.textView)
        let selected = text ?? NSRange(location: editor.textView.selectedRange().location, length: 0)
        editor.textView.setSelectedRange(selected)
        inkSelection = selected
        ink = CompanionInkChoice(box: box, strokes: Set(strokes), text: text)
        refresh()
    }
    /// The text a loop (in the text view's units) holds: from the first character with its middle inside to the last.
    package func passage(inside polygon: [CGPoint]) -> NSRange? {
        let view = editor.textView
        guard polygon.count > 2, let layout = view.layoutManager, let container = view.textContainer else { return nil }
        let path = NSBezierPath()
        let origin = view.textContainerOrigin
        path.move(to: CGPoint(x: polygon[0].x - origin.x, y: polygon[0].y - origin.y))
        for p in polygon.dropFirst() { path.line(to: CGPoint(x: p.x - origin.x, y: p.y - origin.y)) }
        path.close()
        let text = view.string as NSString
        var first = Int.max, end = 0
        let glyphs = layout.glyphRange(forBoundingRect: path.bounds, in: container)
        for glyph in glyphs.location..<NSMaxRange(glyphs) {
            let at = layout.characterIndexForGlyph(at: glyph)
            let c = text.rangeOfComposedCharacterSequence(at: at)
            if text.substring(with: c).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            let box = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            if box.width > 0, path.contains(CGPoint(x: box.midX, y: box.midY)) { first = min(first, c.location); end = max(end, NSMaxRange(c)) }
        }
        return end > first ? NSRange(location: first, length: end - first) : nil
    }
    /// A finished loop, in the points of this view: the handwriting and the text in it are chosen. A loop with neither chooses nothing.
    package func choose(loop points: [CGPoint]) {
        let inText = points.map { editor.textView.convert($0, from: self) }
        let loop = points.map { toCanvas($0) }.map { Pt(Float($0.x), Float($0.y)) }
        let range = passage(inside: inText)
        let taken = Handwriting.inside(loop, strokes())
        if let first = taken.first { choose(handwriting: taken.dropFirst().reduce(first.box) { $0.union($1.box) }, strokes: taken.map(\.id), text: range); return }
        guard let range else { return }
        choose(paragraph: range)
    }

    package override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        for view in [button, ring] as [NSView] where !view.isHidden && view.frame.contains(local) { return view.hitTest(local) }
        return lassoArmed && bounds.contains(local) ? self : nil
    }
    package override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    package override func mouseDown(with event: NSEvent) { if lassoArmed { loop = [convert(event.locationInWindow, from: nil)] } }
    package override func mouseDragged(with event: NSEvent) { if !loop.isEmpty { loop.append(convert(event.locationInWindow, from: nil)) } }
    package override func mouseUp(with event: NSEvent) {
        let points = loop
        loop = []
        choose(loop: points)
        refresh()
    }
    package override func scrollWheel(with event: NSEvent) { editor.textView.scrollWheel(with: event) }
    package override func resetCursorRects() { if lassoArmed { addCursorRect(bounds, cursor: .crosshair) } }
    package override func draw(_ dirtyRect: NSRect) {
        if let ink {
            let outline = NSBezierPath(roundedRect: toView(ink.box).insetBy(dx: -6, dy: -6), xRadius: 6, yRadius: 6)
            outline.lineWidth = 1.2
            outline.setLineDash([5, 4], count: 2, phase: 0)
            Paper.accent.setStroke(); outline.stroke()
        }
        guard loop.count > 1 else { return }
        let path = NSBezierPath()
        path.move(to: loop[0])
        for p in loop.dropFirst() { path.line(to: p) }
        path.line(to: loop[0])
        path.lineWidth = 1.6; path.lineCapStyle = .round; path.lineJoinStyle = .round
        path.setLineDash([6, 5], count: 2, phase: 0)
        Paper.accent.setStroke(); path.stroke()
    }
}

/// The salmon ring in the gutter beside a paragraph.
@MainActor package final class GutterRing: HandView {
    var run: () -> Void = {}
    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 44, height: 44))
        toolTip = "Ask about this paragraph"
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel("Ask about this paragraph")
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    package override var isFlipped: Bool { true }
    package override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    package override func mouseDown(with event: NSEvent) {}
    package override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { run() } }
    package override func accessibilityPerformPress() -> Bool { run(); return true }
    package override func draw(_ dirtyRect: NSRect) {
        let ring = NSBezierPath(ovalIn: NSRect(x: bounds.midX - 8.5, y: bounds.midY - 8.5, width: 17, height: 17))
        ring.lineWidth = 1.6
        Paper.accent.setStroke(); ring.stroke()
    }
}
