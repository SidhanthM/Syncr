import AppKit
import MetalKit
import SyncrCore

/// The note workspace: tab bar, the companion's two rows, and the full-width Metal canvas.
/// Pan and zoom are gestures; Fit and zoom are commands.
@MainActor package final class NoteDetailView: NSView, MTKViewDelegate, CAMetalDisplayLinkDelegate {
    let tabBar = TabBarView()
    private let model: LibraryModel
    private let canvas: CanvasView
    package let renderer: MeshRenderer?
    package let device: MTLDevice?
    // Input may advance while a Metal frame is in flight. AppKit must stay at the
    // viewport of the presented frame, not run ahead of the ink on each event.
    private var displayedViewport = Viewport()
    /// Something other than the viewport may have moved the text or the cards since they were last placed: every redraw but a
    /// pen frame's, and an editor that laid its text out again. A frame at the same viewport places nothing unless this is set.
    private var textPositionsDirty = true
    /// Checks only: how many times the text was placed, and how many sticky-title timers were made.
    package private(set) var textPositionings = 0, stickyTimersMade = 0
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
    // The sticky title (look-and-ink v1 §4.2): shows once the page's own title has scrolled off, steps aside for typing
    // and pad ink, and returns on mouse movement or a quiet moment.
    private let stickyTitle = StickyTitleView()
    private var sticky = StickyTitleState() { didSet { stickyTitle.setShown(sticky.visible) } }
    private var stickyTimer: Timer?
    private var stickyTracking: NSTrackingArea?
    /// Where the paper is: the pages of a Note, or nothing for a Canvas.
    package var geometry: NoteGeometry { model.drawing?.geometry ?? .legacy }
    /// The thumbnail sidebar and the renderer that draws its pictures (apart from the window's, so neither rebuilds the other's targets).
    private let strip = PageStrip()
    /// The phone's tool bar, shown on the leading edge while a pad with `tools` is on (tablet-tools-v1 B).
    let padBar = PadToolBarView()
    private var stripShown = false
    private var stripToEdge: NSLayoutConstraint!, stripToStrip: NSLayoutConstraint!
    private var thumbRenderer: MeshRenderer?
    private var stripTimer: Timer?
    /// Add a page after the last one (the pull past the end), and the thumbnail sidebar's actions.
    package var onAddPageAtEnd: (() -> Void)? {
        get { mover.onAddPageAtEnd }
        set { mover.onAddPageAtEnd = newValue }
    }
    var onPageAction: ((PageStripAction, [String]) -> Void)?
    var onMovePages: (([String], String?) -> Void)?
    /// The page most in view, as the strip and the page commands see it.
    package var currentSheet: String? { mover.currentSheet }
    /// A Canvas's camera and panels; idle while a Note is open. The camera is in note units and double precision, and
    /// `viewport` is made from it, so everything that already speaks `Viewport` (ink, text, the pad) follows it.
    private let canvasSession = CanvasSession()
    private var isCanvas: Bool { geometry.isCanvas }
    package var showsCanvas: Bool { isCanvas }
    private var canvasHeads: String?
    /// A Canvas's saved views were changed in the panel: the window writes them to the note.
    var onCanvasWaypoints: (([Waypoint]) -> Void)?
    let documentEditor = DocumentEditor()
    let companionStrip = CompanionStrip()
    /// The companion's cards beside and between the text (`CompanionCardLayer`).
    private let cards: CompanionCardLayer
    /// The ask thread whose answer is being written: its stored card waits until the pass ends.
    package var streamingAsk: String? {
        get { cards.streamingAsk }
        set { cards.streamingAsk = newValue }
    }
    var onStreamingAskChanged: (() -> Void)? {
        get { cards.onStreamingAskChanged }
        set { cards.onStreamingAskChanged = newValue }
    }
    var onCompanionActivity: ((Bool) -> Void)?
    /// The text lines or the cards may have moved: the link sends the pad a new `layout` (native pad v1 N.3), coalesced there.
    package var onTextLayoutChanged: (() -> Void)?
    private let textLayer = CanvasTextLayer()
    /// Erasing, selecting, moving and restyling ink, from the pad's pen and the mouse (tablet-tools-v1 E), and what it draws over the note.
    let inkEdit: InkEditSession
    private let inkOverlay: InkSelectionOverlay
    /// The pad's pen frame (Local mode), in canvas units; nil hides the outline.
    private var padFrame: CGRect? { didSet { if padFrame != oldValue { positionPadFrame() } } }
    private let padOutline = PadFrameOutline()
    private var documentVisible = false
    private var freeEditors: [(x: CGFloat, y: CGFloat, width: CGFloat, editor: DocumentEditor)] = []
    var onFreeText: ((CGFloat, CGFloat) -> Void)?
    var onFreeMove: ((Int, CGFloat, CGFloat) -> Void)?
    var onFreeEnd: ((Int) -> Void)?
    private weak var live: LiveInkCoordinator?
    /// Live-ink status for the window's status bar.
    var onLiveStatus: ((String?) -> Void)?
    /// Runs only while live ink is on screen: on the main run loop, one callback per display refresh.
    private var link: CAMetalDisplayLink?
    private var lastVersion: UInt64 = .max
    private var linkDirty = true
    private var linkCallbacks = 0
    private let empty = NSTextField(labelWithString: "")
    private let emptyArt = EmptyArtView(EmptyArtData.notebook)
    private var emptyPlayed = false
    private let pairingCard = ThemedView()
    private let pairingCaption = NSTextField(wrappingLabelWithString: "")
    private let pairingDigits = NSTextField(labelWithString: "")
    var onError: ((Error) -> Void)?

    package init(model: LibraryModel) {
        self.model = model
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        renderer = device.flatMap { try? MeshRenderer(device: $0) }
        canvas = CanvasView(frame: .zero, device: device)
        mover = NoteViewportController(canvasSession: canvasSession)
        cards = CompanionCardLayer(editor: documentEditor)
        inkEdit = InkEditSession(model: model)
        inkOverlay = InkSelectionOverlay(session: inkEdit)
        super.init(frame: .zero)
        mover.host = self
        canvas.colorPixelFormat = .bgra8Unorm
        // Nothing reads or blits from the drawable: each frame resolves into it, and thumbnails, the pixel checks and the debug
        // ink count draw into textures of their own.
        canvas.framebufferOnly = true
        canvas.isPaused = true
        canvas.enableSetNeedsDisplay = true
        canvas.delegate = self
        canvas.onScroll = { [weak self] x, y in self?.scroll(x: x, y: y) }
        canvas.onScrollEnded = { [weak self] in self?.scrollEnded() }
        let pinch = NSMagnificationGestureRecognizer(target: self, action: #selector(magnifyNote(_:)))
        addGestureRecognizer(pinch)
        documentEditor.onScroll = canvas.onScroll
        documentEditor.onWidthPreview = { [weak self] in self?.positionText() }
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
        cards.onItemsChanged = { [weak self] in self?.refreshCanvasItems() }
        padOutline.isHidden = true
        textLayer.addSubview(padOutline)
        documentEditor.onActivity = { [weak self] in self?.onCompanionActivity?(false); self?.stickyActivity() }
        documentEditor.isHidden = true

        empty.font = .systemFont(ofSize: 14)
        empty.textColor = Theme.muted
        wantsLayer = true
        empty.alignment = .center
        empty.stringValue = "No note open\n⌘N new note   ⌘O open note   ⌘P commands"
        empty.maximumNumberOfLines = 3
        pairingCard.fill = Theme.panel
        pairingCard.radius = 12
        pairingCard.wantsLayer = true
        pairingCard.shadow = NSShadow()
        pairingCard.layer?.shadowOpacity = 0.25
        pairingCard.layer?.shadowRadius = 12
        pairingCard.layer?.shadowOffset = CGSize(width: 0, height: -3)
        pairingCard.isHidden = true
        pairingCaption.font = .systemFont(ofSize: 13)
        pairingCaption.textColor = Theme.muted
        pairingCaption.alignment = .center
        pairingDigits.font = .monospacedDigitSystemFont(ofSize: 54, weight: .semibold)
        pairingDigits.textColor = Theme.ink
        pairingDigits.alignment = .center
        let cardStack = NSStackView(views: [pairingDigits, pairingCaption])
        cardStack.orientation = .vertical
        cardStack.spacing = 6
        cardStack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        pairingCard.addSubview(cardStack)
        NSLayoutConstraint.activate([
            cardStack.leadingAnchor.constraint(equalTo: pairingCard.leadingAnchor), cardStack.trailingAnchor.constraint(equalTo: pairingCard.trailingAnchor),
            cardStack.topAnchor.constraint(equalTo: pairingCard.topAnchor), cardStack.bottomAnchor.constraint(equalTo: pairingCard.bottomAnchor)
        ])
        stripToEdge = canvas.leadingAnchor.constraint(equalTo: leadingAnchor)
        stripToStrip = canvas.leadingAnchor.constraint(equalTo: strip.trailingAnchor)
        strip.isHidden = true
        strip.onSelect = { [weak self] in self?.goToPage($0) }
        strip.onMenu = { [weak self] in self?.onPageAction?($0, $1) }
        strip.onMove = { [weak self] in self?.onMovePages?($0, $1) }
        strip.picture = { [weak self] id, size in self?.thumbnail(sheet: id, pixels: size) }
        canvasSession.onCamera = { [weak self] camera in self?.mover.apply(camera) }
        canvasSession.onWaypoints = { [weak self] in self?.onCanvasWaypoints?($0) }
        canvasSession.loadViews = { [weak model] in model?.readState(CanvasLastViews.file) }
        canvasSession.saveViews = { [weak model] in model?.writeState(CanvasLastViews.file, $0) }
        canvasSession.controls.isHidden = true; canvasSession.minimap.isHidden = true
        for view in [tabBar, companionStrip, strip, canvas, textLayer, inkOverlay, canvasSession.controls, canvasSession.minimap, padBar, stickyTitle, emptyArt, empty, pairingCard] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            strip.topAnchor.constraint(equalTo: companionStrip.bottomAnchor), strip.leadingAnchor.constraint(equalTo: leadingAnchor), strip.bottomAnchor.constraint(equalTo: bottomAnchor),
            tabBar.topAnchor.constraint(equalTo: topAnchor), tabBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: trailingAnchor), tabBar.heightAnchor.constraint(equalToConstant: 32),
            companionStrip.topAnchor.constraint(equalTo: tabBar.bottomAnchor), companionStrip.leadingAnchor.constraint(equalTo: leadingAnchor),
            companionStrip.trailingAnchor.constraint(equalTo: trailingAnchor), companionStrip.height,
            canvas.topAnchor.constraint(equalTo: companionStrip.bottomAnchor), stripToEdge,
            canvas.trailingAnchor.constraint(equalTo: trailingAnchor), canvas.bottomAnchor.constraint(equalTo: bottomAnchor),
            textLayer.topAnchor.constraint(equalTo: canvas.topAnchor), textLayer.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            textLayer.trailingAnchor.constraint(equalTo: canvas.trailingAnchor), textLayer.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            inkOverlay.topAnchor.constraint(equalTo: canvas.topAnchor), inkOverlay.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            inkOverlay.trailingAnchor.constraint(equalTo: canvas.trailingAnchor), inkOverlay.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            padBar.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 14),
            padBar.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),
            canvasSession.controls.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 14),
            canvasSession.controls.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -14),
            canvasSession.minimap.trailingAnchor.constraint(equalTo: canvas.trailingAnchor, constant: -CanvasMinimapMap.margin),
            canvasSession.minimap.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -CanvasMinimapMap.margin),
            canvasSession.minimap.widthAnchor.constraint(equalToConstant: CanvasMinimapMap.size.width),
            canvasSession.minimap.heightAnchor.constraint(equalToConstant: CanvasMinimapMap.size.height),
            stickyTitle.topAnchor.constraint(equalTo: canvas.topAnchor), stickyTitle.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            stickyTitle.trailingAnchor.constraint(equalTo: canvas.trailingAnchor), stickyTitle.heightAnchor.constraint(equalToConstant: StickyTitleView.height),
            empty.centerXAnchor.constraint(equalTo: canvas.centerXAnchor), empty.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 40),
            emptyArt.centerXAnchor.constraint(equalTo: canvas.centerXAnchor), emptyArt.bottomAnchor.constraint(equalTo: empty.topAnchor, constant: -14),
            emptyArt.widthAnchor.constraint(equalToConstant: EmptyArtData.size.width), emptyArt.heightAnchor.constraint(equalToConstant: EmptyArtData.size.height),
            pairingCard.centerXAnchor.constraint(equalTo: canvas.centerXAnchor), pairingCard.topAnchor.constraint(equalTo: tabBar.bottomAnchor, constant: 56),
            pairingCard.widthAnchor.constraint(equalToConstant: 340)
        ])
        wireInkEdit()
        show(title: nil, readOnly: false)
    }
    package required init?(coder: NSCoder) { fatalError("not used") }
    package override var wantsUpdateLayer: Bool { true }
    package override func updateLayer() { layer?.backgroundColor = Theme.page.cgColor }

    /// nil title = nothing open (empty state, canvas hidden).
    func show(title: String?, readOnly: Bool) {
        let wasEmpty = !empty.isHidden
        empty.isHidden = title != nil
        emptyArt.isHidden = title != nil
        if title == nil && !wasEmpty { emptyArt.play(); emptyPlayed = true }
        canvas.isHidden = title == nil
        requestRedraw()
    }

    /// The four digits a phone must type to pair, or nil to hide them.
    func showPairing(_ info: (phone: String, code: String)?) {
        pairingCard.isHidden = info == nil
        guard let info else { return }
        pairingDigits.stringValue = info.code
        pairingCaption.stringValue = "“\(info.phone)” wants to pair.\nType this code on the phone within 2 minutes."
    }

    package func noteChanged() {
        inkEdit.drawingChanged()
        syncCanvas()
        updateLegacyHeight()
        if let drawing = model.drawing { mover.pagesKnown(drawing.geometry) }
        live?.sheetsChanged(first: model.drawing?.sheetId, geometry: model.drawing?.geometry ?? .legacy)
        if stripShown && !model.loading { scheduleStrip() }
        mover.notePage()
        requestRedraw()
    }

    /// The old page is as tall as its content really is, which only the editor can measure.
    private func updateLegacyHeight() {
        guard let drawing = model.drawing, drawing.geometry.hasLegacyPage else { return }
        let before = drawing.geometry
        drawing.setLegacyHeight(CGFloat(max(drawing.lowestInk, documentVisible ? Float(documentEditor.textView.frame.maxY) : 0)))
        if drawing.geometry != before { requestRedraw() }
    }
    // MARK: Canvas

    /// Opens, feeds or closes the canvas session to match the note on show.
    private func syncCanvas() {
        guard let drawing = model.drawing, drawing.geometry.isCanvas, let id = model.shownNote, let state = drawing.canvas else {
            if canvasSession.active { canvasSession.close(); canvasHeads = nil; strokeRects = nil; viewport = Viewport(); requestRedraw() }
            return
        }
        canvasSession.viewSize = canvas.bounds.size
        if canvasSession.noteId != id { canvasSession.open(note: id); canvasHeads = nil; strokeRects = nil }
        // Our own edits come back as new heads; while the panel is open its values are the truth.
        if canvasHeads != state.waypointsHead.operationId, !canvasSession.panelOpen { canvasSession.waypoints = state.waypoints }
        canvasHeads = state.waypointsHead.operationId
        refreshCanvasItems()
        if !model.loading { canvasSession.applyOpeningView(contentLoaded: true) }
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
        companionStrip.updateHotkeys(store)
    }

    /// Reading view for the open note: the text editors stop taking changes, the rest of the page is unchanged.
    private(set) var reading = false
    func setReading(_ on: Bool) {
        reading = on
        documentEditor.reading = on
        freeEditors.forEach { $0.editor.reading = on }
    }
    package func showDocument(_ document: (any TextDocument)?, title: String, width: CGFloat = 1600, opening: Bool = false) {
        documentVisible = document != nil
        documentEditor.isHidden = document == nil
        if document == nil {
            cards.forgetNote()
            mover.documentClosed()
        }
        if let document { documentEditor.show(document: document, title: title, width: width) }
        if opening && document != nil { documentView() } else { mover.recentre() }
        positionText()
        stickyScrolled()
    }
    func showFree(_ blocks: [(CGFloat, CGFloat, CGFloat, any TextDocument)]) {
        let previous = freeEditors
        freeEditors = blocks.enumerated().map { index, block in
            let editor = previous.first { $0.editor.represents(block.3) }?.editor ?? DocumentEditor()
            editor.isFree = true
            editor.onLayout = { [weak self] in self?.textLaidOut() }
            editor.reading = reading
            editor.show(document: block.3, title: "⋮⋮", width: block.2)
            editor.title.isEditable = false
            editor.onScroll = canvas.onScroll
            editor.onFind = documentEditor.onFind; editor.slashCommands = documentEditor.slashCommands; editor.onAsk = documentEditor.onAsk
            editor.onLink = documentEditor.onLink; editor.resolve = documentEditor.resolve; editor.complete = documentEditor.complete
            editor.onMove = { [weak self] dx, dy in self?.onFreeMove?(index, block.0 + dx, block.1 + dy) }
            editor.onEndEditing = { [weak self] in self?.onFreeEnd?(index) }
            if editor.superview == nil { textLayer.addSubview(editor) }
            return (block.0, block.1, block.2, editor)
        }
        for old in previous where !freeEditors.contains(where: { $0.editor === old.editor }) { old.editor.flush(); old.editor.removeFromSuperview() }
        positionText()
        refreshCanvasItems()
        if let last = freeEditors.last, !previous.contains(where: { $0.editor === last.editor }), blocks.last?.3.writable == true, blocks.last?.3.text.isEmpty == true {
            window?.makeFirstResponder(last.editor.textView)
        }
    }
    func refreshTextPreview() {
        documentEditor.refreshPreview(); freeEditors.forEach { $0.editor.refreshPreview() }
        // A border was let go or reset: the column glides back to the middle.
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
    private func ensureTextVisible(_ offset: Int) {
        let view = documentEditor.textView
        guard offset < view.string.utf16.count, let manager = view.layoutManager else { return }
        let glyph = manager.glyphIndexForCharacter(at: offset)
        let rect = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).offsetBy(dx: 100, dy: 260)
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
        stickyTitle.set(title: documentEditor.title.stringValue)
        if sticky.titleOnScreen == gone { sticky.masthead(onScreen: !gone) }
    }
    private func stickyActivity() {
        sticky.activity(at: CACurrentMediaTime())
        scheduleStickyReturn()
    }
    /// A waiting timer is left alone: activity only moves the return later, so it fires early at worst and waits again for what is
    /// left. This runs at every pen frame.
    private func scheduleStickyReturn() {
        guard stickyTimer == nil, let wait = sticky.wake(at: CACurrentMediaTime()) else { return }
        let timer = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stickyTimer = nil
                self.sticky.tick(at: CACurrentMediaTime()); self.scheduleStickyReturn()
            }
        }
        RunLoop.main.add(timer, forMode: .common); stickyTimer = timer; stickyTimersMade += 1
    }
    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow(); window?.acceptsMouseMovedEvents = true
        if !emptyPlayed, !empty.isHidden { emptyPlayed = true; emptyArt.play() }
    }
    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = stickyTracking { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area); stickyTracking = area
    }
    package override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard sticky.hidden else { return }
        sticky.mouseMoved(at: CACurrentMediaTime()); scheduleStickyReturn()
    }
    package override func layout() { super.layout(); mover.recentre(); positionText(); live?.viewChanged(viewport) }
    private func textLaidOut() {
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
        if cards.takeMoved() { onTextLayoutChanged?() }
    }

    // MARK: Ink editing (tablet-tools-v1 E)

    private func wireInkEdit() {
        inkEdit.noteId = { [weak self] in self?.model.shownNote }
        inkEdit.readOnly = { [weak self] in
            guard let self, let id = self.model.shownNote, self.model.drawing != nil else { return true }
            return self.reading || !self.model.isWritable(id)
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
            self?.onLiveStatus?(text)
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { MainActor.assumeIsolated { self?.onLiveStatus?(nil) } }
        }
    }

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
        guard !reading, let window else { return }
        NSApp.activate(ignoringOtherApps: true)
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

    /// The pad's `path`, in canvas units already or mapped by the engine.
    func padPath(_ path: PadPath) { inkEdit.pad(path) }

    // MARK: The phone's pad (rework-v1 §V)

    /// What the view shows, in canvas units.
    package var visibleCanvasRect: CGRect { mover.visibleCanvasRect }

    /// The pad's pen frame reached the edge of the view: the view follows it, by canvas units.
    package func padScroll(dx: CGFloat, dy: CGFloat) { mover.padScroll(dx: dx, dy: dy) }

    /// Read on the pad: the phone pinched; the view's zoom is multiplied about its middle.
    package func padZoom(_ factor: CGFloat) { mover.padZoom(factor) }

    private func positionPadFrame() {
        let viewport = displayedViewport
        guard let rect = padFrame, textLayer.bounds.width > 0 else { padOutline.isHidden = true; return }
        let scale = textLayer.bounds.width / CGFloat(viewport.visibleSize(textLayer.bounds.size).x)
        padOutline.frame = CGRect(x: (rect.minX - CGFloat(viewport.left)) * scale, y: (rect.minY - CGFloat(viewport.top)) * scale,
                                  width: rect.width * scale, height: rect.height * scale).insetBy(dx: -1, dy: -1)
        padOutline.isHidden = false
    }

    // MARK: The companion's cards (`CompanionCardLayer`)

    package func showCompanion(items: [CompanionItemView], colour: NSColor, controller: any CompanionCardActions, drawings: Bool = false, images: [ImageMarkView] = [], warnings: [String: String] = [:]) {
        cards.show(items: items, colour: colour, controller: controller, drawings: drawings, images: images, warnings: warnings)
    }
    /// The answer being written, under the passage it answers, with the named step. `passageEnd` is a UTF-16 offset in
    /// the text; nil clears it.
    package func showStreamAnswer(passageEnd: Int?, text: String, step: String?, thread: String? = nil, keep: Bool = false) {
        cards.showStreamAnswer(passageEnd: passageEnd, text: text, step: step, thread: thread, keep: keep)
    }
    package func showStreamText(_ text: String?) { cards.showStreamText(text) }
    package func showStreamPlaceholder(_ on: Bool) { cards.showStreamPlaceholder(on) }
    func showStreamPicture(_ picture: MacPicture?, step: Int? = nil, animate: Bool = true) { cards.showStreamPicture(picture, step: step, animate: animate) }
    /// `keepAnswer`: the pass ended with an answer to store, so its words stay up until the stored reply arrives.
    package func clearStream(keepAnswer: Bool = false) { cards.clearStream(keepAnswer: keepAnswer) }

    /// What the pad needs to place the phone's text where this view has it (native pad v1 N.3): per text block (the document's, then each free
    /// one shown) the UTF-16 start and the fragment top of every visual line, where the first glyph sits and the column's width, with a stamp
    /// of the text laid out; and every companion card's rectangle by item ID. Lines beyond `lines` in all, and cards beyond `cards`, are left
    /// out (the phone lays those out itself). Nil with no note text on screen.
    package func padLayout(lines budget: Int, cards cardBudget: Int) -> (scale: Double, blocks: [LayoutBlock], cards: [LayoutCard])? {
        guard let drawing = model.drawing else { return nil }
        var blocks: [LayoutBlock] = []
        var left = budget
        func block(_ id: String, _ editor: DocumentEditor, origin: CGPoint, width: CGFloat) {
            let found = editor.visualLines(origin: origin, limit: left)
            guard let first = found.first else { return }
            left -= found.count
            blocks.append(LayoutBlock(id: id, stamp: layoutTextStamp(text: editor.textView.string), x: Double(first.x), w: Double(width),
                                      starts: found.map { UInt32(clamping: $0.chars.location) }, tops: found.map { Double($0.rect.minY) }))
        }
        if documentVisible, let doc = drawing.textBlocks.first(where: { $0.role == .document && !$0.tombstone }) {
            block(doc.id, documentEditor, origin: .zero, width: documentEditor.textWidth)
        }
        let free = drawing.shownFreeBlocks
        if free.count == freeEditors.count {
            for (b, e) in zip(free, freeEditors) where left > 0 && blocks.count < Int(wireLimits().maxLayoutBlocks) { block(b.id, e.editor, origin: CGPoint(x: e.x, y: e.y), width: e.width) }
        }
        var placed: [LayoutCard] = []
        for (id, view, x, y, w, h) in cards.identified where placed.count < cardBudget && !(view is DrawingCard) && w > 0 && h > 0 {
            if let id { placed.append(LayoutCard(id: id, x: Double(x), y: Double(y), w: Double(w), h: Double(h))) }
        }
        guard !blocks.isEmpty || !placed.isEmpty else { return nil }
        return (Double(AppPreferences.shared.textScale), blocks, placed)
    }

    /// `opening`: a note was just activated; once its pages are known the view fits the first page's width.
    package func resetViewport(opening: Bool = false) { mover.reset(opening: opening) }
    /// With live ink wired, every draw goes through the display link: a layer driven by a
    /// CAMetalDisplayLink must not have `nextDrawable` called by anyone else (MTKView would trap). The
    /// link is unpaused for a redraw and pauses itself again when nothing is live, so an idle view
    /// does not redraw. Without it (no GPU or no live layer) MTKView draws on demand as before.
    private var linkDriven: Bool { live != nil && renderer != nil && canvas.layer is CAMetalLayer }
    package func requestRedraw() {
        textPositionsDirty = true
        guard linkDriven else { canvas.setNeedsDisplay(canvas.bounds); return }
        linkDirty = true
        wake()
    }

    package func attach(_ live: LiveInkCoordinator) {
        self.live = live
        live.viewport = { [weak self] in self?.viewport ?? Viewport() }
        live.onWake = { [weak self] in
            // The work at each wake is named, so a long main-thread pass at pen-down is not just "other".
            // The frame first: the companion and the title can wait for it.
            PenProbe.span("draw") { self?.wake() }
            PenProbe.span("companion activity") { self?.onCompanionActivity?(true) }
            PenProbe.span("sticky title") { self?.stickyActivity() }
        }
        live.onStatus = { [weak self] text in self?.onLiveStatus?(text) }
        live.visibleRect = { [weak self] in self?.visibleCanvasRect ?? .zero }
        live.scrollBy = { [weak self] dx, dy in self?.padScroll(dx: dx, dy: dy) }
        live.zoomBy = { [weak self] factor in self?.padZoom(factor) }
        live.showPadFrame = { [weak self] rect in self?.padFrame = rect }
        PenProbe.redraws { [weak self] in self?.requestRedraw() }
        live.pageBottom = { [weak self] in
            guard let self else { return 0 }
            return CGFloat(max(self.model.drawing?.lowestInk ?? 0, self.documentVisible ? Float(self.documentEditor.textView.frame.maxY) : 0))
        }
        live.viewChanged(viewport)
        inkEdit.viewForRev = { [weak live, weak self] rev in rev.flatMap { live?.engine.recordedView(rev: $0) } ?? self?.viewport ?? Viewport() }
    }

    /// Presentation modes, selected with `SYNCR_MAC_PRESENT_MODE` (see README for the measurements).
    /// `SYNCR_MAC_DRAWABLES` (2 or 3) and `SYNCR_MAC_FRAME_LATENCY` (link only) tune them.
    private let mode = PresentMode.current
    private var presentPolicy = PresentPolicy()
    /// Same rule as `presentPolicy`, kept for every mode: the dry-ink cache is used only on frames where the view is still.
    private var motionPolicy = PresentPolicy()
    private var inFlight = false
    private var again = false
    private var cold = false
    private var lastDrawnEmpty = true

    private func configure(_ layer: CAMetalLayer) {
        let env = ProcessInfo.processInfo.environment
        layer.maximumDrawableCount = Int(env["SYNCR_MAC_DRAWABLES"] ?? "") .map { min(3, max(2, $0)) } ?? 2
        // Adaptive starts as `arrival`; present() switches both per frame.
        layer.displaySyncEnabled = mode != .arrival && mode != .arrivalAdaptive
        layer.presentsWithTransaction = mode == .arrivalTransaction
        if env["SYNCR_MAC_OPAQUE"] == "1" { layer.isOpaque = true }
    }

    /// New wet frame or redraw request. Link mode: unpause the display link, which draws on its next
    /// refresh. Arrival modes: draw now, with at most one frame in flight.
    private func wake() {
        guard let layer = canvas.layer as? CAMetalLayer, renderer != nil else { return }
        if !configured { configure(layer); configured = true }
        if mode == .link { wakeLink(layer) } else { arrive(layer) }
    }
    private var configured = false

    private func wakeLink(_ layer: CAMetalLayer) {
        if link == nil {
            let new = CAMetalDisplayLink(metalLayer: layer)
            new.delegate = self
            new.preferredFrameLatency = Float(ProcessInfo.processInfo.environment["SYNCR_MAC_FRAME_LATENCY"] ?? "") ?? 1
            new.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            new.add(to: .main, forMode: .common)
            link = new
        }
        if link?.isPaused != false { cold = true }
        link?.isPaused = false
    }

    /// `nextDrawable` may wait for the compositor to release one. Prefetching it on another queue was
    /// tried and measured no better (the frame then waits for the drawable instead), so it is taken here.
    private func arrive(_ layer: CAMetalLayer) {
        guard let live else { return }
        if inFlight { again = true; return }
        let taken = live.engine.take()
        guard taken.frame.version != lastVersion || linkDirty || !taken.times.isEmpty else { return }
        let waiting = PenProbe.begin()
        guard let drawable = layer.nextDrawable() else { linkDirty = true; return }
        PenProbe.end("waiting for a drawable", waiting)
        lastVersion = taken.frame.version; linkDirty = false; inFlight = true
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

    package nonisolated func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        nonisolated(unsafe) let drawable = update.drawable  // delivered on the main run loop
        MainActor.assumeIsolated { linkFired(drawable) }
    }

    private func linkFired(_ drawable: CAMetalDrawable) {
        guard let live else { link?.isPaused = true; return }
        let taken = live.engine.take()
        if taken.frame.version != lastVersion || linkDirty || !taken.times.isEmpty {
            lastVersion = taken.frame.version; linkDirty = false
            present(drawable, wet: taken.frame, times: taken.times, sent: taken.sent, cold: cold && !taken.times.isEmpty)
            cold = false
        }
        linkCallbacks += 1
        if live.debug && linkCallbacks % 30 == 0 { live.statusChanged() }
        // Nothing live any more (that last draw showed the committed ink): back to on-demand drawing.
        if taken.frame.isEmpty { link?.isPaused = true }
    }

    private func present(_ drawable: CAMetalDrawable, wet: WetFrame?, times: [UInt64], sent: [UInt64] = [], cold: Bool, done: (@Sendable () -> Void)? = nil) {
        guard let renderer else { return }
        if !configured, let layer = canvas.layer as? CAMetalLayer { configure(layer); configured = true }
        let frameViewport = viewport
        var transaction = mode == .arrivalTransaction
        // The hitch hunt's switch (false in the shipped app): plain arrival, never the window's transaction.
        let arrivalOnly = PenProbe.arrivalOnly
        if arrivalOnly, let layer = canvas.layer as? CAMetalLayer, layer.presentsWithTransaction {
            layer.presentsWithTransaction = false; layer.displaySyncEnabled = false; transaction = false
        }
        let wet = PenProbe.overlay(wet, note: model.shownNote, device: device)
        if mode == .arrivalAdaptive, !arrivalOnly, let layer = canvas.layer as? CAMetalLayer {
            transaction = presentPolicy.transaction(viewport: frameViewport, size: canvas.bounds.size,
                                                    animating: mover.animating || canvas.inLiveResize, ink: !times.isEmpty)
            // Same settings as the fixed modes, chosen for this frame only.
            if layer.presentsWithTransaction != transaction { layer.presentsWithTransaction = transaction; layer.displaySyncEnabled = transaction }
        }
        let moving = motionPolicy.transaction(viewport: frameViewport, size: canvas.bounds.size, animating: mover.animating || canvas.inLiveResize)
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
                                afterScheduled: transaction, cacheDry: !moving)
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
    fileprivate func scrollEnded() { mover.scrollEnded() }
    /// Fit whole page, fit page width or fit page height, on the current page.
    package func fitPage(_ fit: NoteGeometry.Fit) { mover.fitPage(fit) }
    /// Brings a page into view at the current zoom (scrolling down to it, or flipping to its row).
    package func goToPage(_ sheet: String) { mover.goToPage(sheet) }
    package func stepPage(_ delta: Int) { mover.stepPage(delta) }
    /// The layout (single, double, cover) and the flip are per note, per device. The view stays on the current page.
    package func setPageView(_ view: NoteGeometry.View) { mover.setPageView(view) }
    package var pageView: NoteGeometry.View { geometry.view }
    /// The page a new text box goes on: the one most in view.
    package var currentPageForText: NoteGeometry.Page? { mover.activePage }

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
    /// Fit to window: the whole page of a Note (the old page keeps its zoom 1 view); a Canvas fits all its content.
    @objc package func fit() { mover.fit() }

    // MARK: Thumbnail sidebar

    package var thumbnailsShown: Bool { stripShown }
    package func setThumbnails(_ on: Bool) {
        guard on != stripShown else { return }
        stripShown = on
        strip.isHidden = !on
        stripToEdge.isActive = !on; stripToStrip.isActive = on
        if on { refreshStrip(); if let current = currentSheet { strip.reveal(current) } }
        needsLayout = true
        requestRedraw()
    }
    private func scheduleStrip() {
        stripTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.refreshStrip() } }
        RunLoop.main.add(timer, forMode: .common); stripTimer = timer
    }
    private func refreshStrip() {
        guard stripShown else { return }
        let g = geometry
        guard !g.isCanvas, let drawing = model.drawing else { strip.reload(items: [], current: nil); return }
        var counts: [String: Int] = [:]
        for stroke in drawing.strokes { counts[stroke.sheetId, default: 0] += 1 }
        let items = g.pages.map { page -> PageStrip.Item in
            var h = Hasher()
            h.combine(counts[page.sheetId] ?? 0); h.combine(Int(page.rect.width)); h.combine(Int(page.rect.height))
            h.combine(page.style.pattern); h.combine(page.style.spacing); h.combine(page.style.paper.map { Int($0.x) << 16 | Int($0.y) << 8 | Int($0.z) } ?? -1)
            h.combine(page.style.patternColour.x); h.combine(page.style.patternColour.w)
            h.combine(drawing.id)
            return PageStrip.Item(sheetId: page.sheetId, width: page.rect.width, height: page.rect.height, signature: h.finalize())
        }
        strip.reload(items: items, current: currentSheet)
    }
    /// A page of the note drawn small: paper, ruling and ink (the typed text is not part of it).
    private func thumbnail(sheet: String, pixels: CGSize) -> CGImage? {
        guard let device, let drawing = model.drawing, let page = drawing.geometry.page(forSheet: sheet) else { return nil }
        if thumbRenderer == nil { thumbRenderer = try? MeshRenderer(device: device, dryCache: false) }
        guard let renderer = thumbRenderer else { return nil }
        let w = max(16, Int(pixels.width)), h = max(16, Int((CGFloat(w) * page.rect.height / page.rect.width).rounded()))
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]; desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let bytes = ctx.data else { return nil }
        let reference = referenceCanvas
        let fit = min(Float(w) / reference.width, Float(h) / reference.viewHeight)
        let view = Viewport(left: Float(page.rect.minX), top: Float(page.rect.minY), zoom: Float(w) / (fit * Float(page.rect.width)))
        let dark = canvas.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        do { try renderer.render(drawing, wet: nil, viewport: view, dark: dark, target: texture) } catch { return nil }
        texture.getBytes(bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        return ctx.makeImage()
    }

    package func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if canvasSession.active { canvasSession.viewSize = canvas.bounds.size; mover.apply(canvasSession.camera) }
        requestRedraw()
    }
    package func draw(in view: MTKView) {
        guard !linkDriven else { requestRedraw(); return }  // the link owns the drawables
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
    package var presentationName: String { mode.rawValue }
    package func scrollGesture(x: Float, y: Float) { canvas.scrollIsMomentum = false; scroll(x: x, y: y) }
    package func scrollGestureEnded() { scrollEnded() }
    package func openInkStylePanel() { inkOverlay.debugOpenStyle() }
}
#endif

