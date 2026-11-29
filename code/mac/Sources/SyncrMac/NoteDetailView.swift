import AppKit
import MetalKit
import SyncrCore

/// The note workspace: tab bar, the companion's two rows, and the full-width Metal canvas.
/// Pan and zoom are gestures; Fit and zoom are commands.
@MainActor final class NoteDetailView: NSView, MTKViewDelegate, CAMetalDisplayLinkDelegate {
    let tabBar = TabBarView()
    private let model: LibraryModel
    private let canvas: CanvasView
    private let renderer: MeshRenderer?
    let device: MTLDevice?
    // Input may advance while a Metal frame is in flight. AppKit must stay at the
    // viewport of the presented frame, not run ahead of the ink on each event.
    private var displayedViewport = Viewport()
    private var viewport = Viewport() {
        didSet {
            live?.viewChanged(viewport)
            if renderer == nil { displayedViewport = viewport; positionText() }
            stickyScrolled()
            notePage()
        }
    }
    // The sticky title (look-and-ink v1 §4.2): shows once the page's own title has scrolled off, steps aside for typing
    // and pad ink, and returns on mouse movement or a quiet moment.
    private let stickyTitle = StickyTitleView()
    private var sticky = StickyTitleState() { didSet { stickyTitle.setShown(sticky.visible) } }
    private var stickyTimer: Timer?
    private var stickyTracking: NSTrackingArea?
    /// Where the paper is: the pages of a Note, or nothing for a Canvas.
    private var geometry: NoteGeometry { model.drawing?.geometry ?? .legacy }
    /// A note was just opened: its first view is fitted to the page width as soon as its pages are known (old notes keep the
    /// centred document view instead).
    private var pendingFit = false
    /// The row a flipped (paginated) note shows.
    private var flipRow = 0
    /// The thumbnail sidebar and the renderer that draws its pictures (apart from the window's, so neither rebuilds the other's targets).
    private let strip = PageStrip()
    /// The phone's tool bar, shown on the leading edge while a pad with `tools` is on (tablet-tools-v1 B).
    let padBar = PadToolBarView()
    private var stripShown = false
    private var stripToEdge: NSLayoutConstraint!, stripToStrip: NSLayoutConstraint!
    private var thumbRenderer: MeshRenderer?
    private var stripTimer: Timer?
    /// The pull past the end that adds a page: how far the view is stretched (points), whether the trigger was passed.
    private var pullY: CGFloat = 0, pullX: CGFloat = 0
    private var pullArmed = false
    private var pullTimer: Timer?
    /// The numbers this pull is judged by, taken from the core when it starts and dropped when the fingers lift.
    private var pullNumbers: PagePull?
    private var pullRule: PagePull {
        if let pullNumbers { return pullNumbers }
        let made = PagePull(width: canvas.bounds.width, zoomPercent: NoteGeometry.percent(zoom: viewport.zoom, view: canvas.bounds.size))
        pullNumbers = made
        return made
    }
    /// Add a page after the last one (the pull past the end), and the thumbnail sidebar's actions.
    var onAddPageAtEnd: (() -> Void)?
    var onPageAction: ((PageStripAction, [String]) -> Void)?
    var onMovePages: (([String], String?) -> Void)?
    /// The page most in view, as the strip and the page commands see it.
    private(set) var currentSheet: String? { didSet { if currentSheet != oldValue { strip.reload(items: strip.items, current: currentSheet) } } }
    private var pinchStart: Viewport?
    private var pinchAnchor = SIMD2<Float>(0.5, 0.5)
    /// A Canvas's camera and panels; idle while a Note is open. The camera is in note units and double precision, and
    /// `viewport` is made from it, so everything that already speaks `Viewport` (ink, text, the pad) follows it.
    private let canvasSession = CanvasSession()
    private var isCanvas: Bool { geometry.isCanvas }
    var showsCanvas: Bool { isCanvas }
    private var canvasHeads: String?
    /// A Canvas's saved views were changed in the panel: the window writes them to the note.
    var onCanvasWaypoints: (([Waypoint]) -> Void)?
    /// The document view keeps the text column in the middle of the window by showing space left of the canvas (a
    /// negative `left`): ink and text shift together, so nothing moves relative to anything else. The side notes keep
    /// their room on the right, so in a narrow view the column sits left of the middle rather than pushing them off.
    /// The view follows the window, the zoom and the column's borders until the owner pans sideways.
    private var centred = false
    private var slide: Timer?
    let documentEditor = DocumentEditor()
    let companionStrip = CompanionStrip()
    private let companionOverlay = CompanionOverlay()
    private let streamOverlay = CompanionOverlay()
    private var streamPicture: PictureCard?
    /// A stippled stand-in for the picture the companion has begun to draw, of the size its card will have.
    private var streamPlaceholder: DitherLines?
    private var streamAnswer: AnswerCard?
    /// The ask thread whose answer is being written: its stored card waits until the pass ends.
    var streamingAsk: String? { didSet { if streamingAsk != oldValue { onStreamingAskChanged?() } } }
    var onStreamingAskChanged: (() -> Void)?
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
    private var pictureCache: [String: MacPicture] = [:]
    private var shownPictures = Set<String>()
    private var streamText: NSTextField?
    private var companionCards: [(NSView, CGFloat, CGFloat, CGFloat, CGFloat)] = []
    var onCompanionActivity: ((Bool) -> Void)?
    /// The text lines or the cards may have moved: the link sends the pad a new `layout` (native pad v1 N.3), coalesced there.
    var onTextLayoutChanged: (() -> Void)?
    private var shownCards: [CGRect] = []
    private let textLayer = CanvasTextLayer()
    /// Erasing, selecting, moving and restyling ink, from the pad's pen and the mouse (tablet-tools-v1 E), and what it draws over the note.
    let inkEdit: InkEditSession
    private let inkOverlay: InkSelectionOverlay
    /// The pad's pen frame (Local mode), in canvas units; nil hides the outline.
    private var padFrame: CGRect? { didSet { if padFrame != oldValue { positionPadFrame() } } }
    private let padOutline = PadFrameOutline()
    private var documentVisible = false
    /// Cards of stored companion items by item id, so one that goes (dismissed, undone) can dissolve out in place.
    private var cardIDs: [String: NSView] = [:]
    private var leaving: [NSView] = []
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

