import AppKit
import SyncrCore

/// Owns the window and turns commands into `Workspace` calls. No note state lives here.
@MainActor package final class MainWindowController: NSObject, SidebarDelegate, NSMenuItemValidation, NSWindowDelegate {
    let model: LibraryModel
    let workspace: Workspace
    package let hotkeys = HotkeyStore()
    private lazy var settingsWindow = SettingsWindow(store: hotkeys, host: window)
    private var hotkeyMonitor: Any?
    /// ⌘V on ink: taken only when the pad's selection or clipboard has ink and no text is being edited (or a selection is up).
    private var inkPasteMonitor: Any?
    package let window: NSWindow
    private let sidebar = SidebarView()
    package let notebook: NotebookController
    private let detail: NoteDetailView
    private lazy var companion = CompanionController(model: model, workspace: workspace, notebook: notebook, detail: detail)
    private var displayedDocument: String?
    /// The note the title field was last filled for: a title edit ends after the active note has moved on.
    private var titleNote: String?
    private var documentRevision = ""
    private var freeRevision = ""
    private var pendingReveal: (String, Int)?
    private let sidebarItem: NSSplitViewItem
    private lazy var palettes = CommandPalettes(model: model, workspace: workspace, notebook: notebook, detail: detail, window: window)
    private lazy var router = CommandRouter(model: model, workspace: workspace, notebook: notebook, host: self)
    private lazy var transfer = makeTransfer()
    private let phone: PadLinkBinding
    package var live: LiveInkCoordinator? { phone.live }
    package var link: LinkController? { phone.link }
    private let statusBar = StatusBarView()
    private let titleLeading = TitleBarLeading()
    private let titleTrailing = TitleBarTrailing()
    private var sidebarObservation: NSKeyValueObservation?

    /// The main menu is the executable's (`MainMenu`): it is built again whenever the hotkeys change.
    private let makeMenu: @MainActor (MainWindowController) -> NSMenu

    package init(model: LibraryModel, workspace: Workspace, menu: @escaping @MainActor (MainWindowController) -> NSMenu) {
        makeMenu = menu
        self.model = model
        self.workspace = workspace
        notebook = NotebookController(model: model, workspace: workspace)
        detail = NoteDetailView(model: model)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        let sidebarVC = NSViewController(); sidebarVC.view = sidebar
        let detailVC = NSViewController(); detailVC.view = detail
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarVC)
        sidebarItem.minimumThickness = 200
        sidebarItem.maximumThickness = 420
        sidebarItem.canCollapse = true
        sidebarItem.allowsFullHeightLayout = false
        let split = NSSplitViewController()
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(NSSplitViewItem(viewController: detailVC))
        // File tree | note, with one status bar under both.
        let root = NSViewController()
        let dropView = DocumentDropView()
        root.view = dropView
        root.addChild(split)
        // The line under the title bar, as the bottom bar has one over it.
        let titleLine = ThemedView(); titleLine.topLine = true
        // The page's colour under the split, whose divider would show the title bar's.
        let ground = ThemedView(); ground.fill = Paper.page
        for view in [ground, split.view, statusBar, titleLine] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.view.addSubview(view)
        }
        NSLayoutConstraint.activate([
            split.view.leadingAnchor.constraint(equalTo: root.view.leadingAnchor), split.view.trailingAnchor.constraint(equalTo: root.view.trailingAnchor),
            split.view.topAnchor.constraint(equalTo: root.view.topAnchor), split.view.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: root.view.leadingAnchor), statusBar.trailingAnchor.constraint(equalTo: root.view.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: root.view.bottomAnchor),
            ground.leadingAnchor.constraint(equalTo: split.view.leadingAnchor), ground.trailingAnchor.constraint(equalTo: split.view.trailingAnchor),
            ground.topAnchor.constraint(equalTo: split.view.topAnchor), ground.bottomAnchor.constraint(equalTo: split.view.bottomAnchor),
            titleLine.leadingAnchor.constraint(equalTo: root.view.leadingAnchor), titleLine.trailingAnchor.constraint(equalTo: root.view.trailingAnchor),
            titleLine.topAnchor.constraint(equalTo: root.view.topAnchor), titleLine.heightAnchor.constraint(equalToConstant: 1)
        ])
        phone = PadLinkBinding(model: model, workspace: workspace, notebook: notebook, detail: detail,
                               titleBar: titleTrailing, sidebar: sidebar, hotkeys: hotkeys)
        super.init()
        // Note and canvas files dropped on the window (sidebar, canvas) or the editor are imported and opened.
        dropView.onDrop = { [weak self] urls in self?.importAndOpen(urls) }
        detail.documentEditor.textView.onDocuments = { [weak self] urls in self?.importAndOpen(urls) }
        detail.inkEdit.groupHistory = { [weak self] in self?.notebook.groupHistory($0) }
        window.contentViewController = root
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // The title bar shows it, in one with the bar at the bottom.
        window.backgroundColor = Theme.panel
        window.setContentSize(NSSize(width: 1280, height: 820))
        window.minSize = NSSize(width: 720, height: 480)
        window.center()
        window.delegate = self
        window.setFrameAutosaveName("SyncrMainWindow")
        window.addTitlebarAccessoryViewController(titleLeading)
        window.addTitlebarAccessoryViewController(titleTrailing)
        sidebarObservation = sidebarItem.observe(\.isCollapsed, options: [.initial, .new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.titleLeading.show(collapsed: self.sidebarItem.isCollapsed)
            }
        }
        settingsWindow.onCommand = { [weak self] in self?.run($0) }
        settingsWindow.onImport = { [weak self] in self?.transfer.importFiles() }
        settingsWindow.onVisibility = { [weak self] shown in
            self?.titleLeading.inert = shown; self?.titleTrailing.inert = shown; self?.detail.mode.inert = shown; self?.detail.more.isEnabled = !shown; self?.detail.inkEdit.covered = shown; self?.detail.scrollBar.covered = shown
        }
        settingsWindow.companionContent = { [weak self] in self?.companion.makeSettingsView() }
        settingsWindow.link = { [weak self] in self?.link }
        phone.onChange = { [weak self] in self?.settingsWindow.linkChanged() }
        phone.onToolChange = { [weak self] in self?.showMode() }
        settingsWindow.libraryFolder = { [weak self] in self?.model.folder ?? FileManager.default.homeDirectoryForCurrentUser }
        hotkeys.onChange = { [weak self] in self?.hotkeysChanged() }
        hotkeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.take(key: event, in: event.window) } == true ? nil : event
        }
        inkPasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let taken = MainActor.assumeIsolated {
                guard let self, event.window === self.window, self.window.isKeyWindow, self.window.attachedSheet == nil, !self.settingsWindow.isShown,
                      event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.charactersIgnoringModifiers == "v" else { return false }
                return self.detail.inkEdit.pasteFromKeyboard(responder: self.window.firstResponder)
            }
            return taken ? nil : event
        }
        hotkeysChanged()
        NotificationCenter.default.addObserver(self, selector: #selector(presentationChanged), name: AppPreferences.didChange, object: AppPreferences.shared)

        phone.connect()
        titleLeading.onToggleSidebar = { [weak self] in self?.run(.toggleSidebar) }
        titleLeading.onSearch = { [weak self] in self?.run(.searchNotes) }
        detail.more.onClick = { [weak self] in guard let self else { return }; self.moreMenu(at: self.detail.more) }
        titleTrailing.onPin = { [weak self] in
            self?.attempt { try AppPreferences.shared.update(quietly: true) { $0.keepOnTop.toggle() } }
            self?.showPin()
        }
        showPin()
        titleTrailing.onPhone = { [weak self] in self?.phoneMenu(at: $0) }
        detail.onLiveStatus = { [weak self] in self?.statusBar.show(live: $0) }
        companion.onBudget = { [weak self] text, tip, paused in self?.statusBar.show(budget: text, tooltip: tip, paused: paused) }
        companion.onSay = { [weak self] text in self?.statusBar.show(said: text) }
        sidebar.delegate = self
        detail.onError = { [weak self] in self?.fail($0) }
        detail.onDeleteRefused = { [weak self] id in self?.askToDelete(id) }
        titleTrailing.onBack = { [weak self] in self?.run(.goBack) }
        titleTrailing.onForward = { [weak self] in self?.run(.goForward) }
        detail.mode.shortcut = hotkeys.binding(for: .toggleDrawType)?.compact ?? ""
        detail.mode.onClick = { [weak self] in self?.run(.toggleDrawType) }
        workspace.onChange = { [weak self] in self?.refresh() }
        workspace.onActivate = { [weak self] id in
            guard let self else { return }
            self.detail.flushText(); self.notebook.flushAll()
            self.displayedDocument = nil; self.documentRevision = ""; self.freeRevision = ""; self.detail.openedNote = nil
            self.detail.showDocument(nil, title: ""); self.detail.showFree([])
            if let id { self.detail.resetViewport(); self.model.openAsync(id: id) } else { self.model.clearDrawing() }
        }
        model.onChange = { [weak self] in
            guard let self else { return }
            self.notebook.refreshIndex()
            self.syncNotebook()
            self.detail.noteChanged()
            self.link?.stateChanged()
            if let error = self.model.error { self.fail(NSError(domain: "Syncr", code: 1, userInfo: [NSLocalizedDescriptionKey: error])) }
        }
        notebook.onChange = { [weak self] in
            guard let self else { return }
            self.syncNotebook(); self.detail.refreshTextPreview()
            self.sidebar.update(self.workspace.sidebar, active: self.workspace.active, live: self.link?.liveNote)
        }
        notebook.onState = { [weak self] id in
            guard let self, self.workspace.active == id else { return }
            self.showSaveState(self.notebook.status(note: id))
        }
        notebook.onError = { [weak self] in self?.fail($0) }
        detail.documentEditor.onFind = { [weak self] in self?.findInEditor() }
        detail.documentEditor.onRename = { [weak self] title in
            guard let self, let id = self.titleNote else { return }
            self.notebook.rename(id, to: title)
        }
        detail.onColumnSettled = { [weak self] in self?.companion.refreshPresentation() }
        detail.documentEditor.resolve = { [weak self] in self?.model.notebookIndex.resolve($0) != nil }
        detail.documentEditor.complete = { [weak self] in self?.model.notebookIndex.completions($0).map(\.title) ?? [] }
        detail.documentEditor.slashCommands = notebook.slashCommands
        detail.documentEditor.onAsk = { [weak self] in self?.companion.ask() }
        detail.documentEditor.onSketch = { [weak self] in self?.companion.sketch() }
        detail.documentEditor.onSelected = { [weak self] in self?.companion.prepareSketch() }
        detail.documentEditor.onLink = { [weak self] title in self?.attempt { try self?.notebook.openLink(title) } }
        detail.onCanvasWaypoints = { [weak self] in self?.saveCanvasWaypoints($0) }
        detail.onFreeText = { [weak self] x, y in
            guard let self, let id = self.workspace.active else { return }
            // On a page, the box belongs to the page, which starts at the origin.
            if let g = self.model.drawing?.geometry, g.drawsPaper { self.notebook.addFree(note: id, x: x, y: y, sheet: g.sheetId) }
            else { self.notebook.addFree(note: id, x: x, y: y) }
        }
        detail.onFreeMove = { [weak self] block, x, y in
            guard let self, let id = self.workspace.active, let drawing = self.model.drawing,
                  let mark = drawing.shownFreeBlocks.first(where: { $0.id == block }) else { return }
            self.notebook.moveFree(note: id, block: mark, x: x, y: y)
        }
        companion.onShowSettings = { [weak self] in self?.settingsWindow.show(page: .companion) }
    }

    /// Matches the editors to the shown note. The derived index is refreshed by what changed the library, not here: this also runs
    /// when a new index is published.
    private func syncNotebook() {
        guard let id = workspace.active, model.shownNote == id, let drawing = model.drawing else { companion.observe(); return }
        let block = drawing.textBlocks.first { $0.role == .document && !$0.tombstone }
        let debugNoDocument = LiveInkCoordinator.debugRequested && ProcessInfo.processInfo.environment["SYNCR_MAC_DEBUG_NO_DOCUMENT"] == "1"
        // Only the old page has the document column; pages made since hold free text boxes.
        let show = block != nil || (model.isWritable(id) && !debugNoDocument && !drawing.geometry.isCanvas)
        let opening = displayedDocument != id
        displayedDocument = id
        let title = workspace.title(of: id)
        let width = CGFloat(block?.width ?? 1600)
        let docRevision = "\(id)|\(show)|\(model.isWritable(id))|\(title)|\(width)|\(block?.id ?? "")|\(block?.head.operationId ?? "")"
        if opening || docRevision != documentRevision {
            documentRevision = docRevision; titleNote = id
            detail.showDocument(show ? notebook.document(note: id, block: block) : nil, title: title, width: width, opening: opening)
            if opening { detail.openedNote = id }
            showSaveState(notebook.status(note: id))
        }
        if opening && model.isWritable(id) && show { window.makeFirstResponder(detail.documentEditor.textView) }
        let free = drawing.shownFreeBlocks
        let g = drawing.geometry
        let revision = id + free.map { $0.id + $0.head.operationId }.joined() + g.sheetId
        if revision != freeRevision {
            freeRevision = revision
            detail.showFree(free.map { b in
                return (b.id, CGFloat(b.originX) + CGFloat(b.transform.tx), CGFloat(b.originY) + CGFloat(b.transform.ty), CGFloat(b.width), notebook.document(note: id, block: b))
            })
            detail.onFreeEnd = { [weak self] block in
                if let mark = free.first(where: { $0.id == block }) { self?.notebook.deleteEmptyFree(note: id, block: mark) }
            }
        }
        if let reveal = pendingReveal, reveal.0 == id { pendingReveal = nil; detail.revealText(reveal.1) }
        companion.observe()
    }
    private func openMatch(_ id: String, offset: Int) {
        pendingReveal = (id, offset); workspace.open(id)
        if model.shownNote == id, !model.loading { syncNotebook() }
    }

    private func showSaveState(_ text: String) {
        let words = detail.documentEditor.isHidden ? nil : detail.documentEditor.textView.string.split(whereSeparator: { $0.isWhitespace }).count
        statusBar.show(save: text, words: words)
    }

    /// The title bar's "more" menu: what makes a note or acts on the shown one, then Settings.
    private func moreMenu(at view: NSView) {
        let menu = NSMenu()
        for (command, title) in [(AppCommand.newCanvas, "New Canvas…"), (.renameNote, "Rename"),
                                 (.moveNote, "Move to…"), (.deleteNote, "Delete"), (nil, ""), (.settings, "Settings…")] as [(AppCommand?, String)] {
            guard let command else { menu.addItem(.separator()); continue }
            let item = NSMenuItem(title: title, action: #selector(runMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = command.rawValue
            menu.addItem(item)
        }
        if let id = workspace.active, workspace.activeIsWritable, let shown = model.drawing?.geometry.pattern {
            let background = NSMenu()
            for (title, pattern) in [("Plain", PagePattern.none), ("Dotted", .dots), ("Grid", .grid), ("Lined", .lines)] {
                let item = NSMenuItem(title: title, action: #selector(pickBackground(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = BackgroundChoice(note: id, pattern: pattern)
                item.state = pattern == shown ? .on : .off
                background.addItem(item)
            }
            let parent = NSMenuItem(title: "Background", action: nil, keyEquivalent: "")
            parent.submenu = background
            menu.insertItem(parent, at: 0); menu.insertItem(.separator(), at: 1)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
    }

    private final class BackgroundChoice: NSObject {
        let note: String; let pattern: PagePattern
        init(note: String, pattern: PagePattern) { self.note = note; self.pattern = pattern }
    }
    @objc private func pickBackground(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? BackgroundChoice else { return }
        model.setBackground(id: choice.note, choice.pattern) { [weak self] error in if let error { self?.fail(error) } }
    }

    /// The phone's controls, from the title bar.
    private func phoneMenu(at view: NSView) { phone.phoneMenu(at: view, target: self, action: #selector(runMenu(_:))) }

    package func quit() {
        link?.stop()
        if let hotkeyMonitor { NSEvent.removeMonitor(hotkeyMonitor); self.hotkeyMonitor = nil }
        if let inkPasteMonitor { NSEvent.removeMonitor(inkPasteMonitor); self.inkPasteMonitor = nil }
    }

    @objc private func presentationChanged() {
        detail.refreshTextPreview()
        link?.stateChanged()   // the pen frame's paper follows Ink in margins
        companion.refreshPresentation()
    }

    package func setSidebarCollapsed(_ collapsed: Bool) {
        if AppPreferences.shared.reducedMotion { sidebarItem.isCollapsed = collapsed }
        else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Motion.slow; context.timingFunction = Motion.easeOut; context.allowsImplicitAnimation = true
                sidebarItem.animator().isCollapsed = collapsed
            }
        }
    }

    /// The commands that still act while Settings covers the window: they only turn its pages.
    private static let settingsCommands: Set<AppCommand> = [.settings, .hotkeys, .companionSettings]

    /// A key while Settings is up. Escape closes it; no hotkey reaches the note behind; the rest goes on to the panel.
    private func settingsKey(_ event: NSEvent) -> Bool {
        if settingsWindow.handleKey(event) { return true }
        if event.keyCode == 53, (window.firstResponder as? NSTextView)?.hasMarkedText() != true { settingsWindow.close(); return true }
        guard let command = hotkeys.command(for: event), Self.settingsCommands.contains(command) else { return false }
        run(command)
        return true
    }

    /// File > Close Window (Cmd-W): the Settings panel first, else the key window.
    @objc package func closeWindow(_ sender: Any?) {
        if settingsWindow.isShown, NSApplication.shared.keyWindow === window { settingsWindow.close() }
        else { NSApplication.shared.keyWindow?.performClose(sender) }
    }

    private func showPin() {
        let pinned = AppPreferences.shared.values.keepOnTop
        window.level = pinned ? .floating : .normal
        phone.pairWindow?.level = window.level
        titleTrailing.showPin(pinned)
    }

    private func hotkeysChanged() {
        detail.mode.shortcut = hotkeys.binding(for: .toggleDrawType)?.compact ?? ""
        // Menus and hints reflect the same effective registry used by keyboard dispatch.
        NSApplication.shared.mainMenu = makeMenu(self)
        titleLeading.updateHotkeys(hotkeys)
        titleLeading.show(collapsed: sidebarItem.isCollapsed)
        titleTrailing.updateHotkeys(hotkeys)
        sidebar.updateHotkeys(hotkeys)
        detail.updateHotkeys(hotkeys)
        settingsWindow.reload()
    }
    package func flushBeforeQuit(_ done: @escaping @MainActor (Bool) -> Void) {
        detail.documentEditor.commitTitle()
        detail.flushText()
        notebook.flushAll { [weak self] ok in
            if !ok { self?.showSaveState("Not saved: your changes are still here. Check the library folder before you close.") }
            guard let self else { done(ok); return }
            self.model.drainNotebookWork { done(ok) }
        }
    }
    private var activeEditor: DocumentEditor {
        (window.firstResponder as? MarkdownTextView)?.superview as? DocumentEditor ?? detail.documentEditor
    }
    /// Cmd-W and the close button put the window away, its edits saved; Syncr and the phone link go on until Quit.
    package func windowShouldClose(_ sender: NSWindow) -> Bool {
        settingsWindow.close()
        flushBeforeQuit { [weak self] ok in if ok { self?.window.orderOut(nil) } }
        return false
    }
    /// Brings the window back: the Dock icon, or anything that needs it seen.
    package func reveal() {
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    package func show() {
        refresh()
        link?.start()
        phone.linkChanged()
        #if SYNCR_DEBUG_CONTROL
        startDebugControl()
        #endif
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        if let id = workspace.active { model.openAsync(id: id) }
        if let error = model.error { fail(NSError(domain: "Syncr", code: 1, userInfo: [NSLocalizedDescriptionKey: error])) }
    }

    private func refresh() {
        notebook.refreshIndex()
        live?.syncTarget()
        link?.stateChanged()
        sidebar.update(workspace.sidebar, active: workspace.active, live: link?.liveNote)
        titleTrailing.show(canGoBack: !workspace.back.isEmpty, canGoForward: !workspace.forward.isEmpty)
        showMode()
        if let id = workspace.active {
            window.title = workspace.title(of: id)
            detail.show(title: workspace.title(of: id))
        } else {
            window.title = "Syncr"
            detail.show(title: nil)
            statusBar.show(save: "", words: nil)
        }
    }

    private func showMode() {
        detail.more.isHidden = workspace.active == nil
        detail.mode.show(typing: workspace.active.map { _ in link?.tools.tool == .typing }, readOnly: workspace.active.map { workspace.isReadOnly($0) } ?? false)
        // The button says what the page takes: in Draw the cursor inks and nothing is typed.
        detail.setDrawing(workspace.activeIsWritable && link != nil && link?.tools.tool != .typing)
        phone.syncBar()
    }

    package func fail(_ error: Error) {
        if live?.debug == true { FileHandle.standardError.write(Data("link: error \(error.localizedDescription)\n".utf8)) }
        if !window.isVisible { reveal() }
        SheetDialog.error(error, over: window)
    }
    private func attempt(_ work: () throws -> Void) { do { try work() } catch { fail(error) } }

    // MARK: Commands

    /// A key for `target`, before the menus and the views get it. True when it is dealt with here.
    package func take(key event: NSEvent, in target: NSWindow?) -> Bool {
        // Cmd-Delete deletes to the start of the line while text is being edited (the note, the title, a filter, a sheet). File > Delete Note
        // would take it first.
        if let text = target?.firstResponder as? NSTextView, text.isEditable, KeyBinding(event: event) == KeyBinding("\u{7f}") { text.keyDown(with: event); return true }
        guard target === window, window.isKeyWindow, window.attachedSheet == nil else { return false }
        if settingsWindow.isShown { return settingsKey(event) }
        if event.keyCode == 53, detail.companionPage.letGo() { return true }
        // Esc stops Syncr, after the slash menu, letters being composed, the lasso and a field that has the keys (title, filter, reply line) have had it.
        let typing = target?.firstResponder as? NSTextView
        if event.keyCode == 53, companion.working, !detail.documentEditor.menuOpen, typing?.hasMarkedText() != true, typing?.isFieldEditor != true { companion.stopWriting(); return true }
        guard let command = hotkeys.command(for: event) else { return false }
        if command.padTool != nil { return phone.toolKey(command, event, in: window) }
        guard workspace.availableCommands().contains(command) else { return false }
        if !event.isARepeat || [.zoomIn, .zoomOut].contains(command) { run(command) }
        return true
    }

    @objc package func runMenu(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let command = AppCommand(rawValue: raw) {
            // A command given with the window away brings it back; the phone link's switches work without it.
            if !window.isVisible && ![.phoneLink, .followPhone].contains(command) { reveal() }
            run(command)
        }
    }

    package func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let raw = item.representedObject as? String, let command = AppCommand(rawValue: raw) else { return true }
        if [.undo, .redo].contains(command), let field = NSApplication.shared.keyWindow?.firstResponder as? NSTextView, field.isFieldEditor {
            return command == .undo ? field.undoManager?.canUndo == true : field.undoManager?.canRedo == true
        }
        if settingsWindow.isShown && !Self.settingsCommands.contains(command) { return false }
        // A sheet is answered first: its keys must not reach the note behind it.
        if window.attachedSheet != nil { return false }
        switch command {
        case .toggleSidebar: item.title = sidebarItem.isCollapsed ? "Show Left Sidebar" : "Hide Left Sidebar"
        case .toggleCompanionOff:
            let off = companion.isCompanionOffForActiveNote
            item.title = off ? "Turn Companion On for This Note" : "Turn Companion Off for This Note"
            item.state = off ? .on : .off
        default: break
        }
        if let link {
            if command == .phoneLink { item.state = link.enabled ? .on : .off }
            if command == .followPhone { item.state = link.follow ? .on : .off }
        }
        return workspace.availableCommands().contains(command)
    }

    func run(_ command: AppCommand) { router.run(command) }

    #if SYNCR_DEBUG_CONTROL
    /// Debug only (`SYNCR_MAC_DEBUG_AUTOREPLAY=1` with the replay flag): makes a note and runs three
    /// replays unattended, for launching without a driver for the GUI. Pair with a disposable library.
    package func debugAutoReplay() {
        guard let live, live.debug, ProcessInfo.processInfo.environment["SYNCR_MAC_DEBUG_AUTOREPLAY"] == "1" else { return }
        attempt { _ = try workspace.newNote() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.detail.documentView()
            if let path = ProcessInfo.processInfo.environment["SYNCR_MAC_DEBUG_DOCUMENT"], let text = try? String(contentsOfFile: path, encoding: .utf8) {
                self.detail.documentEditor.debugSetText(text); self.detail.flushText()
            }
        }
        for (delay, kind) in [(1.0, ReplayKind.pen), (4.0, .highlighter)] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { live.replay(kind) } }
        }
        // The same pen replay again while the view pans: text and ink must change viewport together.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
            MainActor.assumeIsolated { self?.detail.debug.panStart(seconds: 2.5); live.replay(.pen) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 13.5) { [weak self] in
            MainActor.assumeIsolated {
                if let report = self?.detail.debug.panReport() { FileHandle.standardError.write(Data((report + "\n").utf8)) }
            }
        }
    }
    #endif

    /// What the command palette shows beside a command's name.
    private func detail(of command: AppCommand) -> String {
        switch command {
        case .phoneLink: link.map { $0.enabled ? "on" : "off" } ?? ""
        case .followPhone: link.map { $0.follow ? "on" : "off" } ?? ""
        default: hotkeys.binding(for: command)?.compact ?? ""
        }
    }

    #if SYNCR_DEBUG_CONTROL
    /// Debug control only: forgets every paired phone, as Forget Phone does for one.
    func debugForgetAllPhones() {
        guard let link else { return }
        for phone in link.store.all { link.forget(phoneId: phone.phoneId) }
        phone.linkChanged()
    }

    private var debugControl: DebugControl?
    private func startDebugControl() {
        guard let live, let link, live.debug, let path = ProcessInfo.processInfo.environment["SYNCR_MAC_DEBUG_CONTROL"], !path.isEmpty else { return }
        debugControl = DebugControl(path: path, model: model, workspace: workspace, live: live, link: link, detail: detail, notebook: notebook, companion: companion,
                                    notebookAction: { [weak self] action, argument in
                                        guard let self else { return }
                                        switch action {
                                        case "command": if let command = AppCommand(rawValue: argument) { self.run(command) }
                                        case "pair-shot": self.phone.pairWindow?.writeSnapshot(to: argument)
                                        case "settings": self.settingsWindow.show(page: .init(rawValue: argument))
                                        case "palette": self.palettes.palette.debugQuery(argument)
                                        case "accept": self.palettes.palette.debugAccept()
                                        case "tag-open": self.sidebarOpen(note: "tag:" + argument)
                                        case "scrollby": self.debugScroll(argument)
                                        default: break
                                        }
                                    }, forgetPhones: { [weak self] in self?.debugForgetAllPhones() })
    }
    #endif

    private func flushText() { detail.flushText(); notebook.flushAll() }

    #if SYNCR_DEBUG_CONTROL
    /// Debug control only: scrolls the note view without a pointer (`scrollby <x> <y>`, points).
    private func debugScroll(_ argument: String) {
        let words = argument.split(separator: " ").map(String.init)
        if words.count == 2, let x = Float(words[0]), let y = Float(words[1]) {
            detail.debug.scroll(x: x, y: y)
            FileHandle.standardError.write(Data("link: ack scrollby\n".utf8))
        }
    }
    #endif

    /// Shift-Cmd-N and the palette's "New canvas…": a name and nothing else, then the canvas opens.
    private func newCanvas() {
        SheetDialog.prompt(over: window, title: "New canvas", initial: model.nextUntitledCanvas(), placeholder: "Canvas name", ok: "Create") { [weak self] name in
            guard let self, let name else { return }
            attempt { _ = try workspace.newCanvas(title: name) }
        }
    }

    private func saveCanvasWaypoints(_ list: [Waypoint]) {
        guard let id = workspace.active else { return }
        model.editNote(id: id, work: { try CanvasCommands.setWaypoints($0, list, newId: { newId() }) }, completion: { [weak self] result in
            switch result { case .success(let snapshot): self?.model.publishText(snapshot); case .failure(let error): self?.fail(error) }
        })
    }

    private func newNotebook() {
        SheetDialog.prompt(over: window, title: "New notebook", initial: "", placeholder: "Notebook name", ok: "Create") { [weak self] name in
            guard let self, let name else { return }
            attempt { try workspace.createNotebook(name) }
        }
    }

    /// The one question before a delete, which nothing can undo. Return and Esc keep the note.
    private func askToDelete(_ id: String) {
        guard workspace.note(id) != nil else { return }
        let detail = link?.phoneName.map { "It goes from this Mac and from \($0). Nothing can bring it back." } ?? "Nothing can bring it back."
        SheetDialog.confirm(over: window, title: "Delete “\(workspace.title(of: id))” for good?", detail: detail, ok: "Delete for good",
                            destructive: true, keeps: true, cancel: "Keep it") { [weak self] ok in
            guard ok, let self else { return }
            attempt { try workspace.delete(id) }
        }
    }

    private func rename(note id: String) {
        if !sidebarItem.isCollapsed, workspace.filter.isEmpty { sidebar.beginRename(note: id); return }
        SheetDialog.prompt(over: window, title: "Rename note", initial: workspace.title(of: id), placeholder: "Untitled", ok: "Rename") { [weak self] title in
            if let title { self?.notebook.rename(id, to: title) }
        }
    }

    // MARK: Import and folder

    private func makeTransfer() -> LibraryTransfer {
        let transfer = LibraryTransfer(model: model, workspace: workspace, notebook: notebook, detail: detail, window: window,
                                       flush: { [weak self] done in self?.flushBeforeQuit(done) },
                                       fail: { [weak self] in self?.fail($0) })
        transfer.onFolderChanged = { [weak self] in self?.link?.libraryFolderChanged() }
        return transfer
    }

    /// Finder's Open, a drop and the Import panel.
    package func importAndOpen(_ urls: [URL]) { reveal(); transfer.importAndOpen(urls) }
    package func importAndOpen(_ url: URL) { reveal(); transfer.importAndOpen(url) }

    // MARK: SidebarDelegate

    package func sidebarOpen(note id: String) {
        if id.hasPrefix("tag:") { palettes.tagged(String(id.dropFirst(4))) } else { workspace.open(id) }
    }
    package func sidebarSelectNotebook(_ name: String?) { workspace.selectNotebook(name) }
    package func sidebarFilterChanged(_ text: String) { workspace.filter = text; refresh() }
    package func sidebarExpanded(_ key: String, _ expanded: Bool) { workspace.setExpanded(key, expanded) }
    package func sidebarNewNote() { run(.newNote) }
    package func sidebarNewNotebook() { newNotebook() }
    package func sidebarRename(note id: String, to title: String) { notebook.rename(id, to: title); refresh() }
    package func sidebarRename(notebook name: String, to new: String) {
        if new.trimmingCharacters(in: .whitespaces) != name { attempt { try workspace.renameNotebook(name, to: new) } }
        refresh()
    }
    package func sidebarMove(note id: String, to notebook: String?) { attempt { try workspace.move(id, to: notebook) } }
    package func sidebarDelete(note id: String) { askToDelete(id) }
    package func sidebarDelete(notebook name: String) {
        SheetDialog.confirm(over: window, title: "Delete notebook “\(name)”?", detail: "Its notes move to the Inbox.", ok: "Delete Notebook", destructive: true) { [weak self] ok in
            guard ok, let self else { return }
            attempt { try workspace.deleteNotebook(name) }
        }
    }
    package func sidebarPutAway(note id: String) { attempt { try workspace.putAway(id) } }
    package func sidebarNotebookNames() -> [String] { model.notebooks.map(\.name) }
}

