import AppKit
import Foundation
import SyncrCore
import SyncrMacKit
import SyncrCheckKit

// Hardening v1, typed text and the library: each check forces the bad state (text marked, a box deleted elsewhere, a late
// listing) and asks that nothing typed is lost.

private let nowhere = NSRange(location: NSNotFound, length: 0)

@MainActor private func pump(_ what: String, until condition: () -> Bool) throws {
    try spinMainLoop("hardening: " + what, timeout: 10, until: condition)
}
/// The run loop turns for a while: whatever was queued for the main thread has run.
@MainActor private func turn() { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3)) }
@MainActor private func flush(_ session: TextSession) throws {
    var ok: Bool?
    session.flush { ok = $0 }
    try pump("save") { ok != nil }
    try check(ok == true, "save failed: \(session.status)")
}
private func scratch() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("syncr-hardening-" + UUID().uuidString) }

@MainActor private func host(_ editor: DocumentEditor) -> NSWindow {
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled], backing: .buffered, defer: true)
    let host = NSView(frame: CGRect(x: 0, y: 0, width: 1000, height: 800)); window.contentView = host
    editor.frame = host.bounds; host.addSubview(editor)
    return window
}
/// An input method composing `words` at the end of the text.
@MainActor private func compose(_ view: NSTextView, _ words: String) throws {
    view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
    view.setMarkedText(words, selectedRange: NSRange(location: words.utf16.count, length: 0), replacementRange: nowhere)
    try check(view.hasMarkedText(), "the text is marked")
}

/// A note in a real library, shown in an editor through its real session.
@MainActor private final class EditorRig {
    let dir = scratch()
    let model: LibraryModel, workspace: Workspace, notebook: NotebookController
    let id: String
    let editor = DocumentEditor()
    var window: NSWindow!
    let doc: TextSession
    var view: MarkdownTextView { editor.textView }
    init(_ text: String) throws {
        model = LibraryModel(folder: dir); workspace = Workspace(model: model)
        notebook = NotebookController(model: model, workspace: workspace)
        id = try workspace.newNote(); try model.open(id: id)
        doc = notebook.document(note: id)
        doc.replace(with: text); try flush(doc)
        window = host(editor)
        editor.show(document: doc, title: "Note", width: 1600)
        window.makeFirstResponder(view)
    }
    deinit { try? FileManager.default.removeItem(at: dir) }
    func block(_ note: String? = nil) throws -> TextBlockView {
        try storedSnapshot(model, note ?? id).textBlocks.first { $0.role == .document && !$0.tombstone }!
    }
    /// An edit from the phone, stored, then handed to the session as a merge is.
    func phone(_ insert: String) throws {
        _ = try editAndWait(model, id) { note in
            let mark = try note.snapshot().textBlocks.first { $0.role == .document && !$0.tombstone }!
            _ = try note.submit(command: NotebookController.command(mark.head, .spliceText(markId: mark.id, base: NotebookController.base(mark.head), offset: 0, delete: 0, insert: insert)))
        }
        _ = notebook.document(note: id, block: try block())
    }
    func saveAll() throws { editor.flush(); try pump("saved") { doc.status == "Saved" } }
}

@MainActor private func composingMergeChecks() throws {
    let rig = try EditorRig("hello ")
    defer { rig.window.contentView = nil }
    if #available(macOS 14.0, *) { try check(rig.view.inlinePredictionType == .no, "inline predictions are off on the note's text") }
    try compose(rig.view, "ni"); try rig.saveAll()
    try rig.phone("A ")
    try check(rig.view.hasMarkedText() && rig.view.string == "hello ni", "a merge waits while text is marked: \(rig.view.string.debugDescription)")
    rig.view.insertText("に", replacementRange: nowhere)
    try rig.saveAll()
    try check(try rig.block().text == "A hello に", "the phone's words and the composed one are both stored: \(try rig.block().text.debugDescription)")
    try pump("the newest text is shown") { rig.view.string == "A hello に" }
    // A composition that is given up leaves nothing of itself, and the newest text still arrives.
    try compose(rig.view, "xx"); try rig.saveAll()
    try rig.phone("B ")
    rig.view.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: nowhere)
    try check(!rig.view.hasMarkedText(), "the composition is given up")
    try pump("the newest text after giving up") { rig.view.string == "B A hello に" }
    try rig.saveAll()
    try check(try rig.block().text == "B A hello に", "nothing unfinished is stored: \(try rig.block().text.debugDescription)")
}

