import AppKit

/// Handwriting chosen by the AI Lasso or the ring: its box in canvas units, the strokes taken, and the typed text caught with it.
package struct CompanionInkChoice: Equatable {
    package let box: CGRect
    package let strokes: Set<String>
    package let text: NSRange?
}

/// What summons the companion on the page (companion ink v1, slice 7): the pill by a chosen passage, the ring in the gutter beside the
/// paragraph under the pointer, and the AI Lasso's loop. Typed text ends as a selection of the note's text, handwriting as a choice
/// outlined on the page; the pill sits by either, and Ask, Sketch and Challenge act on it. It lies over the note in view points and takes a mouse only on the pill, the ring, or while the
/// lasso is out.
@MainActor package final class CompanionPageOverlay: NSView {
    private let editor: DocumentEditor
    /// Whether the companion may be asked about the shown note now.
    var available: () -> Bool = { false }
    var ask: () -> Void = {}, sketch: () -> Void = {}, challenge: () -> Void = {}
    /// The companion's cards on the note, which the pill keeps off.
    var cards: () -> [NSView] = { [] }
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
    package private(set) var pill: CompanionPill!
    package let ring = GutterRing()
    /// The sketch being waited for: its plan strip and the line under its passage, shown whether or not anything may be asked now.
    package var wait: SketchWait? { didSet { if wait != oldValue { placeWait() } } }
    package let strip = SketchStrip()
    package let underline = PassageUnderline()
    /// Where the strip goes, here: its top left corner and the width there is. Nil until the note has a place for it.
    var stripSlot: () -> CGRect? = { nil }
    /// The strip's height in points (0: none), for the note to keep room for it.
    var onStripHeight: (CGFloat) -> Void = { _ in }
    /// A drag in the text is under way: the pill waits for it to end.
    var selecting = false { didSet { refresh() } }
    /// The selection the pill was used on or put away for; it returns when the selection changes.
    private var spent: NSRange?
    private var hovered: NSRange?
    /// The last loop's box in the text view's units, so the pill sits clear of the loop too.
    private var looped: (range: NSRange, box: CGRect)?
    package private(set) var lassoArmed = false { didSet { if lassoArmed != oldValue { loop = []; window?.invalidateCursorRects(for: self) } } }
    private var loop: [CGPoint] = [] { didSet { needsDisplay = true } }
    package override var isFlipped: Bool { true }

    package init(editor: DocumentEditor) {
        self.editor = editor
        super.init(frame: .zero)
        pill = CompanionPill(ask: { [weak self] in self?.act(self?.ask) }, sketch: { [weak self] in self?.act(self?.sketch) },
                             challenge: { [weak self] in self?.act(self?.challenge) })
        pill.isHidden = true; ring.isHidden = true
        ring.run = { [weak self] in
            guard let self else { return }
            if let hovered = self.hovered { self.choose(paragraph: hovered) }
            else if let block = self.block { self.choose(handwriting: block, strokes: self.strokes().filter { block.contains($0.box) }.map(\.id), text: nil) }
        }
        strip.isHidden = true; underline.isHidden = true
        addSubview(underline); addSubview(ring); addSubview(pill); addSubview(strip)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func act(_ action: (() -> Void)?) {
        spent = editor.textView.selectedRange()
        lassoArmed = false
        action?()
        ink = nil
        refresh()
    }
    /// A click anywhere else puts a handwriting choice away (a text selection ends by itself).
    private func watchClicks() {
        if ink == nil { if let clicks { NSEvent.removeMonitor(clicks) }; clicks = nil; return }
        guard clicks == nil else { return }
        clicks = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window, !self.lassoArmed else { return }
                let at = self.convert(event.locationInWindow, from: nil)
                if !([self.strip, self.pill, self.ring] as [NSView]).contains(where: { !$0.isHidden && $0.frame.contains(at) }) { self.ink = nil; self.refresh() }
            }
            return event
        }
    }
    /// Another note is shown.
    func reset() { ink = nil; block = nil; blocks = nil; spent = nil; hovered = nil; looped = nil; lassoArmed = false; ring.isHidden = true; pill.isHidden = true }

    private func placeWait() {
        guard let wait, !editor.isHidden else {
            if self.wait == nil { strip.closeField() }
            strip.isHidden = true; underline.isHidden = true; onStripHeight(0); return
        }
        underline.frame = bounds
        if wait.plan.inWords { underline.isHidden = true }
        else { underline.show(wait.box.map { [toView($0)] } ?? wait.passage.map { lines(of: $0).map(here) } ?? [], for: wait.id) }
        // The first fit is what asks for the room; its place follows from that.
        strip.fit(wait.plan, width: min(520, max(280, stripSlot()?.width ?? 520)))
        onStripHeight(strip.frame.height)
        if let slot = stripSlot() {
            strip.setFrameOrigin(CGPoint(x: slot.minX, y: slot.minY))
            strip.isHidden = false
        } else { strip.isHidden = true }
    }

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

    /// Puts the pill and the ring where the text is now.
    package func refresh() {
        placeWait()
        guard usable else { ink = nil; pill.isHidden = true; ring.isHidden = true; lassoArmed = false; return }
        let selected = editor.textView.selectedRange()
        if selected != spent { spent = nil }
        if ink != nil, selected != inkSelection { ink = nil }
        // A card's top and bottom edges are empty: a few points of them may be borrowed to fit the pill in a gap.
        let clear = { self.cards().map { self.convert($0.bounds, from: $0).insetBy(dx: 0, dy: 3) } }
        if let ink {
            var at = toView(ink.box)
            if let text = ink.text, let box = box(of: text) { at = at.union(here(box)) }
            pill.offersChallenge = ink.text != nil
            pill.isHidden = !at.intersects(bounds)
            pill.setFrameOrigin(Self.place(by: at, size: pill.frame.size, in: bounds, clearOf: clear()))
            needsDisplay = true
        } else if selected.length > 0, spent == nil, !selecting, var box = box(of: selected) {
            if let looped, looped.range == selected { box = box.union(looped.box) }
            let at = here(box)
            let paragraph = self.box(of: (editor.textView.string as NSString).paragraphRange(for: selected)).map(here)
            pill.offersChallenge = true
            pill.isHidden = !at.intersects(bounds)
            pill.setFrameOrigin(Self.place(by: at, paragraph: paragraph, size: pill.frame.size, in: bounds, clearOf: clear()))
        } else { pill.isHidden = true }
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
    /// selection or past a card. Cards are kept clear of while any spot allows.
    package static func place(by box: CGRect, paragraph: CGRect? = nil, size: CGSize, in screen: CGRect, clearOf cards: [CGRect] = []) -> CGPoint {
        let gap: CGFloat = 8, tight: CGFloat = 2
        let x = min(max(box.midX - size.width / 2, screen.minX + gap), screen.maxX - gap - size.width)
        let y = min(max(box.midY - size.height / 2, screen.minY + gap), screen.maxY - gap - size.height)
        let end = max(box.maxY, paragraph?.maxY ?? box.maxY)
        var spots = [CGPoint(x: x, y: box.minY - gap - size.height), CGPoint(x: x, y: box.minY - tight - size.height),
                     CGPoint(x: x, y: end + gap), CGPoint(x: x, y: end + tight),
                     CGPoint(x: box.maxX + gap, y: y), CGPoint(x: box.minX - gap - size.width, y: y),
                     CGPoint(x: x, y: box.maxY + gap)]
        spots += cards.flatMap { [CGPoint(x: x, y: $0.minY - gap - size.height), CGPoint(x: x, y: $0.maxY + gap)] }
            .sorted { abs($0.y - box.midY) < abs($1.y - box.midY) }
        let inside = screen.insetBy(dx: tight, dy: tight)
        let open = spots.map { CGRect(origin: $0, size: size) }.filter { inside.contains($0) && !$0.intersects(box) }
        let at = open.first { spot in !cards.contains { $0.intersects(spot) } } ?? open.first
        return at?.origin ?? CGPoint(x: x, y: y)
    }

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
    /// The ring, or the keyboard's command: the whole paragraph is chosen and the pill opens.
    package func choose(paragraph range: NSRange) {
        guard usable else { return }
        ink = nil
        window?.makeFirstResponder(editor.textView)
        spent = nil
        editor.textView.setSelectedRange(range)
        refresh()
    }
    func chooseCaretParagraph() {
        if let range = Self.words(of: editor.textView.string as NSString, at: editor.textView.selectedRange().location) { choose(paragraph: range) }
    }

    // MARK: AI Lasso

    func toggleLasso() { lassoArmed = !lassoArmed && usable; if lassoArmed { ink = nil; pill.isHidden = true } }
    /// Escape: whether there was a lasso or a handwriting choice to put away.
    package func leaveLasso() -> Bool {
        defer { lassoArmed = false; if ink != nil { ink = nil; refresh() } }
        return lassoArmed || ink != nil
    }
    /// Handwriting (these strokes, in this box in canvas units) is chosen, with any typed text caught with it, and the pill opens.
    private func choose(handwriting box: CGRect, strokes: [String], text: NSRange?) {
        guard usable else { return }
        window?.makeFirstResponder(editor.textView)
        spent = nil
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
    /// A finished loop, in the points of this view: the handwriting and the text in it are chosen and the pill opens at the loop. A
    /// loop with neither chooses nothing.
    package func choose(loop points: [CGPoint]) {
        let inText = points.map { editor.textView.convert($0, from: self) }
        let loop = points.map { toCanvas($0) }.map { Pt(Float($0.x), Float($0.y)) }
        let range = passage(inside: inText)
        let taken = Handwriting.inside(loop, strokes())
        if let first = taken.first { choose(handwriting: taken.dropFirst().reduce(first.box) { $0.union($1.box) }, strokes: taken.map(\.id), text: range); return }
        guard let range else { return }
        let xs = inText.map(\.x), ys = inText.map(\.y)
        looped = (range, CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!))
        choose(paragraph: range)
    }

    package override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        for view in [strip, pill, ring] as [NSView] where !view.isHidden && view.frame.contains(local) { return view.hitTest(local) }
        return lassoArmed && bounds.contains(local) ? self : nil
    }
    package override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    package override func mouseDown(with event: NSEvent) { if lassoArmed { pill.isHidden = true; loop = [convert(event.locationInWindow, from: nil)] } }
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

