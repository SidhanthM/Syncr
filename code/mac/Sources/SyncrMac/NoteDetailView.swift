import AppKit
import MetalKit
import SyncrCore

/// The note workspace: the full-width Metal canvas and what sits over it.
/// Pan and zoom are gestures; Fit and zoom are commands.
@MainActor package final class NoteDetailView: NSView, MTKViewDelegate {
    private let model: LibraryModel
    private let canvas: CanvasView
    package let renderer: MeshRenderer?
    package let device: MTLDevice?
    // Input may advance while a Metal frame is in flight. AppKit must stay at the
    // viewport of the presented frame, not run ahead of the ink on each event.
    private var displayedViewport = Viewport()
    /// The part of the page on screen, in canvas units.
    package var visibleCanvas: CGRect {
        let v = displayedViewport, size = v.visibleSize(textLayer.bounds.size)
        return CGRect(x: CGFloat(v.left), y: CGFloat(v.top), width: CGFloat(size.x), height: CGFloat(size.y))
    }
    /// Something besides the viewport may have moved text or cards (any redraw but a pen frame, or a text relayout). A frame at
    /// the same viewport places nothing unless set.
    private var textPositionsDirty = true
    /// Checks only: how many times the text was placed.
    package private(set) var textPositionings = 0
    /// Where the view is and how it moves (`NoteViewportController`).
    private let mover: NoteViewportController
    private var viewport: Viewport {
        get { mover.viewport }
        set { mover.viewport = newValue }
    }
    #if SYNCR_DEBUG_CONTROL
    /// The debug control's and the latency harness's way into this view, made the first time either asks.
    private var debugDriver: NoteViewDebug?
    package var debug: NoteViewDebug {
        if let debugDriver { return debugDriver }
        let made = NoteViewDebug(host: self, mover: mover, canvasSession: canvasSession, cards: cards, editor: documentEditor)
        debugDriver = made
        return made
    }
    #endif
    private let sticky = StickyTitleCoordinator()
    private var stickyTracking: NSTrackingArea?
    /// The salmon scrollbar over a Note's right edge (scrollbar v1).
    package let scrollBar = ScrollBarView()
    /// Checks only: how many sticky-title timers were made.
    package var stickyTimersMade: Int { sticky.timersMade }
    /// Where the paper is: a Note's one page, or nothing for a Canvas.
    package var geometry: NoteGeometry { model.drawing?.geometry ?? .legacy }
    /// The phone's tool bar, shown on the leading edge while a pad with `tools` is on.
    let padBar = PadToolBarView()
    let mode = ModeButton()
    let more = ChromeIconButton(PenArtData.page_more, label: "Note settings", points: 22)
    /// What the note area says for a note with fixed pages, and the Delete button's action (the shown note's id).
    private let fixedNotice = FixedPagesNotice()
    package var onDeleteRefused: ((String) -> Void)?
    /// A Canvas's camera and panels; idle for a Note. The camera is in note units, double precision; `viewport` is made from
    /// it, so ink, text and pad follow it.
    package let canvasSession = CanvasSession()
    private var isCanvas: Bool { geometry.isCanvas }
    package var showsCanvas: Bool { isCanvas }
    private var canvasHeads: String?
    /// A Canvas's saved views were changed in the panel: the window writes them to the note.
    var onCanvasWaypoints: (([Waypoint]) -> Void)?
    package let documentEditor = DocumentEditor()
    /// The companion's cards beside and between the text (`CompanionCardLayer`).
    private let cards: CompanionCardLayer
    /// The answer being waited for, typed, drawn or just stopped.
    package var liveAnswer: LiveAnswer? {
        get { cards.live }
        set { cards.live = newValue }
    }
    package var liveCard: ThreadCard? { cards.liveCard }
    /// The pencil and its words are on the page.
    package var waiting: Bool { cards.waiting != nil }
    package func answerCard(_ id: String) -> ThreadCard? { cards.identified.first { $0.0 == id }?.1 as? ThreadCard }
    /// The height the drawing being made was asked for at; it moves down under the words that come first.
    var liveAnchorY: CGFloat = 0
    private var foldedSketches: Set<String> = []
    var onCompanionActivity: ((Bool) -> Void)?
    var onCompanionTyped: ((String) -> Void)?
    /// "Syncr answers", in the corner beside the mode button.
    package let answers = AnswersControl()
    private var answersWidth: NSLayoutConstraint?, answersHeight: NSLayoutConstraint?
    /// The pen is writing or hovering on the pad.
    var penNear: Bool { live?.engine.currentFrame.isEmpty == false }
    /// The companion's pen: its strokes ride the live-ink layer while it draws.
    package let sketchPen: SketchPen
    /// Live anchor offsets for parametric sketches (`CompanionCardLayer.onSketchOffsets`), kept across reloads.
    private var sketchOffsets: [String: SIMD2<Float>] = [:]
    /// The text lines or cards may have moved: the link sends the pad a new `layout`, coalesced there.
    package var onTextLayoutChanged: (() -> Void)?
    private let textLayer = CanvasTextLayer()
    /// Erasing, selecting, moving and restyling ink, from the pad's pen and the mouse, and what it draws over the note.
    package let inkEdit: InkEditSession
    /// Ink keeps its words.
    package let inkPage: InkPage
    private let inkOverlay: InkSelectionOverlay
    /// The cursor's pen, over the text while the note is in Draw mode.
    package let mouseInk = MouseInkView()
    package private(set) var drawingMode = false
    /// Ask and Draw beside selected words.
    package let companionPage: CompanionPageOverlay
    /// The pad's pen frame (Local mode), in canvas units; nil hides the outline.
    private var padFrame: CGRect? { didSet { if padFrame != oldValue { positionPadFrame() } } }
    private let padOutline = PadFrameOutline()
    private var documentVisible = false
    private var freeEditors: [(x: CGFloat, y: CGFloat, width: CGFloat, editor: DocumentEditor)] = []
    var onFreeText: ((CGFloat, CGFloat) -> Void)?
    /// A free text box was moved or left, named by its block's ID.
    var onFreeMove: ((String, CGFloat, CGFloat) -> Void)?
    var onFreeEnd: ((String) -> Void)?
    private weak var live: LiveInkCoordinator?
    /// Live-ink status for the window's bottom bar.
    var onLiveStatus: ((String?) -> Void)?
    /// Takes an ink edit's message off the status bar again.
    private let bannerClear = Coalescer()
    private var lastVersion: UInt64 = .max
    private var redrawWanted = true
    private let empty = NSTextField(labelWithString: "")
    private let emptyArt = PenGlyphView(height: 96)
    private let pairingCard = PairingCard()
    var onError: ((Error) -> Void)?

    package init(model: LibraryModel) {
        self.model = model
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        renderer = device.flatMap { try? MeshRenderer(device: $0) }
        canvas = CanvasView(frame: .zero, device: device)
        mover = NoteViewportController(canvasSession: canvasSession)
        cards = CompanionCardLayer(editor: documentEditor)
        sketchPen = SketchPen(device: device)
        inkEdit = InkEditSession(model: model)
        inkOverlay = InkSelectionOverlay(session: inkEdit)
        companionPage = CompanionPageOverlay(editor: documentEditor)
        inkPage = InkPage(model: model, editor: documentEditor)
        super.init(frame: .zero)
        mover.host = self
        fixedNotice.onDelete = { [weak self] in if let id = self?.model.refusedNote { self?.onDeleteRefused?(id) } }
        canvas.colorPixelFormat = .bgra8Unorm
        // Nothing reads or blits from the drawable: each frame resolves into it, and the pixel checks and the debug
        // ink count draw into textures of their own.
        canvas.framebufferOnly = true
        canvas.isPaused = true
        canvas.enableSetNeedsDisplay = true
        canvas.delegate = self
        canvas.onScroll = { [weak self] x, y in self?.scroll(x: x, y: y) }
        let pinch = NSMagnificationGestureRecognizer(target: self, action: #selector(magnifyNote(_:)))
        addGestureRecognizer(pinch)
        documentEditor.onScroll = canvas.onScroll
        documentEditor.onColumnChanged = { [weak self] in self?.mover.columnChanged(); self?.positionText() }
        documentEditor.onLayout = { [weak self] in self?.textLaidOut() }
        documentEditor.onReveal = { [weak self] in self?.ensureTextVisible($0) }
        canvas.onDoubleClick = { [weak self] point in
            guard let self else { return }
            let size = self.viewport.visibleSize(self.canvas.bounds.size)
            let x = CGFloat(self.viewport.left) + point.x * CGFloat(size.x) / max(1, self.canvas.bounds.width)
            let y = CGFloat(self.viewport.top) + point.y * CGFloat(size.y) / max(1, self.canvas.bounds.height)
            if !self.documentVisible || x > self.documentEditor.pageWidth { self.onFreeText?(x, y) }
        }
        textLayer.wantsLayer = true; textLayer.layer?.masksToBounds = true
        textLayer.addSubview(documentEditor)
        textLayer.addSubview(cards.overlay)
        textLayer.addSubview(cards.streamOverlay)
        cards.geometry = { [weak self] in self?.geometry ?? .legacy }
        cards.inWindow = { [weak self] in self?.window != nil }
        cards.onReposition = { [weak self] in self?.positionText() }
        cards.onItemsChanged = { [weak self] in self?.companionPage.strokesChanged(); self?.refreshCanvasItems() }
        cards.sketchExtent = { [weak self] in self?.sketchExtent($0) }
        cards.onReveal = { [weak self] in self?.mover.reveal($0) }
        companionPage.strokes = { [weak self] in self?.ownerStrokes() ?? [] }
        companionPage.strokesFor = { [weak self] ids in self?.ownerStrokes(matching: ids) ?? [] }
        companionPage.toView = { [weak self] rect in
            guard let self else { return rect }
            let a = self.canvasToText(rect.origin), b = self.canvasToText(CGPoint(x: rect.maxX, y: rect.maxY))
            return self.companionPage.convert(CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y), from: self.textLayer)
        }
        companionPage.selected = { [weak self] in self?.inkEdit.selection?.strokes ?? [] }
        inkEdit.onLasso = { [weak self] in self?.companionPage.lassoed($0) }
        inkOverlay.offers = { [weak self] in
            guard let self, self.companionPage.usable else { return (false, false) }
            let writing = self.hasOwnerStroke(in: self.inkEdit.selection?.strokes ?? [])
            return (writing || self.replyToHeld != nil, writing)
        }
        inkOverlay.ask = { [weak self] in
            guard let self else { return }
            if self.companionPage.ink == nil { self.replyToHeld?() } else { self.companionPage.ask() }
        }
        inkOverlay.draw = { [weak self] in self?.companionPage.draw() }
        documentEditor.textView.onSelecting = { [weak self] in self?.companionPage.selecting = $0 }
        cards.sketchBottom = { [weak self] in self?.sketchBounds($0)?.maxY }
        cards.sketchCaption = { [weak self] in self?.model.drawing?.sketches[$0]?.captions.last ?? "" }
        cards.onSketchOffsets = { [weak self] offsets, hidden in
            guard let self else { return }
            self.sketchOffsets = offsets
            self.hideFolded(hidden)
            self.applySketchOffsets()
        }
        cards.onLiveDrawing = { [weak self] top in
            guard let self else { return }
            self.sketchPen.shift = top - self.liveAnchorY
        }
        cards.drag.ink = { [weak self] in self?.companionPage.strokes().map(\.box) ?? [] }
        cards.drag.sketchLocal = { [weak self] id in
            self?.model.drawing?.sketches[id].map { CGRect(x: CGFloat($0.bounds.x), y: CGFloat($0.bounds.y), width: CGFloat($0.bounds.width), height: CGFloat($0.bounds.height)) }
        }
        cards.drag.insideShifts = { [weak self] in self?.inkPage.insideShifts ?? [:] }
        cards.drag.insideChanged = { [weak self] in self?.inkPage.insideChanged() }
        cards.ownerDrawing = { [weak self] in self?.live?.engine.currentFrame.strokes.isEmpty == false }
        cards.streamOverlay.wantsLayer = true
        cards.streamOverlay.layer?.addSublayer(sketchPen.tip)
        sketchPen.redraw = { [weak self] in self?.redrawInk() }
        sketchPen.ownerDrawing = { [weak self] in self?.live?.engine.currentFrame.strokes.isEmpty == false }
        padOutline.isHidden = true
        textLayer.addSubview(padOutline)
        documentEditor.onActivity = { [weak self] in
            self?.onCompanionActivity?(false)
            self?.cards.writtenOn()
            self?.sticky.activity()
            if self?.cards.hasSketches == true { self?.cards.refresh() }
        }
        documentEditor.onWritten = { [weak self] text in self?.onCompanionTyped?(text) }
        answers.onChange = { [weak self] in self?.placeAnswers() }
        documentEditor.isHidden = true
        documentEditor.onSelectionChanged = { [weak self] in self?.inkPage.keepCaretOff(); self?.companionPage.refresh() }

        empty.font = .systemFont(ofSize: 14)
        empty.textColor = Paper.muted
        wantsLayer = true
        empty.alignment = .center
        empty.stringValue = "No note open\n⌘N new note   ⌘O open note   ⌘P commands"
        empty.maximumNumberOfLines = 3
        emptyArt.tint = Paper.ink; emptyArt.show(PenArtData.blank)
        fixedNotice.isHidden = true
        scrollBar.onDrag = { [weak self] top in
            guard let self else { return }
            self.mover.move(0, Float(top) - self.viewport.top)
        }
        scrollBar.onScrollWheel = { [weak canvas] in canvas?.scrollWheel(with: $0) }
        canvasSession.onCamera = { [weak self] camera in self?.mover.apply(camera) }
        canvasSession.onWaypoints = { [weak self] in self?.onCanvasWaypoints?($0) }
        canvasSession.loadViews = { [weak model] in model?.readState(CanvasLastViews.file) }
        canvasSession.saveViews = { [weak model] in model?.writeState(CanvasLastViews.file, $0) }
        canvasSession.controls.isHidden = true; canvasSession.minimap.isHidden = true
        for view in [canvas, textLayer, mouseInk, inkOverlay, companionPage, canvasSession.controls, canvasSession.minimap, padBar, sticky.view, answers, scrollBar, mode, more, emptyArt, empty, fixedNotice, pairingCard] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        answersWidth = answers.widthAnchor.constraint(equalToConstant: 0); answersHeight = answers.heightAnchor.constraint(equalToConstant: 30)
        NSLayoutConstraint.activate([
            canvas.topAnchor.constraint(equalTo: topAnchor), canvas.leadingAnchor.constraint(equalTo: leadingAnchor),
            fixedNotice.topAnchor.constraint(equalTo: canvas.topAnchor), fixedNotice.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            fixedNotice.trailingAnchor.constraint(equalTo: canvas.trailingAnchor), fixedNotice.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            canvas.trailingAnchor.constraint(equalTo: trailingAnchor), canvas.bottomAnchor.constraint(equalTo: bottomAnchor),
            textLayer.topAnchor.constraint(equalTo: canvas.topAnchor), textLayer.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            textLayer.trailingAnchor.constraint(equalTo: canvas.trailingAnchor), textLayer.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            mouseInk.topAnchor.constraint(equalTo: canvas.topAnchor), mouseInk.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            mouseInk.trailingAnchor.constraint(equalTo: canvas.trailingAnchor), mouseInk.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            inkOverlay.topAnchor.constraint(equalTo: canvas.topAnchor), inkOverlay.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            inkOverlay.trailingAnchor.constraint(equalTo: canvas.trailingAnchor), inkOverlay.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            companionPage.topAnchor.constraint(equalTo: canvas.topAnchor), companionPage.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            companionPage.trailingAnchor.constraint(equalTo: canvas.trailingAnchor), companionPage.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            padBar.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 14),
            padBar.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),
            canvasSession.controls.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 14),
            canvasSession.controls.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -14),
            canvasSession.minimap.trailingAnchor.constraint(equalTo: canvas.trailingAnchor, constant: -CanvasMinimapMap.margin),
            canvasSession.minimap.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -CanvasMinimapMap.margin),
            canvasSession.minimap.widthAnchor.constraint(equalToConstant: CanvasMinimapMap.size.width),
            canvasSession.minimap.heightAnchor.constraint(equalToConstant: CanvasMinimapMap.size.height),
            sticky.view.topAnchor.constraint(equalTo: canvas.topAnchor), sticky.view.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            sticky.view.trailingAnchor.constraint(equalTo: canvas.trailingAnchor), sticky.view.heightAnchor.constraint(equalToConstant: StickyTitleView.height),
            scrollBar.topAnchor.constraint(equalTo: canvas.topAnchor, constant: ScrollBarGeometry.endInset),
            scrollBar.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -ScrollBarGeometry.endInset),
            scrollBar.trailingAnchor.constraint(equalTo: canvas.trailingAnchor, constant: -ScrollBarGeometry.rightInset),
            scrollBar.widthAnchor.constraint(equalToConstant: ScrollBarGeometry.trackWidth),
            mode.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 8),
            more.centerYAnchor.constraint(equalTo: mode.centerYAnchor),
            more.trailingAnchor.constraint(equalTo: scrollBar.leadingAnchor, constant: -6),
            more.widthAnchor.constraint(equalToConstant: 30), more.heightAnchor.constraint(equalToConstant: 28),
            mode.trailingAnchor.constraint(equalTo: more.leadingAnchor, constant: -2),
            answers.trailingAnchor.constraint(equalTo: mode.leadingAnchor, constant: -8),
            answers.topAnchor.constraint(equalTo: mode.topAnchor, constant: -1),   // 30 high around the button's 28
            answersWidth!, answersHeight!,
            empty.centerXAnchor.constraint(equalTo: canvas.centerXAnchor), empty.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 40),
            emptyArt.centerXAnchor.constraint(equalTo: canvas.centerXAnchor), emptyArt.bottomAnchor.constraint(equalTo: empty.topAnchor, constant: -14),
            pairingCard.centerXAnchor.constraint(equalTo: canvas.centerXAnchor), pairingCard.topAnchor.constraint(equalTo: topAnchor, constant: 56),
            pairingCard.widthAnchor.constraint(equalToConstant: 340)
        ])
        wireInkEdit()
        wireMouseInk()
        wireInkPage()
        show(title: nil)
    }
    private func wireInkPage() {
        inkPage.shown = { [weak self] in self?.documentVisible == true }
        inkPage.rooms = { [weak self] in self?.cards.inkGaps ?? [:] }
        inkPage.setRooms = { [weak self] in self?.cards.setInkGaps($0) }
        inkPage.onMoved = { [weak self] in
            guard let self else { return }
            self.companionPage.strokesChanged()
            self.inkEdit.drawingChanged()
            self.strokeRects = nil
            self.requestRedraw()
            self.onTextLayoutChanged?()   // the pad is told the new shifts
        }
        inkPage.inside = { [weak self] in self?.cards.drag.inside ?? [] }
        inkPage.onInsideMoved = { [weak self] in self?.cards.refresh() }
        inkEdit.moveAnswer = { [weak self] in self?.cards.moveDrawing($0, by: $1) ?? false }
        model.inkHome = { [weak self] in self?.inkPage.lift($0) }
        inkEdit.rehome = { [weak self] in self?.inkPage.rehome($0, by: $1) }
    }
    package required init?(coder: NSCoder) { fatalError("not used") }
    package override var wantsUpdateLayer: Bool { true }
    package override func updateLayer() { layer?.backgroundColor = Paper.page.cgColor }

    /// nil title = nothing open (empty state, canvas hidden).
    package func show(title: String?) {
        empty.isHidden = title != nil
        emptyArt.isHidden = title != nil
        syncRefusal()
        if canvas.isHidden { padOutline.isHidden = true } else { positionPadFrame() }
        requestRedraw()
    }

    /// Whether the fixed-pages notice is up in place of the note.
    package var showsFixedPagesNotice: Bool { !fixedNotice.isHidden }
    /// Checks: a click on the notice's Delete button.
    package func pressRefusedDelete() { fixedNotice.onDelete?() }

    /// A note with fixed pages is not drawn: its notice takes the canvas's place.
    private func syncRefusal() {
        let refused = model.refusedNote != nil && empty.isHidden
        fixedNotice.isHidden = !refused
        canvas.isHidden = !empty.isHidden || refused
        updateScrollBar()
    }

    private func updateScrollBar() {
        var scroll: NoteScroll?
        if !canvas.isHidden, let drawing = model.drawing {
            var content = CGFloat(drawing.lowestInk)
            // The text view is padded to at least 1200 units: the bar goes by where the text itself ends.
            let text = documentEditor.textView
            if documentVisible, let manager = text.layoutManager, let container = text.textContainer {
                content = max(content, text.frame.minY + manager.usedRect(for: container).maxY)
            }
            scroll = mover.verticalScroll(content: content)
        }
        scrollBar.update(scroll, note: model.shownNote, viewport: viewport, size: canvas.bounds.size)
    }

    /// The four digits a phone must type to pair, or nil to hide them.
    func showPairing(_ info: (phone: String, code: String)?) {
        // A code to type has to be seen, even with the window put away.
        if info != nil, let window, !window.isVisible { window.makeKeyAndOrderFront(nil) }
        pairingCard.show(info)
    }

    package func noteChanged() {
        inkPage.update()
        companionPage.strokesChanged()
        applySketchOffsets()
        sketchPen.drawingChanged(model.drawing)
        // A sketch's room under its paragraph comes from its strokes, which a load or reload has just brought.
        if cards.hasSketches { cards.refresh() }
        inkEdit.drawingChanged()
        syncCanvas()
        updateLegacyHeight()
        live?.sheetsChanged(first: model.drawing?.sheetId, geometry: model.drawing?.geometry ?? .legacy)
        syncRefusal()
        requestRedraw()
    }

    /// The old page is as tall as its content really is, which only the editor can measure.
    private func updateLegacyHeight() {
        guard let drawing = model.drawing, !drawing.geometry.isCanvas else { return }
        let before = drawing.geometry
        drawing.setLegacyHeight(CGFloat(max(drawing.lowestInk, documentVisible ? Float(documentEditor.textView.frame.maxY) : 0)))
        if drawing.geometry != before { requestRedraw() }
    }
    // MARK: Canvas

    /// Opens, feeds or closes the canvas session to match the note on show.
    private func syncCanvas() {
        guard let drawing = model.drawing, drawing.geometry.isCanvas, let id = model.shownNote, let state = drawing.canvas else { closeCanvas(); return }
        canvasSession.viewSize = canvas.bounds.size
        if canvasSession.noteId != id { canvasSession.open(note: id); canvasHeads = nil; strokeRects = nil }
        // A list from the phone goes into an open panel too, or its next Save would write over it.
        if canvasHeads != state.waypointsHead.operationId { canvasSession.waypoints = state.waypoints }
        canvasHeads = state.waypointsHead.operationId
        refreshCanvasItems()
        if !model.loading { canvasSession.applyOpeningView(contentLoaded: true) }
    }

    private func closeCanvas() {
        guard canvasSession.active else { return }
        canvasSession.close(); canvasHeads = nil; strokeRects = nil; viewport = Viewport(); requestRedraw()
    }

    private var strokeRects: (drawing: UUID, rects: [CGRect])?

    /// Every item's box in note units: strokes (cached, they only ever arrive at the end), typed text and companion cards.
    private func refreshCanvasItems() {
        guard isCanvas, let drawing = model.drawing else { return }
        if strokeRects?.drawing != drawing.id || (strokeRects?.rects.count ?? 0) > drawing.strokes.count { strokeRects = (drawing.id, []) }
        var rects = strokeRects?.rects ?? []
        for s in drawing.strokes.dropFirst(rects.count) {
            rects.append(CGRect(x: CGFloat(s.mesh.minX + s.originX), y: CGFloat(s.mesh.minY + s.originY),
                                width: CGFloat(s.mesh.maxX - s.mesh.minX), height: CGFloat(s.mesh.maxY - s.mesh.minY)))
        }
        strokeRects = (drawing.id, rects)
        var all = rects
        for b in freeEditors { all.append(CGRect(x: b.x, y: b.y, width: b.width, height: max(40, b.editor.textView.frame.maxY))) }
        all += cards.rects
        canvasSession.items = all
    }

    func updateHotkeys(_ store: HotkeyStore) {
        let hints = [(AppCommand.newNote, "new note"), (.quickSwitcher, "open note"), (.commandPalette, "commands")].compactMap { command, title in
            store.binding(for: command).map { "\($0.compact) \(title)" }
        }
        empty.stringValue = "No note open\n" + hints.joined(separator: "   ")
    }

    /// Puts the cursor in the note's text, if it is on screen and may be typed in; a note still opening gets it when it arrives.
    package func focusBody() { if !documentEditor.isHidden { window?.makeFirstResponder(documentEditor.textView) } }

    package func showDocument(_ document: (any TextDocument)?, title: String, width: CGFloat = 1600, opening: Bool = false) {
        if opening { companionPage.reset() }
        let wasVisible = documentVisible
        documentVisible = document != nil
        documentEditor.isHidden = document == nil
        if document == nil {
            documentEditor.detach()
            cards.forgetNote()
            // Only when a shown document goes away: a canvas has none and passes here on every change (each stroke).
            if wasVisible { mover.documentClosed() }
        }
        if let document {
            // Before the note's opening view: closing a canvas resets the viewport.
            closeCanvas()
            documentEditor.show(document: document, title: title, width: width)
        }
        inkPage.update()
        if opening && document != nil { documentView() } else { mover.recentre() }
        positionText()
        stickyScrolled()
    }
    package func showFree(_ blocks: [(id: String, x: CGFloat, y: CGFloat, width: CGFloat, document: any TextDocument)]) {
        let previous = freeEditors
        freeEditors = blocks.map { block in
            let editor = previous.first { $0.editor.represents(block.document) }?.editor ?? DocumentEditor()
            editor.isFree = true
            editor.locked = drawingMode
            editor.onLayout = { [weak self] in self?.textLaidOut() }
            editor.show(document: block.document, title: "⋮⋮", width: block.width)
            editor.title.isEditable = false
            editor.onScroll = canvas.onScroll
            editor.onFind = documentEditor.onFind; editor.slashCommands = documentEditor.slashCommands; editor.onAsk = documentEditor.onAsk
            editor.onLink = documentEditor.onLink; editor.resolve = documentEditor.resolve; editor.complete = documentEditor.complete
            editor.onMove = { [weak self] dx, dy in self?.onFreeMove?(block.id, block.x + dx, block.y + dy) }
            editor.onEndEditing = { [weak self] in self?.onFreeEnd?(block.id) }
            if editor.superview == nil { textLayer.addSubview(editor) }
            return (block.x, block.y, block.width, editor)
        }
        for old in previous where !freeEditors.contains(where: { $0.editor === old.editor }) { old.editor.detach(); old.editor.removeFromSuperview() }
        positionText()
        refreshCanvasItems()
        if let last = freeEditors.last, !previous.contains(where: { $0.editor === last.editor }), blocks.last?.document.writable == true, blocks.last?.document.text.isEmpty == true {
            window?.makeFirstResponder(last.editor.textView)
        }
    }
    /// Ink in margins as the view last applied it.
    private var inkInMargins = AppPreferences.shared.values.inkInMargins
    private func applyMargins() {
        guard inkInMargins != AppPreferences.shared.values.inkInMargins else { return }
        inkInMargins.toggle()
        // The next stroke is placed by it, and a view panned out into a margin that closed comes back.
        live?.marginsChanged()
        mover.move(0, 0)
    }
    func refreshTextPreview() {
        applyMargins()
        documentEditor.refreshPreview(); freeEditors.forEach { $0.editor.refreshPreview() }
        // The column changed: it glides back to the middle.
        mover.recentre(animated: true)
        positionText()
    }
    package func flushText() {
        documentEditor.flush()
        freeEditors.forEach { block in
            block.editor.flush()
            if block.editor.textView.string.isEmpty { block.editor.onEndEditing?() }
        }
    }
    package func documentView() { mover.documentView() }
    /// The line a caret at `offset` sits on, in the text view's own space. At the very end that is the last line, or the empty one after a final newline.
    package static func caretLine(in view: NSTextView, at offset: Int) -> CGRect? {
        guard offset <= view.string.utf16.count, let manager = view.layoutManager, manager.numberOfGlyphs > 0 else { return nil }
        guard offset == view.string.utf16.count else {
            return manager.lineFragmentRect(forGlyphAt: manager.glyphIndexForCharacter(at: offset), effectiveRange: nil)
        }
        let last = manager.numberOfGlyphs - 1
        manager.ensureLayout(forGlyphRange: NSRange(location: last, length: 1))
        return manager.extraLineFragmentRect.isEmpty ? manager.lineFragmentRect(forGlyphAt: last, effectiveRange: nil) : manager.extraLineFragmentRect
    }
    private func ensureTextVisible(_ offset: Int) {
        guard let line = Self.caretLine(in: documentEditor.textView, at: offset) else { return }
        let rect = line.offsetBy(dx: 100, dy: 260)
        mover.keepVisible(rect, visibleHeight: CGFloat(viewport.visibleSize(textLayer.bounds.size).y))
    }
    package func revealText(_ offset: Int) {
        documentEditor.reveal(offset)
        let page = DocumentPage(title: "", text: documentEditor.textView.string)
        if let line = DocumentLayout.lines(note: page, width: documentEditor.textWidth).first(where: { NSLocationInRange(offset, $0.range) || $0.range.location == offset }) {
            viewport.top = offset == 0 ? 0 : Float(max(0, line.rect.minY - 120)); requestRedraw()
        }
    }
    private func stickyScrolled() {
        // The page's own title sits at canvas y 70 and is about one line tall; it is gone once the view's top passes it.
        let gone = documentVisible && CGFloat(viewport.top) > 70 + 90 * AppPreferences.shared.textScale
        sticky.scrolled(gone: gone, title: documentEditor.title.stringValue)
    }
    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow(); window?.acceptsMouseMovedEvents = true
    }
    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = stickyTracking { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area); stickyTracking = area
    }
    package override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        sticky.mouseMoved()
    }
    /// The lasso round `loop` (canvas units), for the checks and the debug control.
    package func debugLasso(_ loop: [Pt]) { inkEdit.selectLasso(loop); companionPage.lassoed(loop); inkOverlay.refresh() }
    package func choosePassage() { companionPage.chooseCaretParagraph() }
    package override func layout() { super.layout(); fitWindow(); mover.recentre(); positionText(); live?.viewChanged(viewport) }

    /// The page area as it was last laid out.
    private var fittedSize = CGSize.zero
    /// A resize has stopped changing the column.
    private let columnSettle = Coalescer()
    var onColumnSettled: (() -> Void)?
    /// With readable line length off a resize keeps the text's size on screen and gives the column the new width.
    private func fitWindow() {
        let size = canvas.bounds.size
        guard size.width > 0, size.height > 0, size != fittedSize else { return }
        let old = fittedSize
        fittedSize = size
        DocumentLayout.viewWidth = size.width
        guard documentVisible, !AppPreferences.shared.values.readableLineLength else { return }
        let reshaped = documentEditor.fitColumn()
        mover.viewResized(from: old)
        if reshaped { columnSettle.restart(afterMs: 300) { [weak self] in self?.onColumnSettled?() } }
    }
    private func textLaidOut() {
        inkPage.update()
        textPositionsDirty = true
        onTextLayoutChanged?()
    }
    private func positionText() {
        let positioning = PenProbe.begin()
        defer { PenProbe.end("text positioning", positioning) }
        let viewport = displayedViewport
        guard textLayer.bounds.width > 0 else { return }
        textPositionsDirty = false
        textPositionings += 1
        // Panning is a direct manipulation, not an animated layout change. Keep
        // existing TextKit/layer contents and move their origins without resizing.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let visible = viewport.visibleSize(textLayer.bounds.size)
        let scale = textLayer.bounds.width / CGFloat(visible.x)
        inkOverlay.mapping = (CGFloat(viewport.left), CGFloat(viewport.top), scale)
        mouseInk.refreshCursor()
        func place(_ editor: DocumentEditor, x: CGFloat, y: CGFloat, width: CGFloat) {
            // A canvas block is as tall as its text: at 6400% a 4000-unit view would be a quarter of a million points.
            let height = isCanvas ? max(60, editor.textView.frame.maxY + 40) : max(4000, editor.textView.frame.maxY + 200)
            if isCanvas {
                let on = CGRect(x: x, y: y, width: width, height: height).intersects(CGRect(x: CGFloat(viewport.left), y: CGFloat(viewport.top), width: CGFloat(visible.x), height: CGFloat(visible.y)))
                let editing = window?.firstResponder === editor.textView
                if editor.isHidden == on && !editing { editor.isHidden = !on }
                if !on && !editing { return }
            }
            placeView(editor,
                      frame: CGRect(x: (x - CGFloat(viewport.left)) * scale, y: (y - CGFloat(viewport.top)) * scale, width: width * scale, height: height * scale),
                      bounds: CGRect(x: 0, y: 0, width: width, height: height))
        }
        if documentVisible { place(documentEditor, x: 0, y: 0, width: documentEditor.pageWidth) }
        for b in freeEditors { place(b.editor, x: b.x, y: b.y, width: b.width) }
        cards.position(viewport: viewport, visible: visible, viewSize: textLayer.bounds.size, scale: scale, geometry: geometry)
        positionPadFrame()
        updateScrollBar()
        companionPage.refresh()
        placeAnswers()
        if cards.takeMoved() { onTextLayoutChanged?() }
    }
    /// Its words go where they would lie over the note's column, and a title that would reach the control is cut before it.
    private func placeAnswers() {
        guard answers.mode != nil else {
            if !answers.isHidden { answers.isHidden = true }
            documentEditor.titleTaken = 0
            return
        }
        var column: CGRect?
        if documentVisible, textLayer.bounds.width > 0 {
            column = convert(companionPage.toView(CGRect(x: documentEditor.columnLeft, y: 70, width: documentEditor.textWidth, height: 56 * AppPreferences.shared.textScale)), from: companionPage)
        }
        let right = mode.frame.minX - 8
        let fullSize = answers.size(compact: false)
        let compact = column.map { right - fullSize.width < $0.maxX + 16 } ?? false
        let size = compact ? answers.size(compact: true) : fullSize
        var layoutChanged = false
        if answers.compact != compact { answers.compact = compact; layoutChanged = true }
        if answersWidth?.constant != size.width { answersWidth?.constant = size.width; layoutChanged = true }
        if answersHeight?.constant != size.height { answersHeight?.constant = size.height; layoutChanged = true }
        documentEditor.titleTaken = column.map { max(0, $0.maxX + 16 - (right - size.width)) / max(0.01, $0.width / max(1, documentEditor.textWidth)) } ?? 0
        if layoutChanged { answers.needsLayout = true }
        if answers.isHidden { answers.isHidden = false }
    }

    // MARK: Ink editing

    private func wireInkEdit() {
        let owns = inkEdit.ownsWindowPoint
        inkEdit.ownsWindowPoint = { [weak scrollBar, weak mode, weak more] event in owns(event) || scrollBar?.owns(event) == true || mode?.owns(event) == true || more.map { !$0.isHidden && $0.bounds.contains($0.convert(event.locationInWindow, from: nil)) } == true }
        inkEdit.ownsKeys = { [weak self] in $0 === self?.window && $0.attachedSheet == nil }
        inkEdit.noteId = { [weak self] in self?.model.shownNote }
        inkEdit.readOnly = { [weak self] in
            guard let self, let id = self.model.shownNote, self.model.drawing != nil else { return true }
            return !self.model.isWritable(id)
        }
        inkEdit.unitsPerPoint = { [weak self] in
            guard let self, self.canvas.bounds.width > 0 else { return 1 }
            return Float(CGFloat(self.viewport.visibleSize(self.canvas.bounds.size).x) / self.canvas.bounds.width)
        }
        inkEdit.visibleRect = { [weak self] in self?.visibleCanvasRect ?? .zero }
        inkEdit.freeTexts = { [weak self] in self?.freeTextRects() ?? [:] }
        inkEdit.redraw = { [weak self] in self?.requestRedraw() }
        inkEdit.typeAt = { [weak self] in self?.padTypeAt($0) }
        inkEdit.onError = { [weak self] in self?.onError?($0) }
        inkEdit.banner = { [weak self] text in
            guard let self else { return }
            self.showStatus(text)
            self.bannerClear.restart(afterMs: 4000) { [weak self] in self?.onLiveStatus?(nil) }
        }
    }

    /// A newer status takes the bar and stays: an older ink message's wait no longer clears it.
    private func showStatus(_ text: String?) { bannerClear.cancel(); onLiveStatus?(text) }

    /// The free text boxes on screen by block id, in canvas units: the live ones of the shown pages, in the order the editors were made.
    private func freeTextRects() -> [String: InkBounds] {
        guard let drawing = model.drawing else { return [:] }
        let blocks = drawing.shownFreeBlocks
        guard blocks.count == freeEditors.count else { return [:] }
        var out: [String: InkBounds] = [:]
        for (block, editor) in zip(blocks, freeEditors) {
            out[block.id] = InkBounds(left: Float(editor.x), top: Float(editor.y), right: Float(editor.x + editor.width), bottom: Float(editor.y + max(40, editor.editor.textView.frame.maxY)))
        }
        return out
    }

    /// A pen tap with the Typing tool: the caret goes where a click there would put it (on a canvas, or on empty paper, a new free text
    /// block), and the window takes key focus so the keyboard types.
    private func padTypeAt(_ point: CGPoint) {
        guard let window else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        func caret(in editor: DocumentEditor) {
            let local = editor.textView.convert(canvasToText(point), from: textLayer)
            window.makeFirstResponder(editor.textView)
            editor.textView.setSelectedRange(NSRange(location: editor.textView.characterIndexForInsertion(at: local), length: 0))
        }
        if let hit = freeEditors.first(where: { CGRect(x: $0.x, y: $0.y, width: $0.width, height: max(40, $0.editor.textView.frame.maxY)).contains(point) }) {
            caret(in: hit.editor); return
        }
        if documentVisible, point.x >= 0, point.x <= documentEditor.pageWidth {
            caret(in: documentEditor); return
        }
        onFreeText?(point.x, point.y)
    }

    /// A canvas point in the text layer's own points.
    private func canvasToText(_ p: CGPoint) -> CGPoint {
        let visible = displayedViewport.visibleSize(textLayer.bounds.size)
        let scale = textLayer.bounds.width / max(1, CGFloat(visible.x))
        return CGPoint(x: (p.x - CGFloat(displayedViewport.left)) * scale, y: (p.y - CGFloat(displayedViewport.top)) * scale)
    }

    /// A point of the companion's page overlay in canvas units.
    private func textToCanvas(_ point: CGPoint) -> CGPoint {
        let p = textLayer.convert(point, from: companionPage), viewport = displayedViewport
        let scale = textLayer.bounds.width / max(1, CGFloat(viewport.visibleSize(textLayer.bounds.size).x))
        return CGPoint(x: p.x / scale + CGFloat(viewport.left), y: p.y / scale + CGFloat(viewport.top))
    }

    /// A stroke's box as drawn, in canvas units.
    private func canvasBox(_ s: DrawStroke, _ drawing: Drawing) -> CGRect {
        let o = s.origin
        return CGRect(x: CGFloat(o.x + s.mesh.minX), y: CGFloat(o.y + s.mesh.minY), width: CGFloat(s.mesh.maxX - s.mesh.minX), height: CGFloat(s.mesh.maxY - s.mesh.minY))
    }
    /// Ask and Draw may be offered, or no longer: beside words and in the lasso's menu.
    func refreshAsk() { companionPage.refresh(); inkOverlay.refresh() }
    /// Asking about one of Syncr's own drawings, when it is all the lasso holds, is a reply to it.
    private var replyToHeld: (() -> Void)? {
        guard let held = inkEdit.selection?.ids, let drawing = model.drawing else { return nil }
        let ids = Set(held.map { $0.split(separator: ":").first.map(String.init) ?? $0 })
        guard ids.count == 1, let id = ids.first, drawing.sketches[id] != nil else { return nil }
        return cards.reply(under: id)
    }
    private func hasOwnerStroke(in ids: Set<String>) -> Bool {
        guard !ids.isEmpty, let drawing = model.drawing else { return false }
        return drawing.strokes.contains { s in
            guard let id = s.markId, ids.contains(id) else { return false }
            return !drawing.overlay.hidden.contains(id) && !drawing.geometry.hidden.contains(s.sheetId)
        }
    }
    /// The strokes on show (the companion's sketches live outside `drawing.strokes`).
    private func ownerStrokes(matching ids: Set<String>? = nil) -> [PageStroke] {
        guard let drawing = model.drawing else { return [] }
        return drawing.strokes.compactMap { s in
            guard let id = s.markId, ids?.contains(id) != false, !drawing.overlay.hidden.contains(id), !drawing.geometry.hidden.contains(s.sheetId) else { return nil }
            return PageStroke(id: id, box: canvasBox(s, drawing))
        }
    }
    /// Where a stored parametric sketch sits on screen, in canvas units.
    private func sketchBounds(_ id: String) -> CGRect? {
        guard let drawing = model.drawing, let cached = drawing.sketches[id] else { return nil }
        let offset = drawing.overlay.sketchOffsets[id] ?? .zero
        return CGRect(x: CGFloat(cached.bounds.x + offset.x), y: CGFloat(cached.bounds.y + offset.y),
                      width: CGFloat(cached.bounds.width), height: CGFloat(cached.bounds.height))
    }
    /// Where things stand on the page as shown, in canvas units, for a drawing from the terminal.
    package struct ShownPlaces {
        /// Lines of typed text with something on them.
        package var lines: [CGRect] = []
        /// A canvas's text boxes.
        package var boxes: [(text: String, rect: CGRect)] = []
        /// Drawings on show, by item.
        package var drawings: [String: CGRect] = [:]
        /// Answers' cards and pictures, with the stored item's id where there is one.
        package var cards: [(id: String?, rect: CGRect)] = []
        /// The bottom of each line of the typed text.
        package var bottoms: [CGFloat] = []
        /// Words selected in the text or in a box.
        package var selected: String?
    }
    package func shownPlaces() -> ShownPlaces {
        var out = ShownPlaces()
        out.cards = cards.identified.map { ($0.0, CGRect(x: $0.2, y: $0.3, width: $0.4, height: $0.5)) }
        for id in model.drawing?.sketches.keys ?? [:].keys where !foldedSketches.contains(id) { out.drawings[id] = sketchBounds(id) }
        func select(_ editor: DocumentEditor) {
            let range = editor.textView.selectedRange()
            if range.length > 0, out.selected == nil { out.selected = (editor.textView.string as NSString).substring(with: range) }
        }
        // Its lines, not its editor's frame, which reaches far below them.
        out.boxes = freeEditors.map { b in (b.editor.textView.string, b.editor.visualLines(origin: CGPoint(x: b.x, y: b.y)).reduce(CGRect(x: b.x, y: b.y, width: b.width, height: 40)) { $0.union($1.rect) }) }
        freeEditors.forEach { select($0.editor) }
        guard documentVisible else { return out }
        select(documentEditor)
        let text = documentEditor.textView.string as NSString, lines = documentEditor.visualLines(origin: .zero)
        out.lines = lines.filter { !text.substring(with: $0.chars).allSatisfy(\.isWhitespace) }.map(\.used)
        var start = 0, next = 0, bottom: CGFloat = 0
        for line in (text as String).split(separator: "\n", omittingEmptySubsequences: false) {
            let end = start + line.utf16.count
            while next < lines.count, lines[next].chars.location <= end { bottom = lines[next].rect.maxY; next += 1 }
            out.bottoms.append(bottom)
            start = end + 1
        }
        return out
    }
    /// The owner's strokes on the note's sheet, as shown.
    package func ownerInk() -> [DrawStroke] {
        guard let drawing = model.drawing, let sheet = drawing.sheetId else { return [] }
        return drawing.strokes.filter { $0.sheetId == sheet && $0.markId.map { !drawing.overlay.hidden.contains($0) } == true }
    }
    /// Pans to a drawing, or its card, of which any part is out of the view: its top first when it is taller than the view.
    package func bringIntoSight(sketch id: String) {
        guard let drawn = sketchBounds(id) else { return }
        let rect = cards.identified.reduce(drawn) { all, card in
            let box = CGRect(x: card.2, y: card.3, width: card.4, height: card.5)
            return card.0 == id || box.intersects(drawn) ? all.union(box) : all
        }
        guard !visibleCanvas.contains(rect) else { return }
        mover.reveal(rect, onCanvasToo: true)
    }
    /// What the core's clusters and the tagged picture use for handwriting chosen in `box` (canvas units): sheet, box on it,
    /// strokes for the core (`authors` by stroke) and for the picture, and their heads.
    func handwriting(_ choice: CompanionInkChoice) -> (sheetID: String, chosen: CGRect, strokes: [ClusterStroke], drawn: [DrawStroke], others: [SketchRect], heads: [String: String])? {
        guard let drawing = model.drawing, let sheet = drawing.sheetId else { return nil }
        let shown = drawing.strokes.filter { $0.sheetId == sheet && $0.markId.map { !drawing.overlay.hidden.contains($0) } == true }
        // Only what was chosen is tagged, markable and in the picture; the rest the marks' labels keep off.
        let drawn = shown.filter { $0.markId.map(choice.strokes.contains) == true }
        func box(_ s: DrawStroke) -> SketchRect { SketchRect(canvasBox(s, drawing)) }
        let strokes = drawn.map { ClusterStroke(markId: $0.markId!, authorId: "owner", highlighter: $0.highlighter, bounds: box($0)) }
        let others = shown.filter { $0.markId.map(choice.strokes.contains) != true }.map(box)
        let heads = Dictionary(drawn.compactMap { s in s.markId.flatMap { id in s.head.map { (id, $0) } } }, uniquingKeysWith: { a, _ in a })
        return (sheet, choice.box, strokes, drawn, others, heads)
    }

    // MARK: Draw mode

    package func setDrawing(_ on: Bool) {
        drawingMode = on
        mouseInk.isHidden = !on
        documentEditor.locked = on
        for free in freeEditors { free.editor.locked = on }
        mouseInk.refreshCursor()
    }

    package func attach(_ tools: PadTools) { mouseInk.tools = tools }

    private func wireMouseInk() {
        mouseInk.isHidden = true
        mouseInk.noteId = { [weak self] in self?.model.shownNote }
        mouseInk.page = { [weak self] in
            guard let self, let sheet = model.drawing?.sheetId else { return nil }
            // The phone's rule: a note keeps ink on its page downwards, and across too unless ink in the margins is on.
            let canvas = isCanvas, margins = AppPreferences.shared.values.inkInMargins, right = geometry.bounds.maxX
            return (sheet, { p in
                if canvas { return p }
                return CGPoint(x: margins ? p.x : min(max(0, p.x), right), y: max(0, p.y))
            })
        }
        mouseInk.scale = { [weak self] in
            guard let self else { return 1 }
            return self.textLayer.bounds.width / max(1, CGFloat(self.displayedViewport.visibleSize(self.textLayer.bounds.size).x))
        }
        mouseInk.origin = { [weak self] in
            guard let self else { return .zero }
            return CGPoint(x: CGFloat(self.displayedViewport.left), y: CGFloat(self.displayedViewport.top))
        }
        // Companion cards lie in the text layer and keep their clicks; the text itself does not.
        mouseInk.passes = { [weak self] point in
            var view = self?.textLayer.hitTest(point)
            guard view != nil else { return false }
            while let v = view { if v is DocumentEditor { return false }; view = v.superview }
            return true
        }
        mouseInk.onScroll = { [weak self] in self?.canvas.scrollWheel(with: $0) }
        mouseInk.onPath = { [weak self] in self?.padPath($0) }
        mouseInk.onStroke = { [weak self] note, sheet, points, times, brush, done in self?.saveStroke(note, sheet, points, times, brush, done) }
    }

    /// A stroke the cursor drew, written as the phone's are (`LiveInkCoordinator.commit`), so it undoes and syncs like any other.
    private func saveStroke(_ note: String, _ sheet: String?, _ points: [CGPoint], _ times: [UInt32], _ brush: Brush, _ done: @escaping @MainActor () -> Void) {
        guard let sheet else { done(); return }
        let id = newId(), generation = model.generation
        let samples: Data
        do {
            samples = try encodeSamples(channels: SampleChannels(x: points.map { Float($0.x) }, y: points.map { Float($0.y) },
                pressure: Array(repeating: 0.5, count: points.count), elapsedMs: times, tilt: nil, orientation: nil))
        } catch { done(); onError?(error); return }
        model.appendLiveStroke(StrokeCommit(noteId: note, sheetId: sheet, strokeId: id, brush: brush, samples: samples)) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error): done(); self.onError?(error)
            case .success(let write):
                var mesh: DrawStroke?
                if case .saved(let made, _) = write { mesh = made }
                if self.model.install(noteId: note, markId: id, mesh, writtenAt: generation) == .needsReload {
                    self.model.reloadInPlace(id: note) { _ in done() }
                } else { done() }
                self.requestRedraw()
            }
        }
    }

    /// The pad's `path`, in canvas units already or mapped by the engine.
    func padPath(_ path: PadPath) { inkEdit.pad(path) }

    // MARK: The phone's pad

    /// What the view shows, in canvas units.
    package var visibleCanvasRect: CGRect { mover.visibleCanvasRect }

    /// The pad's pen frame reached the edge of the view: the view follows it, by canvas units.
    package func padScroll(dx: CGFloat, dy: CGFloat) { mover.padScroll(dx: dx, dy: dy) }

    /// The shown note's opening view is in place (the document view, or a canvas's opening camera): the pad's pen frame may be kept there.
    package var openingViewSettled: Bool {
        guard let id = model.shownNote, !model.loading else { return false }
        return isCanvas ? canvasSession.noteId == id && canvasSession.openingViewApplied : openedNote == id
    }
    /// The note whose opening view `showDocument` last applied (the window sets it).
    package var openedNote: String?

    private func positionPadFrame() {
        let viewport = displayedViewport
        guard !canvas.isHidden, let rect = padFrame, textLayer.bounds.width > 0 else { padOutline.isHidden = true; return }
        let scale = textLayer.bounds.width / CGFloat(viewport.visibleSize(textLayer.bounds.size).x)
        padOutline.frame = CGRect(x: (rect.minX - CGFloat(viewport.left)) * scale, y: (rect.minY - CGFloat(viewport.top)) * scale,
                                  width: rect.width * scale, height: rect.height * scale).insetBy(dx: -1, dy: -1)
        padOutline.isHidden = false
    }

    // MARK: The companion's cards (`CompanionCardLayer`)

    /// A thread just made or pinned: the view pans to its margin card if that is out of sight.
    func reveal(thread id: String) { cards.reveal(thread: id) }

    package func showCompanion(items: [CompanionItemView], colour: NSColor, controller: any CompanionCardActions, images: [ImageMarkView] = []) {
        cards.show(items: items, colour: colour, controller: controller, images: images)
    }
    package func showStreamText(_ text: String?) { cards.showStreamText(text) }
    package func expect(sketch id: String, height: CGFloat) { cards.expect(sketch: id, height: height) }
    func freeCardHeight(caption: String) -> CGFloat { cards.freeCardHeight(caption: caption) }
    func replySent(_ anchor: String, _ words: String) { cards.replySent(anchor, words) }

    /// Returns what the pad needs to place the phone's text as this view has it, with positions in UTF-16 and at most `lines`
    /// lines and `cards` cards. It is nil when there is nothing to place, unless there is no typed text.
    package func padLayout(lines budget: Int, cards cardBudget: Int) -> PadLayout? {
        guard let drawing = model.drawing else { return nil }
        var blocks: [LayoutBlock] = []
        var left = budget
        func block(_ id: String, _ editor: DocumentEditor, origin: CGPoint, width: CGFloat, free: Bool) {
            let found = editor.visualLines(origin: origin, limit: left)
            guard let first = found.first else { return }
            left -= found.count
            let text = editor.textView.string
            blocks.append(LayoutBlock(id: id, stamp: layoutTextStamp(text: text), x: Double(first.x), w: Double(width),
                                      starts: found.map { UInt32(clamping: $0.chars.location) }, tops: found.map { Double($0.rect.minY) }, text: text, free: free))
        }
        if documentVisible, let doc = drawing.textBlocks.first(where: { $0.role == .document && !$0.tombstone }) {
            block(doc.id, documentEditor, origin: .zero, width: documentEditor.textWidth, free: false)
        }
        let free = drawing.shownFreeBlocks
        if free.count == freeEditors.count {
            for (b, e) in zip(free, freeEditors) where left > 0 && blocks.count < Int(wireLimits().maxLayoutBlocks) { block(b.id, e.editor, origin: CGPoint(x: e.x, y: e.y), width: e.width, free: true) }
        }
        var placed: [LayoutCard] = []
        for (id, _, x, y, w, h) in cards.identified where placed.count < cardBudget && w > 0 && h > 0 {
            if let id { placed.append(LayoutCard(id: id, x: Double(x), y: Double(y), w: Double(w), h: Double(h))) }
        }
        let whole = drawing.textBlocks.allSatisfy { b in b.tombstone || b.text.isEmpty || blocks.contains { $0.id == b.id } }
        guard !blocks.isEmpty || !placed.isEmpty || whole else { return nil }
        let ids = drawing.strokes.compactMap { $0.sheetId == drawing.sheetId ? $0.markId : nil }
        return PadLayout(scale: Double(AppPreferences.shared.textScale), blocks: blocks, cards: placed, title: whole ? drawing.title : nil,
                         shifts: PadLayout.runs(of: ids, shifts: drawing.shifts(of: Set(ids))))
    }

    /// `opening`: a note was just activated; once its pages are known the view fits the first page's width.
    package func resetViewport() { mover.reset() }
    /// With live ink wired, every draw goes through `wake()`, which takes its own drawable. Without it (no GPU or no live layer)
    /// MTKView draws on demand.
    private var liveDriven: Bool { live != nil && renderer != nil && canvas.layer is CAMetalLayer }
    package func requestRedraw() {
        textPositionsDirty = true
        guard liveDriven else { canvas.setNeedsDisplay(canvas.bounds); return }
        redrawWanted = true
        wake()
    }

    package func attach(_ live: LiveInkCoordinator) {
        self.live = live
        live.viewport = { [weak self] in self?.viewport ?? Viewport() }
        live.onWake = { [weak self] in
            // The work at each wake is named, so a long main-thread pass at pen-down is not just "other".
            // The frame first: the companion and the title can wait for it.
            PenProbe.span("draw") { self?.wake() }
            PenProbe.span("companion activity") { self?.onCompanionActivity?(true); self?.cards.writtenOn() }
            PenProbe.span("sticky title") { self?.sticky.activity() }
        }
        live.onStatus = { [weak self] text in self?.showStatus(text) }
        live.visibleRect = { [weak self] in self?.visibleCanvasRect ?? .zero }
        live.scrollBy = { [weak self] dx, dy in self?.padScroll(dx: dx, dy: dy) }
        live.sidewaysSpan = { [weak self] in self?.mover.sidewaysSpan }
        live.viewSettled = { [weak self] in self?.openingViewSettled ?? false }
        live.showPadFrame = { [weak self] rect in self?.padFrame = rect }
        PenProbe.redraws { [weak self] in self?.requestRedraw() }
        live.pageBottom = { [weak self] in
            guard let self else { return 0 }
            return CGFloat(max(self.model.drawing?.lowestInk ?? 0, self.documentVisible ? Float(self.documentEditor.textView.frame.maxY) : 0))
        }
        live.viewChanged(viewport)
    }

    /// Judges every frame's motion: presentation is picked by it (`arrival-adaptive`; measurements in the README), and the
    /// dry-ink cache is used only while the view is still.
    private var motion = PresentPolicy()
    private var inFlight = false
    private var again = false
    private var lastDrawnEmpty = true
    private var configured = false

    private func configure(_ layer: CAMetalLayer) {
        layer.maximumDrawableCount = 2
        // Starts as plain arrival; present() switches both per frame.
        layer.displaySyncEnabled = false
        layer.presentsWithTransaction = false
        configured = true
    }

    /// New wet frame or redraw request: draw now, at most one frame in flight. `nextDrawable` may wait; taken here, since
    /// prefetching on another queue measured no better.
    private func wake() {
        guard let layer = canvas.layer as? CAMetalLayer, renderer != nil else { return }
        if !configured { configure(layer) }
        guard let live else { return }
        if inFlight { again = true; return }
        let taken = live.engine.take()
        guard taken.frame.version != lastVersion || redrawWanted || !taken.times.isEmpty else { return }
        let waiting = PenProbe.begin()
        guard let drawable = layer.nextDrawable() else { redrawWanted = true; return }
        PenProbe.end("waiting for a drawable", waiting)
        lastVersion = taken.frame.version; redrawWanted = false; inFlight = true
        let wasIdle = lastDrawnEmpty
        lastDrawnEmpty = taken.frame.isEmpty
        present(drawable, wet: taken.frame, times: taken.times, sent: taken.sent, cold: wasIdle && !taken.times.isEmpty) { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self else { return }
                self.inFlight = false
                if self.again { self.again = false; self.wake() }
            } }
        }
    }

    /// A folded answer's drawing is not on the page; it comes back when the answer opens.
    private func hideFolded(_ ids: Set<String>) {
        let back = foldedSketches.subtracting(ids)
        foldedSketches = ids
        guard let drawing = model.drawing, !back.isEmpty || !ids.isSubset(of: drawing.overlay.hiddenSketches) else { return }
        drawing.setOverlay { $0.hiddenSketches = $0.hiddenSketches.subtracting(back).union(ids) }
        companionPage.strokesChanged()
        requestRedraw()
    }
    /// Applies the live anchor offsets for parametric sketches onto the shown drawing immediately (zero debounce lag).
    private func applySketchOffsets() {
        guard let drawing = model.drawing else { return }
        // A sketch on show keeps its last place until a reload drops it: deleting it must not send it to the corner first.
        let next = drawing.overlay.sketchOffsets.filter { drawing.sketches[$0.key] != nil }.merging(sketchOffsets) { _, new in new }
        guard drawing.overlay.sketchOffsets != next else { return }
        drawing.setOverlay { $0.sketchOffsets = next }
        companionPage.strokesChanged()
        inkEdit.drawingChanged()
        requestRedraw()
    }
    /// How far below its anchor point a stored parametric sketch reaches, directly from its cached synthesized bounds.
    private func sketchExtent(_ id: String) -> CGFloat? {
        guard let cached = model.drawing?.sketches[id] else { return nil }
        return CGFloat(cached.bounds.y + cached.bounds.height)
    }
    /// The anchor point and request for a new sketch under the passage ending at UTF-16 `passageEnd`, laid out to stay where the cards will
    /// keep it. Its labels keep off the owner's strokes below the passage.
    package func marksRequest(anchorID: String, seed: UInt32, crop: TaggedCrop) -> SketchRequest {
        let column = (x: documentEditor.columnLeft, width: documentEditor.textWidth)
        // Marks stay on the handwriting, so `anchorY` is not used.
        return SketchRequest(seed: seed, anchorId: anchorID, columnX: Float(column.x), columnWidth: Float(column.width),
                             anchorY: 0, obstacles: crop.obstacles, clusters: crop.clusters)
    }
    package func sketchRequest(anchorID: String, passageEnd: Int, seed: UInt32) -> SketchRequest {
        let at = cards.sketchAnchor(passageEnd: passageEnd)
        let band = CGRect(x: -10_000, y: at.y, width: 20_000, height: 3000)
        let obstacles = (model.drawing?.strokes ?? []).compactMap { s -> SketchRect? in
            guard let drawing = model.drawing else { return nil }
            let o = s.origin
            let r = CGRect(x: CGFloat(o.x + s.mesh.minX), y: CGFloat(o.y + s.mesh.minY), width: CGFloat(s.mesh.maxX - s.mesh.minX), height: CGFloat(s.mesh.maxY - s.mesh.minY))
            guard r.intersects(band) else { return nil }
            return SketchRect(x: Float(r.minX), y: Float(r.minY), width: Float(r.width), height: Float(r.height))
        }
        return SketchRequest(seed: seed, anchorId: anchorID, columnX: Float(at.x), columnWidth: Float(documentEditor.textWidth),
                             anchorY: Float(at.y), obstacles: obstacles, clusters: [])
    }
    /// The companion's pen moved: the wet layer only, the text stays where it is.
    private func redrawInk() {
        guard liveDriven else { canvas.setNeedsDisplay(canvas.bounds); return }
        redrawWanted = true
        wake()
    }

    private func present(_ drawable: CAMetalDrawable, wet: WetFrame?, times: [UInt64], sent: [UInt64] = [], cold: Bool, done: (@Sendable () -> Void)? = nil) {
        guard let renderer else { return }
        if !configured, let layer = canvas.layer as? CAMetalLayer { configure(layer) }
        let frameViewport = viewport
        let wet = sketchPen.overlay(PenProbe.overlay(wet, note: model.shownNote, device: device))
        let adaptive = motion.transaction(viewport: frameViewport, size: canvas.bounds.size,
                                          animating: mover.animating || canvas.inLiveResize, ink: !times.isEmpty)
        // The hitch hunt's switch (false in the shipped app): plain arrival, never the window's transaction.
        let transaction = adaptive && !PenProbe.arrivalOnly
        if let layer = canvas.layer as? CAMetalLayer, layer.presentsWithTransaction != transaction {
            layer.presentsWithTransaction = transaction; layer.displaySyncEnabled = transaction
        }
        // Present the drawable and move the AppKit overlays in one CA commit.
        // In particular, never show new text coordinates over an older ink frame.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let dark = canvas.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let engine = live?.engine
        let failed: @Sendable (String?) -> Void = { [weak self] message in
            done?()
            guard let message else { return }
            DispatchQueue.main.async { [weak self] in
                self?.onError?(NSError(domain: "SyncrMetal", code: 1, userInfo: [NSLocalizedDescriptionKey: message]))
            }
        }
        var stage: (@Sendable (String, UInt64) -> Void)?
        if !times.isEmpty, let engine { stage = engine.stageSink(times, cold: cold, sent: sent) }
        let recorded = PenProbe.frame(transaction: transaction, cacheBuilds: renderer.dryCacheBuilds, stage: &stage)
        #if SYNCR_DEBUG_CONTROL
        debugDriver?.frameStage(&stage)
        #endif
        do {
            try renderer.render(model.drawing, wet: wet, viewport: frameViewport, dark: dark, target: drawable.texture,
                                presenting: drawable, completion: failed, stage: stage,
                                afterScheduled: transaction, cacheDry: !motion.inMotion)
            recorded.rendered(cacheBuilds: renderer.dryCacheBuilds)
            let moved = frameViewport != displayedViewport
            displayedViewport = frameViewport
            if moved || textPositionsDirty { positionText() }
            #if SYNCR_DEBUG_CONTROL
            debugDriver?.framePresented(ink: frameViewport, transaction: transaction)
            #endif
        } catch { done?(); onError?(error) }
    }

    // MARK: Moving the view (`NoteViewportController`)

    private func scroll(x: Float, y: Float) { mover.scroll(x: x, y: y) }

    @objc private func magnifyNote(_ gesture: NSMagnificationGestureRecognizer) {
        switch gesture.state {
        case .began:
            guard isCanvas || !canvas.isHidden else { return }
            mover.pinchBegan(at: gesture.location(in: canvas))
        case .changed: mover.pinchChanged(magnification: gesture.magnification)
        case .ended, .cancelled, .failed: mover.pinchEnded()
        default: if isCanvas { mover.pinchEnded() }
        }
    }
    @objc package func zoomIn() { mover.zoomIn() }
    @objc package func zoomOut() { mover.zoomOut() }
    /// Fit to window: a Note goes back to its first view (zoom 1); a Canvas fits all its content.
    @objc package func fit() { mover.fit() }

    package func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if canvasSession.active { canvasSession.viewSize = canvas.bounds.size; mover.apply(canvasSession.camera) }
        requestRedraw()
    }
    package func draw(in view: MTKView) {
        guard !liveDriven else { requestRedraw(); return }  // `wake()` takes the drawables
        guard let drawable = view.currentDrawable else { return }
        let taken = live?.engine.take()
        present(drawable, wet: taken?.frame, times: taken?.times ?? [], sent: taken?.sent ?? [], cold: false)
    }
}