@MainActor private func composingSwitchChecks() throws {
    let rig = try EditorRig("first ")
    defer { rig.window.contentView = nil }
    let other = try rig.workspace.newNote(); try rig.model.open(id: other)
    let second = rig.notebook.document(note: other)
    second.replace(with: "second"); try flush(second)
    try compose(rig.view, "ni")
    rig.editor.show(document: second, title: "Other", width: 1600)
    turn(); try flush(rig.doc); try flush(second)
    try check(rig.view.string == "second" && !rig.view.hasMarkedText(), "the other note is shown as it is: \(rig.view.string.debugDescription)")
    try check(try rig.block().text == "first ni" && rig.block(other).text == "second", "the composed words stay in their own note")
}

@MainActor private func composingEditChecks() throws {
    let memory = MemoryTextDocument("")
    let editor = DocumentEditor()
    let window = host(editor)
    defer { window.contentView = nil }
    editor.show(document: memory, title: "T", width: 1600)
    let view = editor.textView
    window.makeFirstResponder(view)
    editor.debugSetText("word "); try compose(view, "ni")
    editor.shortcut("bold"); turn()
    try check(!view.hasMarkedText() && memory.text == "word **ni**", "a shortcut ends the composition, then edits: \(memory.text.debugDescription)")
    editor.debugSetText("- [ ] a\n"); try compose(view, "ni")
    view.onTask?(0); turn()
    try check(!view.hasMarkedText() && memory.text == "- [x] a\nni", "a task box ends the composition, then flips: \(memory.text.debugDescription)")
    editor.debugSetText("left "); try compose(view, "ni")
    editor.detach(); turn()
    try check(!view.hasMarkedText() && view.string == "" && memory.text == "left ni", "detach keeps the composed words and empties the field: \(memory.text.debugDescription)")
}

@MainActor private func pastedNulChecks() throws {
    let memory = MemoryTextDocument("")
    let editor = DocumentEditor()
    let window = host(editor)
    defer { window.contentView = nil }
    editor.show(document: memory, title: "T", width: 1600)
    let view = editor.textView
    window.makeFirstResponder(view)
    let board = NSPasteboard(name: NSPasteboard.Name("dev.syncr.mac.checks.nul"))
    defer { board.clearContents() }
    view.pasteboard = board
    board.clearContents(); board.setString("a\u{0}b", forType: .string)
    view.paste(nil)
    try check(view.string == "ab" && memory.text == "ab", "a pasted NUL is removed: \(memory.text.debugDescription)")
}

@MainActor private func halfTypedTitleChecks() throws {
    let editor = DocumentEditor()
    let window = host(editor)
    defer { window.contentView = nil }
    var renamed: [String] = []
    editor.onRename = { renamed.append($0) }
    editor.show(document: MemoryTextDocument("x"), title: "Old", width: 1600)
    window.makeFirstResponder(editor.title)
    guard let field = editor.title.currentEditor() else { throw CheckFailure(description: "the title is not being edited") }
    field.string = "New"
    editor.detach()
    try check(renamed == ["New"], "a half-typed title is renamed when the note goes away: \(renamed)")
}

@MainActor private func emptyFolderChecks() throws {
    let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir.appendingPathComponent("a")), workspace = Workspace(model: model)
    _ = try workspace.newNote()
    var shown: [String?] = []
    workspace.onActivate = { shown.append($0) }
    model.setFolder(dir.appendingPathComponent("b"))
    workspace.restoreSession()
    try check(workspace.active == nil && shown == [nil], "a folder with no note says that none is shown: \(shown)")
}

@MainActor private func deletedBoxChecks() throws {
    let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir), workspace = Workspace(model: model)
    let notebook = NotebookController(model: model, workspace: workspace)
    let id = try workspace.newNote(); try model.open(id: id)
    func drain(_ what: String) throws { var done = false; model.drainNotebookWork { done = true }; try pump(what) { done } }
    func boxes() throws -> [TextBlockView] { try storedSnapshot(model, id).textBlocks.filter { $0.role == .free && !$0.tombstone } }
    notebook.addFree(note: id, x: 400, y: 300); try drain("add")
    notebook.moveFree(note: id, block: try boxes()[0], x: 500, y: 350); try drain("move")
    let free = try boxes()[0]
    let box = notebook.document(note: id, block: free)
    box.replace(with: "abc"); try flush(box)
    // The phone deletes the box; the Mac has not drawn that yet and goes on typing in it.
    _ = try editAndWait(model, id) { note in
        let mark = try note.snapshot().textBlocks.first { $0.id == free.id }!
        _ = try note.submit(command: NotebookController.command(mark.head, .deleteText(markId: mark.id, base: NotebookController.base(mark.head))))
    }
    box.replace(with: "abcdef"); try flush(box)
    var live = try boxes()
    try check(live.count == 1 && live[0].text == "abcdef", "the words go into a new box: \(live.map(\.text))")
    let at = (Double(live[0].originX) + live[0].transform.tx, Double(live[0].originY) + live[0].transform.ty)
    try check(at == (500, 350), "at the same place: \(at)")
    box.replace(with: "abcdefg"); try flush(box)
    live = try boxes()
    try check(live.count == 1 && live[0].text == "abcdefg", "and the next words go into that box: \(live.map(\.text))")
    try check(notebook.document(note: id, block: live[0]) === box, "which keeps the session, so its editor and caret stay")
}

