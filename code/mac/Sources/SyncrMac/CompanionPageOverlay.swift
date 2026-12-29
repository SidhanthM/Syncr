import AppKit

/// Handwriting chosen by the lasso: its box in canvas units, the strokes taken, and the typed text caught with it.
package struct CompanionInkChoice: Equatable {
    package let box: CGRect
    package let strokes: Set<String>
    package let text: NSRange?
}

/// Ask and Draw beside words that are selected, by the mouse, the keyboard or the lasso. Handwriting has them in the lasso's own
/// menu (`InkPill`). Takes the mouse only on the pill.
@MainActor package final class CompanionPageOverlay: NSView {
    private let editor: DocumentEditor
    /// Whether the companion may be asked about the shown note now.
    var available: () -> Bool = { false }
    var ask: () -> Void = {}, draw: () -> Void = {}
    /// The owner's strokes, and from canvas units to this view's points.
    package var strokes: () -> [PageStroke] = { [] }
    /// Fast lookup for only the selected stroke IDs; falls back to filtering `strokes()`.
    var strokesFor: ((Set<String>) -> [PageStroke])?
    package var toView: (CGRect) -> CGRect = { $0 }
    /// The strokes the lasso holds.
    package var selected: () -> Set<String> = { [] }
    /// Handwriting was chosen, or is no longer as it was: its crop is made ahead of the tap, or thrown away.
    var onInkChoice: (CompanionInkChoice?) -> Void = { _ in }
    /// The words the lasso's last loop held, selected in the text until a click elsewhere.
    private var caught: NSRange? { didSet { if caught != oldValue { watchClicks() } } }
    private var clicks: Any?
    package let pill: AskPill
    /// A drag in the text is under way: the pill waits for it to end.
    var selecting = false { didSet { refresh() } }
    /// The selection the pill was used on: it returns when the selection changes.
    private var spent: NSRange?
    package override var isFlipped: Bool { true }

    package init(editor: DocumentEditor) {
        self.editor = editor
        pill = AskPill()
        super.init(frame: .zero)
        pill.ask = { [weak self] in self?.act { $0.ask() } }
        pill.draw = { [weak self] in self?.act { $0.draw() } }
        pill.isHidden = true
        addSubview(pill)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func act(_ action: (CompanionPageOverlay) -> Void) {
        spent = editor.textView.selectedRange()
        action(self)
        refresh()
    }
    /// In Draw mode a click never reaches the text, so words the lasso selected are let go of here.
    private func watchClicks() {
        if caught == nil { if let clicks { NSEvent.removeMonitor(clicks) }; clicks = nil; return }
        guard clicks == nil else { return }
        clicks = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window else { return }
                let onPill = !self.pill.isHidden && self.pill.frame.contains(self.convert(event.locationInWindow, from: nil))
                if !onPill, self.selected().isEmpty { self.letGo() }
            }
            return event
        }
    }
    /// Another note is shown.
    func reset() { caught = nil; spent = nil; pill.isHidden = true }
    /// Escape, or a new loop: whether there were words of the lasso's to let go of.
    @discardableResult package func letGo() -> Bool {
        guard let was = caught else { return false }
        caught = nil
        if editor.textView.selectedRange() == was { editor.textView.setSelectedRange(NSRange(location: was.location, length: 0)) }
        refresh()
        return true
    }

    /// The owner's handwriting the lasso holds; nil when it holds none.
    package var ink: CompanionInkChoice? {
        let ids = selected()
        guard !ids.isEmpty else { return nil }
        let taken = strokesFor?(ids) ?? strokes().filter { ids.contains($0.id) }
        guard let first = taken.first else { return nil }
        return CompanionInkChoice(box: taken.dropFirst().reduce(first.box) { $0.union($1.box) }, strokes: Set(taken.map(\.id)), text: caught)
    }
    /// The strokes changed: a crop made ahead no longer shows them.
    func strokesChanged() { onInkChoice(nil) }

    var usable: Bool { window != nil && !editor.isHidden && available() }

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

    /// Puts the pill by the selected words. With handwriting held, the lasso's menu has Ask and Draw instead.
    package func refresh() {
        let selected = editor.textView.selectedRange()
        if selected != spent { spent = nil }
        if let caught, caught != selected { self.caught = nil }
        guard usable, selected.length > 0, spent == nil, !selecting, self.selected().isEmpty, let box = box(of: selected).map(here), box.intersects(bounds) else {
            pill.isHidden = true; return
        }
        let at = PillPlacement.place(box: InkBounds(box), width: Float(pill.frame.width), height: Float(pill.frame.height), screen: InkBounds(bounds), gap: 8, margin: 8)
        pill.setFrameOrigin(CGPoint(x: CGFloat(at.x), y: CGFloat(at.y)))
        pill.isHidden = false
    }

    /// The paragraph holding `offset` without its line break; nil when it is blank.
    package static func words(of text: NSString, at offset: Int) -> NSRange? {
        guard offset >= 0, offset <= text.length else { return nil }
        var range = text.paragraphRange(for: NSRange(location: offset, length: 0))
        while range.length > 0, let c = Unicode.Scalar(text.character(at: NSMaxRange(range) - 1)), CharacterSet.newlines.contains(c) { range.length -= 1 }
        return text.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : range
    }
    /// The whole paragraph is selected.
    package func choose(paragraph range: NSRange) {
        guard usable else { return }
        window?.makeFirstResponder(editor.textView)
        spent = nil
        editor.textView.setSelectedRange(range)
        refresh()
    }
    func chooseCaretParagraph() {
        if let range = Self.words(of: editor.textView.string as NSString, at: editor.textView.selectedRange().location) { choose(paragraph: range) }
    }

    // MARK: The lasso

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
    /// The lasso closed round `loop` (canvas units) and holds what it took: typed words inside are selected too.
    package func lassoed(_ loop: [Pt]) {
        letGo()
        guard usable else { return }
        let points = loop.map { editor.textView.convert(toView(CGRect(x: CGFloat($0.x), y: CGFloat($0.y), width: 0, height: 0)).origin, from: self) }
        if let range = passage(inside: points) { choose(paragraph: range); caught = range }
        if let ink { onInkChoice(ink) }
    }

    package override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return !pill.isHidden && pill.frame.contains(local) ? pill.hitTest(local) : nil
    }
}

/// Ask and Draw, by selected words.
@MainActor package final class AskPill: RaisedSurface {
    var ask: () -> Void = {}, draw: () -> Void = {}
    init() {
        super.init(radius: 12)
        var x: CGFloat = 4
        for button in Self.buttons(ask: { [weak self] in self?.ask() }, draw: { [weak self] in self?.draw() }) {
            button.frame.origin = NSPoint(x: x, y: 4); addSubview(button); x = button.frame.maxX
        }
        setFrameSize(NSSize(width: x + 4, height: 8 + InkPill.cell))
        setAccessibilityLabel("Syncr")
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    /// The same two in the lasso's menu.
    static func buttons(ask: @escaping () -> Void, draw: @escaping () -> Void) -> [InkGlyphButton] {
        [InkGlyphButton(PenArtData.companion, label: "Ask", word: "Ask", cell: InkPill.cell, run: ask),
         InkGlyphButton(PenArtData.mode_draw, label: "Draw", word: "Draw", cell: InkPill.cell, run: draw)]
    }
}
