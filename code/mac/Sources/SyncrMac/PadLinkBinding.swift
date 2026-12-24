import AppKit
import SyncrCore

/// The phone link and its pad, wired to the window: makes the live-ink engine and the link, connects them to the note view and the
/// pad tool bar, and shows their state in the title bar and sidebar.
@MainActor final class PadLinkBinding {
    private let model: LibraryModel
    private let workspace: Workspace
    private let notebook: NotebookController
    private let detail: NoteDetailView
    private let titleBar: TitleBarTrailing
    private let sidebar: SidebarView
    private let hotkeys: HotkeyStore
    private(set) var live: LiveInkCoordinator?
    private(set) var link: LinkController?
    private(set) var pairWindow: PairingWindowController?

    /// The link's state changed (the Connection page of Settings).
    var onChange: (() -> Void)?
    /// The shared tool changed, here or on the phone.
    var onToolChange: (() -> Void)?

    init(model: LibraryModel, workspace: Workspace, notebook: NotebookController, detail: NoteDetailView,
         titleBar: TitleBarTrailing, sidebar: SidebarView, hotkeys: HotkeyStore) {
        self.model = model; self.workspace = workspace; self.notebook = notebook; self.detail = detail
        self.titleBar = titleBar; self.sidebar = sidebar; self.hotkeys = hotkeys
    }

    /// Makes the engine and the link when there is a GPU.
    func connect() {
        guard let device = detail.device else { return }
        let live = LiveInkCoordinator(model: model, workspace: workspace, device: device)
        self.live = live
        detail.attach(live)
        let link = LinkController(model: model, workspace: workspace, live: live)
        self.link = link
        link.onStatus = { [weak self] in self?.linkChanged() }
        link.settle = { [weak self] id in
            guard let self else { return false }
            return await notebook.settle(id, penDown: { self.live?.engine.strokeOpen == true || NSEvent.pressedMouseButtons != 0 },
                                         flushShown: { self.detail.flushText() })
        }
        detail.padBar.attach(link.tools)
        detail.attach(link.tools)
        detail.padBar.bindings = { [weak self] in self?.hotkeys.binding(for: $0) }
        detail.padBar.onUndo = { [weak self] in self?.history(redo: false) }
        detail.padBar.onRedo = { [weak self] in self?.history(redo: true) }
        detail.padBar.onMore = { [weak self] in self?.moreMenu(at: $0) }
        link.tools.onChange = { [weak self] in self?.detail.padBar.refresh(); self?.onToolChange?() }
        link.onPadHistory = { [weak self] in self?.history(redo: $0) }
        link.onPadPath = { [weak self] in self?.detail.padPath($0) }
        link.textLayout = { [weak self] lines, cards in self?.detail.padLayout(lines: lines, cards: cards) }
        detail.onTextLayoutChanged = { [weak link] in link?.layoutChanged() }
        detail.inkEdit.tool = { [weak link] in link?.tools.state.tool.rawValue ?? "pen" }
        detail.inkEdit.lassoBox = { [weak link] in link?.tools.state.lassoBox ?? false }
        detail.inkEdit.onSelection = { [weak link] in link?.padSelected(note: $0, ids: $1) }
        link.onPairing = { [weak self] in self?.detail.showPairing($0); self?.pairWindow?.pairingChanged($0) }
        link.onPaired = { [weak self] in self?.pairWindow?.phonePaired($0) }
        link.consentWindow = { [weak self] in self?.detail.window }
    }

    func linkChanged() {
        guard let link else {
            titleBar.showPhone(colour: Theme.muted, tip: "No phone link")
            return
        }
        workspace.hasPairedPhones = link.hasPairedPhones
        syncBar()
        if !link.toolsOn && !detail.drawingMode { detail.inkEdit.padEnded() }
        let colour: NSColor = switch link.status { case .connected: Theme.connected; case .off: Theme.muted; default: Theme.disconnected }
        titleBar.showPhone(colour: colour, tip: link.statusText)
        sidebar.update(workspace.sidebar, active: workspace.active, live: link.liveNote)
        onChange?()
    }

