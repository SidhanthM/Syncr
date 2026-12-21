import AppKit
import SyncrCore
import SyncrCheckKit
import SyncrMacKit

@MainActor let commandRouterSuite: [Check] = [
    Check("router.dispatch", "router") { try routerDispatchChecks() },
    Check("router.reading-guard", "router") { try routerReadingChecks() },
    Check("router.workspace-and-history", "router") { try routerWorkspaceChecks() },
    Check("router.free-text", "router") { try routerFreeTextChecks() },
]

/// The window, the note view and the companion in one: it records what it was asked. No window, and no phone link.
@MainActor private final class RecordingHost: CommandHost, CommandNoteView, CommandCompanion {
    var calls: [String] = []
    /// What was recorded since the last take.
    func take() -> [String] { defer { calls = [] }; return calls }

    var noteView: any CommandNoteView { self }
    var companionCommands: any CommandCompanion { self }
    let live: LiveInkCoordinator? = nil
    let link: LinkController? = nil
    var sidebarCollapsed = false
    var fieldEditor: NSTextView?
    func setSidebarCollapsed(_ collapsed: Bool) { sidebarCollapsed = collapsed; calls.append("sidebar \(collapsed)") }
    func open(_ screen: CommandScreen) { calls.append("open \(screen)") }
    func editorShortcut(_ name: String) { calls.append("shortcut \(name)") }
    func findInEditor() { calls.append("find") }
    func fail(_ error: Error) { calls.append("fail \(error.localizedDescription)") }

    var showsCanvas = false
    var visibleCanvasRect = CGRect.zero
    func flushText() { calls.append("flush") }
    func focusBody() { calls.append("focus-body") }
    func documentView() { calls.append("document-view") }
    func choosePassage() { calls.append("choose-passage") }
    func toggleAILasso() { calls.append("ai-lasso") }
    func challenge() { calls.append("challenge") }
    func zoomIn() { calls.append("zoom-in") }
    func zoomOut() { calls.append("zoom-out") }
    func fit() { calls.append("fit") }

    func ask(all: Bool) { calls.append("ask all=\(all)") }
    func sketch(source: (any SketchSource)?) { calls.append("sketch") }
    func sketchWithInstruction() { calls.append("sketch-with-instruction") }
    func toggleCompanionOff() { calls.append("toggle-companion-off") }
    func showSettings() { calls.append("companion-settings") }
    func lastRequest() { calls.append("last-request") }
    func undoAgent(redo: Bool) { calls.append("undo-agent redo=\(redo)") }
}

/// A router over a library in a temporary folder.
@MainActor private func withRouter(_ body: (CommandRouter, RecordingHost, LibraryModel, Workspace) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-router-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir)
    let workspace = Workspace(model: model)
    workspace.restoreSession()
    let notebook = NotebookController(model: model, workspace: workspace)
    let host = RecordingHost()
    try body(CommandRouter(model: model, workspace: workspace, notebook: notebook, host: host), host, model, workspace)
}

/// With no note open: what each command asks of the host. Every command has a row, so a new one needs one.
@MainActor private func routerDispatchChecks() throws {
    let want: [AppCommand: [String]] = [
        .settings: ["open settings"], .hotkeys: ["open hotkeys"], .commandPalette: ["open commandPalette"],
        .askSyncr: ["ask all=false"], .askAllReaders: ["ask all=true"], .sketchSelection: ["sketch"],
        .sketchWithInstruction: ["sketch-with-instruction"],
        .challengeSelection: ["challenge"], .choosePassage: ["choose-passage"], .aiLasso: ["ai-lasso"],
        .toggleCompanionOff: ["toggle-companion-off"],
        .companionSettings: ["companion-settings"], .lastCompanionRequest: ["last-request"],
        .undoCompanion: ["undo-agent redo=false"], .redoCompanion: ["undo-agent redo=true"],
        .undo: [], .redo: [], .browseTags: ["open tags"], .outline: ["open outline"], .toggleReading: [],
        .bold: ["shortcut bold"], .italic: ["shortcut italic"], .insertLink: ["shortcut link"], .toggleTask: ["shortcut task"],
        .findInNote: ["find"], .searchNotes: ["open searchNotes"], .documentView: ["document-view"],
        .importMarkdown: ["open importMarkdown"], .exportMarkdown: ["open exportMarkdown"], .slashMenu: ["open slashMenu"], .freeText: [],
        .newCanvas: ["open newCanvas"], .newNotebook: ["open newNotebook"], .quickSwitcher: ["open quickSwitcher"],
        .renameNote: [], .moveNote: ["open moveNote"], .deleteNote: [], .restoreNote: ["open restoreNote"], .deleteFixedPages: ["open deleteFixedPages"],
        .goBack: [], .goForward: [],
        .zoomIn: ["zoom-in"], .zoomOut: ["zoom-out"], .fit: ["fit"],
        .pairPhone: ["open pairPhone"], .phoneLink: [], .followPhone: [], .forgetPhone: ["open forgetPhone"],
        .toolPen: [], .toolHighlighter: [], .toolEraser: [], .toolLasso: [], .toolTyping: [],
        .importExport: ["open importCopy"], .exportCopy: ["open exportCopy"], .chooseFolder: ["open chooseFolder"],
        .replayTestStroke: [], .replayHighlighter: [], .replayCancelled: [], .replayViewRelative: [], .simulateDisconnect: [],
    ]
    // These keep state from one run to the next, or write to the library: checked on their own.
    let apart: Set<AppCommand> = [.toggleSidebar, .newNote]
    try withRouter { router, host, _, _ in
        for command in AppCommand.allCases where !apart.contains(command) {
            guard let expected = want[command] else { throw CheckFailure(description: "no expectation for the command \(command.rawValue)") }
            router.run(command)
            let got = host.take()
            try check(got == expected, "\(command.rawValue) asked \(got), not \(expected)")
        }
        host.sidebarCollapsed = false
        router.run(.toggleSidebar); router.run(.toggleSidebar)
        try check(host.take() == ["sidebar true", "sidebar false"], "the sidebar toggles from where it is")
    }
}

