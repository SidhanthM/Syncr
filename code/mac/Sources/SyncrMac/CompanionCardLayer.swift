import AppKit
import SyncrCore

/// What a card may ask of the companion.
@MainActor package protocol CompanionCardActions: AnyObject {
    /// A reply typed under an answer (`id`: its thread, or its drawing); false when it could not be sent, so the words stay.
    func reply(_ id: String, text: String, restore: @escaping (String) -> Void) -> Bool
    /// Stops the answer being worked on, and `askAgain` asks for it once more.
    func stopWriting()
    func askAgain()
    /// Fold and Open: where the answer on `anchor` stands, stored as the owner's.
    func stand(_ anchor: String, _ to: StandTo)
    /// The same, where what to store names the note's words as they stand once typing is saved (nil: a note without any).
    func stand(_ anchor: String, by to: @escaping @Sendable (TextBlockView?) -> StandTo)
    /// This note is only answered when asked from here on.
    func onlyWhenAsked()
    /// x: the whole answer on `anchor` goes.
    func removeAnswer(_ anchor: String)
    func storedImage(_ id: String) -> NSImage?
    func replaySketch(_ id: String)
}

/// The answer being waited for, typed or drawn, or just stopped: what the controller knows of it.
package struct LiveAnswer: Equatable {
    /// The thread the words go to; its stored card waits while this stands in its place.
    package var thread: String?
    /// The UTF-16 end of the passage asked about, or the handwriting's box in canvas units.
    package var end: Int?
    package var passage: NSRange?
    package var box: CGRect?
    package var words = ""
    package var typing = false
    package var stopped = false
    /// Why it did not come, in place of "Stopped".
    package var why: String?
    /// The waiting line, until the first letter or stroke is in hand.
    package var line: WaitWords?
    /// Where the first stroke begins, from the drawing's own corner: a drawing comes, not words.
    package var stroke: CGPoint?
    /// The room the drawing being made takes, and the ID its strokes will be stored under.
    package var drawing: CGFloat = 0
    package var record: String?
    package init() {}
}

