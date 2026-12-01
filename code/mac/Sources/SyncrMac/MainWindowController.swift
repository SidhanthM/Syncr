import AppKit
import SyncrCore

/// Owns the window and turns commands into `Workspace` calls. No note state lives here.
@MainActor package final class MainWindowController: NSObject, SidebarDelegate, NSMenuItemValidation, NSWindowDelegate {
    let model: LibraryModel
    let workspace: Workspace
    package let hotkeys = HotkeyStore()
    private lazy var settingsWindow = SettingsWindow(store: hotkeys)
    private var hotkeyMonitor: Any?
    /// ⌘V on ink: taken only when the pad's selection or clipboard has ink and no text is being edited (or a selection is up).
    private var inkPasteMonitor: Any?
    let window: NSWindow
    private let sidebar = SidebarView()
    let notebook: NotebookController
    private let detail: NoteDetailView
    private lazy var companion = CompanionController(model: model, workspace: workspace, notebook: notebook, detail: detail)
    private var displayedDocument: String?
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
    private let ribbon = RibbonView()
    private let statusBar = StatusBarView()
    private lazy var leftSidebarToggle = SidebarToggle { [weak self] in self?.run(.toggleSidebar) }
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
        // Ribbon | file tree | note, with one status bar under all of it.
        let root = NSViewController()
        let dropView = DocumentDropView()
        root.view = dropView
        root.addChild(split)
        for view in [ribbon, split.view, statusBar] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.view.addSubview(view)
        }
        NSLayoutConstraint.activate([
            ribbon.leadingAnchor.constraint(equalTo: root.view.leadingAnchor), ribbon.topAnchor.constraint(equalTo: root.view.topAnchor),
            ribbon.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            split.view.leadingAnchor.constraint(equalTo: ribbon.trailingAnchor), split.view.trailingAnchor.constraint(equalTo: root.view.trailingAnchor),
            split.view.topAnchor.constraint(equalTo: root.view.topAnchor), split.view.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: root.view.leadingAnchor), statusBar.trailingAnchor.constraint(equalTo: root.view.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: root.view.bottomAnchor)
        ])
        phone = PadLinkBinding(model: model, workspace: workspace, notebook: notebook, detail: detail,
                               ribbon: ribbon, statusBar: statusBar, sidebar: sidebar, hotkeys: hotkeys)
        super.init()
        // Note and canvas files dropped on the window (sidebar, canvas) or the editor are imported and opened.
        dropView.onDrop = { [weak self] urls in self?.importAndOpen(urls) }
        detail.documentEditor.textView.onDocuments = { [weak self] urls in self?.importAndOpen(urls) }
        detail.inkEdit.groupHistory = { [weak self] in self?.notebook.groupHistory($0) }
        window.contentViewController = root
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = Theme.panel
        window.setContentSize(NSSize(width: 1280, height: 820))
        window.minSize = NSSize(width: 720, height: 480)
        window.center()
        window.delegate = self
        window.setFrameAutosaveName("SyncrMainWindow")
        window.addTitlebarAccessoryViewController(leftSidebarToggle)
        sidebarObservation = sidebarItem.observe(\.isCollapsed, options: [.initial, .new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.leftSidebarToggle.show(collapsed: self.sidebarItem.isCollapsed)
            }
        }
        settingsWindow.onCommand = { [weak self] in self?.run($0) }
        settingsWindow.companionContent = { [weak self] in self?.companion.makeSettingsView() }
        settingsWindow.libraryFolder = { [weak self] in self?.model.folder ?? FileManager.default.homeDirectoryForCurrentUser }
        ribbon.onSettings = { [weak self] in self?.run(.settings) }
        hotkeys.onChange = { [weak self] in self?.hotkeysChanged() }
        hotkeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated {
                guard let self, event.window === self.window, self.window.isKeyWindow,
                      self.window.attachedSheet == nil,
                      let command = self.hotkeys.command(for: event) else { return false }
                if command.padTool != nil { return self.phone.toolKey(command, event, in: self.window) }
                guard self.workspace.availableCommands().contains(command) else { return false }
                if !event.isARepeat || [.zoomIn, .zoomOut].contains(command) { self.run(command) }
                return true
            }
            return handled ? nil : event
        }
        inkPasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let taken = MainActor.assumeIsolated {
                guard let self, event.window === self.window, self.window.isKeyWindow, self.window.attachedSheet == nil,
                      event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.charactersIgnoringModifiers == "v" else { return false }
                return self.detail.inkEdit.pasteFromKeyboard(responder: self.window.firstResponder)
            }
            return taken ? nil : event
        }
        hotkeysChanged()
        NotificationCenter.default.addObserver(self, selector: #selector(presentationChanged), name: AppPreferences.didChange, object: AppPreferences.shared)

        phone.connect()
        ribbon.onFiles = { [weak self] in self?.run(.toggleSidebar) }
        ribbon.onSearch = { [weak self] in self?.run(.searchNotes) }
        ribbon.onDaily = { [weak self] in self?.run(.dailyNote) }
        ribbon.onPhone = { [weak self] in self?.phoneMenu(at: $0) }
        statusBar.onPhone = { [weak self] in self?.phoneMenu(at: $0) }
        detail.onLiveStatus = { [weak self] in self?.statusBar.show(live: $0) }
        companion.onBudget = { [weak self] text, tip, paused in self?.statusBar.show(budget: text, tooltip: tip, paused: paused) }
        sidebar.delegate = self
        detail.onError = { [weak self] in self?.fail($0) }
        detail.onAddPageAtEnd = { [weak self] in
            if self?.reading == true { return }
            if self?.live?.debug == true { FileHandle.standardError.write(Data("link: pull-add\n".utf8)) }
            self?.addPage(after: self?.model.drawing?.geometry.pages.last?.sheetId)
        }
        detail.onPageAction = { [weak self] action, ids in if self?.reading != true { self?.pageAction(action, ids) } }
        detail.onMovePages = { [weak self] ids, after in if self?.reading != true { self?.movePages(ids, after: after) } }
        detail.tabBar.onSelect = { [weak self] in self?.workspace.activate($0) }
        detail.tabBar.onClose = { [weak self] in self?.workspace.closeTab($0) }
        detail.tabBar.onToggleReading = { [weak self] in self?.run(.toggleReading) }
        workspace.onChange = { [weak self] in self?.refresh() }
        workspace.onActivate = { [weak self] id in
            guard let self else { return }
            self.detail.flushText(); self.notebook.flushAll()
            self.displayedDocument = nil; self.documentRevision = ""; self.freeRevision = ""
            self.detail.showDocument(nil, title: ""); self.detail.showFree([])
            if let id { self.detail.resetViewport(opening: true); self.model.openAsync(id: id) } else { self.model.clearDrawing() }
        }
        model.onChange = { [weak self] in
            guard let self else { return }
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
            guard let self, let id = self.workspace.active else { return }
            self.notebook.rename(id, to: title)
        }
        detail.documentEditor.onColumn = { [weak self] left, right in
            do { try AppPreferences.shared.update { if let left { $0.columnLeft = Double(left) }; if let right { $0.columnRight = Double(right) } } }
            catch { self?.fail(error) }
        }
        detail.documentEditor.resolve = { [weak self] in self?.model.notebookIndex.resolve($0) != nil }
        detail.documentEditor.complete = { [weak self] in self?.model.notebookIndex.completions($0).map(\.title) ?? [] }
        detail.documentEditor.slashCommands = notebook.slashCommands
        detail.documentEditor.onAsk = { [weak self] draw in self?.companion.ask(draw: draw) }
        detail.documentEditor.onLink = { [weak self] title, newTab in self?.attempt { try self?.notebook.openLink(title, newTab: newTab) } }
        detail.onCanvasWaypoints = { [weak self] in self?.saveCanvasWaypoints($0) }
        detail.onFreeText = { [weak self] x, y in
            guard let self, !self.reading, let id = self.workspace.active else { return }
            // On a page, the box belongs to the page under the click and sits where it was clicked on that page.
            if let g = self.model.drawing?.geometry, g.drawsPaper, let page = g.page(at: CGPoint(x: x, y: y)) {
                self.notebook.addFree(note: id, x: x - page.rect.minX, y: y - page.rect.minY, sheet: page.sheetId)
            } else { self.notebook.addFree(note: id, x: x, y: y) }
        }
        detail.onFreeMove = { [weak self] index, x, y in
            guard let self, !self.reading, let id = self.workspace.active, let drawing = self.model.drawing else { return }
            let blocks = drawing.shownFreeBlocks
            if index < blocks.count {
                let o = drawing.geometry.origin(ofSheet: blocks[index].sheetId)
                self.notebook.moveFree(note: id, block: blocks[index], x: x - o.x, y: y - o.y)
            }
        }
        companion.onShowSettings = { [weak self] in self?.settingsWindow.show(page: .companion) }
    }

    private func syncNotebook() {
        notebook.refreshIndex()
        guard let id = workspace.active, model.shownNote == id, let drawing = model.drawing else { companion.observe(); return }
        let block = drawing.textBlocks.first { $0.role == .document && !$0.tombstone }
        let debugNoDocument = LiveInkCoordinator.debugRequested && ProcessInfo.processInfo.environment["SYNCR_MAC_DEBUG_NO_DOCUMENT"] == "1"
        // Only the old page has the document column; pages made since hold free text boxes.
        let show = block != nil || (model.isWritable(id) && !debugNoDocument && drawing.geometry.hasLegacyPage)
        let opening = displayedDocument != id
        displayedDocument = id
        let title = workspace.title(of: id)
        let width = CGFloat(block?.width ?? 1600)
        let docRevision = "\(id)|\(show)|\(model.isWritable(id))|\(title)|\(width)|\(block?.id ?? "")|\(block?.head.operationId ?? "")"
        if opening || docRevision != documentRevision {
            documentRevision = docRevision
            detail.showDocument(show ? notebook.document(note: id, block: block) : nil, title: title, width: width, opening: opening)
            showSaveState(notebook.status(note: id))
        }
        if opening && model.isWritable(id) && !reading && show { window.makeFirstResponder(detail.documentEditor.textView) }
        let free = drawing.shownFreeBlocks
        let g = drawing.geometry
        let revision = id + free.map { $0.id + $0.head.operationId }.joined() + g.pages.map { "\($0.sheetId)\($0.rect.minX),\($0.rect.minY)" }.joined()
        if revision != freeRevision {
            freeRevision = revision
            detail.showFree(free.map { b in
                let o = g.origin(ofSheet: b.sheetId)
                return (CGFloat(b.originX) + CGFloat(b.transform.tx) + o.x, CGFloat(b.originY) + CGFloat(b.transform.ty) + o.y, CGFloat(b.width), notebook.document(note: id, block: b))
            })
            detail.onFreeEnd = { [weak self] index in
                if index < free.count { self?.notebook.deleteEmptyFree(note: id, block: free[index]) }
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

    /// The phone's controls, from the ribbon or the status bar's pill.
    private func phoneMenu(at view: NSView) { phone.phoneMenu(at: view, target: self, action: #selector(runMenu(_:))) }

    package func quit() {
        link?.stop()
        if let hotkeyMonitor { NSEvent.removeMonitor(hotkeyMonitor); self.hotkeyMonitor = nil }
        if let inkPasteMonitor { NSEvent.removeMonitor(inkPasteMonitor); self.inkPasteMonitor = nil }
    }

    @objc private func presentationChanged() {
        detail.refreshTextPreview()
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

    private func hotkeysChanged() {
        // Menus and hints reflect the same effective registry used by keyboard dispatch.
        NSApplication.shared.mainMenu = makeMenu(self)
        leftSidebarToggle.shortcut = hotkeys.binding(for: .toggleSidebar)?.compact ?? ""
        leftSidebarToggle.show(collapsed: sidebarItem.isCollapsed)
        ribbon.updateHotkeys(hotkeys)
        sidebar.updateHotkeys(hotkeys)
        detail.updateHotkeys(hotkeys)
        settingsWindow.reload()
    }
    package func flushBeforeQuit(_ done: @escaping @MainActor (Bool) -> Void) {
        detail.flushText()
        notebook.flushAll { [weak self] ok in
            if !ok { self?.showSaveState("Not saved: edits retained; fix the write error before closing") }
            guard let self else { done(ok); return }
            self.model.drainNotebookWork { done(ok) }
        }
    }
    private var activeEditor: DocumentEditor {
        (window.firstResponder as? MarkdownTextView)?.superview as? DocumentEditor ?? detail.documentEditor
    }
    private var closingReady = false
    package func windowShouldClose(_ sender: NSWindow) -> Bool {
        if closingReady { return true }
        flushBeforeQuit { [weak self] ok in if ok { self?.closingReady = true; self?.window.performClose(nil) } }
        return false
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
        detail.tabBar.update(workspace.tabs.map { TabInfo(id: $0, title: workspace.title(of: $0), readOnly: workspace.isReadOnly($0)) },
                             active: workspace.active)
        detail.setReading(workspace.activeIsReading)
        detail.tabBar.showMode(reading: workspace.active.map { workspace.isReading($0) })
        if let id = workspace.active {
            window.title = workspace.title(of: id)
            detail.show(title: workspace.title(of: id), readOnly: workspace.isReadOnly(id))
            statusBar.show(note: workspace.isReadOnly(id) ? "From the phone · read-only until sync" : nil)
        } else {
            window.title = "Syncr"
            detail.show(title: nil, readOnly: false)
            statusBar.show(note: nil)
            statusBar.show(save: "", words: nil)
        }
    }

    package func fail(_ error: Error) {
        if live?.debug == true { FileHandle.standardError.write(Data("link: error \(error.localizedDescription)\n".utf8)) }
        window.presentError(error)
    }
    private func attempt(_ work: () throws -> Void) { do { try work() } catch { fail(error) } }

    // MARK: Commands

    @objc package func runMenu(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let command = AppCommand(rawValue: raw) {
            if command == .closeTab, let keyWindow = NSApplication.shared.keyWindow, keyWindow !== window {
                keyWindow.performClose(nil)
            } else { run(command) }
        }
    }

    package func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let raw = item.representedObject as? String, let command = AppCommand(rawValue: raw) else { return true }
        if command == .closeTab, let keyWindow = NSApplication.shared.keyWindow, keyWindow !== window { return keyWindow.styleMask.contains(.closable) }
        if [.undo, .redo].contains(command), let field = NSApplication.shared.keyWindow?.firstResponder as? NSTextView, field.isFieldEditor {
            return command == .undo ? field.undoManager?.canUndo == true : field.undoManager?.canRedo == true
        }
        switch command {
        case .toggleSidebar: item.title = sidebarItem.isCollapsed ? "Show Left Sidebar" : "Hide Left Sidebar"
        case .toggleThumbnails: item.title = detail.thumbnailsShown ? "Hide Page Thumbnails" : "Show Page Thumbnails"
        case .toggleReading: item.title = workspace.activeIsReading ? "Switch to Editing" : "Switch to Reading"
        case .toggleFlip: item.title = detail.pageView.flip ? "Pages: Switch to Scroll" : "Pages: Switch to Flip"
        default: break
        }
        if let link {
            if command == .phoneLink { item.state = link.enabled ? .on : .off }
            if command == .followPhone { item.state = link.follow ? .on : .off }
        }
        return workspace.availableCommands().contains(command)
    }

    private var reading: Bool { workspace.activeIsReading }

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
        for (delay, kind) in [(1.0, ReplayKind.pen), (4.0, .highlighter), (7.0, .viewRelative)] {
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
                                        case "palette": self.palettes.palette.debugQuery(argument)
                                        case "accept": self.palettes.palette.debugAccept()
                                        case "tag-open": self.sidebarOpen(note: "tag:" + argument, newTab: false)
                                        case "pageop", "pages", "strip", "fit", "layout", "go", "scrollby", "scrollend": self.debugPages(action, argument)
                                        default: break
                                        }
                                    }, forgetPhones: { [weak self] in self?.debugForgetAllPhones() })
    }
    #endif

    // MARK: Pages

    private final class Box<T>: @unchecked Sendable { var value: T? }

    /// Adds a page after `sheet` (the page in view when nil) and goes to it.
    func addPage(after sheet: String?) {
        guard let id = workspace.active, model.isWritable(id) else { return }
        flushText()
        let after = sheet ?? detail.currentSheet
        let made = Box<String>()
        model.editPages(id: id, work: { note in made.value = try PageActions.add(note, after: after) }, completion: { [weak self] result in
            switch result {
            case .success: if let new = made.value { DispatchQueue.main.async { MainActor.assumeIsolated { self?.detail.goToPage(new) } } }
            case .failure(let error): self?.fail(error)
            }
        })
    }
    private func flushText() { detail.flushText(); notebook.flushAll() }

    /// What the thumbnail sidebar's menu and the multi-select bar ask for.
    private func pageAction(_ action: PageStripAction, _ ids: [String]) {
        guard let id = workspace.active, model.isWritable(id), !ids.isEmpty else { return }
        flushText()
        let done: @MainActor (Result<Void, Error>) -> Void = { [weak self] result in if case .failure(let error) = result { self?.fail(error) } }
        switch action {
        case .add: addPage(after: ids.last)
        case .duplicate: model.editPages(id: id, reloadInk: true, work: { try PageActions.duplicate($0, sheets: ids) }, completion: done)
        case .rotate(let quarters): model.editPages(id: id, reloadInk: true, work: { note in for s in ids { try PageActions.rotate(note, sheet: s, quarters: quarters) } }, completion: done)
        case .delete: model.editPages(id: id, work: { try PageActions.delete($0, sheets: ids) }, completion: done)
        case .size:
            guard let extent = askPageSize() else { return }
            model.editPages(id: id, work: { note in for s in ids { try PageActions.resize(note, sheet: s, width: extent.0, height: extent.1) } }, completion: done)
        }
    }
    func movePages(_ ids: [String], after: String?) {
        guard let id = workspace.active, model.isWritable(id) else { return }
        flushText()
        model.editPages(id: id, work: { try PageActions.move($0, sheets: ids, after: after) }, completion: { [weak self] result in
            if case .failure(let error) = result { self?.fail(error) }
        })
    }

    /// "Page size…": a named size and orientation, or millimetres.
    private func askPageSize() -> (Float, Float)? {
        let alert = NSAlert()
        alert.messageText = "Page size"
        alert.informativeText = "The content is not scaled or moved."
        alert.addButton(withTitle: "Set Size"); alert.addButton(withTitle: "Cancel")
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        let names = pageSizes().map(\.name) + ["Custom (mm)"]
        popup.addItems(withTitles: names)
        let orientation = NSSegmentedControl(labels: ["Portrait", "Landscape"], trackingMode: .selectOne, target: nil, action: nil)
        orientation.selectedSegment = 0
        let w = NSTextField(string: "210"), h = NSTextField(string: "297")
        for f in [w, h] { f.alignment = .right; f.widthAnchor.constraint(equalToConstant: 60).isActive = true }
        let custom = NSStackView(views: [NSTextField(labelWithString: "Width"), w, NSTextField(labelWithString: "Height"), h]); custom.spacing = 6
        let stack = NSStackView(views: [popup, orientation, custom]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 260, height: 100)
        alert.accessoryView = stack
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        if popup.indexOfSelectedItem == names.count - 1 {
            guard NewNoteOptions.customRange.contains(w.doubleValue), NewNoteOptions.customRange.contains(h.doubleValue) else {
                fail(NSError(domain: "Syncr", code: 1, userInfo: [NSLocalizedDescriptionKey: "Each side between 10 and 2000 mm"])); return nil
            }
            return (Float(w.doubleValue) * NewNoteOptions.unitsPerMM, Float(h.doubleValue) * NewNoteOptions.unitsPerMM)
        }
        let size = pageSizes()[popup.indexOfSelectedItem]
        return orientation.selectedSegment == 1 ? (size.height, size.width) : (size.width, size.height)
    }

    #if SYNCR_DEBUG_CONTROL
    /// Debug control only: drives the page features without a pointer. Indices count pages from 1.
    private func debugPages(_ action: String, _ argument: String) {
        let words = argument.split(separator: " ").map(String.init)
        let pages = model.drawing?.geometry.pages ?? []
        func sheet(_ w: String) -> String? { Int(w).flatMap { $0 >= 1 && $0 <= pages.count ? pages[$0 - 1].sheetId : nil } }
        func say(_ line: String) { FileHandle.standardError.write(Data(("link: " + line + "\n").utf8)) }
        switch action {
        case "pages":
            let g = model.drawing?.geometry
            say("pages kind=\(g?.isCanvas == true ? "canvas" : "note") legacy=\(g?.hasLegacyPage == true) flip=\(g?.view.flip == true) mode=\(g?.view.mode.rawValue ?? "-") current=\(detail.currentSheet.flatMap { id in pages.firstIndex { $0.sheetId == id }.map { $0 + 1 } } ?? 0) " +
                pages.enumerated().map { i, p in "\(i + 1):\(Int(p.rect.minX)),\(Int(p.rect.minY)),\(Int(p.rect.width))x\(Int(p.rect.height))\(p.autoHeight ? "a" : "")p\(p.style.pattern)" }.joined(separator: " "))
        case "strip": detail.setThumbnails(words.first != "off"); say("ack strip")
        case "fit": detail.fitPage(words.first == "width" ? .width : words.first == "height" ? .height : .whole); say("ack fit")
        case "layout":
            var v = detail.pageView
            switch words.first { case "double": v.mode = .double; case "cover": v.mode = .cover; case "single": v.mode = .single; case "flip": v.flip = true; case "scroll": v.flip = false; default: break }
            detail.setPageView(v); say("ack layout")
        case "go": if let id = words.first.flatMap(sheet) { detail.goToPage(id); say("ack go") }
        case "scrollby": if words.count == 2, let x = Float(words[0]), let y = Float(words[1]) { detail.debug.scroll(x: x, y: y); say("ack scrollby") }
        case "scrollend": detail.debug.scrollEnd(); say("ack scrollend")
        default:  // pageop
            guard let op = words.first else { return }
            let rest = Array(words.dropFirst())
            switch op {
            case "add": addPage(after: rest.first.flatMap(sheet))
            case "dup": pageAction(.duplicate, rest.compactMap(sheet))
            case "delete": pageAction(.delete, rest.compactMap(sheet))
            case "rotate": if let id = rest.first.flatMap(sheet), rest.count == 2, let q = Int(rest[1]) { pageAction(.rotate(q), [id]) }
            case "size":
                if let id = rest.first.flatMap(sheet), rest.count == 3, let w = Float(rest[1]), let h = Float(rest[2]), let note = workspace.active {
                    model.editPages(id: note, work: { try PageActions.resize($0, sheet: id, width: w * NewNoteOptions.unitsPerMM, height: h * NewNoteOptions.unitsPerMM) }) { r in say("size \(r)") }
                }
            case "move":  // move <i,j,k> <after index | 0>
                if rest.count == 2 { movePages(rest[0].split(separator: ",").compactMap { sheet(String($0)) }, after: sheet(rest[1])) }
            default: break
            }
            say("ack pageop \(op)")
        }
    }
    #endif

    /// The New note sheet (sidebar button, Cmd-N, the palette). Creating opens the note in a new tab.
    private var newNoteSheet: NewNoteSheet?
    private func newNote() {
        guard newNoteSheet == nil else { return }
        let sheet = NewNoteSheet(options: model.newNoteOptions(), notebook: workspace.selectedNotebook)
        newNoteSheet = sheet
        sheet.present(over: window) { [weak self] options in
            guard let self else { return }
            self.newNoteSheet = nil
            if let options { self.attempt { _ = try self.workspace.newNote(options) } }
        }
    }

    /// Shift-Cmd-N and the palette's "New canvas…": a name and nothing else, then the canvas opens in a new tab.
    private func newCanvas() {
        guard let name = prompt("New canvas", initial: model.nextUntitledCanvas(), ok: "Create") else { return }
        attempt { _ = try workspace.newCanvas(title: name) }
    }

    private func saveCanvasWaypoints(_ list: [Waypoint]) {
        guard let id = workspace.active else { return }
        model.editNote(id: id, work: { try CanvasCommands.setWaypoints($0, list, newId: { newId() }) }, completion: { [weak self] result in
            switch result { case .success(let snapshot): self?.model.publishText(snapshot); case .failure(let error): self?.fail(error) }
        })
    }

    private func newNotebook() {
        guard let name = prompt("New notebook", initial: "", ok: "Create") else { return }
        attempt { try workspace.createNotebook(name) }
    }

    private func rename(note id: String) {
        if !sidebarItem.isCollapsed, workspace.filter.isEmpty { sidebar.beginRename(note: id); return }
        guard let title = prompt("Rename note", initial: workspace.title(of: id), ok: "Rename") else { return }
        notebook.rename(id, to: title)
    }

    private func prompt(_ message: String, initial: String, ok: String) -> String? {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: ok)
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initial
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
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
    package func importAndOpen(_ urls: [URL]) { transfer.importAndOpen(urls) }
    package func importAndOpen(_ url: URL) { transfer.importAndOpen(url) }

    // MARK: SidebarDelegate

    func sidebarOpen(note id: String, newTab: Bool) {
        if id.hasPrefix("tag:") { palettes.tagged(String(id.dropFirst(4))) } else { workspace.open(id, newTab: newTab) }
    }
    func sidebarSelectNotebook(_ name: String?) { workspace.selectNotebook(name) }
    func sidebarFilterChanged(_ text: String) { workspace.filter = text; refresh() }
    func sidebarExpanded(_ key: String, _ expanded: Bool) { workspace.setExpanded(key, expanded) }
    func sidebarNewNote() { newNote() }
    func sidebarNewNotebook() { newNotebook() }
    func sidebarRename(note id: String, to title: String) { notebook.rename(id, to: title); refresh() }
    func sidebarRename(notebook name: String, to new: String) {
        if new.trimmingCharacters(in: .whitespaces) != name { attempt { try workspace.renameNotebook(name, to: new) } }
        refresh()
    }
    func sidebarMove(note id: String, to notebook: String?) { attempt { try workspace.move(id, to: notebook) } }
    func sidebarDelete(note id: String) { attempt { try workspace.delete(id) } }
    func sidebarDelete(notebook name: String) {
        let alert = NSAlert()
        alert.messageText = "Delete notebook “\(name)”?"
        alert.informativeText = "Its notes move to the Inbox."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete Notebook")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        attempt { try workspace.deleteNotebook(name) }
    }
    func sidebarRestore(note id: String) { attempt { try workspace.restore(id) } }
    func sidebarPurge(note id: String) {
        let alert = NSAlert()
        alert.messageText = "Delete this note permanently?"
        alert.informativeText = "This cannot be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete Permanently")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        attempt { try workspace.purge(id) }
    }
    func sidebarNotebookNames() -> [String] { model.notebooks.map(\.name) }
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
    package func addPage() { addPage(after: nil) }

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
        case .restoreNote: palettes.restoreDeleted(fail: { [weak self] in self?.fail($0) })
        case .forgetPhone: if let link { palettes.forgetPhone(link, forgotten: { [weak self] in self?.phone.linkChanged() }) }
        case .newNote: newNote()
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
