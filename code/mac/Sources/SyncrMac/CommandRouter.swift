import AppKit

/// What a command does to the note view. `NoteDetailView` is it.
@MainActor package protocol CommandNoteView: AnyObject {
    var showsCanvas: Bool { get }
    var visibleCanvasRect: CGRect { get }
    var currentPageForText: NoteGeometry.Page? { get }
    var thumbnailsShown: Bool { get }
    var pageView: NoteGeometry.View { get }
    func flushText()
    /// Puts the cursor in the note's text.
    func focusBody()
    func documentView()
    func zoomIn()
    func zoomOut()
    func fit()
    func fitPage(_ fit: NoteGeometry.Fit)
    func setThumbnails(_ on: Bool)
    func setPageView(_ view: NoteGeometry.View)
    func stepPage(_ delta: Int)
}

/// What a command asks the companion for.
@MainActor package protocol CommandCompanion: AnyObject {
    func ask(draw: Bool, all: Bool)
    func showSettings()
    func lastRequest()
    func undoAgent(redo: Bool)
}

/// A window, sheet, panel or palette a command opens.
package enum CommandScreen: Equatable, Sendable {
    case settings, hotkeys, pairPhone
    case commandPalette, tags, outline, quickSwitcher, searchNotes, slashMenu, moveNote, restoreNote, forgetPhone
    case newPagedNote, newCanvas, newNotebook, rename(note: String)
    case importMarkdown, exportMarkdown, importCopy, exportCopy, chooseFolder
}

/// The window's side of a command: what only the window and its views can do.
@MainActor package protocol CommandHost: AnyObject {
    var noteView: any CommandNoteView { get }
    var companionCommands: any CommandCompanion { get }
    /// Nil without a GPU, which is also without a phone link.
    var live: LiveInkCoordinator? { get }
    var link: LinkController? { get }
    var sidebarCollapsed: Bool { get }
    /// A text field being typed in, which takes Undo and Redo for itself.
    var fieldEditor: NSTextView? { get }
    func setSidebarCollapsed(_ collapsed: Bool)
    func open(_ screen: CommandScreen)
    /// A formatting shortcut, or Find, on the text editor that has the keys.
    func editorShortcut(_ name: String)
    func findInEditor()
    func addPage()
    func fail(_ error: Error)
}

/// Where a New free text block goes: canvas units, on `sheet` when the box belongs to a page.
package struct FreeTextPlacement: Equatable, Sendable {
    package var x, y: CGFloat
    package var sheet: String?
    /// The view fits the note afterwards, so that the box is in sight.
    package var fitAfter = false

    package init(x: CGFloat, y: CGFloat, sheet: String? = nil, fitAfter: Bool = false) {
        self.x = x; self.y = y; self.sheet = sheet; self.fitAfter = fitAfter
    }

    package static func place(canvas: Bool, visible: () -> CGRect, geometry: NoteGeometry?, currentPage: () -> NoteGeometry.Page?) -> FreeTextPlacement {
        if canvas {
            let view = visible()   // a canvas: at the left third of what you are looking at
            return FreeTextPlacement(x: view.minX + view.width / 3, y: view.midY - 40)
        }
        if let g = geometry, g.drawsPaper, !g.hasLegacyPage || g.pages.count > 1, let page = currentPage() {
            let at = visible()
            return FreeTextPlacement(x: min(max(0, at.midX - page.rect.minX - 300), page.rect.width - 400),
                                     y: min(max(0, at.midY - page.rect.minY - 100), page.rect.height - 200), sheet: page.sheetId)
        }
        return FreeTextPlacement(x: 3400, y: 200, fitAfter: true)
    }
}

