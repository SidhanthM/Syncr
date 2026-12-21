import AppKit

/// What a command does to the note view. `NoteDetailView` is it.
@MainActor package protocol CommandNoteView: AnyObject {
    var showsCanvas: Bool { get }
    var visibleCanvasRect: CGRect { get }
    func flushText()
    /// Puts the cursor in the note's text.
    func focusBody()
    func documentView()
    func zoomIn()
    func zoomOut()
    func fit()
    func choosePassage()
    func toggleAILasso()
}

/// What a command asks the companion for.
@MainActor package protocol CommandCompanion: AnyObject {
    func ask(all: Bool)
    func sketch(source: (any SketchSource)?)
    func sketchWithInstruction()
    func challenge()
    func toggleCompanionOff()
    func showSettings()
    func lastRequest()
    func undoAgent(redo: Bool)
}

/// A window, sheet, panel or palette a command opens.
package enum CommandScreen: Equatable, Sendable {
    case settings, hotkeys, pairPhone
    case commandPalette, tags, outline, quickSwitcher, searchNotes, slashMenu, moveNote, restoreNote, forgetPhone
    case newCanvas, newNotebook, rename(note: String), deleteFixedPages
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
    func fail(_ error: Error)
}

/// Where a New free text block goes, in canvas units.
package struct FreeTextPlacement: Equatable, Sendable {
    package var x, y: CGFloat
    /// The view fits the note afterwards, so that the box is in sight.
    package var fitAfter = false

    package init(x: CGFloat, y: CGFloat, fitAfter: Bool = false) {
        self.x = x; self.y = y; self.fitAfter = fitAfter
    }

    package static func place(canvas: Bool, visible: () -> CGRect) -> FreeTextPlacement {
        if canvas {
            let view = visible()   // a canvas: at the left third of what you are looking at
            return FreeTextPlacement(x: view.minX + view.width / 3, y: view.midY - 40)
        }
        return FreeTextPlacement(x: 3400, y: 200, fitAfter: true)   // a page: beside the column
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
        case .askSyncr: host.companionCommands.ask(all: false)
        case .askAllReaders: host.companionCommands.ask(all: true)
        case .sketchSelection: host.companionCommands.sketch(source: nil)
        case .sketchWithInstruction: host.companionCommands.sketchWithInstruction()
        case .challengeSelection: host.companionCommands.challenge()
        case .choosePassage: host.noteView.choosePassage()
        case .aiLasso: host.noteView.toggleAILasso()
        case .toggleCompanionOff: host.companionCommands.toggleCompanionOff()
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
        case .newCanvas: host.open(.newCanvas)
        case .newNotebook: host.open(.newNotebook)
        case .quickSwitcher: host.open(.quickSwitcher)
        case .renameNote: if let id = workspace.active { host.open(.rename(note: id)) }
        case .moveNote: host.open(.moveNote)
        case .deleteNote: if let id = workspace.active { attempt { try workspace.delete(id) } }
        case .restoreNote: host.open(.restoreNote)
        case .deleteFixedPages: host.open(.deleteFixedPages)
        case .goBack: workspace.goBack()
        case .goForward: workspace.goForward()
        case .toggleSidebar: host.setSidebarCollapsed(!host.sidebarCollapsed)
        case .zoomIn: host.noteView.zoomIn()
        case .zoomOut: host.noteView.zoomOut()
        case .fit: host.noteView.fit()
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
        let at = FreeTextPlacement.place(canvas: view.showsCanvas, visible: { view.visibleCanvasRect })
        notebook.addFree(note: id, x: at.x, y: at.y)
        if at.fitAfter { view.fit() }
    }
}