@MainActor private func lateListingChecks() throws {
    let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let model = LibraryModel(folder: dir.appendingPathComponent("a")), workspace = Workspace(model: model)
    let id = try workspace.newNote()
    let copy = dir.appendingPathComponent("copy.snote")
    let note = try model.library!.openNote(noteId: id); _ = try note.exportCopy(destinationPath: copy.path); try note.closeNote()
    func merge(_ between: () throws -> Void) throws {
        var done = false
        model.syncIncoming(file: copy, noteId: id, phone: "phone") { _ in done = true }
        model.worker.sync {}   // the merge ran and read the lists; adopting them waits for the main thread
        try between()
        try pump("merge") { done }
    }
    var made = ""
    try merge { made = try model.createNote(notebook: nil) }
    try check(model.notes.contains { $0.id == made }, "a note made meanwhile stays listed")
    try merge { model.setFolder(dir.appendingPathComponent("b")) }
    try check(model.notes.isEmpty, "the old folder's notes are not listed in the new one: \(model.notes.count)")
}

@MainActor private func unopenableFolderChecks() throws {
    let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir.appendingPathComponent("a")), workspace = Workspace(model: model)
    _ = try workspace.newNote()
    let file = dir.appendingPathComponent("not-a-folder"); try Data("x".utf8).write(to: file)
    model.setFolder(file)
    try check(model.notes.isEmpty && model.error != nil, "a folder that cannot be opened lists nothing and says why: \(model.notes.count)")
}

@MainActor private func reloadCallbackChecks() throws {
    let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir), workspace = Workspace(model: model)
    let id = try workspace.newNote(); try model.open(id: id)
    var ran = 0
    model.reloadInPlace(id: id) { _ in ran += 1 }
    model.reloadInPlace(id: id) { _ in ran += 1 }
    try pump("reload") { !model.reloading }; turn()
    try check(ran == 2, "a reload that was overtaken still answers its caller: \(ran)")
    _ = try model.library!.deleteNoteForever(noteId: id)
    ran = 0
    model.reloadInPlace(id: id) { _ in ran += 1 }
    try pump("failed reload") { !model.reloading }; turn()
    try check(ran == 1, "a reload that failed answers its caller: \(ran)")
    // Leaving the note answers whoever still waits for it.
    let next = try workspace.newNote(); try model.open(id: next)
    ran = 0
    model.reloadInPlace(id: next) { _ in ran += 1 }
    model.clearDrawing()
    try check(ran == 1, "leaving the note answers the caller: \(ran)")
}

@MainActor private func hiddenFolderImportChecks() throws {
    let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }
    for path in [".trash/gone.md", ".obsidian/app.json", "kept.md"] {
        let file = dir.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
    }
    let mapped = try MarkdownImport.map(dir)
    try check(mapped.entries.map(\.title) == ["kept"] && mapped.skipped.isEmpty, "hidden folders stay out: \(mapped.entries.map(\.title)) \(mapped.skipped)")
}

@MainActor private func refusedNotebookNameChecks() throws {
    let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }
    let vault = dir.appendingPathComponent("Inbox")
    let long = String(repeating: "é", count: 40)
    let paths = ["a.md", "\(long)/\(long)/b.md", "back\\slash/c.md", "tail /d.md"]
    for path in paths {
        let file = vault.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(path.utf8).write(to: file)
    }
    let model = LibraryModel(folder: dir.appendingPathComponent("lib")), workspace = Workspace(model: model)
    let notebook = NotebookController(model: model, workspace: workspace)
    var imported: Result<MarkdownImport, Error>?
    var listed: [Int] = []
    model.onChange = { listed.append(model.notes.count) }
    notebook.importMarkdown(vault) { imported = $0 }
    try pump("import") { imported != nil }
    _ = try imported!.get()
    try check(model.notes.count == paths.count, "every file came in: \(model.notes.count)")
    try check(listed.allSatisfy { $0 == 0 }, "the lists are read once, at the import's end: \(listed)")
}