/// Companion answers on the note, under passages or in the margin, their room, and the one being written. Cards in canvas
/// units; `position` places them.
@MainActor package final class CompanionCardLayer {
    let documentEditor: DocumentEditor
    /// What is aside, and the answer in the hand (CompanionDrag.swift).
    package let drag = AnswerDrag()
    var controller: (any CompanionCardActions)? { lastShown?.controller }
    func storedItem(_ id: String) -> CompanionItemView? { lastShown?.items.first { $0.id == id } }
    /// The two layers the cards are drawn in, in canvas coordinates: stored items below, what is being written above.
    package let overlay = CompanionOverlay()
    package let streamOverlay = CompanionOverlay()
    var geometry: () -> NoteGeometry = { .legacy }
    /// Whether the view is in a window: with none, nothing glides.
    var inWindow: () -> Bool = { false }
    /// Show this rectangle (canvas units): the margin card of a thread just made or pinned.
    var onReveal: (CGRect) -> Void = { _ in }
    private var revealing: String?
    /// Cards moved, or the text under them: the view places everything again.
    package var onReposition: () -> Void = {}
    /// The stored items on screen changed.
    package var onItemsChanged: () -> Void = {}
    package init(editor: DocumentEditor) { documentEditor = editor }
    /// How far below its anchor point a stored parametric sketch reaches, by sketch item ID.
    package var sketchExtent: (String) -> CGFloat? = { _ in nil }
    /// Live anchor offset `(columnLeft, top)` for each text-anchored parametric sketch, and the ones a folded answer hides.
    package var onSketchOffsets: ([String: SIMD2<Float>], _ hidden: Set<String>) -> Void = { _, _ in }
    /// Where the drawing being made goes: the top of its room, in canvas units.
    package var onLiveDrawing: (CGFloat) -> Void = { _ in }
    /// Set by the controller; laid out where its answer will stand.
    package var live: LiveAnswer? { didSet { if live != oldValue { follow(oldValue) } } }
    package private(set) var liveCard: ThreadCard?
    package private(set) var waiting: WaitView?
    var ownerDrawing: () -> Bool = { false }
    /// The bottom of a stored pinned sketch (canvas units), by sketch item ID.
    var sketchBottom: (String) -> CGFloat? = { _ in nil }
    /// The last caption of a stored sketch, by item ID.
    var sketchCaption: (String) -> String = { _ in "" }
    /// Heights the pass gave each sketch it drew, standing in until its strokes are read back.
    private var sketchHeights: [String: CGFloat] = [:]
    /// How much a free drawing's card takes under it with `caption`, at the narrowest a card is.
    func freeCardHeight(caption: String) -> CGFloat {
        var content = CompanionThreadContent(id: ""), controls = ThreadCard.Controls()
        content.sketches = [""]; content.caption = caption; controls.remove = {}
        return ThreadCard(content, width: DrawPlace.cardWidth, controls: controls).fittedHeight
    }
    /// The height a drawing will have, told before its strokes are read back.
    package func expect(sketch id: String, height: CGFloat) { sketchHeights[id] = height }
    /// The room stored answers take under each paragraph (by its start), as last laid out: a new one goes under them.
    private var answerRoom: [Int: CGFloat] = [:]
    private var lastShown: (items: [CompanionItemView], colour: NSColor, controller: (any CompanionCardActions)?, images: [ImageMarkView])?
    /// Lays the stored cards out again as last shown: a sketch's strokes arrived, or the sketch being drawn changed.
    package func refresh() {
        guard let l = lastShown, let controller = l.controller else { return }
        show(items: l.items, colour: l.colour, controller: controller, images: l.images)
    }
    /// The owner wrote: the buttons of earlier answers are now the mouse's to bring up, and "Stopped" goes.
    package func writtenOn() {
        if live?.stopped == true { live = nil }
        guard !fresh.isEmpty else { return }
        fresh = []
        refresh()
    }
    /// Whether any stored sketch is on the note.
    package var hasSketches: Bool { lastShown?.items.contains { if case .sketch = $0.body { return !$0.tombstone }; return false } ?? false }
    private var isCanvas: Bool { geometry().isCanvas }

    /// Folded answers, those being replied to and their reply lines, by anchor: how the cards look here, not part of the note.
    /// A line with words in it is kept for the app's run.
    private var replying: Set<String> = []
    private var fresh: Set<String> = []
    private var replies: [String: ReplyField] = [:]
    /// While the cards are laid out: the one that has the reply line being typed in.
    private var typingCard: ThreadCard?
    private var retype: NSRange?
    private var companionGaps: [Int: CGFloat] = [:]
    /// The room ink keeps under paragraphs (`InkPage`), by UTF-16 offset. It never glides: the strokes move with it, at once.
    package private(set) var inkGaps: [Int: CGFloat] = [:]
    package func setInkGaps(_ gaps: [Int: CGFloat]) {
        guard gaps != inkGaps else { return }
        inkGaps = gaps; applyGaps()
    }
    private func withInk(_ gaps: [Int: CGFloat]) -> [Int: CGFloat] {
        let ns = documentEditor.textView.string as NSString
        return inkGaps.reduce(into: gaps) { out, ink in
            let start = ns.length > 0 ? ns.paragraphRange(for: NSRange(location: min(max(0, ink.key), ns.length - 1), length: 0)).location : 0
            out[start, default: 0] += ink.value
        }
    }
    /// Words of a just-ended answer, shown until the stored reply arrives (more companion messages than `before`).
    private var finishedAnswer: (thread: String, text: String, before: Int, at: CFTimeInterval)?
    /// Companion items already on screen for this note; nil until its first load. Only later arrivals dissolve in.
    private var knownItems: Set<String>?
    private var knownImages: Set<String>?
    private var arrivedAt: [String: CFTimeInterval] = [:]
    /// Paragraph gaps as laid out right now, gliding towards `targetGaps` when an answer grows or settles.
    private var shownGaps: [Int: CGFloat] = [:]
    private var targetGaps: [Int: CGFloat] = [:]
    /// The same without ink's room: what the glide moves to.
    private var glideTargets: [Int: CGFloat] = [:]
    private var glide: Timer?
    private var streamText: NSTextField?
    private var companionCards: [(NSView, CGFloat, CGFloat, CGFloat, CGFloat)] = []
    private var shownCards: [CGRect] = []
    /// Cards of stored companion items by item id, so one that goes (removed, undone) can dissolve out in place.
    private var cardIDs: [String: NSView] = [:]
    private var leaving: [NSView] = []

    /// A change of the answer being waited for: its line's words, its first letter or stroke, its end.
    private func follow(_ old: LiveAnswer?) {
        if let old, let thread = old.thread, !old.words.isEmpty, live?.thread != thread, live?.stopped != true,
           case let stored = storedThread(thread)?.content.messages.filter(\.companion) ?? [], stored.last?.text.hasPrefix(old.words.prefix(80)) != true {
            finishedAnswer = (thread, old.words, stored.count, CACurrentMediaTime())
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.keptAnswerSeconds + 0.1) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.finishedAnswer?.thread == thread else { return }
                    self.finishedAnswer = nil; self.refresh()
                }
            }
        }
        refresh()
    }
    private func storedThread(_ id: String) -> (content: CompanionThreadContent, inMargin: Bool)? {
        lastShown.flatMap { l in l.items.first { $0.id == id }.flatMap { CompanionStore.thread($0, in: l.items) } }
    }

    /// How far left and right the margin cards go, so that a view may be panned to them.
    var marginReach: ClosedRange<Float>? {
        var spans = companionCards.filter { $0.3 == ThreadCard.marginWidth }.map { ($0.1, $0.1 + $0.3) }
        if let live = liveCard, live.frame.width == ThreadCard.marginWidth { spans.append((live.frame.minX, live.frame.maxX)) }
        spans += (Array(drag.boxes.values) + drag.handles.values.map(\.frame)).map { ($0.minX, $0.maxX) }
        guard let low = spans.map(\.0).min(), let high = spans.map(\.1).max() else { return nil }
        return Float(low)...Float(high)
    }
    /// Asks the view to show the thread's margin card, now or when it is first placed there.
    func reveal(thread id: String) { revealing = id; refresh() }
    private func revealPlaced() {
        guard let id = revealing, let card = identified.first(where: { $0.0 == id }), card.4 == ThreadCard.marginWidth else { return }
        revealing = nil
        onReveal(CGRect(x: card.2, y: card.3, width: card.4, height: card.5))
    }
    /// The cards' rectangles, in canvas units.
    package var rects: [CGRect] { companionCards.map { CGRect(x: $0.1, y: $0.2, width: $0.3, height: $0.4) } }
    /// Every placed card with its stored item's ID, when it has one.
    package var identified: [(String?, NSView, CGFloat, CGFloat, CGFloat, CGFloat)] {
        let ids = Dictionary(cardIDs.map { (ObjectIdentifier($0.value), $0.key) }, uniquingKeysWith: { a, _ in a })
        return companionCards.map { (ids[ObjectIdentifier($0.0)], $0.0, $0.1, $0.2, $0.3, $0.4) }
    }
    /// Opens the reply line of the answer that drawing `sketch` belongs to; nil where that answer takes no reply.
    func reply(under sketch: String) -> (() -> Void)? {
        guard case .sketch(let anchor, _, _, _, _, _, _)? = storedItem(sketch)?.body else { return nil }
        return companionCards.lazy.compactMap { $0.0 as? ThreadCard }.first { $0.content.anchor == anchor }?.controls.reply
    }
    /// The note's document went away: what was known about its cards goes too.
    package func forgetNote() {
        revealing = nil; replying = []; fresh = []; replies = replies.filter { !$0.value.stringValue.isEmpty }; knownItems = nil; knownImages = nil; finishedAnswer = nil; lastShown = nil
        drag.forget()
        sketchHeights = [:]; answerRoom = [:]; live = nil; liveCard?.removeFromSuperview(); liveCard = nil; waiting?.removeFromSuperview(); waiting = nil
    }

    /// What was asked for under `anchor` has started: its words leave the line.
    func replySent(_ anchor: String, _ words: String) {
        guard let field = replies[anchor], field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) == words else { return }
        let typing = field.currentEditor() != nil
        field.stringValue = ""; replying.remove(anchor); refresh()
        if typing { keysToNote() }
    }
    /// After a reply is sent or put away, and never because its card has gone.
    private func keysToNote() { if !documentEditor.isHidden { documentEditor.textView.window?.makeFirstResponder(documentEditor.textView) } }

    /// Puts the layers and the cards where the view at `viewport` shows them: `visible` canvas units across a view of `viewSize`
    /// points, `scale` points to a unit.
    package func position(viewport: Viewport, visible: SIMD2<Float>, viewSize: CGSize, scale: CGFloat, geometry: NoteGeometry) {
        let overlayHeight = max(8000, documentEditor.textView.frame.maxY + 3000)
        // Include negative canvas coordinates so left-margin cards both draw and receive clicks.
        let asides = drag.boxes.values.reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -300, dy: 0)
        let overlayLeft = min(0, documentEditor.columnLeft - 140 - ThreadCard.marginWidth, asides.isNull ? 0 : asides.minX)
        let overlayWidth = max(geometry.bounds.maxX, documentEditor.columnRight + 140 + ThreadCard.marginWidth, asides.isNull ? 0 : asides.maxX) - overlayLeft
        var overlayFrame = CGRect(x: (overlayLeft - CGFloat(viewport.left)) * scale, y: -CGFloat(viewport.top) * scale, width: overlayWidth * scale, height: overlayHeight * scale)
        var overlayBounds = CGRect(x: overlayLeft, y: 0, width: overlayWidth, height: overlayHeight)
        if geometry.isCanvas {
            // No edges: the overlays are exactly the view, looking at the part of the canvas the view shows.
            overlayFrame = CGRect(origin: .zero, size: viewSize)
            overlayBounds = CGRect(x: CGFloat(viewport.left), y: CGFloat(viewport.top), width: CGFloat(visible.x), height: CGFloat(visible.y))
        }
        placeView(overlay, frame: overlayFrame, bounds: overlayBounds)
        placeView(streamOverlay, frame: overlayFrame, bounds: overlayBounds)
        streamText?.frame = CGRect(x: documentEditor.columnLeft - 140 - ThreadCard.marginWidth,y: 260,width: ThreadCard.marginWidth,height: 360)
        for (view,x,y,w,h) in companionCards where view !== drag.heldCard {
            placeView(view, frame: CGRect(x:x,y:y,width:w,height:h), bounds: CGRect(x: 0, y: 0, width: w, height: h))
        }
    }

    /// Whether any card moved or was resized since this was last asked.
    package func takeMoved() -> Bool {
        // A pan calls this too; only cards that moved or were resized are news for the pad.
        let now = rects
        guard now != shownCards else { return false }
        shownCards = now
        return true
    }

    package func show(items: [CompanionItemView], colour: NSColor, controller: any CompanionCardActions, images: [ImageMarkView] = []) {
        lastShown = (items, colour, controller, images)
        // An answer in the air keeps its card; the page is laid again when the hand lets go.
        if drag.lifted { return }
        let insideBefore = drag.inside
        drag.answers = [:]; drag.boxes = [:]; drag.inside = []
        if let live, let record = live.record, live.drawing > 0 { sketchHeights[record] = live.drawing }
        let previousCards = companionCards, previousIDs = cardIDs
        // The card whose reply is being typed stays on the page and is updated in place (`card`): taking its field off the page,
        // even for a moment, would commit an input method's unfinished text.
        let typing = replies.values.first { $0.currentEditor() != nil }
        typingCard = typing?.superview as? ThreadCard
        // Set when that card has to be made again: the new one's line takes the keys back.
        defer {
            if let typing, let window = typing.window, let caret = retype { window.makeFirstResponder(typing); typing.currentEditor()?.selectedRange = caret }
            retype = nil
        }
        overlay.subviews.filter { v in v !== typingCard && !leaving.contains { $0 === v } }.forEach { $0.removeFromSuperview() }
        companionCards = companionCards.filter { c in leaving.contains { $0 === c.0 } }; cardIDs = [:]
        defer { dissolveGone(previousIDs, previousCards, items: items) }
        let arrived = knownItems.map { Set(items.map(\.id)).subtracting($0) } ?? []
        knownItems = Set(items.map(\.id))
        let freshImages = knownImages.map { Set(images.map(\.id)).subtracting($0) } ?? []
        knownImages = Set(images.map(\.id))
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        // An answer is new when anything of it just came: its thread, a reply or its drawing.
        for id in arrived {
            switch byID[id]?.body {
            case .marginNote(let a, _, _, _, _, _): fresh.insert(a)
            case .sketch(let a, _, _, _, _, _, _): fresh.insert(a)
            case .threadMessage(let thread, _, _, _, _): if case .marginNote(let a, _, _, _, _, _) = byID[thread]?.body { fresh.insert(a) }
            default: break
            }
        }
        // Something that arrived within the last dissolve keeps dissolving through a rebuild of the cards.
        var arrivals: [(NSView, CFTimeInterval)] = []
        let now = CACurrentMediaTime()
        func arrive(_ view: NSView, _ id: String, fresh: Bool) {
            if fresh { arrivedAt[id] = now }
            if let t = arrivedAt[id], Dither.freeze != nil || now - t < Motion.reveal { arrivals.append((view, now - t)) }
        }
        let text = documentEditor.textView.string
        func utf16(_ byte: UInt32) -> Int { let bytes = Array(text.utf8); guard Int(byte) <= bytes.count else { return 0 }; return String(decoding: bytes[..<Int(byte)], as: UTF8.self).utf16.count }
        // Where each anchor of a passage ends. A deleted passage keeps its place, so that its answer stays there.
        var gone: Set<String> = []
        let anchorEnd = Dictionary(uniqueKeysWithValues: items.compactMap { item -> (String, Int)? in
            if case .anchor(.text(_,_,let end,let lost), _) = item.body, !item.tombstone { if lost { gone.insert(item.id) }; let at = utf16(end); return (item.id, max(0, at - 1)) }; return nil
        })
        // The drawings of each anchor, pinned marks aside: they keep their place on the canvas.
        var drawings: [String: [CompanionItemView]] = [:]
        for item in items.sorted(by: { $0.id < $1.id }) where !item.tombstone {
            if case .sketch(let a, _, _, _, _, false, _) = item.body, anchorEnd[a] != nil { drawings[a, default: []].append(item) }
        }
        func height(_ item: CompanionItemView) -> CGFloat {
            guard case .sketch(_, _, _, _, let offsetY, _, _) = item.body else { return 0 }
            return sketchExtent(item.id) ?? sketchHeights[item.id] ?? CGFloat(offsetY + 240)
        }
        /// The drawing's part of an answer's content.
        func draw(_ list: [CompanionItemView], into content: inout CompanionThreadContent) {
            content.sketches = list.map(\.id)
            content.drawing = list.map(height).reduce(0, +)
            content.caption = list.map { sketchCaption($0.id) }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        let stored = Dictionary(companionAnswers(items: items).map { ($0.anchorId, $0) }, uniquingKeysWith: { a, _ in a })
        func dressed(_ content: CompanionThreadContent) -> CompanionThreadContent {
            var content = content
            if let answer = stored[content.anchor] {
                content.folded = answer.stand == .folded
                content.began = answer.began
                content.unopened = CompanionStore.unopened(answer, items)
            }
            content.aside = stored[content.anchor]?.isAside == true
            content.fresh = fresh.contains(content.anchor)
            content.replying = replying.contains(content.anchor) || replies[content.anchor]?.stringValue.isEmpty == false
            return content
        }
        // Each answer under a passage: (anchor, where its paragraph is, what it shows). Margin notes apart.
        var answers: [(anchor: String, at: Int, content: CompanionThreadContent)] = []
        var asides: [CompanionThreadContent] = []
        var margins: [(id: String, anchorID: String, anchor: MarginAnchor, range: NSRange, content: CompanionThreadContent)] = []
        // On a canvas the cards hang from the boxes their anchors name, placed by the shared `layout_canvas_cards`.
        var canvasAnchors: [String: CGRect] = [:]
        let views = CompanionStore.threads(items)
        for item in items where !item.tombstone {
            guard case .marginNote(let a, _, _, _, _, _) = item.body, var (content, inMargin) = CompanionStore.thread(item, among: views) else { continue }
            let anchor = byID[a].flatMap { $0.tombstone ? nil : $0 }
            var marginAnchor = MarginAnchor.none, detached = true, range = NSRange(location: 0, length: 0), end: Int?
            if let anchor, case .anchor(let target, _) = anchor.body {
                switch target {
                case .text(_, let start, let stop, let lost):
                    marginAnchor = .text(offset: UInt32(utf16(start))); detached = lost; range = NSRange(location: utf16(start), length: max(0, utf16(stop) - utf16(start)))
                    end = anchorEnd[a]
                case .canvas(_, let cx, let cy, let cw, let ch):
                    marginAnchor = .canvas(y: Float(cy)); detached = false; canvasAnchors[a] = CGRect(x: cx, y: cy, width: cw, height: ch)
                }
            }
            if let kept = finishedAnswer, kept.thread == item.id, item.id != live?.thread {
                if content.messages.filter(\.companion).count == kept.before, CACurrentMediaTime() - kept.at < Self.keptAnswerSeconds {
                    content.messages.append(.init(companion: true, text: kept.text))
                } else { finishedAnswer = nil }
            }
            if stored[a]?.isAside == true, item.id != live?.thread {
                // Dragged: it stands where the owner put it, whatever became of the words it answered.
                draw(drawings.removeValue(forKey: a) ?? [], into: &content)
                asides.append(content)
            } else {
                if detached { content.meta = content.meta.isEmpty ? "Its words are gone" : "Its words are gone · " + content.meta }
                if inMargin { margins.append((item.id, a, marginAnchor, range, content)) }
                else if let end {
                    draw(drawings.removeValue(forKey: a) ?? [], into: &content)
                    // The one being worked on stands in its place; a drawing it already has stays with it.
                    if item.id != live?.thread { answers.append((a, end, content)) }
                }
            }
        }
        // A drawing with no words is an answer of its own.
        for (a, list) in drawings {
            guard let first = list.first, let at = anchorEnd[a] else { continue }
            var content = CompanionThreadContent(id: first.id)
            content.anchor = a
            if gone.contains(a) { content.meta = "Its words are gone" }
            draw(list, into: &content)
            if stored[a]?.isAside == true { asides.append(content) } else { answers.append((a, at, content)) }
        }
        answers.sort { $0.anchor < $1.anchor }

        // Room under paragraphs: images first as they are, then the answers, then the one being worked on.
        var gaps: [Int: CGFloat] = [:], room: [Int: CGFloat] = [:]
        var placed: [(card: ThreadCard, at: Int, below: CGFloat, content: CompanionThreadContent)] = []
        var folds: Set<String> = []
        for answer in answers {
            var content = dressed(answer.content)
            content.movable = !content.folded && !isCanvas
            let card = self.card(content, width: documentEditor.textWidth, items: byID, controller: controller)
            let start = paragraphStart(answer.at), taken = card.fittedHeight + Self.apart
            placed.append((card, answer.at, room[start] ?? 0, content)); room[start, default: 0] += taken; gaps[answer.at, default: 0] += taken
            if content.folded { folds.formUnion(content.sketches) }
            cardIDs[content.id] = card
        }
        answerRoom = room
        // A drawing just stored, with no words of its own, is its stored card from here on: not two rooms.
        let replaced = live?.thread == nil && live?.record.map { byID[$0]?.tombstone == false } == true
        if replaced { liveCard?.removeFromSuperview(); liveCard = nil }
        var liveSpot: (at: Int, below: CGFloat)?
        if !replaced, let live, let card = showLive(live, controller: controller), let end = live.end, live.box == nil, card.frame.width != ThreadCard.marginWidth {
            let at = max(0, end - 1), start = paragraphStart(at)
            liveSpot = (at, room[start] ?? 0); gaps[at, default: 0] += card.fittedHeight + Self.apart
        } else if live == nil { endLive() }
        var imageSpots: [(ImageMarkView, Int, CGFloat)] = []
        for image in images where !image.tombstone {
            guard case .text(let anchor, _, let imageHeight) = image.placement, let at = anchorEnd[anchor], !gone.contains(anchor) else { continue }
            gaps[at, default: 0] += CGFloat(imageHeight) + 40; imageSpots.append((image, at, room[paragraphStart(at)] ?? 0))
        }
        companionGaps = gaps; applyGaps()
        var page = DocumentPage(title: "", text: text); page.imageGaps = targetGaps
        let lines = DocumentLayout.lines(note: page, width: documentEditor.textWidth)
        func y(_ offset: Int) -> CGFloat { lines.first(where: { NSLocationInRange(offset, $0.range) || $0.range.location == offset })?.rect.minY ?? 260 }

        // The passage a margin note answers carries a thin muted underline: the only link between text and margin.
        var passages: [NSRange] = []
        // The core orders and places the margin cards in one pass (CompanionMarginLayout); here they are only measured and built.
        var marginLayout = CompanionMarginLayout(columnLeft: documentEditor.columnLeft,
            columnRight: documentEditor.columnRight, width: ThreadCard.marginWidth)
        var marginViews: [String: (view: NSView, height: CGFloat, fresh: Bool)] = [:]
        var canvasRequests: [CanvasCards.Request] = []
        let whole = NSRange(location: 0, length: text.utf16.count)
        for note in margins {
            if note.range.length > 0, NSMaxRange(note.range) <= whole.length { passages.append(note.range) }
            var view: NSView = NSView(), height = liveCard?.fittedHeight ?? 300
            if note.id != live?.thread {
                let card = self.card(dressed(note.content), width: ThreadCard.marginWidth, items: byID, controller: controller)
                let range = note.range
                card.hover = { [weak self] on in
                    guard let view = self?.documentEditor.textView, let layout = view.layoutManager else { return }
                    layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: view.string.utf16.count))
                    if on && NSMaxRange(range) <= view.string.utf16.count { layout.addTemporaryAttribute(.backgroundColor, value: colour.withAlphaComponent(0.15), forCharacterRange: range) }
                }
                place(card); cardIDs[note.id] = card
                view = card; height = card.fittedHeight
            }
            marginLayout.addNote(note.id, anchor: note.anchor, height: height)
            // The answer being written has no stored card here: only its place is kept.
            marginViews[note.id] = (view, height, arrived.contains(note.id))
            canvasRequests.append(.init(id: note.id, anchor: note.anchorID, width: ThreadCard.marginWidth, height: height))
        }
        documentEditor.textView.passages = passages
        // The answers aside, before the margin: no card lies on one.
        drag.lines = lines
        var offsets: [String: SIMD2<Float>] = [:]
        for aside in asides {
            var content = dressed(aside)
            content.folded = false; content.movable = true
            let card = self.card(content, width: asideWidth(content.sketches), items: byID, controller: controller)
            place(card); cardIDs[content.id] = card
            guard let answer = stored[content.anchor] else { continue }
            let box = layAside(answer, card: card, sketches: content.sketches, text: text, lines: lines) { byID[$0].map(height) ?? 0 }
            offsets.merge(drag.answers[content.anchor]?.offsets ?? [:]) { _, new in new }
            grips(on: card, anchor: content.anchor, controller: controller)
            companionCards.append((card, box.minX, box.minY, box.width, card.fittedHeight))
            arrive(card, content.id, fresh: arrived.contains(content.id))
        }
        var streamSpot: CGPoint?
        func put(_ id: String, at: CGPoint) {
            guard let (view, height, isFresh) = marginViews[id] else { return }
            if id == live?.thread { streamSpot = at; return }
            companionCards.append((view, at.x, at.y, ThreadCard.marginWidth, height))
            arrive(view, id, fresh: isFresh)
        }
        if isCanvas {
            let spots = CanvasCards.place(anchors: canvasAnchors, cards: canvasRequests)
            for r in canvasRequests { put(r.id, at: spots[r.id] ?? .zero) }
        } else {
            for p in marginLayout.place(lines: lines.map { .init(range: $0.range, top: $0.rect.minY) }, taken: drag.boxes.values.map { SketchRect($0) }).placements {
                put(p.id, at: CGPoint(x: CGFloat(p.x), y: CGFloat(p.y)))
            }
        }
        for spot in placed {
            let top = paragraphBottom(spot.at, lines: lines, text: text) + spot.below + 16
            var drawn = top + spot.card.drawingTop
            for id in spot.content.sketches {
                offsets[id] = SIMD2(Float(documentEditor.columnLeft), Float(drawn))
                if let item = byID[id] { drawn += height(item) }
            }
            place(spot.card)
            companionCards.append((spot.card, documentEditor.columnLeft, top, documentEditor.textWidth, spot.card.fittedHeight))
            arrive(spot.card, spot.content.id, fresh: arrived.contains(spot.content.id))
            if spot.content.movable {
                drag.answers[spot.content.anchor] = .init(anchor: spot.content.anchor, card: spot.card,
                    offsets: offsets.filter { spot.content.sketches.contains($0.key) }, room: (spot.at, spot.card.fittedHeight + Self.apart))
                grips(on: spot.card, anchor: spot.content.anchor, controller: controller)
            }
        }
        // A sketch hung from a place on the canvas (marks on handwriting) keeps no room: its caption and row sit under it.
        for item in items where !item.tombstone {
            guard case .sketch(let a, _, _, _, _, _, _) = item.body, let anchor = byID[a], !anchor.tombstone,
                  case .anchor(.canvas(_, let x, let top, let w, let h), _) = anchor.body else { continue }
            var content = CompanionThreadContent(id: item.id)
            content.anchor = a; content.sketches = [item.id]; content.caption = sketchCaption(item.id)
            let width = min(documentEditor.textWidth, max(600, CGFloat(w)))
            // Folding hides red marks for no room back, and a drawing on its own answers nothing that a reply could reach.
            let card = self.card(dressed(content), width: width, items: byID, controller: controller, reply: !sketchStandsFree(body: item.body), fold: false)
            place(card); cardIDs[item.id] = card
            if card.content.folded { folds.insert(item.id) }
            companionCards.append((card, CGFloat(x), max(CGFloat(top + h), sketchBottom(item.id) ?? 0) + 16, width, card.fittedHeight))
        }
        if let live, let card = liveCard {
            if let box = live.box { card.frame.origin = CGPoint(x: box.minX, y: box.maxY + 16) }
            else if let spot = liveSpot { card.frame.origin = CGPoint(x: documentEditor.columnLeft, y: paragraphBottom(spot.at, lines: lines, text: text) + spot.below + 16) }
            else { card.frame.origin = streamSpot ?? CGPoint(x: documentEditor.columnRight + 140, y: live.end.map { y(max(0, $0 - 1)) } ?? 260) }
            if live.drawing > 0, live.box == nil { onLiveDrawing(card.frame.minY + card.drawingTop) }
            placeWaiting(live, under: card)
            if card.frame.width == ThreadCard.marginWidth, live.thread == revealing { revealing = nil; onReveal(card.frame) }
        }
        for (image, at, below) in imageSpots {
            guard case .text(_, let width, let imageHeight) = image.placement else { continue }
            let paragraph = (text as NSString).paragraphRange(for: NSRange(location: min(at, max(0, (text as NSString).length - 1)), length: 0))
            let lastLine = lines.filter { NSIntersectionRange($0.range, paragraph).length > 0 || $0.range.location == paragraph.location }.map { $0.rect.maxY }.max() ?? y(at)
            let view = StoredImageView(image: controller.storedImage(image.id), seen: image.seenByCompanion)
            overlay.addSubview(view); companionCards.append((view,documentEditor.columnLeft + 70,lastLine + below + 16,CGFloat(width),CGFloat(imageHeight)))
            arrive(view, image.id, fresh: freshImages.contains(image.id))
        }
        layHandles(companionCards.map { CGRect(x: $0.1, y: $0.2, width: $0.3, height: $0.4) }.filter { !drag.boxes.values.contains($0) }, controller: controller)
        drag.offsets = offsets; drag.folds = folds
        onSketchOffsets(offsets, folds)
        // Later, so that the ink's layout does not run inside this one.
        if drag.inside != insideBefore { DispatchQueue.main.async { [drag] in MainActor.assumeIsolated { drag.insideChanged() } } }
        onReposition()
        onItemsChanged()
        // Its thread is gone: so is its line, and the keys with it.
        if let old = typingCard, !cardIDs.values.contains(where: { $0 === old }) { old.window?.makeFirstResponder(nil); old.removeFromSuperview() }
        typingCard = nil
        revealPlaced()
        arrivals.forEach { Dither.reveal($0.0, elapsed: $0.1) }
    }
    /// Cards of items no longer shown but still existing (dismissed, undone) dissolve out in place. Moved or rebuilt cards do
    /// not count.
    private func dissolveGone(_ before: [String: NSView], _ cards: [(NSView, CGFloat, CGFloat, CGFloat, CGFloat)], items: [CompanionItemView]) {
        let existing = Set(items.map(\.id))
        // The thread being written has handed over to its live card, which stands where it did.
        for (id, view) in before where cardIDs[id] == nil && id != live?.thread && existing.contains(id) && !leaving.contains(where: { $0 === view }) {
            guard let tuple = cards.first(where: { $0.0 === view }) else { continue }
            overlay.addSubview(view); companionCards.append(tuple); leaving.append(view)
            view.layoutSubtreeIfNeeded()
            onReposition()
            Dither.dissolveOut(view) { [weak self, weak view] in
                guard let self, let view else { return }
                view.removeFromSuperview()
                self.leaving.removeAll { $0 === view }
                self.companionCards.removeAll { $0.0 === view }
                // The view and the pad hear that the card's rectangle is gone.
                self.onReposition()
            }
        }
    }
    /// How long a finished answer's words stand in for the stored reply before the card says there is none.
    private static let keptAnswerSeconds: CFTimeInterval = 6
    /// Between two answers under one paragraph, and between an answer and the next words.
    private static let apart: CGFloat = 40

    private func paragraphBottom(_ at: Int, lines: [DocumentLayoutLine], text: String) -> CGFloat {
        let ns = text as NSString
        guard ns.length > 0 else { return 260 }
        let paragraph = ns.paragraphRange(for: NSRange(location: min(at, ns.length - 1), length: 0))
        return lines.filter { NSIntersectionRange($0.range, paragraph).length > 0 || $0.range.location == paragraph.location }.map { $0.rect.maxY }.max()
            ?? lines.first(where: { NSLocationInRange(at, $0.range) })?.rect.minY ?? 260
    }
    /// Space left under paragraphs for images and answers, including the live one. Offsets fold to their paragraph, where
    /// layout applies space.
    private func applyGaps() {
        let ns = documentEditor.textView.string as NSString
        var merged: [Int: CGFloat] = [:]
        for (offset, gap) in companionGaps {
            let start = ns.length > 0 ? ns.paragraphRange(for: NSRange(location: min(max(0, offset), ns.length - 1), length: 0)).location : 0
            merged[start, default: 0] += gap
        }
        targetGaps = withInk(merged)
        glideTargets = merged
        // Changed or newly opening answer gaps glide. Others are set at once: typing moves offsets, and an opening note should
        // not slide.
        let still = AppPreferences.shared.reducedMotion || !inWindow() || ns.length > 20_000
        var next: [Int: CGFloat] = [:]
        for (start, gap) in merged { next[start] = still ? gap : shownGaps[start] ?? (live == nil ? gap : 0) }
        shownGaps = next
        documentEditor.imageGaps = withInk(next)
        if next == merged { glide?.invalidate(); glide = nil } else if glide == nil {
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
                let finished = MainActor.assumeIsolated {
                    guard let self else { return true }
                    for (start, gap) in self.shownGaps {
                        let target = self.glideTargets[start] ?? gap
                        self.shownGaps[start] = abs(target - gap) < 2 ? target : gap + (target - gap) * 0.45
                    }
                    self.documentEditor.imageGaps = self.withInk(self.shownGaps)
                    self.onReposition()
                    if self.shownGaps == self.glideTargets { self.glide = nil; return true }
                    return false
                }
                if finished { timer.invalidate() }
            }
            RunLoop.main.add(timer, forMode: .common); glide = timer
        }
    }
    /// A stored answer's card, with its buttons and its reply line.
    private func card(_ content: CompanionThreadContent, width: CGFloat, items: [String: CompanionItemView], controller: any CompanionCardActions, reply: Bool = true, fold: Bool = true) -> ThreadCard {
        let id = content.id, anchor = content.anchor
        let field = replies[anchor] ?? ReplyField(width: width, size: 42)
        replies[anchor] = field
        // A refused write gives the words back, unless something new has been typed since.
        field.send = { [weak self, weak controller, weak field] in
            let sent = controller?.reply(id, text: $0, restore: { if field?.stringValue.isEmpty == true { field?.stringValue = $0 } }) ?? false
            if sent { self?.replying.remove(anchor); self?.keysToNote() }
            return sent
        }
        field.leave = { [weak self] in self?.replying.remove(anchor); self?.refresh(); self?.keysToNote() }
        var controls = ThreadCard.Controls()
        // Where Syncr began by itself, the choice to stop that stands in Reply's place.
        if content.began == nil {
            controls.reply = { [weak self, weak field] in
                guard let self else { return }
                self.replying.insert(anchor); self.refresh()
                if let field { field.window?.makeFirstResponder(field) }
            }
        } else { controls.quiet = { [weak controller] in controller?.onlyWhenAsked() } }
        let to: StandTo = content.folded ? .inText : .folded
        controls.fold = { [weak controller] in controller?.stand(anchor, to) }
        if !reply { controls.reply = nil; controls.quiet = nil }
        // One folded before this can still be opened.
        if !fold, !content.folded { controls.fold = nil }
        controls.remove = { [weak controller] in controller?.removeAnswer(anchor) }
        if content.movable {
            controls.moveLeft = { [weak self, weak controller] in self?.moveAside(anchor, left: true, controller) }
            controls.moveRight = { [weak self, weak controller] in self?.moveAside(anchor, left: false, controller) }
        }
        // A dragged answer folds no more and takes no reply.
        if content.aside { controls.reply = nil; controls.fold = nil; controls.putBack = { [weak controller] in controller?.stand(anchor, .inText) } }
        if let drawing = content.sketches.last { controls.replay = { [weak controller] in controller?.replaySketch(drawing) } }
        let mini = content.folded ? mini(content.sketches, items: items) : nil
        guard let held = typingCard, field.superview === held else { return ThreadCard(content, width: width, mini: mini, reply: field, controls: controls) }
        // A second card of one answer (a note and a drawing on one anchor) leaves the line on the card that has it.
        if held.content.id != content.id, items[held.content.id]?.tombstone == false { return ThreadCard(content, width: width, mini: mini, controls: controls) }
        if held.frame.width == width, content.replying, !content.folded, !content.writing {
            held.set(content, mini: mini, reply: field, controls: controls)
            return held
        }
        // The card has to be made again: the words are committed to the field first.
        if content.replying, !content.folded, !content.writing { retype = field.currentEditor()?.selectedRange }
        held.window?.makeFirstResponder(nil)
        held.removeFromSuperview()
        return ThreadCard(content, width: width, mini: mini, reply: field, controls: controls)
    }
    /// A card that was kept is on the page already, and putting it there again would take its field off for a moment.
    private func place(_ card: NSView) { if card.superview !== overlay { overlay.addSubview(card) } }
    /// A folded answer's drawing at line height (48 units), from its own lines.
    private func mini(_ sketches: [String], items: [String: CompanionItemView]) -> NSBezierPath? {
        let path = NSBezierPath()
        for stroke in sketches.flatMap({ items[$0].map { SketchReplay.strokes($0.body, at: .zero) } ?? [] }) {
            path.move(to: stroke.start)
            for i in stride(from: 1, to: stroke.channels.x.count, by: 1) { path.line(to: stroke.point(i)) }
        }
        guard !path.isEmpty, path.bounds.height > 0 else { return nil }
        let k = min(48 / path.bounds.height, 150 / max(1, path.bounds.width))
        path.transform(using: AffineTransform(scale: k))
        return path
    }

    /// The live answer, one view: words so far, arriving text, drawing room, Stop. It sits where its stored card will.
    private func showLive(_ live: LiveAnswer, controller: any CompanionCardActions) -> ThreadCard? {
        let known = live.thread.flatMap(storedThread)
        var content = known?.content ?? CompanionThreadContent(id: live.thread ?? "")
        if live.stopped || live.line != nil { content.messages = content.messages.filter { !$0.companion } }
        content.writing = !live.stopped
        content.stopped = live.stopped
        content.why = live.why
        content.typing = live.typing
        content.sources = []
        content.drawing = live.drawing
        // Words stored while the drawing still goes on are not shown twice.
        if !live.words.isEmpty, content.messages.last(where: \.companion)?.text.hasPrefix(live.words.prefix(80)) != true {
            content.messages.append(.init(companion: true, text: live.words))
        }
        var controls = ThreadCard.Controls()
        controls.stop = { [weak controller] in controller?.stopWriting() }
        controls.askAgain = { [weak controller] in controller?.askAgain() }
        let width = known?.inMargin == true ? ThreadCard.marginWidth : live.box.map { min(documentEditor.textWidth, max(600, $0.width)) } ?? documentEditor.textWidth
        let arriving = liveCard?.content.messages.isEmpty ?? true
        if let card = liveCard, card.frame.width == width { card.set(content, controls: controls) }
        else {
            liveCard?.removeFromSuperview()
            let card = ThreadCard(content, width: width, controls: controls)
            streamOverlay.addSubview(card); liveCard = card
        }
        if arriving, !content.messages.isEmpty, let card = liveCard { card.revealWords() }
        return liveCard
    }
    /// The answer being worked on is over: its card dissolves out where it stood, and the pen's line goes.
    private func endLive() {
        if let card = liveCard { Dither.dissolveOut(card) { [weak card] in card?.removeFromSuperview() }; liveCard = nil }
        waiting?.removeFromSuperview(); waiting = nil
    }
    /// The waiting line and its pen stand on the answer's first line, and leave shortly after the first letter or stroke.
    private func placeWaiting(_ live: LiveAnswer, under card: ThreadCard) {
        if live.stopped { waiting?.removeFromSuperview(); waiting = nil; return }
        guard let line = live.line else {
            guard let view = waiting else { return }
            view.answer(stroke: live.stroke.map { view.local(CGPoint(x: documentEditor.columnLeft + $0.x, y: card.frame.minY + card.drawingTop + $0.y)) })
            waiting = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak view] in view?.removeFromSuperview() }
            return
        }
        let unit = AnswerRow.unit
        let asked = live.box.map { [$0] } ?? live.passage.map { passageRects($0) } ?? []
        let start = CGPoint(x: card.frame.minX, y: card.frame.minY + 80)
        let top = min(asked.map(\.minY).min() ?? start.y, start.y - 120) - 60
        let left = min(asked.map(\.minX).min() ?? start.x, start.x) - 90
        let right = max(asked.map(\.maxX).max() ?? 0, documentEditor.columnRight) + 90
        let view = waiting ?? WaitView()
        view.ownerDrawing = ownerDrawing
        view.frame = CGRect(x: left, y: top, width: right - left, height: start.y + 120 - top)
        view.bounds = CGRect(x: 0, y: 0, width: view.frame.width / unit, height: view.frame.height / unit)
        view.place = .init(asked: asked.map { CGRect(origin: view.local($0.origin), size: CGSize(width: $0.width / unit, height: $0.height / unit)) },
                           handwriting: live.box != nil, at: view.local(start), width: (documentEditor.columnRight - start.x) / unit)
        view.say(line)
        if waiting == nil { streamOverlay.addSubview(view, positioned: .below, relativeTo: card); waiting = view }
    }
    /// Each line of the passage, in canvas units.
    private func passageRects(_ range: NSRange) -> [CGRect] {
        let view = documentEditor.textView
        guard let layout = view.layoutManager, let container = view.textContainer, NSMaxRange(range) <= view.string.utf16.count else { return [] }
        var rects: [CGRect] = []
        layout.enumerateEnclosingRects(forGlyphRange: layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil),
                                       withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
            rects.append(self.streamOverlay.convert(rect.offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y), from: view))
        }
        return rects
    }
    /// Where a new sketch under the passage ending at UTF-16 `end` hangs: column's left edge, below words and earlier sketches.
    /// Stored sketches use the same rule.
    package func sketchAnchor(passageEnd end: Int) -> CGPoint {
        let at = max(0, end - 1), string = documentEditor.textView.string
        var page = DocumentPage(title: "", text: string); page.imageGaps = documentEditor.imageGaps
        let lines = DocumentLayout.lines(note: page, width: documentEditor.textWidth)
        let kept = answerRoom[paragraphStart(at)] ?? 0
        return CGPoint(x: documentEditor.columnLeft, y: paragraphBottom(at, lines: lines, text: string) + kept)
    }
    func paragraphStart(_ offset: Int) -> Int {
        let ns = documentEditor.textView.string as NSString
        return ns.length > 0 ? ns.paragraphRange(for: NSRange(location: min(max(0, offset), ns.length - 1), length: 0)).location : 0
    }

    func showStreamText(_ text: String?) {
        let arriving = streamText == nil
        streamText?.removeFromSuperview(); streamText = nil
        if let text {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = Theme.serif(50); label.textColor = Paper.ink; label.preferredMaxLayoutWidth = 1000
            streamOverlay.addSubview(label); streamText = label
        }
        onReposition()
        if arriving, let streamText { Dither.reveal(streamText) }
    }
}