extension NoteDetailView: NoteViewportHost {
    package var viewSize: CGSize { canvas.bounds.size }
    package var drawableSize: CGSize { canvas.drawableSize }
    package var documentColumn: NoteDocumentColumn? {
        documentVisible ? NoteDocumentColumn(left: documentEditor.columnLeft, right: documentEditor.columnRight, textBottom: documentEditor.textView.frame.maxY) : nil
    }
    package var lowestInk: Float { model.drawing?.lowestInk ?? 0 }
    package var hasWindow: Bool { window != nil }
    package var scrollIsMomentum: Bool { canvas.scrollIsMomentum }
    package var shownNote: String? { model.shownNote }
    package func keepPageView(_ view: NoteGeometry.View, for note: String) { model.setPageView(view, for: note) }
    package func viewportChanged() {
        live?.viewChanged(viewport)
        if renderer == nil { displayedViewport = viewport; positionText() }
        stickyScrolled()
    }
    package func currentSheetChanged() { strip.reload(items: strip.items, current: currentSheet) }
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
        layer?.borderColor = NSColor(calibratedRed: 0.83, green: 0.60, blue: 0.60, alpha: 0.7).cgColor
    }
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
    /// The fingers came off the trackpad (what a pull past the end waits for).
    var onScrollEnded: (() -> Void)?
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
        if event.phase == .ended || event.phase == .cancelled { onScrollEnded?() }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        setNeedsDisplay(bounds)
    }
}

extension NoteDetailView: CommandNoteView {}