@MainActor private func routerReadingChecks() throws {
    try withRouter { router, host, model, workspace in
        let id = try workspace.newNote()
        let before = try storedSnapshot(model, id).localSequence
        router.run(.toggleReading)
        try check(workspace.isReading(id) && host.take() == ["flush"], "Reading starts after the text is flushed")
        for command in AppCommand.changesNote {
            router.run(command)
            let got = host.take()
            try check(got.isEmpty, "\(command.rawValue) is refused in Reading view, but asked \(got)")
        }
        try check(try storedSnapshot(model, id).localSequence == before, "nothing is written in Reading view")
        router.run(.fit); router.run(.outline)
        try check(host.take() == ["fit", "open outline"], "commands that change nothing still run")
        router.run(.toggleReading)
        try check(!workspace.isReading(id), "and Reading is left again")
    }
}

private final class UndoTextView: NSTextView {
    let own = UndoManager()
    override var undoManager: UndoManager? { own }
}
@MainActor private final class Counter { var value = 0 }

@MainActor private func routerWorkspaceChecks() throws {
    try withRouter { router, host, model, workspace in
        let first = try workspace.newNote(), second = try workspace.newNote()
        router.run(.goBack)
        try check(workspace.active == first, "Go Back")
        router.run(.goForward)
        try check(workspace.active == second, "Go Forward")
        router.run(.renameNote)
        try check(host.take() == ["open rename(note: \"\(second)\")"], "rename names the active note")

        router.run(.undo); router.run(.redo)
        try check(host.take() == ["flush", "flush"], "the note's undo and redo flush the text first")
        // A text field being typed in takes both for itself.
        let field = UndoTextView(frame: .zero)
        let undone = Counter(), redone = Counter()
        field.own.registerUndo(withTarget: undone) { target in
            MainActor.assumeIsolated {
                target.value += 1
                field.own.registerUndo(withTarget: redone) { target in MainActor.assumeIsolated { target.value += 1 } }
            }
        }
        host.fieldEditor = field
        router.run(.undo)
        try check(undone.value == 1 && redone.value == 0, "undo goes to the field")
        router.run(.redo)
        try check(redone.value == 1 && host.take().isEmpty, "redo goes to the field and the note is left alone")
        host.fieldEditor = nil

        router.run(.deleteNote)
        try check(workspace.active == first && model.deleted.map(\.id) == [second], "delete takes the shown note away and goes back")
        router.run(.deleteNote)
        try check(workspace.active == nil && model.deleted.count == 2, "and then to nothing")
        router.run(.newNote)
        let today = workspace.active
        try check(today.map { workspace.title(of: $0) } == NotebookIndex.dailyTitle() && host.take() == ["focus-body"], "New Note opens today's note, cursor in the text")
        router.run(.newNote)
        try check(workspace.active == today && host.take() == ["focus-body"], "and again opens the same one")
    }
}

@MainActor private func routerFreeTextChecks() throws {
    var visibleReads = 0
    func place(canvas: Bool, visible: CGRect) -> FreeTextPlacement {
        FreeTextPlacement.place(canvas: canvas, visible: { visibleReads += 1; return visible })
    }
    let visible = CGRect(x: 4000, y: 1000, width: 1200, height: 800)
    try check(place(canvas: true, visible: visible) == FreeTextPlacement(x: 4400, y: 1360),
              "on a canvas: a third across what is in view, a little above its middle")
    visibleReads = 0
    try check(place(canvas: false, visible: visible) == FreeTextPlacement(x: 3400, y: 200, fitAfter: true), "on a note: beside its column, then fit")
    try check(visibleReads == 0, "and the view is not asked for")

    // Through the command, the box is stored where it was placed.
    try withRouter { router, host, model, workspace in
        let id = try workspace.newNote()
        host.showsCanvas = true; host.visibleCanvasRect = visible
        router.run(.freeText)
        try check(host.take().isEmpty, "a canvas is not moved")
        @MainActor func boxes() throws -> [[Float]] { try storedSnapshot(model, id).textBlocks.filter { $0.role == .free && !$0.tombstone }.map { [$0.originX, $0.originY] } }
        try spinMainLoop("free text stored", timeout: 15) { (try? boxes().count) == 1 }
        try check(try boxes() == [[4400, 1360]], "the box is stored at its placement")
        host.showsCanvas = false
        router.run(.freeText)
        try check(host.take() == ["fit"], "the fallback fits the note")
        try spinMainLoop("second free text stored", timeout: 15) { (try? boxes().count) == 2 }
    }
}