    // MARK: Pad tool bar (tablet-tools-v1 B)

    /// The bar is for the phone's pen in Tablet mode and for the cursor in Draw mode.
    private var barShown: Bool { link?.toolsOn == true || detail.drawingMode }

    func syncBar() {
        detail.padBar.setShown(barShown, reducedMotion: AppPreferences.shared.reducedMotion)
        if barShown { refreshHistory() }
    }

    /// A key that is bound to a pad tool. A bare key acts only while the bar is showing and no text is being edited; a key the user
    /// rebound to a modified chord works always. Returns whether the key was taken.
    func toolKey(_ command: AppCommand, _ event: NSEvent, in window: NSWindow) -> Bool {
        guard let link, let tool = command.padTool else { return false }
        let bare = hotkeys.binding(for: command)?.modifiers == 0
        /// A field editor or a text view that takes typing holds the first responder.
        let editingText = (window.firstResponder as? NSTextView)?.isEditable == true
        if bare && (!barShown || editingText) { return false }
        if !event.isARepeat { link.tools.choose(tool) }
        return true
    }

    /// The pad's Undo or Redo, or the bar's: one step on the note the pad is writing into.
    private func history(redo: Bool) {
        guard let id = workspace.active, workspace.activeIsWritable else { return }
        notebook.undoStep(note: id, redo: redo)
        refreshHistory()
    }

    private var historyProbe: DispatchWorkItem?
    /// Dims the bar's Undo and Redo when the note has nothing to take back or put back (read off the main thread, settled a moment).
    private func refreshHistory() {
        historyProbe?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.barShown, let id = self.workspace.active else { return }
                self.model.readNote(id: id, work: { note in
                    let s = try note.snapshot()
                    return (s.undoTarget != nil, s.redoTarget != nil)
                }, completion: { [weak self] result in
                    guard let self, case .success(let (undo, redo)) = result else { return }
                    self.detail.padBar.canUndo = undo; self.detail.padBar.canRedo = redo
                })
            }
        }
        historyProbe = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// The pad's own switches, as the phone's pad bar has them. Only the phone can change these today, so they are shown, not
    /// offered: Trackpad or Pen, and whether the pad maps onto the pen frame or the whole view.
    private func moreMenu(at view: NSView) {
        guard let link else { return }
        let menu = NSMenu()
        func line(_ title: String) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        line("Phone as: " + (link.trackpadOn ? "Trackpad" : "Pen"))
        if let mode = link.padMode {
            line("Phone shows: " + (mode.local ? "Part of the page" : "Whole window"))
        }
        menu.addItem(.separator())
        line("Change these on the phone")
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.width + 6, y: 0), in: view)
    }

    /// The phone's controls, from the title bar's glyph. Choosing one runs `action` on `target`, the command sent
    /// as the item's represented object.
    func phoneMenu(at view: NSView, target: AnyObject, action: Selector) {
        let menu = NSMenu()
        for command in [AppCommand.pairPhone, .phoneLink, .followPhone, .forgetPhone] {
            let item = NSMenuItem(title: command.title, action: action, keyEquivalent: "")
            item.target = target
            item.representedObject = command.rawValue
            menu.addItem(item)
        }
        if let link {
            menu.insertItem(.separator(), at: 0)
            let state = NSMenuItem(title: link.statusText, action: nil, keyEquivalent: "")
            state.isEnabled = false
            menu.insertItem(state, at: 0)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.height + 4 : -4), in: view)
    }

    func showPairWindow() {
        guard let link else { return }
        let controller = pairWindow ?? PairingWindowController(link: link)
        pairWindow = controller
        controller.level = detail.window?.level ?? .normal
        controller.show()
    }
}