    init(model: LibraryModel) {
        self.model = model
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        renderer = device.flatMap { try? MeshRenderer(device: $0) }
        canvas = CanvasView(frame: .zero, device: device)
        inkEdit = InkEditSession(model: model)
        inkOverlay = InkSelectionOverlay(session: inkEdit)
        super.init(frame: .zero)
        canvas.colorPixelFormat = .bgra8Unorm
        canvas.framebufferOnly = false
        canvas.isPaused = true
        canvas.enableSetNeedsDisplay = true
        canvas.delegate = self
        canvas.onScroll = { [weak self] x, y in self?.scroll(x: x, y: y) }
        canvas.onScrollEnded = { [weak self] in self?.scrollEnded() }
        let pinch = NSMagnificationGestureRecognizer(target: self, action: #selector(magnifyNote(_:)))
        addGestureRecognizer(pinch)
        documentEditor.onScroll = canvas.onScroll
        documentEditor.onWidthPreview = { [weak self] in self?.positionText() }
        documentEditor.onLayout = { [weak self] in self?.onTextLayoutChanged?() }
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
        textLayer.addSubview(companionOverlay)
        textLayer.addSubview(streamOverlay)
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
        canvasSession.onCamera = { [weak self] camera in self?.applyCamera(camera) }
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
    required init?(coder: NSCoder) { fatalError("not used") }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = Theme.page.cgColor }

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

    func noteChanged() {
        inkEdit.drawingChanged()
        syncCanvas()
        updateLegacyHeight()
        if pendingFit, let drawing = model.drawing, drawing.geometry.drawsPaper {
            pendingFit = false
            if !drawing.geometry.hasLegacyPage, let first = drawing.geometry.pages.first {
                centred = false; slide?.invalidate(); slide = nil
                viewport = drawing.geometry.fitting(first, .width, view: canvas.bounds.size); move(0, 0)
            }
        }
        if stripShown { scheduleStrip() }
        notePage()
        requestRedraw()
    }

    /// The old page is as tall as its content really is, which only the editor can measure.
    private func updateLegacyHeight() {
        guard let drawing = model.drawing, drawing.geometry.hasLegacyPage else { return }
        let before = drawing.geometry
        drawing.setLegacyHeight(CGFloat(max(drawing.lowestInk, documentVisible ? Float(documentEditor.textView.frame.maxY) : 0)))
        if drawing.geometry != before { requestRedraw() }
    }
    /// The page most in view.
    private func notePage() {
        let g = geometry
        currentSheet = g.currentPage(in: visibleCanvasRect)?.sheetId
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
        for card in companionCards { all.append(CGRect(x: card.1, y: card.2, width: card.3, height: card.4)) }
        canvasSession.items = all
    }

    /// The camera moved: the viewport follows, the text and the ink with it.
    private func applyCamera(_ camera: CanvasCamera) {
        guard canvasSession.active else { return }
        centred = false; slide?.invalidate(); slide = nil
        viewport = camera.viewport(in: canvas.bounds.size)
        requestRedraw()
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
    func showDocument(_ document: (any TextDocument)?, title: String, width: CGFloat = 1600, opening: Bool = false) {
        documentVisible = document != nil
        documentEditor.isHidden = document == nil
        if document == nil {
            knownItems = nil; knownImages = nil; finishedAnswer = nil
            centred = false; slide?.invalidate(); slide = nil
            if viewport.left < 0 { viewport.left = 0 }
        }
        if let document { documentEditor.show(document: document, title: title, width: width) }
        if opening && document != nil { documentView() } else { recentre() }
        positionText()
        stickyScrolled()
    }
    func showFree(_ blocks: [(CGFloat, CGFloat, CGFloat, any TextDocument)]) {
        let previous = freeEditors
        freeEditors = blocks.enumerated().map { index, block in
            let editor = previous.first { $0.editor.represents(block.3) }?.editor ?? DocumentEditor()
            editor.isFree = true
            editor.onLayout = { [weak self] in self?.onTextLayoutChanged?() }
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
        recentre(animated: true)
        positionText()
    }
    func debugDragFree(_ index: Int, dx: CGFloat, dy: CGFloat) {
        if freeEditors.indices.contains(index) { freeEditors[index].editor.debugDragFree(dx: dx, dy: dy) }
    }
    func debugEditFree(_ index: Int, text: String) {
        guard freeEditors.indices.contains(index) else { return }
        freeEditors[index].editor.debugSetText(text); freeEditors[index].editor.flush()
    }
    func flushText() {
        documentEditor.flush()
        freeEditors.forEach { block in
            block.editor.flush()
            if block.editor.textView.string.isEmpty { block.editor.onEndEditing?() }
        }
    }
    func documentView() {
        guard !isCanvas else { return }   // a canvas has no document to centre
        slide?.invalidate(); slide = nil
        centred = documentVisible
        viewport = Viewport(left: centredLeft(zoom: 1.5), zoom: 1.5); requestRedraw()
    }
    /// Center the document itself, leaving equal usable annotation space on either side.
    private func centredLeft(zoom: Float) -> Float {
        guard documentVisible, canvas.bounds.width > 0, canvas.bounds.height > 0 else { return 0 }
        let visible = CGFloat(Viewport(zoom: zoom).visibleSize(canvas.bounds.size).x)
        return Float(CompanionMarginLayout.centeredLeft(columnLeft: documentEditor.columnLeft,
            columnRight: documentEditor.columnRight, visibleWidth: visible))
    }
    /// Puts a centred view back in the middle after the window, the zoom or a border changed.
    private func recentre(animated: Bool = false) {
        guard centred else { return }
        let target = centredLeft(zoom: viewport.zoom)
        guard abs(target - viewport.left) > 0.5 else { return }
        slide?.invalidate(); slide = nil
        guard animated, window != nil, !AppPreferences.shared.reducedMotion else { viewport.left = target; requestRedraw(); return }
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
    private func ensureTextVisible(_ offset: Int) {
        let view = documentEditor.textView
        guard offset < view.string.utf16.count, let manager = view.layoutManager else { return }
        let glyph = manager.glyphIndexForCharacter(at: offset)
        let rect = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).offsetBy(dx: 100, dy: 260)
        let height = CGFloat(viewport.visibleSize(textLayer.bounds.size).y), top = CGFloat(viewport.top)
        if rect.minY < top + 30 { viewport.top = Float(max(0, rect.minY - 60)); requestRedraw() }
        else if rect.maxY > top + height - 30 { viewport.top = Float(max(0, rect.maxY - height + 60)); requestRedraw() }
    }
    func revealText(_ offset: Int) {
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
    private func scheduleStickyReturn() {
        stickyTimer?.invalidate(); stickyTimer = nil
        guard let wait = sticky.wake(at: CACurrentMediaTime()) else { return }
        let timer = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sticky.tick(at: CACurrentMediaTime()); self.scheduleStickyReturn()
            }
        }
        RunLoop.main.add(timer, forMode: .common); stickyTimer = timer
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow(); window?.acceptsMouseMovedEvents = true
        if !emptyPlayed, !empty.isHidden { emptyPlayed = true; emptyArt.play() }
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = stickyTracking { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area); stickyTracking = area
    }
    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard sticky.hidden else { return }
        sticky.mouseMoved(at: CACurrentMediaTime()); scheduleStickyReturn()
    }
    override func layout() { super.layout(); recentre(); positionText(); live?.viewChanged(viewport) }
    private func positionText() {
        #if SYNCR_HITCH
        let hitchStart = monotonicNs()
        defer { HitchRecorder.shared.endSpan("text positioning", hitchStart) }
        #endif
        let viewport = displayedViewport
        guard textLayer.bounds.width > 0 else { return }
        // Panning is a direct manipulation, not an animated layout change. Keep
        // existing TextKit/layer contents and move their origins without resizing.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        func placeView(_ view: NSView, frame: CGRect, bounds: CGRect) {
            if view.frame.size != frame.size { view.setFrameSize(frame.size) }
            if view.frame.origin != frame.origin { view.setFrameOrigin(frame.origin) }
            if view.bounds != bounds { view.bounds = bounds }
        }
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
        let overlayHeight = max(8000, documentEditor.textView.frame.maxY + 3000)
        // Include negative canvas coordinates so left-margin cards both draw and receive clicks.
        let overlayLeft = min(0, documentEditor.columnLeft - 140 - MarginCard.width)
        let overlayWidth = max(geometry.bounds.maxX, documentEditor.columnRight + 140 + PictureCard.width) - overlayLeft
        var overlayFrame = CGRect(x: (overlayLeft - CGFloat(viewport.left)) * scale, y: -CGFloat(viewport.top) * scale, width: overlayWidth * scale, height: overlayHeight * scale)
        var overlayBounds = CGRect(x: overlayLeft, y: 0, width: overlayWidth, height: overlayHeight)
        if isCanvas {
            // No edges: the overlays are exactly the view, looking at the part of the canvas the view shows.
            overlayFrame = CGRect(origin: .zero, size: textLayer.bounds.size)
            overlayBounds = CGRect(x: CGFloat(viewport.left), y: CGFloat(viewport.top), width: CGFloat(visible.x), height: CGFloat(visible.y))
        }
        placeView(companionOverlay, frame: overlayFrame, bounds: overlayBounds)
        placeView(streamOverlay, frame: overlayFrame, bounds: overlayBounds)
        streamText?.frame = CGRect(x: documentEditor.columnLeft - 140 - MarginCard.width,y: 260,width: MarginCard.width,height: 360)
        if let card = streamPicture {
            card.frame = CGRect(x: documentEditor.pageWidth+40,y: streamText == nil ? 260 : 660,width: PictureCard.width,height: card.fittedHeight)
        }
        streamPlaceholder?.frame.origin = CGPoint(x: documentEditor.pageWidth+40, y: streamText == nil ? 260 : 660)
        for (view,x,y,w,h) in companionCards {
            var bounds = CGRect(x: 0, y: 0, width: w, height: h)
            if let card = view as? DrawingCard { bounds = CGRect(x:0,y:0,width:max(1100,card.drawing.width),height:card.drawing.height+180) }
            if let card = view as? PictureCard { bounds = CGRect(x:0,y:0,width:PictureCard.width,height:card.fittedHeight) }
            placeView(view, frame: CGRect(x:x,y:y,width:w,height:h), bounds: bounds)
        }
        positionPadFrame()
        // A pan calls this too; only cards that moved or were resized are news for the pad.
        let cards = companionCards.map { CGRect(x: $0.1, y: $0.2, width: $0.3, height: $0.4) }
        if cards != shownCards { shownCards = cards; onTextLayoutChanged?() }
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
        let blocks = drawing.textBlocks.filter { $0.role == .free && !$0.tombstone && !drawing.geometry.hidden.contains($0.sheetId) }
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

    func debugOpenStylePanel() { inkOverlay.debugOpenStyle() }

    /// The pad's `path`, in canvas units already or mapped by the engine.
    func padPath(_ path: PadPath) { inkEdit.pad(path) }

    // MARK: The phone's pad (rework-v1 §V)

    /// What the view shows, in canvas units.
    var visibleCanvasRect: CGRect {
        // A canvas's camera is the truth; the viewport copy of it can lag a note switch by a step.
        if isCanvas, canvasSession.viewSize.width > 0 { return canvasSession.camera.visibleRect(in: canvasSession.viewSize) }
        let size = viewport.visibleSize(canvas.bounds.size)
        return CGRect(x: CGFloat(viewport.left), y: CGFloat(viewport.top), width: CGFloat(size.x), height: CGFloat(size.y))
    }

    /// The pad's pen frame reached the edge of the view: the view follows it, by canvas units.
    func padScroll(dx: CGFloat, dy: CGFloat) {
        if isCanvas { let k = canvasSession.camera.pointsPerUnit; canvasSession.scroll(points: Double(dx) * k, Double(dy) * k); return }
        if dx != 0 { centred = false; slide?.invalidate(); slide = nil }
        move(Float(dx), Float(dy))
    }

    /// Read on the pad: the phone pinched; the view's zoom is multiplied about its middle.
    func padZoom(_ factor: CGFloat) {
        guard factor.isFinite, factor > 0 else { return }
        if isCanvas { canvasSession.zoom(to: canvasSession.camera.zoom * Double(factor)) } else { zoom(to: viewport.zoom * Float(factor)) }
    }

    private func positionPadFrame() {
        let viewport = displayedViewport
        guard let rect = padFrame, textLayer.bounds.width > 0 else { padOutline.isHidden = true; return }
        let scale = textLayer.bounds.width / CGFloat(viewport.visibleSize(textLayer.bounds.size).x)
        padOutline.frame = CGRect(x: (rect.minX - CGFloat(viewport.left)) * scale, y: (rect.minY - CGFloat(viewport.top)) * scale,
                                  width: rect.width * scale, height: rect.height * scale).insetBy(dx: -1, dy: -1)
        padOutline.isHidden = false
    }

    func showCompanion(items: [CompanionItemView], colour: NSColor, controller: CompanionController, drawings: Bool = false, images: [ImageMarkView] = [], warnings: [String: String] = [:]) {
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
        guard !items.isEmpty || !images.isEmpty else {
            documentEditor.drawingHeights = [:]; companionGaps = [:]; applyGaps()
            documentEditor.textView.passages = []
            return
        }
        let text = documentEditor.textView.string
        var heights: [String: CGFloat] = [:]
        let inlineRatio = min(1,documentEditor.textWidth/1100)
        pictureCache = pictureCache.filter { id, _ in items.contains { $0.id == id } }
        if drawings { for item in items where !item.tombstone {
            if case .drawing(_,_,let width,let height,_) = item.body { heights[item.id] = (height + 180) * min(1,documentEditor.textWidth/max(1100,width)) }
            if case .picture(_,_,let svg) = item.body {
                if pictureCache[item.id] == nil { pictureCache[item.id] = try? CorePictureInspector.mac(svg: svg) }
                if let picture = pictureCache[item.id] { heights[item.id] = PictureCard.fittedHeight(picture) * inlineRatio }
            }
        } }
        documentEditor.drawingHeights = heights
        func utf16(_ byte: UInt32) -> Int { let bytes = Array(text.utf8); guard Int(byte) <= bytes.count else { return 0 }; return String(decoding: bytes[..<Int(byte)], as: UTF8.self).utf16.count }
        // Stored images take their height as space after the paragraph they sit under.
        let anchorEnd = Dictionary(uniqueKeysWithValues: items.compactMap { item -> (String, UInt32)? in
            if case .anchor(.text(_,_,let end,let lost)) = item.body, !item.tombstone, !lost { return (item.id, end) }; return nil
        })
        var gaps: [Int: CGFloat] = [:], imageSpots: [(ImageMarkView, Int)] = []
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
        var page = DocumentPage(title: "", text: text); page.drawingHeights = heights; page.imageGaps = gaps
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
                                  discuss: { [weak controller] in controller?.openThread(item.id) },
                                  footnote: warnings[item.id])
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
        if drawings { for item in items where !item.tombstone {
            let embed = "![[syncr-drawing:\(item.id)]]"
            if let range = text.range(of:embed), let drawing = CompanionStore.drawing(item.body) {
                let card = DrawingCard(drawing), ratio = min(1,documentEditor.textWidth/max(1100,drawing.width))
                card.bounds = CGRect(x:0,y:0,width:max(1100,drawing.width),height:drawing.height+180)
                companionOverlay.addSubview(card); cardIDs[item.id] = card; companionCards.append((card,documentEditor.columnLeft + 70,y(text[..<range.lowerBound].utf16.count),max(1100,drawing.width)*ratio,(drawing.height+180)*ratio))
                arrive(card, item.id, fresh: fresh.contains(item.id))
                continue
            }
            guard case .picture(let anchorID,_,_) = item.body, let picture = pictureCache[item.id] else { continue }
            let fresh = !shownPictures.contains(item.id); shownPictures.insert(item.id)
            let card = PictureCard(picture, animate: fresh, pin: { [weak controller] in controller?.pinPicture(item.id) })
            let height = PictureCard.fittedHeight(picture)
            card.bounds = CGRect(x:0,y:0,width:PictureCard.width,height:height)
            cardIDs[item.id] = card
            if let range = text.range(of:embed) {
                // Inline: under the passage, on the page, where its embed line holds the space.
                companionOverlay.addSubview(card); companionCards.append((card,documentEditor.columnLeft + 70,y(text[..<range.lowerBound].utf16.count),PictureCard.width*inlineRatio,height*inlineRatio))
            } else {
                // Its embed line is gone: the picture waits in the margin beside the passage it explains.
                let at = anchorEnd[anchorID].map { MarginAnchor.text(offset: UInt32(utf16($0 > 0 ? $0 - 1 : 0))) } ?? .none
                marginLayout.addPicture(item.id, anchor: at, height: height * MarginCard.width / PictureCard.width)
                companionOverlay.addSubview(card); marginViews[item.id] = (card, height * MarginCard.width / PictureCard.width, false)
            }
        }}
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
        for (card, at) in answerSpots {
            companionOverlay.addSubview(card); companionCards.append((card, documentEditor.columnLeft, paragraphBottom(at, lines: lines, text: text) + 16, documentEditor.textWidth, card.fittedHeight))
        }
        for (image, at) in imageSpots {
            guard case .text(_, let width, let height) = image.placement else { continue }
            let paragraph = (text as NSString).paragraphRange(for: NSRange(location: min(at, max(0, (text as NSString).length - 1)), length: 0))
            let lastLine = lines.filter { NSIntersectionRange($0.range, paragraph).length > 0 || $0.range.location == paragraph.location }.map { $0.rect.maxY }.max() ?? y(at)
            let view = StoredImageView(image: controller.storedImage(image.id), seen: image.seenByCompanion)
            companionOverlay.addSubview(view); companionCards.append((view,documentEditor.columnLeft + 70,lastLine + 16,CGFloat(width),CGFloat(height)))
            arrive(view, image.id, fresh: freshImages.contains(image.id))
        }
        positionText()
        refreshCanvasItems()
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
            positionText()
            Dither.dissolveOut(view) { [weak self, weak view] in
                guard let self, let view else { return }
                view.removeFromSuperview()
                self.leaving.removeAll { $0 === view }
                self.companionCards.removeAll { $0.0 === view }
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
        let still = AppPreferences.shared.reducedMotion || window == nil || ns.length > 20_000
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
                    self.positionText()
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
    func showStreamAnswer(passageEnd: Int?, text: String, step: String?, thread: String? = nil, keep: Bool = false) {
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
        var page = DocumentPage(title: "", text: string); page.drawingHeights = documentEditor.drawingHeights; page.imageGaps = documentEditor.imageGaps
        let lines = DocumentLayout.lines(note: page, width: documentEditor.textWidth)
        card.frame.origin = CGPoint(x: documentEditor.columnLeft, y: paragraphBottom(at, lines: lines, text: string) + 16)
        streamOverlay.addSubview(card); streamAnswer = card
        streamShown = (end, text, step)
        positionText()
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
        positionText()
        if arriving, let streamText { Dither.reveal(streamText) }
    }
    /// The house style's picture is 320 by 230 units; until its first step says otherwise that is the size shown.
    static let placeholderAspect: CGFloat = 230 / 320
    func showStreamPlaceholder(_ on: Bool) {
        guard on != (streamPlaceholder != nil) else { return }
        streamPlaceholder?.removeFromSuperview(); streamPlaceholder = nil
        if on, streamPicture == nil {
            let height = PictureCard.width * Self.placeholderAspect
            let holder = DitherLines(width: PictureCard.width, lines: 1, lineHeight: height)
            streamOverlay.addSubview(holder); streamPlaceholder = holder
            positionText()
            Dither.reveal(holder)
        }
    }
    func showStreamPicture(_ picture: MacPicture?, step: Int? = nil, animate: Bool = true) {
        streamPlaceholder?.removeFromSuperview(); streamPlaceholder = nil
        streamPicture?.removeFromSuperview(); streamPicture = nil
        if let picture {
            let card = PictureCard(picture, animate: step == nil)
            if let step { card.present(step: step, animating: animate) }
            streamOverlay.addSubview(card); streamPicture = card
        }
        positionText()
    }
    /// `keepAnswer`: the pass ended with an answer to store, so its words stay up until the stored reply arrives.
    func clearStream(keepAnswer: Bool = false) { showStreamText(nil); showStreamPicture(nil); showStreamAnswer(passageEnd: nil, text: "", step: nil, keep: keepAnswer) }
    func debugDrawing(_ action:String) {
        if let streamPicture { streamPicture.debug(action) }
        else if let card = companionOverlay.subviews.first(where: { $0 is PictureCard }) as? PictureCard { card.debug(action) }
        else { (companionOverlay.subviews.first { $0 is DrawingCard } as? DrawingCard)?.debug(action) }
    }

    // MARK: Debug pan trace (debug flag only)

    /// One presented frame while the pan test runs: the viewport the ink was drawn at, the viewport the text layer's
    /// frame says it is at right after the same present call, and how the frame was presented.
    private struct PanFrame { var ink: Viewport; var text: Viewport; var transaction: Bool; var moved: Bool }
    private var panTrace: [PanFrame]?
    private var panLast: Viewport?

    private func tracePan(ink: Viewport, transaction: Bool) {
        guard documentVisible, textLayer.bounds.width > 0 else { return }
        let scale = textLayer.bounds.width / CGFloat(ink.visibleSize(textLayer.bounds.size).x)
        let origin = documentEditor.frame.origin
        let text = Viewport(left: Float(-origin.x / scale), top: Float(-origin.y / scale), zoom: ink.zoom)
        panTrace?.append(PanFrame(ink: ink, text: text, transaction: transaction, moved: panLast.map { $0 != ink } ?? false))
        panLast = ink
    }

    /// Pans the view programmatically for `seconds` (a sweep of the page, 120 steps a second) while the caller
    /// replays ink, and traces every presented frame. `debugPanReport` reads the result.
    func debugPanStart(seconds: Double) {
        panTrace = []; panLast = nil
        let start = CACurrentMediaTime(), base = viewport
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            let finished = MainActor.assumeIsolated {
                guard let self else { return true }
                let t = CACurrentMediaTime() - start
                if t >= seconds { return true }
                var next = base
                next.top = base.top + Float(400 * (1 - cos(t * 6)) / 2)
                next.left = base.left + Float(60 * sin(t * 9))
                self.centred = false
                self.viewport = next; self.requestRedraw()
                return false
            }
            if finished { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }
    /// Frames traced, frames where text and ink viewports differ, frames that moved and were not presented through the
    /// transaction (both must be 0), and how many frames each way.
    func debugPanReport() -> String? {
        guard let trace = panTrace else { return nil }
        panTrace = nil
        func differs(_ a: Viewport, _ b: Viewport) -> Bool { abs(a.left - b.left) > 0.05 || abs(a.top - b.top) > 0.05 }
        let split = trace.filter { differs($0.ink, $0.text) }.count
        let moving = trace.filter { $0.moved }
        let unsynced = moving.filter { !$0.transaction }.count
        return "pan-sync [\(mode.rawValue)]: \(trace.count) frames, \(split) with text and ink at different viewports, \(moving.count) moved, \(unsynced) moved without the transaction, \(trace.filter { $0.transaction }.count) transaction, \(trace.filter { !$0.transaction }.count) arrival"
    }

    // MARK: Debug pan bench (debug flag only; `code/shared/latency/run.sh pan`)

    /// Frame times while the view pans: when each frame was presented, and its CPU encode and GPU time.
    private final class PanBench: @unchecked Sendable {
        let lock = NSLock()
        var presented: [UInt64] = [], encode: [Double] = [], gpu: [Double] = [], fallback = 0, frames = 0
        func add(_ body: (PanBench) -> Void) { lock.lock(); body(self); lock.unlock() }
    }
    private var panBench: PanBench?

    /// Pans the shown note or canvas programmatically for `seconds` (a sweep, moved 120 times a second, as a trackpad does)
    /// and reports one line: presented-to-presented frame intervals, encode and GPU time per frame (ms).
    func debugPanBench(seconds: Double, report: @escaping @MainActor (String) -> Void) {
        let bench = PanBench()
        panBench = bench
        renderer?.frameTimes = { encode, gpu, _ in bench.add { $0.encode.append(encode); $0.gpu.append(gpu) } }
        let start = CACurrentMediaTime(), baseView = viewport, baseCamera = debugCamera
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            let finished = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return true }
                let t = CACurrentMediaTime() - start
                if t >= seconds { return true }
                let dx = 1500 * sin(t * 2.1), dy = 900 * (1 - cos(t * 1.3)) / 2
                if let c = baseCamera {
                    self.canvasSession.set(CanvasCamera(left: c.left + dx, top: c.top + dy, zoom: c.zoom))
                } else {
                    var next = baseView
                    next.left = baseView.left + Float(dx / 4); next.top = baseView.top + Float(dy)
                    self.centred = false
                    self.viewport = next
                }
                self.requestRedraw()
                return false
            }
            if finished {
                timer.invalidate()
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.panBench = nil; self.renderer?.frameTimes = nil
                    // Late presented handlers and GPU completions land within a frame or two.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { report(Self.panReport(bench, strokes: self.model.drawing?.strokes.count ?? 0)) }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func panReport(_ b: PanBench, strokes: Int) -> String {
        b.lock.lock(); defer { b.lock.unlock() }
        let p = b.presented.sorted()
        let gaps = zip(p.dropFirst(), p).map { Double($0 &- $1) / 1e6 }.sorted()
        func q(_ v: [Double], _ x: Double) -> Double { v.isEmpty ? -1 : v[min(v.count - 1, Int(Double(v.count) * x))] }
        let e = b.encode.sorted(), g = b.gpu.sorted()
        return String(format: "pan-bench strokes=%d frames=%d interval p50 %.2f p95 %.2f max %.2f ms; encode p50 %.2f p95 %.2f ms; gpu p50 %.2f p95 %.2f max %.2f ms; over-16.7ms=%d presented-fallback=%d",
                      strokes, b.frames, q(gaps, 0.5), q(gaps, 0.95), gaps.last ?? -1, q(e, 0.5), q(e, 0.95), q(g, 0.5), q(g, 0.95), g.last ?? -1,
                      gaps.filter { $0 > 16.7 }.count, b.fallback)
    }

    // MARK: Debug control (DebugControl.swift, debug flag only)

    var debugViewport: Viewport {
        get { viewport }
        set { centred = false; slide?.invalidate(); slide = nil; viewport = newValue; requestRedraw() }
    }

    /// Draws the shown note and the live layer into a small offscreen texture and counts the pixels that are
    /// not paper: what "the note renders" means without looking at the screen. Nil without a GPU.
    func debugInkPixels() -> Int? {
        guard let renderer, let device else { return nil }
        let w = 960, h = 600
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]; desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        let view = Viewport(left: viewport.left, top: viewport.top, zoom: viewport.zoom)
        do { try renderer.render(model.drawing, wet: live?.engine.currentFrame, viewport: view, dark: false, target: texture, paperless: true) }
        catch { return nil }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        texture.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let paper = Array(bytes[0..<4])
        var n = 0
        for i in stride(from: 0, to: bytes.count, by: 4) where Array(bytes[i..<i + 4]) != paper { n += 1 }
        return n
    }
    /// One visual line of an editor as its layout manager has it, in canvas units: the characters it holds (UTF-16), where its first
    /// glyph sits (`x`, and `baseline` on the line), its fragment rectangle (`top` is its minY) and the used rectangle.
    private struct VisualLine {
        var chars: NSRange, glyphs: NSRange
        var x: CGFloat, baseline: CGFloat
        var rect: CGRect, used: CGRect
    }
    /// The editor's lines in order, at most `limit` of them. The text is already laid out (`resizeText` ensures it after every change), so
    /// this reads what the layout manager holds; it lays nothing out itself.
    private static func visualLines(_ editor: DocumentEditor, origin: CGPoint, limit: Int = .max) -> [VisualLine] {
        let view = editor.textView
        guard let manager = view.layoutManager, view.textContainer != nil else { return [] }
        let at = view.convert(CGPoint.zero, to: editor)
        var out: [VisualLine] = []
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { rect, used, _, glyphs, stop in
            let chars = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            let place = manager.location(forGlyphAt: glyphs.location)
            let dx = at.x + origin.x, dy = at.y + origin.y
            out.append(VisualLine(chars: chars, glyphs: glyphs, x: rect.minX + place.x + dx, baseline: rect.minY + place.y + dy,
                                  rect: rect.offsetBy(dx: dx, dy: dy), used: used.offsetBy(dx: dx, dy: dy)))
            if out.count >= limit { stop.pointee = true }
        }
        return out
    }

    /// What the pad needs to place the phone's text where this view has it (native pad v1 N.3): per text block (the document's, then each free
    /// one shown) the UTF-16 start and the fragment top of every visual line, where the first glyph sits and the column's width, with a stamp
    /// of the text laid out; and every companion card's rectangle by item ID. Lines beyond `lines` in all, and cards beyond `cards`, are left
    /// out (the phone lays those out itself). Nil with no note text on screen.
    func padLayout(lines budget: Int, cards cardBudget: Int) -> (scale: Double, blocks: [LayoutBlock], cards: [LayoutCard])? {
        guard let drawing = model.drawing else { return nil }
        var blocks: [LayoutBlock] = []
        var left = budget
        func block(_ id: String, _ editor: DocumentEditor, origin: CGPoint, width: CGFloat) {
            let found = Self.visualLines(editor, origin: origin, limit: left)
            guard let first = found.first else { return }
            left -= found.count
            blocks.append(LayoutBlock(id: id, stamp: layoutTextStamp(text: editor.textView.string), x: Double(first.x), w: Double(width),
                                      starts: found.map { UInt32(clamping: $0.chars.location) }, tops: found.map { Double($0.rect.minY) }))
        }
        if documentVisible, let doc = drawing.textBlocks.first(where: { $0.role == .document && !$0.tombstone }) {
            block(doc.id, documentEditor, origin: .zero, width: documentEditor.textWidth)
        }
        let free = drawing.textBlocks.filter { $0.role == .free && !$0.tombstone && !drawing.geometry.hidden.contains($0.sheetId) }
        if free.count == freeEditors.count {
            for (b, e) in zip(free, freeEditors) where left > 0 && blocks.count < Int(wireLimits().maxLayoutBlocks) { block(b.id, e.editor, origin: CGPoint(x: e.x, y: e.y), width: e.width) }
        }
        let ids = Dictionary(cardIDs.map { (ObjectIdentifier($0.value), $0.key) }, uniquingKeysWith: { a, _ in a })
        var cards: [LayoutCard] = []
        for (view, x, y, w, h) in companionCards where cards.count < cardBudget && !(view is DrawingCard) && w > 0 && h > 0 {
            if let id = ids[ObjectIdentifier(view)] { cards.append(LayoutCard(id: id, x: Double(x), y: Double(y), w: Double(w), h: Double(h))) }
        }
        guard !blocks.isEmpty || !cards.isEmpty else { return nil }
        return (Double(AppPreferences.shared.textScale), blocks, cards)
    }

    /// Measurement only (native pad N.0): the shown note's text layout as this view draws it, in canvas units, as JSON: every visual line of the
    /// document and of each free block (UTF-16 range, fragment top, the baseline and first glyph's x that the pad's layout message sends, and the
    /// x of each character from the line's left), the column, and every companion card with the rectangle `positionText` gives it. Read by the
    /// joined test; never used by the app.
    func debugLayoutJSON() -> String {
        func fragments(_ editor: DocumentEditor, origin: CGPoint) -> [[String: Any]] {
            guard let manager = editor.textView.layoutManager, let container = editor.textView.textContainer else { return [] }
            manager.ensureLayout(for: container)
            return Self.visualLines(editor, origin: origin).map { line in
                var xs: [Double] = []
                var i = line.chars.location
                while i < NSMaxRange(line.chars) { xs.append(Double(manager.location(forGlyphAt: manager.glyphIndexForCharacter(at: i)).x)); i += 1 }
                return ["start": line.chars.location, "end": NSMaxRange(line.chars), "x": Double(line.used.minX), "top": Double(line.rect.minY),
                        "h": Double(line.rect.height), "usedTop": Double(line.used.minY), "usedH": Double(line.used.height), "usedW": Double(line.used.width),
                        "gx": Double(line.x), "baseline": Double(line.baseline), "xs": xs]
            }
        }
        let ids = Dictionary(cardIDs.map { (ObjectIdentifier($0.value), $0.key) }, uniquingKeysWith: { a, _ in a })
        let cards = companionCards.map { (view, x, y, w, h) -> [String: Any] in
            ["id": ids[ObjectIdentifier(view)] ?? "", "kind": String(describing: type(of: view)), "x": Double(x), "y": Double(y), "w": Double(w), "h": Double(h)]
        }
        let free = freeEditors.map { b -> [String: Any] in
            ["x": Double(b.x), "y": Double(b.y), "width": Double(b.width), "text": b.editor.textView.string, "lines": fragments(b.editor, origin: CGPoint(x: b.x, y: b.y))]
        }
        // The lines `showCompanion` hands the core's margin layout, measured again now by the same call.
        var page = DocumentPage(title: "", text: documentEditor.textView.string)
        page.drawingHeights = documentEditor.drawingHeights; page.imageGaps = documentEditor.imageGaps
        let marginLines = DocumentLayout.lines(note: page, width: documentEditor.textWidth).map { ["start": $0.range.location, "end": NSMaxRange($0.range), "top": Double($0.rect.minY)] as [String: Any] }
        let root: [String: Any] = [
            "marginLines": marginLines,
            "text": documentEditor.textView.string, "columnLeft": Double(documentEditor.columnLeft), "columnRight": Double(documentEditor.columnRight),
            "textWidth": Double(documentEditor.textWidth), "pageWidth": Double(documentEditor.pageWidth),
            "textScale": Double(AppPreferences.shared.textScale), "lineSpacing": Double(AppPreferences.shared.values.lineSpacing.multiplier),
            "lines": fragments(documentEditor, origin: .zero), "free": free, "cards": cards,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
    /// `opening`: a note was just activated; once its pages are known the view fits the first page's width.
    func resetViewport(opening: Bool = false) {
        centred = false; slide?.invalidate(); slide = nil; viewport = Viewport(); flipRow = 0; pullY = 0; pullX = 0; pullNumbers = nil
        pendingFit = opening
        requestRedraw()
    }
    /// Debug: what the canvas camera is (nil on a Note).
    var debugCamera: CanvasCamera? { canvasSession.active ? canvasSession.camera : nil }
    func debugSetCamera(_ camera: CanvasCamera) { canvasSession.set(camera) }
    func debugCanvasPanels(_ name: String) {
        if name == "waypoints" { canvasSession.showWaypoints(from: canvasSession.controls) }
        else if name == "minimap" { canvasSession.showsMinimap.toggle() }
    }

    /// With live ink wired, every draw goes through the display link: a layer driven by a
    /// CAMetalDisplayLink must not have `nextDrawable` called by anyone else (MTKView would trap). The
    /// link is unpaused for a redraw and pauses itself again when nothing is live, so an idle view
    /// does not redraw. Without it (no GPU or no live layer) MTKView draws on demand as before.
    private var linkDriven: Bool { live != nil && renderer != nil && canvas.layer is CAMetalLayer }
    private func requestRedraw() {
        guard linkDriven else { canvas.setNeedsDisplay(canvas.bounds); return }
        linkDirty = true
        wake()
    }

    func attach(_ live: LiveInkCoordinator) {
        self.live = live
        live.viewport = { [weak self] in self?.viewport ?? Viewport() }
        live.onWake = { [weak self] in
            #if SYNCR_HITCH
            // Name the work at each wake, so a long main-thread pass at pen-down is not just "other".
            var t = monotonicNs()
            self?.onCompanionActivity?(true); HitchRecorder.shared.endSpan("companion activity", t); t = monotonicNs()
            self?.stickyActivity(); HitchRecorder.shared.endSpan("sticky title", t); t = monotonicNs()
            self?.wake(); HitchRecorder.shared.endSpan("draw", t)
            #else
            self?.onCompanionActivity?(true); self?.stickyActivity(); self?.wake()
            #endif
        }
        live.onStatus = { [weak self] text in self?.onLiveStatus?(text) }
        live.visibleRect = { [weak self] in self?.visibleCanvasRect ?? .zero }
        live.scrollBy = { [weak self] dx, dy in self?.padScroll(dx: dx, dy: dy) }
        live.zoomBy = { [weak self] factor in self?.padZoom(factor) }
        live.showPadFrame = { [weak self] rect in self?.padFrame = rect }
        #if SYNCR_HITCH
        HitchMarks.shared.redraw = { [weak self] in self?.requestRedraw() }
        #endif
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
        #if SYNCR_HITCH
        let waitStart = monotonicNs()
        #endif
        guard let drawable = layer.nextDrawable() else { linkDirty = true; return }
        #if SYNCR_HITCH
        HitchRecorder.shared.endSpan("waiting for a drawable", waitStart)
        #endif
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

    nonisolated func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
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
        #if SYNCR_HITCH
        // Hitch hunt switch: plain arrival, never the window's transaction.
        let arrivalOnly = HitchSwitches.arrivalOnly
        if arrivalOnly, let layer = canvas.layer as? CAMetalLayer, layer.presentsWithTransaction {
            layer.presentsWithTransaction = false; layer.displaySyncEnabled = false; transaction = false
        }
        let wet = HitchMarks.shared.overlay(wet, note: model.shownNote, device: device)
        #else
        let arrivalOnly = false
        #endif
        if mode == .arrivalAdaptive, !arrivalOnly, let layer = canvas.layer as? CAMetalLayer {
            transaction = presentPolicy.transaction(viewport: frameViewport, size: canvas.bounds.size,
                                                    animating: slide != nil || canvas.inLiveResize, ink: !times.isEmpty)
            // Same settings as the fixed modes, chosen for this frame only.
            if layer.presentsWithTransaction != transaction { layer.presentsWithTransaction = transaction; layer.displaySyncEnabled = transaction }
        }
        let moving = motionPolicy.transaction(viewport: frameViewport, size: canvas.bounds.size, animating: slide != nil || canvas.inLiveResize)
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
        #if SYNCR_HITCH
        var hitchSink: (@Sendable (String, UInt64) -> Void)?
        if let sink = HitchRecorder.shared.takeSink() {
            sink("drawable", monotonicNs())
            if transaction { sink("transaction", monotonicNs()) }
            let inner = stage
            stage = { name, ns in inner?(name, ns); sink(name, ns) }
            hitchSink = sink
        }
        let cacheBuilds = renderer.dryCacheBuilds
        #endif
        if let bench = panBench {
            let inner = stage
            bench.add { $0.frames += 1 }
            stage = { name, ns in
                inner?(name, ns)
                if name.hasPrefix("presented") { bench.add { $0.presented.append(ns); if name != "presented" { $0.fallback += 1 } } }
            }
        }
        do {
            try renderer.render(model.drawing, wet: wet, viewport: frameViewport, dark: dark, target: drawable.texture,
                                presenting: drawable, completion: failed, stage: stage,
                                afterScheduled: transaction, cacheDry: !moving)
            #if SYNCR_HITCH
            if renderer.dryCacheBuilds != cacheBuilds { hitchSink?("cache rebuilt", monotonicNs()) }
            #endif
            displayedViewport = frameViewport
            positionText()
            if panTrace != nil { tracePan(ink: frameViewport, transaction: transaction) }
        } catch { done?(); onError?(error) }
    }

    private func move(_ x: Float, _ y: Float) {
        var next = viewport
        next.left += x
        next.top += y
        let minLeft = documentVisible
            ? min(centredLeft(zoom: next.zoom), Float(documentEditor.columnLeft - 140 - MarginCard.width - 20))
            : 0
        let stretch = next.scrollOffset(x: Float(pullX), y: Float(pullY), viewSize: canvas.bounds.size)
        next.clamp(pixels: canvas.drawableSize, geometry: geometry, scrollBottom: max(model.drawing?.lowestInk ?? 0, documentVisible ? Float(documentEditor.textView.frame.maxY) : 0),
                   minLeft: minLeft, region: flipRegion, stretch: stretch.y, stretchX: stretch.x)
        if next != viewport { viewport = next }
        requestRedraw()
    }
    /// The row a flipped note is on: the view stays inside it.
    private var flipRegion: CGRect? {
        guard geometry.view.flip, !geometry.isCanvas else { return nil }
        let rows = geometry.rows
        return rows.isEmpty ? nil : rows[min(flipRow, rows.count - 1)]
    }
    private func scroll(x: Float, y: Float) {
        // A direct gesture owns both axes. Do not suppress diagonal deltas or let
        // an outstanding centring animation pull against a direction reversal.
        guard x != 0 || y != 0 else { return }
        if isCanvas { canvasSession.scroll(points: Double(x), Double(y)); return }
        centred = false
        slide?.invalidate(); slide = nil
        if pull(x: x, y: y) { return }
        // NSEvent deltas are logical points, not backing pixels. Using drawableSize
        // here makes a Retina canvas travel at 1 / backingScaleFactor of the gesture.
        let offset = viewport.scrollOffset(x: x, y: y, viewSize: canvas.bounds.size)
        move(offset.x, offset.y)
    }

    // MARK: Pull past the end (adds a page) and the flip of a paginated note

    /// Whether the view is against the last bit of the document it may show, in each direction.
    private var edges: (right: Bool, left: Bool, bottom: Bool) {
        guard let r = geometry.scrollRange(size: viewport.visibleSize(canvas.bounds.size), scrollBottom: max(model.drawing?.lowestInk ?? 0, documentVisible ? Float(documentEditor.textView.frame.maxY) : 0),
                                           minLeft: 0, region: flipRegion) else { return (false, false, false) }
        return (viewport.left >= r.left.upperBound - 0.5, viewport.left <= r.left.lowerBound + 0.5, viewport.top >= r.top.upperBound - 0.5)
    }

    /// A gesture that goes on past an edge stretches the view instead (resisting by half) until it is let go. Returns true when
    /// it took the movement. A scroll note adds a page after a long pull at its end; a flipped note flips (or adds a page at
    /// its last row) after a long pull sideways.
    private func pull(x: Float, y: Float) -> Bool {
        guard !geometry.isCanvas else { return false }
        let touching = !canvas.scrollIsMomentum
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
    fileprivate func scrollEnded() {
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
    private var activePage: NoteGeometry.Page? { geometry.currentPage(in: visibleCanvasRect) ?? geometry.pages.first }

    /// Fit whole page, fit page width or fit page height, on the current page.
    func fitPage(_ fit: NoteGeometry.Fit) {
        guard let page = activePage, canvas.bounds.width > 0 else { return }
        centred = false; slide?.invalidate(); slide = nil
        if geometry.hasLegacyPage, page.autoHeight, fit != .height { resetViewport(); return }
        glide(to: geometry.fitting(page, fit, view: canvas.bounds.size))
    }

    /// Brings a page into view at the current zoom (scrolling down to it, or flipping to its row).
    func goToPage(_ sheet: String) {
        guard let page = geometry.page(forSheet: sheet) else { return }
        centred = false; slide?.invalidate(); slide = nil
        if geometry.view.flip { showRow(page.row, animated: true); return }
        var target = viewport
        let size = viewport.visibleSize(canvas.bounds.size)
        target.top = Float(page.rect.minY - NoteGeometry.verticalMargin)
        target.left = Float(page.rect.midX) - size.x / 2
        if page.rect.height + 2 * NoteGeometry.verticalMargin < CGFloat(size.y) { target.top = Float(page.rect.midY) - size.y / 2 }
        glide(to: target)
    }
    func stepPage(_ delta: Int) {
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
        var target = geometry.fitting(probe, .whole, view: canvas.bounds.size)
        // Keep the zoom the reader chose when it is closer than the fit; the row is centred.
        if viewport.zoom > target.zoom {
            target.zoom = viewport.zoom
            let size = target.visibleSize(canvas.bounds.size)
            target.left = Float(r.midX) - size.x / 2; target.top = Float(r.minY - NoteGeometry.verticalMargin)
        }
        if animated { glide(to: target) } else { viewport = target; move(0, 0) }
    }

    /// Eases the view to `target` (or jumps with reduced motion).
    private func glide(to target: Viewport) {
        slide?.invalidate(); slide = nil
        let from = viewport, start = CACurrentMediaTime()
        guard window != nil, !AppPreferences.shared.reducedMotion else { viewport = target; move(0, 0); return }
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
    func setPageView(_ view: NoteGeometry.View) {
        guard let id = model.shownNote, let page = currentSheet else { return }
        model.setPageView(view, for: id)
        if let p = geometry.page(forSheet: page) { flipRow = p.row }
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.fitPage(.whole); self?.goToPage(page) } }
    }
    var pageView: NoteGeometry.View { geometry.view }
    /// Debug control: a scroll gesture's deltas (points) and the fingers coming off.
    func debugScroll(x: Float, y: Float) { canvas.scrollIsMomentum = false; scroll(x: x, y: y) }
    func debugScrollEnd() { scrollEnded() }
    /// The page a new text box goes on: the one most in view.
    var currentPageForText: NoteGeometry.Page? { activePage }

    @objc private func magnifyNote(_ gesture: NSMagnificationGestureRecognizer) {
        if isCanvas {
            switch gesture.state {
            case .began:
                let point = gesture.location(in: canvas)
                guard canvas.bounds.contains(point) else { return }
                canvasSession.viewSize = canvas.bounds.size
                canvasSession.pinchBegan(at: CGPoint(x: point.x, y: canvas.bounds.height - point.y))
            case .changed: canvasSession.pinchChanged(magnification: Double(gesture.magnification))
            default: canvasSession.pinchEnded()
            }
            return
        }
        if gesture.state == .began {
            guard !canvas.isHidden, canvas.bounds.width > 0, canvas.bounds.height > 0 else { return }
            let point = gesture.location(in: canvas)
            guard canvas.bounds.contains(point) else { return }
            centred = false; slide?.invalidate(); slide = nil
            pinchStart = viewport
            pinchAnchor = SIMD2(Float(point.x / canvas.bounds.width),
                                Float(1 - point.y / canvas.bounds.height))
        } else if gesture.state == .changed, let start = pinchStart {
            viewport = start.zoomed(to: start.zoom * Float(max(0.01, 1 + gesture.magnification)),
                                    around: pinchAnchor, pixels: canvas.bounds.size, limits: geometry.zoomRange(view: canvas.bounds.size))
            move(0, 0)
        } else if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
            pinchStart = nil
            // Let go near the page width and the view settles on it.
            if !geometry.hasLegacyPage, !geometry.isCanvas {
                let snapped = limited(viewport.zoom)
                if snapped != viewport.zoom { viewport = viewport.zoomed(to: snapped, around: pinchAnchor, pixels: canvas.bounds.size, limits: geometry.zoomRange(view: canvas.bounds.size)); move(0, 0) }
            }
        }
    }
    @objc func zoomIn() { if isCanvas { canvasSession.step(1) } else { zoom(to: viewport.zoom * NoteGeometry.zoomStep) } }
    @objc func zoomOut() { if isCanvas { canvasSession.step(-1) } else { zoom(to: viewport.zoom / NoteGeometry.zoomStep) } }
    /// The zoom within the limits; within 5% of fitting the current page's width it snaps to the fit (not on the old page, whose
    /// width is the window's own zoom 1).
    private func limited(_ value: Float) -> Float {
        let range = geometry.zoomRange(view: canvas.bounds.size)
        var zoom = min(range.upperBound, max(range.lowerBound, value))
        if !geometry.isCanvas, !geometry.hasLegacyPage, let page = activePage {
            let fit = NoteGeometry.zoom(visibleWidth: Float(page.rect.width + 2 * NoteGeometry.sideMargin), view: canvas.bounds.size)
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
            viewport = viewport.zoomed(to: value, around: SIMD2(0.5, 0.5), pixels: canvas.bounds.size, limits: geometry.zoomRange(view: canvas.bounds.size))
        }
        move(0, 0)
    }
    /// Fit to window: the whole page of a Note (the old page keeps its zoom 1 view); a Canvas fits all its content.
    @objc func fit() { if isCanvas { canvasSession.fitAll() } else { fitPage(.whole) } }

    // MARK: Thumbnail sidebar

    var thumbnailsShown: Bool { stripShown }
    func setThumbnails(_ on: Bool) {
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
        let reference = canvasSize()
        let fit = min(Float(w) / reference.width, Float(h) / reference.viewHeight)
        let view = Viewport(left: Float(page.rect.minX), top: Float(page.rect.minY), zoom: Float(w) / (fit * Float(page.rect.width)))
        let dark = canvas.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        do { try renderer.render(drawing, wet: nil, viewport: view, dark: dark, target: texture) } catch { return nil }
        texture.getBytes(bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        return ctx.makeImage()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if canvasSession.active { canvasSession.viewSize = canvas.bounds.size; applyCamera(canvasSession.camera) }
        requestRedraw()
    }
    func draw(in view: MTKView) {
        guard !linkDriven else { requestRedraw(); return }  // the link owns the drawables
        guard let drawable = view.currentDrawable else { return }
        let taken = live?.engine.take()
        present(drawable, wet: taken?.frame, times: taken?.times ?? [], sent: taken?.sent ?? [], cold: false)
    }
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