/// Turns a command into calls on the `Workspace`, the notebook and the host.
@MainActor package struct CommandRouter {
    private let model: LibraryModel
    private let workspace: Workspace
    private let notebook: NotebookController
    private unowned let host: any CommandHost

    package init(model: LibraryModel, workspace: Workspace, notebook: NotebookController, host: any CommandHost) {
        self.model = model; self.workspace = workspace; self.notebook = notebook; self.host = host
    }

    package func run(_ command: AppCommand) {
        if workspace.activeIsReading && AppCommand.changesNote.contains(command) { return }
        switch command {
        case .settings: host.open(.settings)
        case .hotkeys: host.open(.hotkeys)
        case .commandPalette: host.open(.commandPalette)
        case .askSyncr: host.companionCommands.ask(draw: false, all: false)
        case .drawSelection: host.companionCommands.ask(draw: true, all: false)
        case .askAllReaders: host.companionCommands.ask(draw: false, all: true)
        case .companionSettings: host.companionCommands.showSettings()
        case .lastCompanionRequest: host.companionCommands.lastRequest()
        case .undoCompanion: host.companionCommands.undoAgent(redo: false)
        case .redoCompanion: host.companionCommands.undoAgent(redo: true)
        case .undo, .redo: history(redo: command == .redo)
        case .browseTags: host.open(.tags)
        case .outline: host.open(.outline)
        case .toggleReading: toggleReading()
        case .bold: host.editorShortcut("bold")
        case .italic: host.editorShortcut("italic")
        case .insertLink: host.editorShortcut("link")
        case .toggleTask: host.editorShortcut("task")
        case .findInNote: host.findInEditor()
        case .searchNotes: host.open(.searchNotes)
        case .documentView: host.noteView.documentView()
        case .importMarkdown: host.open(.importMarkdown)
        case .exportMarkdown: host.open(.exportMarkdown)
        case .slashMenu: host.open(.slashMenu)
        case .freeText: addFreeText()
        case .newNote: attempt { try notebook.openToday(); host.noteView.focusBody() }
        case .newPagedNote: host.open(.newPagedNote)
        case .newCanvas: host.open(.newCanvas)
        case .newNotebook: host.open(.newNotebook)
        case .quickSwitcher: host.open(.quickSwitcher)
        case .renameNote: if let id = workspace.active { host.open(.rename(note: id)) }
        case .moveNote: host.open(.moveNote)
        case .deleteNote: if let id = workspace.active { attempt { try workspace.delete(id) } }
        case .restoreNote: host.open(.restoreNote)
        case .goBack: workspace.goBack()
        case .goForward: workspace.goForward()
        case .toggleSidebar: host.setSidebarCollapsed(!host.sidebarCollapsed)
        case .zoomIn: host.noteView.zoomIn()
        case .zoomOut: host.noteView.zoomOut()
        case .fit: host.noteView.fit()
        case .fitPage: host.noteView.fitPage(.whole)
        case .fitPageWidth: host.noteView.fitPage(.width)
        case .fitPageHeight: host.noteView.fitPage(.height)
        case .toggleThumbnails: host.noteView.setThumbnails(!host.noteView.thumbnailsShown)
        case .addPage: host.addPage()
        case .layoutSingle: changePageView { $0.mode = .single }
        case .layoutDouble: changePageView { $0.mode = .double }
        case .layoutCover: changePageView { $0.mode = .cover }
        case .toggleFlip: changePageView { $0.flip.toggle() }
        case .nextPage: host.noteView.stepPage(1)
        case .previousPage: host.noteView.stepPage(-1)
        case .pairPhone: host.open(.pairPhone)
        case .phoneLink: host.link?.setEnabled(!(host.link?.enabled ?? true))
        case .followPhone: host.link?.setFollow(!(host.link?.follow ?? true))
        case .forgetPhone: host.open(.forgetPhone)
        case .toolPen, .toolHighlighter, .toolEraser, .toolLasso, .toolTyping: if let tool = command.padTool { host.link?.tools.choose(tool) }
        case .importExport: host.open(.importCopy)
        case .exportCopy: host.open(.exportCopy)
        case .chooseFolder: host.open(.chooseFolder)
        #if SYNCR_DEBUG_CONTROL
        case .replayTestStroke: host.live?.replay(.pen)
        case .replayHighlighter: host.live?.replay(.highlighter)
        case .replayCancelled: host.live?.replay(.cancelled)
        case .replayViewRelative: host.live?.replay(.viewRelative)
        case .simulateDisconnect: host.live?.disconnect()
        #else
        case .replayTestStroke, .replayHighlighter, .replayCancelled, .replayViewRelative, .simulateDisconnect: break  // never listed here
        #endif
        }
    }

    private func attempt(_ work: () throws -> Void) { do { try work() } catch { host.fail(error) } }

    private func history(redo: Bool) {
        if let field = host.fieldEditor {
            if redo { field.undoManager?.redo() } else { field.undoManager?.undo() }
        } else if let id = workspace.active {
            host.noteView.flushText(); notebook.document(note: id).history(redo: redo)
        }
    }

    private func toggleReading() {
        guard let id = workspace.active else { return }
        host.noteView.flushText()
        if !workspace.setReading(id, !workspace.isReading(id)) {
            host.fail(NSError(domain: "Syncr", code: 1, userInfo: [NSLocalizedDescriptionKey: "The reading choice could not be saved."]))
        }
    }

    private func addFreeText() {
        guard let id = workspace.active else { return }
        let view = host.noteView
        let at = FreeTextPlacement.place(canvas: view.showsCanvas, visible: { view.visibleCanvasRect },
                                         geometry: model.drawing?.geometry, currentPage: { view.currentPageForText })
        notebook.addFree(note: id, x: at.x, y: at.y, sheet: at.sheet)
        if at.fitAfter { view.fit() }
    }

    private func changePageView(_ change: (inout NoteGeometry.View) -> Void) {
        var view = host.noteView.pageView
        change(&view)
        host.noteView.setPageView(view)
    }
}