#if SYNCR_DEBUG_CONTROL
extension NoteDetailView: NoteViewDebugHost {
    package var shownDrawing: Drawing? { model.drawing }
    package var wetFrame: WetFrame? { live?.engine.currentFrame }
    package var textLayerSize: CGSize { textLayer.bounds.size }
    package var documentShown: Bool { documentVisible }
    package var freeTextEditors: [(x: CGFloat, y: CGFloat, width: CGFloat, editor: DocumentEditor)] { freeEditors }
    package func scrollGesture(x: Float, y: Float) { canvas.scrollIsMomentum = false; scroll(x: x, y: y) }
    package func openInkStylePanel() { inkOverlay.debugOpenStyle() }
}
#endif

extension NoteDetailView: NoteViewportHost {
    package var viewSize: CGSize { canvas.bounds.size }
    package var drawableSize: CGSize { canvas.drawableSize }
    package var documentColumn: NoteDocumentColumn? {
        documentVisible ? NoteDocumentColumn(left: documentEditor.columnLeft, right: documentEditor.columnRight, textBottom: documentEditor.textView.frame.maxY) : nil
    }
    package var documentPointsPerUnit: CGFloat? { AppPreferences.shared.values.readableLineLength ? nil : DocumentLayout.normalPointsPerUnit }
    package var lowestInk: Float { model.drawing?.lowestInk ?? 0 }
    package var inkAcross: ClosedRange<Float>? { model.drawing?.inkAcross }
    package var cardsAcross: ClosedRange<Float>? { cards.marginReach }
    package var hasWindow: Bool { window != nil }
    package var scrollIsMomentum: Bool { canvas.scrollIsMomentum }
    package var shownNote: String? { model.shownNote }
    package func viewportChanged() {
        live?.viewChanged(viewport)
        if renderer == nil { displayedViewport = viewport; positionText() }
        stickyScrolled()
    }
}