// MARK: Command host

extension MainWindowController: CommandHost {
    package var companionCommands: any CommandCompanion { companion }
    package var noteView: any CommandNoteView { detail }
    package var sidebarCollapsed: Bool { sidebarItem.isCollapsed }
    package var fieldEditor: NSTextView? {
        guard let field = NSApplication.shared.keyWindow?.firstResponder as? NSTextView, field.isFieldEditor else { return nil }
        return field
    }
    package func editorShortcut(_ name: String) { activeEditor.shortcut(name) }
    package func findInEditor() { palettes.find(in: activeEditor) }

    package func open(_ screen: CommandScreen) {
        switch screen {
        case .settings: settingsWindow.show()
        case .hotkeys: settingsWindow.show(page: .hotkeys)
        case .pairPhone: phone.showPairWindow()
        case .commandPalette: palettes.commands(hint: { [weak self] in self?.detail(of: $0) ?? "" }, run: { [weak self] in self?.run($0) })
        case .tags: palettes.tags()
        case .outline: palettes.outline()
        case .quickSwitcher: palettes.switcher()
        case .searchNotes: palettes.searchNotes(open: { [weak self] in self?.openMatch($0, offset: $1) })
        case .slashMenu: palettes.slashCommands()
        case .moveNote: palettes.moveToNotebook(fail: { [weak self] in self?.fail($0) })
        case .delete(let id): askToDelete(id)
        case .forgetPhone: if let link { palettes.forgetPhone(link, forgotten: { [weak self] in self?.phone.linkChanged() }) }
        case .newCanvas: newCanvas()
        case .newNotebook: newNotebook()
        case .rename(let id): rename(note: id)
        case .importMarkdown: transfer.importMarkdown()
        case .exportMarkdown: transfer.exportMarkdown()
        case .importCopy: transfer.importNote()
        case .exportCopy: transfer.exportCopy()
        case .chooseFolder: transfer.chooseFolder()
        }
    }
}