@MainActor private func archivedMemberChecks() throws {
    let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir), workspace = Workspace(model: model)
    try workspace.createNotebook("Work")
    _ = try model.createNote(notebook: "Work")
    let filed = try model.createNote(notebook: "Work")
    _ = try editAndWait(model, filed) { note in
        let head = try note.snapshot().metadataHead
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [head.operationId], body: .setArchived(archived: true, base: NotebookController.base(head))))
    }
    try model.refresh()
    try check(model.notes.count == 1, "one note is archived")
    try workspace.deleteNotebook("Work")
    try check(try model.library!.listNotes().allSatisfy { $0.notebook == nil }, "every member went to the Inbox")
}

@MainActor private func unlinkableTitleChecks() throws {
    let text = "see [[Plan]] and [[Plan|the plan]]"
    for title in ["Plan [v2]", "Plan | old"] {
        try check(Markdown.rewriteLinks(text, from: "Plan", to: title) == text, "links are left alone for \(title): \(Markdown.rewriteLinks(text, from: "Plan", to: title))")
    }
    let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir), workspace = Workspace(model: model)
    let notebook = NotebookController(model: model, workspace: workspace)
    var said = 0
    notebook.onError = { _ in said += 1 }
    let plan = try model.createNote(title: "Plan", notebook: nil)
    let source = try workspace.newNote(); try model.open(id: source)
    let doc = notebook.document(note: source)
    doc.replace(with: text); try flush(doc)
    notebook.refreshIndex(force: true)
    try pump("index") { model.notebookIndex.notes.count == 2 && model.notebookIndex.notes.contains { $0.text == text } }
    var renamed: Bool?
    notebook.rename(plan, to: "Plan [v2]") { renamed = $0 }
    try pump("rename") { renamed != nil }
    try check(renamed == true && said == 1 && workspace.title(of: plan) == "Plan [v2]", "the rename stands and the person is told: \(said)")
    try check(try storedSnapshot(model, source).textBlocks[0].text == text, "the links are as they were")
}

@MainActor private func failedMergeDuringLoadChecks() throws {
    let dir = scratch(); defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir.appendingPathComponent("lib")), workspace = Workspace(model: model)
    let id = try workspace.newNote()
    _ = try editAndWait(model, id) { note in
        let sheet = try note.snapshot().sheets[0]
        let marks: [MarkMutation] = try (0..<3).map { i in
            let samples = try encodeSamples(channels: SampleChannels(x: [100, 200], y: [Float(100 + i * 50), 150], pressure: [0.5, 0.5], elapsedMs: [0, 8], tilt: nil, orientation: nil))
            return .addStroke(markId: newId(), sheetId: sheet.id, samples: samples, brush: Brush(family: .pen, size: .medium, colour: .blue))
        }
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: marks)))
    }
    try model.refresh()
    let bad = dir.appendingPathComponent("bad.snote"); try Data("not a note".utf8).write(to: bad)
    model.openAsync(id: id)
    var failed = false
    do { try model.mergeSynchronously(copy: bad, noteId: id) } catch { failed = true }
    try check(failed, "the merge fails")
    try pump("every stroke still arrives") { !model.loading && model.drawing?.strokes.count == 3 }
}

@MainActor let hardeningEditorSuite: [Check] = [
    Check("hardening.composing-merge", "hardening-editor") { try composingMergeChecks() },
    Check("hardening.composing-switch", "hardening-editor") { try composingSwitchChecks() },
    Check("hardening.composing-edit", "hardening-editor") { try composingEditChecks() },
    Check("hardening.pasted-nul", "hardening-editor") { try pastedNulChecks() },
    Check("hardening.half-typed-title", "hardening-editor") { try halfTypedTitleChecks() },
    Check("hardening.empty-folder", "hardening-editor") { try emptyFolderChecks() },
    Check("hardening.deleted-box", "hardening-editor") { try deletedBoxChecks() },
    Check("hardening.late-listing", "hardening-editor") { try lateListingChecks() },
    Check("hardening.unopenable-folder", "hardening-editor") { try unopenableFolderChecks() },
    Check("hardening.reload-callbacks", "hardening-editor") { try reloadCallbackChecks() },
    Check("hardening.hidden-folders", "hardening-editor") { try hiddenFolderImportChecks() },
    Check("hardening.notebook-names", "hardening-editor") { try refusedNotebookNameChecks() },
    Check("hardening.archived-member", "hardening-editor") { try archivedMemberChecks() },
    Check("hardening.unlinkable-title", "hardening-editor") { try unlinkableTitleChecks() },
    Check("hardening.failed-merge", "hardening-editor") { try failedMergeDuringLoadChecks() },
]