extension NoteDetailView: PenHost {
    package var penBusy: Bool { live.map { Dither.busy($0.engine) } ?? false }
}

/// Gives a view a frame and bounds, touching only what differs.
@MainActor func placeView(_ view: NSView, frame: CGRect, bounds: CGRect) {
    if view.frame.size != frame.size { view.setFrameSize(frame.size) }
    if view.frame.origin != frame.origin { view.setFrameOrigin(frame.origin) }
    if view.bounds != bounds { view.bounds = bounds }
}

/// The pen frame's outline: where the phone's pad writes. Never takes a click.
private final class PadFrameOutline: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.borderWidth = 1.5
        layer?.cornerRadius = 6
    }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.borderColor = Paper.accent.withAlphaComponent(0.7).cgColor }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class CanvasTextLayer: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

private final class CanvasView: MTKView {
    var onScroll: ((Float, Float) -> Void)?
    /// The event being delivered is the trackpad's coasting after the fingers left.
    var scrollIsMomentum = false
    var onDoubleClick: ((CGPoint) -> Void)?
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            let p = convert(event.locationInWindow, from: nil)
            onDoubleClick?(CGPoint(x: p.x, y: bounds.height - p.y))
        }
    }
    override func scrollWheel(with event: NSEvent) {
        let (x, y) = AppPreferences.shared.canvasScroll(event)
        scrollIsMomentum = !event.momentumPhase.isEmpty
        onScroll?(x, y)
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        setNeedsDisplay(bounds)
    }
}

extension NoteDetailView: CommandNoteView {}
