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
    func addPage() { calls.append("add-page") }
    func fail(_ error: Error) { calls.append("fail \(error.localizedDescription)") }

    var showsCanvas = false
    var visibleCanvasRect = CGRect.zero
    var currentPageForText: NoteGeometry.Page?
    var thumbnailsShown = false
    var pageView = NoteGeometry.View()
    var pageViews: [NoteGeometry.View] = []
    func flushText() { calls.append("flush") }
    func focusBody() { calls.append("focus-body") }
    func documentView() { calls.append("document-view") }
    func zoomIn() { calls.append("zoom-in") }
    func zoomOut() { calls.append("zoom-out") }
    func fit() { calls.append("fit") }
    func fitPage(_ fit: NoteGeometry.Fit) { calls.append("fit-page \(fit)") }
    func setThumbnails(_ on: Bool) { thumbnailsShown = on; calls.append("thumbnails \(on)") }
    func setPageView(_ view: NoteGeometry.View) { pageView = view; pageViews.append(view) }
    func stepPage(_ delta: Int) { calls.append("step \(delta)") }

    func ask(draw: Bool, all: Bool) { calls.append("ask draw=\(draw) all=\(all)") }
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
        .askSyncr: ["ask draw=false all=false"], .drawSelection: ["ask draw=true all=false"], .askAllReaders: ["ask draw=false all=true"],
        .companionSettings: ["companion-settings"], .lastCompanionRequest: ["last-request"],
        .undoCompanion: ["undo-agent redo=false"], .redoCompanion: ["undo-agent redo=true"],
        .undo: [], .redo: [], .browseTags: ["open tags"], .outline: ["open outline"], .toggleReading: [],
        .bold: ["shortcut bold"], .italic: ["shortcut italic"], .insertLink: ["shortcut link"], .toggleTask: ["shortcut task"],
        .findInNote: ["find"], .searchNotes: ["open searchNotes"], .documentView: ["document-view"],
        .importMarkdown: ["open importMarkdown"], .exportMarkdown: ["open exportMarkdown"], .slashMenu: ["open slashMenu"], .freeText: [],
        .newPagedNote: ["open newPagedNote"], .newCanvas: ["open newCanvas"], .newNotebook: ["open newNotebook"], .quickSwitcher: ["open quickSwitcher"],
        .renameNote: [], .moveNote: ["open moveNote"], .deleteNote: [], .restoreNote: ["open restoreNote"],
        .goBack: [], .goForward: [],
        .zoomIn: ["zoom-in"], .zoomOut: ["zoom-out"], .fit: ["fit"],
        .fitPage: ["fit-page whole"], .fitPageWidth: ["fit-page width"], .fitPageHeight: ["fit-page height"],
        .addPage: ["add-page"], .nextPage: ["step 1"], .previousPage: ["step -1"],
        .pairPhone: ["open pairPhone"], .phoneLink: [], .followPhone: [], .forgetPhone: ["open forgetPhone"],
        .toolPen: [], .toolHighlighter: [], .toolEraser: [], .toolLasso: [], .toolTyping: [],
        .importExport: ["open importCopy"], .exportCopy: ["open exportCopy"], .chooseFolder: ["open chooseFolder"],
        .replayTestStroke: [], .replayHighlighter: [], .replayCancelled: [], .replayViewRelative: [], .simulateDisconnect: [],
    ]
    // These keep state from one run to the next, or write to the library: checked on their own.
    let apart: Set<AppCommand> = [.toggleSidebar, .toggleThumbnails, .layoutSingle, .layoutDouble, .layoutCover, .toggleFlip, .newNote]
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
        router.run(.toggleThumbnails); router.run(.toggleThumbnails)
        try check(host.take() == ["thumbnails true", "thumbnails false"], "thumbnails toggle from where they are")
        for command in [AppCommand.layoutDouble, .toggleFlip, .layoutCover, .layoutSingle, .toggleFlip] { router.run(command) }
        typealias View = NoteGeometry.View
        try check(host.pageViews == [View(mode: .double), View(mode: .double, flip: true), View(mode: .cover, flip: true),
                                     View(mode: .single, flip: true), View(mode: .single)] && host.take().isEmpty, "layout and flip each keep the other")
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
    var visibleReads = 0, pageReads = 0
    func place(canvas: Bool, geometry: NoteGeometry?, page: NoteGeometry.Page?, visible: CGRect) -> FreeTextPlacement {
        FreeTextPlacement.place(canvas: canvas, visible: { visibleReads += 1; return visible }, geometry: geometry, currentPage: { pageReads += 1; return page })
    }
    let visible = CGRect(x: 4000, y: 1000, width: 1200, height: 800)
    try check(place(canvas: true, geometry: .canvas, page: nil, visible: visible) == FreeTextPlacement(x: 4400, y: 1360),
              "on a canvas: a third across what is in view, a little above its middle")
    try check(pageReads == 0, "a canvas asks for no page")

    let one = NoteGeometry.Page(sheetId: "a", rect: CGRect(x: 0, y: 0, width: 1600, height: 2262), row: 0, autoHeight: false)
    let two = NoteGeometry.Page(sheetId: "b", rect: CGRect(x: 4820, y: 369, width: 1600, height: 2262), row: 0, autoHeight: false)
    let paged = NoteGeometry(pages: [one, two])
    try check(place(canvas: false, geometry: paged, page: two, visible: visible) == FreeTextPlacement(x: 0, y: 931, sheet: "b"),
              "on a page: from the middle of the view, in the page's own units, kept inside its left edge")
    try check(place(canvas: false, geometry: paged, page: one, visible: CGRect(x: 6000, y: 6000, width: 100, height: 100))
              == FreeTextPlacement(x: 1200, y: 2062, sheet: "a"), "and kept inside its far edges")

    let oldPage = NoteGeometry.Page(sheetId: "old", rect: CGRect(x: 0, y: 0, width: 4800, height: 3000), row: 0, autoHeight: true)
    visibleReads = 0; pageReads = 0
    let fallback = FreeTextPlacement(x: 3400, y: 200, fitAfter: true)
    try check(place(canvas: false, geometry: NoteGeometry(pages: [oldPage]), page: oldPage, visible: visible) == fallback,
              "a note that is only the old page: beside its column, then fit")
    try check(place(canvas: false, geometry: nil, page: one, visible: visible) == fallback, "and so with nothing drawn yet")
    try check(visibleReads == 0 && pageReads == 0, "neither the view nor the page is asked for then")
    try check(place(canvas: false, geometry: paged, page: nil, visible: visible) == fallback, "and with no page in view")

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