/// Ask, Sketch and Challenge, lettered by hand.
@MainActor package final class CompanionPill: RaisedSurface {
    package private(set) var words: [PillWord] = []
    init(ask: @escaping () -> Void, sketch: @escaping () -> Void, challenge: @escaping () -> Void) {
        super.init(radius: 24)
        defer { fit() }
        var x: CGFloat = 8
        for (art, label, run) in [(PenArtData.wordAsk, "Ask", ask), (PenArtData.wordSketch, "Sketch", sketch), (PenArtData.wordChallenge, "Challenge", challenge)] {
            let word = PillWord(art, label: label, run: run)
            word.frame.origin = CGPoint(x: x, y: 2); x += word.frame.width
            addSubview(word); words.append(word)
        }
        setAccessibilityLabel("Syncr")
    }
    /// Challenge asks about typed words, so handwriting alone is not offered it.
    package var offersChallenge = true { didSet { if offersChallenge != oldValue { words.last?.isHidden = !offersChallenge; fit() } } }
    private func fit() {
        setFrameSize(NSSize(width: (words.last { !$0.isHidden }?.frame.maxX ?? 0) + 8, height: 48))
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// One of the pill's words, drawn from the generated strands.
@MainActor package final class PillWord: HandView {
    private let word: PenArtData.Word
    private let run: () -> Void
    private var hovering = false { didSet { needsDisplay = true } }
    /// View points to a sheet unit: the lower-case letters stand about nine points high.
    private static let scale: CGFloat = 4.6

    init(_ word: PenArtData.Word, label: String, run: @escaping () -> Void) {
        self.word = word; self.run = run
        super.init(frame: NSRect(x: 0, y: 0, width: max(44, CGFloat(word.width) * Self.scale + 12), height: 44))
        toolTip = label
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel(label)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    package override var isFlipped: Bool { true }
    package override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    package override func mouseEntered(with event: NSEvent) { hovering = true }
    package override func mouseExited(with event: NSEvent) { hovering = false }
    package override func mouseDown(with event: NSEvent) {}
    package override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { run() } }
    package override func accessibilityPerformPress() -> Bool { run(); return true }
    package override func draw(_ dirtyRect: NSRect) {
        let k = Self.scale
        let origin = CGPoint(x: (bounds.width - CGFloat(word.width) * k) / 2, y: (bounds.height - CGFloat(PenArtData.wordHeight) * k) / 2)
        let path = NSBezierPath()
        for strand in word.art.strands {
            let points = PenGlyphView.outline(strand, scale: k)
            guard let first = points.first else { continue }
            path.move(to: CGPoint(x: origin.x + first.x, y: origin.y + first.y))
            for p in points.dropFirst() { path.line(to: CGPoint(x: origin.x + p.x, y: origin.y + p.y)) }
            path.close()
        }
        path.windingRule = .nonZero
        (hovering ? Theme.accent : Theme.ink).setFill()
        path.fill()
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
