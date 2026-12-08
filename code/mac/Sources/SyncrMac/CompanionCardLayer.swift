import AppKit
import SyncrCore

/// What a card may ask of the companion.
@MainActor package protocol CompanionCardActions: AnyObject {
    func setState(_ id: String, _ state: MarginState)
    func openThread(_ id: String)
    func addToNote(_ text: String)
    func readAloud(_ body: CompanionBody)
    func storedImage(_ id: String) -> NSImage?
    func replaySketch(_ id: String)
    func removeSketch(_ id: String)
}

/// The companion's cards on the note: the margin notes, answers and images of its stored items, the space the document
/// leaves under paragraphs for them, and the answer being written. Cards are placed in canvas units; `position` puts them in the view.
@MainActor package final class CompanionCardLayer {
    private let documentEditor: DocumentEditor
    /// The two layers the cards are drawn in, in canvas coordinates: stored items below, what is being written above.
    package let overlay = CompanionOverlay()
    package let streamOverlay = CompanionOverlay()
    private var companionOverlay: CompanionOverlay { overlay }
    var geometry: () -> NoteGeometry = { .legacy }
    /// Whether the view is in a window: with none, nothing glides.
    var inWindow: () -> Bool = { false }
    /// Cards moved, or the text under them: the view places everything again.
    package var onReposition: () -> Void = {}
    /// The stored items on screen changed.
    package var onItemsChanged: () -> Void = {}
    package init(editor: DocumentEditor) { documentEditor = editor }
    /// How far below its anchor point a stored sketch reaches (its offset and its strokes), from the strokes in the drawing; nil until
    /// they are loaded.
    var sketchExtent: (CompanionBody) -> CGFloat? = { _ in nil }
    /// Where each sketch's strokes are drawn now, by stroke ID: worked out by the core from where each anchored paragraph ends.
    package var onSketchShifts: ([String: SIMD2<Float>]) -> Void = { _ in }
    /// The sketch being drawn: its record's ID, the UTF-16 offset of its passage's end, how far below the anchor it reaches, and the
    /// caption of the step being drawn. Its room is kept under the paragraph from the moment its size is known.
    package var pendingSketch: (record: String, at: Int, height: CGFloat, caption: String)? { didSet { refresh() } }
    /// Heights the pass gave each sketch it drew, standing in until its strokes are read back.
    private var sketchHeights: [String: CGFloat] = [:]
    /// The room stored sketches take under each paragraph (by its start), as last laid out: a new sketch goes under them.
    private var sketchRoom: [Int: CGFloat] = [:]
    /// The same with the sketch being drawn: the answer being written goes below it too.
    private var sketchRoomAll: [Int: CGFloat] = [:]
    private var lastShown: (items: [CompanionItemView], colour: NSColor, controller: (any CompanionCardActions)?, images: [ImageMarkView])?
    /// Lays the stored cards out again as last shown: a sketch's strokes arrived, or the sketch being drawn changed.
    package func refresh() {
        guard let l = lastShown, let controller = l.controller else { return }
        show(items: l.items, colour: l.colour, controller: controller, images: l.images)
    }
    /// Whether any stored sketch is on the note.
    package var hasSketches: Bool { lastShown?.items.contains { if case .sketch = $0.body { return !$0.tombstone }; return false } ?? false }
    private var isCanvas: Bool { geometry().isCanvas }

    private var streamAnswer: AnswerCard?
    /// The ask thread whose answer is being written: its stored card waits until the pass ends.
    package var streamingAsk: String? { didSet { if streamingAsk != oldValue { onStreamingAskChanged?() } } }
    package var onStreamingAskChanged: (() -> Void)?
    private var companionGaps: [Int: CGFloat] = [:]
    private var streamGap: (offset: Int, height: CGFloat)?
    /// What the answer being written last showed, so an unchanged refresh leaves the card and its stipple alone.
    private var streamShown: (end: Int, text: String, step: String?)?
    /// When the answer's card and its first words arrived: the card is rebuilt as the text grows, and a dissolve
    /// under way carries on in the new one.
    private var streamArrived: (card: CFTimeInterval, words: CFTimeInterval?)?
    /// The words of an answer whose pass just ended: its stored card shows them until the stored reply arrives.
    private var finishedAnswer: (thread: String, text: String, at: CFTimeInterval)?
    /// Companion items already on screen for this note; nil until its first load. Only later arrivals dissolve in.
    private var knownItems: Set<String>?
    private var knownImages: Set<String>?
    private var arrivedAt: [String: CFTimeInterval] = [:]
    /// Paragraph gaps as laid out right now, gliding towards `targetGaps` when an answer grows or settles.
    private var shownGaps: [Int: CGFloat] = [:]
    private var targetGaps: [Int: CGFloat] = [:]
    private var openingGap: Int?
    private var glide: Timer?
    private var streamText: NSTextField?
    private var companionCards: [(NSView, CGFloat, CGFloat, CGFloat, CGFloat)] = []
    private var shownCards: [CGRect] = []
    /// Cards of stored companion items by item id, so one that goes (dismissed, undone) can dissolve out in place.
    private var cardIDs: [String: NSView] = [:]
    private var leaving: [NSView] = []

    /// The cards' rectangles, in canvas units.
    package var rects: [CGRect] { companionCards.map { CGRect(x: $0.1, y: $0.2, width: $0.3, height: $0.4) } }
    /// Every placed card with its stored item's ID, when it has one.
    package var identified: [(String?, NSView, CGFloat, CGFloat, CGFloat, CGFloat)] {
        let ids = Dictionary(cardIDs.map { (ObjectIdentifier($0.value), $0.key) }, uniquingKeysWith: { a, _ in a })
        return companionCards.map { (ids[ObjectIdentifier($0.0)], $0.0, $0.1, $0.2, $0.3, $0.4) }
    }
    /// The note's document went away: what was known about its cards goes too.
    func forgetNote() { knownItems = nil; knownImages = nil; finishedAnswer = nil; lastShown = nil; sketchHeights = [:]; sketchRoom = [:]; sketchRoomAll = [:]; pendingSketch = nil }

    /// Puts the layers and the cards where the view at `viewport` shows them: `visible` canvas units across a view of `viewSize`
    /// points, `scale` points to a unit.
    package func position(viewport: Viewport, visible: SIMD2<Float>, viewSize: CGSize, scale: CGFloat, geometry: NoteGeometry) {
        let overlayHeight = max(8000, documentEditor.textView.frame.maxY + 3000)
        // Include negative canvas coordinates so left-margin cards both draw and receive clicks.
        let overlayLeft = min(0, documentEditor.columnLeft - 140 - MarginCard.width)
        let overlayWidth = max(geometry.bounds.maxX, documentEditor.columnRight + 140 + MarginCard.width) - overlayLeft
        var overlayFrame = CGRect(x: (overlayLeft - CGFloat(viewport.left)) * scale, y: -CGFloat(viewport.top) * scale, width: overlayWidth * scale, height: overlayHeight * scale)
        var overlayBounds = CGRect(x: overlayLeft, y: 0, width: overlayWidth, height: overlayHeight)
        if geometry.isCanvas {
            // No edges: the overlays are exactly the view, looking at the part of the canvas the view shows.
            overlayFrame = CGRect(origin: .zero, size: viewSize)
            overlayBounds = CGRect(x: CGFloat(viewport.left), y: CGFloat(viewport.top), width: CGFloat(visible.x), height: CGFloat(visible.y))
        }
        placeView(companionOverlay, frame: overlayFrame, bounds: overlayBounds)
        placeView(streamOverlay, frame: overlayFrame, bounds: overlayBounds)
        streamText?.frame = CGRect(x: documentEditor.columnLeft - 140 - MarginCard.width,y: 260,width: MarginCard.width,height: 360)
        for (view,x,y,w,h) in companionCards {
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
        if let p = pendingSketch { sketchHeights[p.record] = p.height }
        let previousCards = companionCards, previousIDs = cardIDs
        companionOverlay.subviews.filter { v in !leaving.contains { $0 === v } }.forEach { $0.removeFromSuperview() }
        companionCards = companionCards.filter { c in leaving.contains { $0 === c.0 } }; cardIDs = [:]
        defer { dissolveGone(previousIDs, previousCards, items: items) }
        let fresh = knownItems.map { Set(items.map(\.id)).subtracting($0) } ?? []
        knownItems = Set(items.map(\.id))
        let freshImages = knownImages.map { Set(images.map(\.id)).subtracting($0) } ?? []
        knownImages = Set(images.map(\.id))
        // Something that arrived within the last dissolve keeps dissolving through a rebuild of the cards.
        var arrivals: [(NSView, CFTimeInterval)] = []
        let now = CACurrentMediaTime()
        func arrive(_ view: NSView, _ id: String, fresh: Bool) {
            if fresh { arrivedAt[id] = now }
            if let t = arrivedAt[id], Dither.freeze != nil || now - t < Motion.reveal { arrivals.append((view, now - t)) }
        }
        guard !items.isEmpty || !images.isEmpty || pendingSketch != nil else {
            companionGaps = [:]; sketchRoom = [:]; sketchRoomAll = [:]; applyGaps(); onSketchShifts([:])
            documentEditor.textView.passages = []
            onReposition()
            return
        }
        let text = documentEditor.textView.string
        func utf16(_ byte: UInt32) -> Int { let bytes = Array(text.utf8); guard Int(byte) <= bytes.count else { return 0 }; return String(decoding: bytes[..<Int(byte)], as: UTF8.self).utf16.count }
        // Stored images take their height as space after the paragraph they sit under.
        let anchorEnd = Dictionary(uniqueKeysWithValues: items.compactMap { item -> (String, UInt32)? in
            if case .anchor(.text(_,_,let end,let lost)) = item.body, !item.tombstone, !lost { return (item.id, end) }; return nil
        })
        var gaps: [Int: CGFloat] = [:], imageSpots: [(ImageMarkView, Int)] = []
        // Sketches come first under their paragraph, stacked in anchor-ID order (as on the phone), the one being drawn last; images and
        // answers go below them. Each keeps its reach and its caption's room.
        var sketchSpots: [(id: String?, anchor: String, at: Int, below: CGFloat, height: CGFloat, caption: String)] = []
        var room: [Int: CGFloat] = [:]
        func addSketch(_ id: String?, _ anchor: String, _ at: Int, _ height: CGFloat, _ caption: String) {
            let start = paragraphStart(at), taken = height + SketchCaption.room(caption, width: documentEditor.textWidth)
            sketchSpots.append((id, anchor, at, room[start] ?? 0, height, caption)); room[start, default: 0] += taken; gaps[at, default: 0] += taken
        }
        let sketches = items.compactMap { item -> (CompanionItemView, String, UInt32)? in
            guard !item.tombstone, case .sketch(let a, _, _, _, _, _, _) = item.body, let end = anchorEnd[a] else { return nil }
            return (item, a, end)
        }.sorted { $0.1 < $1.1 }
        for (item, a, end) in sketches {
            guard case .sketch(_, _, _, _, let offsetY, _, let steps) = item.body else { continue }
            addSketch(item.id, a, utf16(end > 0 ? end - 1 : 0), sketchExtent(item.body) ?? sketchHeights[item.id] ?? CGFloat(offsetY), steps.last?.caption ?? "")
        }
        sketchRoom = room
        if let p = pendingSketch, !items.contains(where: { $0.id == p.record }) { addSketch(nil, "", p.at, p.height, p.caption) }
        sketchRoomAll = room
        func underSketches(_ at: Int) -> CGFloat { room[paragraphStart(at)] ?? 0 }
        for image in images where !image.tombstone {
            guard case .text(let anchor, _, let height) = image.placement, let end = anchorEnd[anchor] else { continue }
            let at = utf16(end > 0 ? end - 1 : 0)
            gaps[at, default: 0] += CGFloat(height) + 40; imageSpots.append((image, at))
        }
        // Direct answers: each takes its height as space after the paragraph it answers.
        var answerSpots: [(AnswerCard, Int)] = []
        let itemByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        for item in items where !item.tombstone && CompanionStore.isAsk(item) && item.id != streamingAsk {
            guard case .marginNote(let a, _, _, _, let state, _) = item.body, state != .dismissed, let anchor = itemByID[a], !anchor.tombstone,
                  case .anchor(.text(_, _, let end, let lost)) = anchor.body, !lost else { continue }
            let thread = items.compactMap { m -> (UInt32, String, String)? in
                guard !m.tombstone, case .threadMessage(let id, let order, let who, let t, _) = m.body, id == item.id else { return nil }
                return (order, who == .you ? "You" : "Syncr", t)
            }.sorted { $0.0 < $1.0 }
            let replies = thread.dropFirst()
            let first = Array(replies.prefix { $0.1 == "Syncr" }), rest = replies.dropFirst(first.count)
            let at = utf16(end > 0 ? end - 1 : 0), id = item.id
            var answer = first.map(\.2).joined(separator: "\n\n")
            if first.isEmpty, rest.isEmpty, let kept = finishedAnswer, kept.thread == id, CACurrentMediaTime() - kept.at < Self.keptAnswerSeconds { answer = kept.text }
            else if finishedAnswer?.thread == id { finishedAnswer = nil }
            let card = AnswerCard(text: answer.isEmpty && rest.isEmpty ? "No answer yet." : answer, step: nil, width: documentEditor.textWidth,
                                  more: rest.map { ($0.1, $0.2) },
                                  writeBack: { [weak controller] in controller?.openThread(id) },
                                  dismiss: { [weak controller] in controller?.setState(id, .dismissed) },
                                  read: { [weak controller] in controller?.readAloud(.threadMessage(marginId: id, order: 0, who: .companion, text: first.map(\.2).joined(separator: " "), sources: [])) },
                                  open: { AnswerPopup.show(id: id, title: "Syncr", messages: thread.dropFirst().map { ($0.1, $0.2) }, writeBack: { [weak controller] in controller?.openThread(id) }) })
            gaps[at, default: 0] += card.fittedHeight + 40; answerSpots.append((card, at)); cardIDs[id] = card
        }
        companionGaps = gaps; applyGaps()
        var page = DocumentPage(title: "", text: text); page.imageGaps = targetGaps
        let lines = DocumentLayout.lines(note: page, width: documentEditor.textWidth)
        func y(_ offset: Int) -> CGFloat { lines.first(where: { NSLocationInRange(offset, $0.range) || $0.range.location == offset })?.rect.minY ?? 260 }
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id,$0) })
        // The core orders and places the margin cards in one pass (CompanionMarginLayout); here they are only measured and built.
        let margins = items.filter { if case .marginNote = $0.body { return !$0.tombstone && !CompanionStore.isAsk($0) }; return false }
        // The passage a note answers carries a thin muted underline: the only link between text and margin.
        let whole = NSRange(location: 0, length: documentEditor.textView.string.utf16.count)
        var passages: [NSRange] = []
        defer { documentEditor.textView.passages = passages }
        var marginLayout = CompanionMarginLayout(columnLeft: documentEditor.columnLeft,
            columnRight: documentEditor.columnRight, width: MarginCard.width)
        var marginViews: [String: (view: NSView, height: CGFloat, fresh: Bool)] = [:]
        // On a canvas the cards hang from the boxes their anchors name, placed by the shared `layout_canvas_cards`.
        var canvasAnchors: [String: CGRect] = [:], canvasRequests: [CanvasCards.Request] = []
        for item in margins {
            guard case .marginNote(let a,let kind,let body,let reader,let state,let urls) = item.body, state != .dismissed else { continue }
            let anchor = byID[a].flatMap { $0.tombstone ? nil : $0 }
            var marginAnchor = MarginAnchor.none, detached = false, range = NSRange(location:0,length:0)
            if let anchor, case .anchor(let target) = anchor.body {
                switch target {
                case .text(_,let start,let end,let lost): marginAnchor = .text(offset: UInt32(utf16(start))); detached = lost; range = NSRange(location:utf16(start),length:max(0,utf16(end)-utf16(start)))
                case .canvas(_,let cx,let cy,let cw,let ch):
                    marginAnchor = .canvas(y: Float(cy)); canvasAnchors[a] = CGRect(x: cx, y: cy, width: cw, height: ch)
                }
            } else { detached = true }
            if range.length > 0, NSMaxRange(range) <= whole.length { passages.append(range) }
            let caption = [detached ? "Detached" : nil, state == .pinned ? "Pinned" : nil, reader, String(describing: kind).capitalized].compactMap { $0 }.joined(separator: " · ")
            let card = MarginCard(text: body, caption: caption, sources: urls, colour: colour,
                                  pin: { [weak controller] in controller?.setState(item.id, state == .pinned ? .open : .pinned) }, pinned: state == .pinned,
                                  dismiss: { [weak controller] in controller?.setState(item.id, .dismissed) },
                                  add: { [weak controller] in controller?.addToNote(body) },
                                  read: { [weak controller] in controller?.readAloud(item.body) },
                                  discuss: { [weak controller] in controller?.openThread(item.id) })
            card.hover = { [weak self] on in
                guard let view = self?.documentEditor.textView, let layout = view.layoutManager else { return }
                layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: view.string.utf16.count))
                if on && NSMaxRange(range) <= view.string.utf16.count { layout.addTemporaryAttribute(.backgroundColor, value: colour.withAlphaComponent(0.15), forCharacterRange: range) }
            }
            companionOverlay.addSubview(card); cardIDs[item.id] = card
            marginLayout.addNote(item.id, anchor: marginAnchor, height: card.fittedHeight)
            marginViews[item.id] = (card, card.fittedHeight, fresh.contains(item.id))
            canvasRequests.append(.init(id: item.id, anchor: a, width: MarginCard.width, height: card.fittedHeight))
        }
        if isCanvas {
            let placed = CanvasCards.place(anchors: canvasAnchors, cards: canvasRequests)
            for r in canvasRequests {
                guard let (view, height, isFresh) = marginViews[r.id] else { continue }
                let at = placed[r.id] ?? .zero
                companionCards.append((view, at.x, at.y, MarginCard.width, height))
                if view is MarginCard { arrive(view, r.id, fresh: isFresh) }
            }
        } else {
            let placed = marginLayout.place(lines: lines.map { .init(range: $0.range, top: $0.rect.minY) })
            for p in placed.placements {
                guard let (view, height, isFresh) = marginViews[p.id] else { continue }
                companionCards.append((view, CGFloat(p.x), CGFloat(p.y), MarginCard.width, height))
                if view is MarginCard { arrive(view, p.id, fresh: isFresh) }
            }
        }
        var places: [AnchorPlace] = []
        for spot in sketchSpots {
            let top = paragraphBottom(spot.at, lines: lines, text: text) + spot.below
            if spot.id != nil { places.append(AnchorPlace(anchorId: spot.anchor, x: Float(documentEditor.columnLeft), y: Float(top))) }
            let caption = SketchCaption(spot.caption, width: documentEditor.textWidth, replay: spot.id.map { id in { [weak controller] in controller?.replaySketch(id) } },
                                        remove: spot.id.map { id in { [weak controller] in controller?.removeSketch(id) } })
            companionOverlay.addSubview(caption)
            companionCards.append((caption, documentEditor.columnLeft, top + spot.height + SketchCaption.gap, documentEditor.textWidth, caption.fittedHeight))
        }
        if let card = streamAnswer, let g = streamGap { card.frame.origin.y = paragraphBottom(g.offset, lines: lines, text: text) + underSketches(g.offset) + 16 }
        onSketchShifts(Dictionary(sketchShifts(items: items, anchors: places).map { ($0.markId, SIMD2($0.dx, $0.dy)) }, uniquingKeysWith: { a, _ in a }))
        for (card, at) in answerSpots {
            companionOverlay.addSubview(card); companionCards.append((card, documentEditor.columnLeft, paragraphBottom(at, lines: lines, text: text) + underSketches(at) + 16, documentEditor.textWidth, card.fittedHeight))
        }
        for (image, at) in imageSpots {
            guard case .text(_, let width, let height) = image.placement else { continue }
            let paragraph = (text as NSString).paragraphRange(for: NSRange(location: min(at, max(0, (text as NSString).length - 1)), length: 0))
            let lastLine = lines.filter { NSIntersectionRange($0.range, paragraph).length > 0 || $0.range.location == paragraph.location }.map { $0.rect.maxY }.max() ?? y(at)
            let view = StoredImageView(image: controller.storedImage(image.id), seen: image.seenByCompanion)
            companionOverlay.addSubview(view); companionCards.append((view,documentEditor.columnLeft + 70,lastLine + underSketches(at) + 16,CGFloat(width),CGFloat(height)))
            arrive(view, image.id, fresh: freshImages.contains(image.id))
        }
        onReposition()
        onItemsChanged()
        arrivals.forEach { Dither.reveal($0.0, elapsed: $0.1) }
    }
    /// A stored companion item that is no longer shown but still exists (dismissed, or undone): its old card stays where
    /// it was and dissolves out, then goes. A card that merely moved or was rebuilt is not one of these.
    private func dissolveGone(_ before: [String: NSView], _ cards: [(NSView, CGFloat, CGFloat, CGFloat, CGFloat)], items: [CompanionItemView]) {
        guard knownBeforeThisPass else { return }
        let existing = Set(items.map(\.id))
        for (id, view) in before where cardIDs[id] == nil && existing.contains(id) && !leaving.contains(where: { $0 === view }) {
            guard let tuple = cards.first(where: { $0.0 === view }) else { continue }
            companionOverlay.addSubview(view); companionCards.append(tuple); leaving.append(view)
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
    private var knownBeforeThisPass: Bool { knownItems != nil }
    /// How long a finished answer's words stand in for the stored reply before the card says there is none.
    private static let keptAnswerSeconds: CFTimeInterval = 6

    private func paragraphBottom(_ at: Int, lines: [DocumentLayoutLine], text: String) -> CGFloat {
        let ns = text as NSString
        guard ns.length > 0 else { return 260 }
        let paragraph = ns.paragraphRange(for: NSRange(location: min(at, ns.length - 1), length: 0))
        return lines.filter { NSIntersectionRange($0.range, paragraph).length > 0 || $0.range.location == paragraph.location }.map { $0.rect.maxY }.max()
            ?? lines.first(where: { NSLocationInRange(at, $0.range) })?.rect.minY ?? 260
    }
    /// Space the document leaves under paragraphs for stored images and answers, with the answer being written.
    /// Offsets are folded to their paragraph, which is where the layout applies the space.
    private func applyGaps() {
        let ns = documentEditor.textView.string as NSString
        var merged: [Int: CGFloat] = [:]
        var all = companionGaps
        if let streamGap { all[streamGap.offset, default: 0] += streamGap.height }
        for (offset, gap) in all {
            let start = ns.length > 0 ? ns.paragraphRange(for: NSRange(location: min(max(0, offset), ns.length - 1), length: 0)).location : 0
            merged[start, default: 0] += gap
        }
        targetGaps = merged
        // A gap whose height changes glides (an answer growing line by line, or settling into its stored card), and so
        // does the one an answer opens as it starts. Any other gap is set at once: typing moves their offsets, and a
        // note being opened should not slide into place.
        let still = AppPreferences.shared.reducedMotion || !inWindow() || ns.length > 20_000
        var next: [Int: CGFloat] = [:]
        for (start, gap) in merged { next[start] = still ? gap : shownGaps[start] ?? (start == openingGap ? 0 : gap) }
        openingGap = nil
        shownGaps = next
        documentEditor.imageGaps = next
        if next == merged { glide?.invalidate(); glide = nil } else if glide == nil {
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
                let finished = MainActor.assumeIsolated {
                    guard let self else { return true }
                    for (start, gap) in self.shownGaps {
                        let target = self.targetGaps[start] ?? gap
                        self.shownGaps[start] = abs(target - gap) < 2 ? target : gap + (target - gap) * 0.45
                    }
                    self.documentEditor.imageGaps = self.shownGaps
                    self.onReposition()
                    if self.shownGaps == self.targetGaps { self.glide = nil; return true }
                    return false
                }
                if finished { timer.invalidate() }
            }
            RunLoop.main.add(timer, forMode: .common); glide = timer
        }
    }
    /// The answer being written, under the passage it answers, with the named step. `passageEnd` is a UTF-16 offset in
    /// the text; nil clears it.
    package func showStreamAnswer(passageEnd: Int?, text: String, step: String?, thread: String? = nil, keep: Bool = false) {
        guard let end = passageEnd else {
            if keep, let asked = streamingAsk, let shown = streamShown, !shown.text.isEmpty {
                finishedAnswer = (asked, shown.text, CACurrentMediaTime())
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.keptAnswerSeconds + 0.1) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.finishedAnswer?.thread == asked else { return }
                        self.finishedAnswer = nil; self.onStreamingAskChanged?()
                    }
                }
            }
            // It dissolves out where it stood (cancelled, or replaced by the stored card), then goes.
            if let card = streamAnswer { Dither.dissolveOut(card) { [weak card] in card?.removeFromSuperview() } }
            streamAnswer = nil; streamShown = nil; streamArrived = nil
            // The stored card is laid out as the ask is released, before the gap is applied again: the space the
            // answer held glides to the stored card's height and never closes in between.
            let held = streamGap != nil
            streamGap = nil
            if streamingAsk != nil { streamingAsk = nil }
            if held { applyGaps() }
            return
        }
        if streamingAsk != thread { streamingAsk = thread }
        // Nothing new: the card and its drifting stipple are left alone.
        if let shown = streamShown, streamAnswer != nil, shown.end == end, shown.text == text, shown.step == step { return }
        let before = streamShown
        streamAnswer?.removeFromSuperview(); streamAnswer = nil
        let card = AnswerCard(text: text, step: step, width: documentEditor.textWidth)
        let at = max(0, end - 1), height = card.fittedHeight + 40
        if streamGap == nil { openingGap = paragraphStart(at) }
        if streamGap?.offset != at || abs((streamGap?.height ?? 0) - height) > 1 { streamGap = (at, height); applyGaps() }
        let string = documentEditor.textView.string
        var page = DocumentPage(title: "", text: string); page.imageGaps = documentEditor.imageGaps
        let lines = DocumentLayout.lines(note: page, width: documentEditor.textWidth)
        card.frame.origin = CGPoint(x: documentEditor.columnLeft, y: paragraphBottom(at, lines: lines, text: string) + (sketchRoomAll[paragraphStart(at)] ?? 0) + 16)
        streamOverlay.addSubview(card); streamAnswer = card
        streamShown = (end, text, step)
        onReposition()
        // The card dissolves in when it arrives and its words when the first of them do; a change of step fades the
        // name in, and growing text just grows.
        let now = CACurrentMediaTime()
        if before == nil { streamArrived = (now, text.isEmpty ? nil : now) }
        else if streamArrived?.words == nil, !text.isEmpty { streamArrived?.words = now }
        if let arrived = streamArrived {
            if now - arrived.card < Dither.revealSeconds { Dither.reveal(card, elapsed: now - arrived.card) }
            else if let words = arrived.words, now - words < Dither.revealSeconds { card.revealWords(elapsed: now - words) }
        }
        if before != nil, before?.step != step { card.fadeStep() }
    }
    /// Where a new sketch under the passage ending at UTF-16 `end` hangs from: the column's left edge, under the paragraph's words and the
    /// sketches already under it. The same rule places stored sketches, so a sketch is laid out where it will stay.
    package func sketchAnchor(passageEnd end: Int) -> CGPoint {
        let at = max(0, end - 1), string = documentEditor.textView.string
        var page = DocumentPage(title: "", text: string); page.imageGaps = documentEditor.imageGaps
        let lines = DocumentLayout.lines(note: page, width: documentEditor.textWidth)
        let kept = sketchRoom[paragraphStart(at)] ?? 0
        return CGPoint(x: documentEditor.columnLeft, y: paragraphBottom(at, lines: lines, text: string) + kept)
    }
    private func paragraphStart(_ offset: Int) -> Int {
        let ns = documentEditor.textView.string as NSString
        return ns.length > 0 ? ns.paragraphRange(for: NSRange(location: min(max(0, offset), ns.length - 1), length: 0)).location : 0
    }

    func showStreamText(_ text: String?) {
        let arriving = streamText == nil
        streamText?.removeFromSuperview(); streamText = nil
        if let text {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = Theme.serif(50); label.textColor = Theme.ink; label.preferredMaxLayoutWidth = 1000
            streamOverlay.addSubview(label); streamText = label
        }
        onReposition()
        if arriving, let streamText { Dither.reveal(streamText) }
    }
    /// `keepAnswer`: the pass ended with an answer to store, so its words stay up until the stored reply arrives.
    package func clearStream(keepAnswer: Bool = false) { showStreamText(nil); showStreamAnswer(passageEnd: nil, text: "", step: nil, keep: keepAnswer) }
}
