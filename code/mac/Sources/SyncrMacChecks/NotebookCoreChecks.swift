import AppKit
import Foundation
import SyncrCore
import SyncrMacKit
import SyncrCheckKit

@MainActor private func pump(_ name: String, until condition: () -> Bool) throws {
    try spinMainLoop("notebook: " + name, timeout: 15, until: condition)
}
@MainActor private func save(_ session: TextSession, _ text: String) throws {
    session.replace(with: text)
    var ok: Bool?
    session.flush { ok = $0 }
    try pump("save") { ok != nil }
    try check(ok == true, "save failed: \(session.status)")
}

/// The same reader seam used by NotebookController; completions are held to exercise interleavings
/// without opening a real note or depending on worker timing.
@MainActor private func incrementalIndexChecks() throws {
    typealias Revision = NotebookIndexUpdater.Revision
    let a = Revision(id: "a", sequence: 1, title: "Alpha", writable: true)
    let b = Revision(id: "b", sequence: 1, title: "Beta", writable: true)
    let c = Revision(id: "c", sequence: 1, title: "Locked", writable: false)
    var source = NotebookIndexUpdater.Source(folder: URL(fileURLWithPath: "/disposable-A"), notes: [a, b, c])
    var reads: [String] = [], waiting: [(String, @MainActor (Result<IndexedNote, Error>) -> Void)] = []
    var publications: [[IndexedNote]] = []
    let updater = NotebookIndexUpdater(source: { source }, read: { id, done in
        reads.append(id); waiting.append((id, done))
    }, publish: { publications.append($0) })
    func finish(_ title: String, _ text: String = "") {
        let (id, done) = waiting.removeFirst()
        done(.success(IndexedNote(id: id, title: title, text: text, writable: true)))
    }
    updater.refresh(); finish("Alpha", "[[Beta]] #tag\nneedle"); finish("Beta")
    try check(reads == ["a", "b"] && publications.last?.count == 3, "initial index reads only writable notes")
    let initial = reads.count
    updater.refresh(); updater.refresh()
    try check(reads.count == initial, "unchanged index performs zero snapshot reads")
    source.notes[0].sequence += 1
    updater.refresh(); finish("Alpha", "[[Beta]] #updated\nnew needle")
    let index = NotebookIndex(notes: publications.last!)
    try check(reads.count == initial + 1 && reads.last == "a", "one-note update reads exactly one snapshot")
    try check(index.tags.first?.0 == "updated" && index.backlinks(to: "Beta").first?.id == "a" && index.search("new needle").first?.id == "a", "incremental tags, backlinks and search")
    source.notes[1].title = "Renamed" // Include title even if a metadata producer did not bump sequence.
    updater.refresh(); finish("Renamed")
    try check(reads.last == "b" && NotebookIndex(notes: publications.last!).resolve("Renamed")?.id == "b", "rename invalidates just its note")
    let beforeDelete = reads.count
    source.notes.remove(at: 1); updater.refresh()
    try check(reads.count == beforeDelete && publications.last?.contains { $0.id == "b" } == false, "delete removes entry without rereads")
    source.notes[0].writable = false; updater.refresh()
    try check(reads.count == beforeDelete && publications.last?.first?.text == "" && publications.last?.first?.writable == false, "writability loss removes indexed text without reading")
    source.notes[0].writable = true; updater.refresh(); finish("Alpha", "restored")
    try check(reads.count == beforeDelete + 1, "writability gain reads the document")

    // Two changes to the same note while reading: old data never publishes, next pass reads it once.
    source.notes[0].sequence += 1; updater.refresh()
    let beforeStale = publications.count
    source.notes[0].sequence += 1; updater.refresh(); updater.refresh()
    finish("Alpha", "stale")
    try check(publications.count == beforeStale && waiting.count == 1, "stale pass is not published; in-flight refreshes coalesce")
    finish("Alpha", "latest")
    try check(publications.last?.first?.text == "latest", "edit during pass is reindexed")
    // Also reconcile live metadata with no refresh notification.
    source.notes[0].sequence += 1; updater.refresh(); source.notes.removeFirst()
    finish("Alpha", "deleted during read")
    try check(publications.last?.map(\.id) == ["c"], "delete during pass cannot resurrect a note")

    source.notes = [a, b]; updater.refresh()
    let beforeSwitch = publications.count
    source.folder = URL(fileURLWithPath: "/disposable-B"); source.notes = [a]
    updater.reset(); updater.refresh()
    finish("Old library", "stale")
    try check(publications.count == beforeSwitch, "old library result ignored after reset")
    finish("New library", "new body")
    try check(publications.last?.first?.title == "New library", "same ID/sequence in a new library rereads")
    source.notes[0].sequence += 1; updater.refresh()
    // Return to A while a B read is in flight, with the same metadata as the first A load.
    source.folder = URL(fileURLWithPath: "/disposable-A"); source.notes = [a]
    updater.reset(); updater.refresh(); finish("Late B"); finish("Back to A")
    try check(publications.last?.first?.title == "Back to A", "A-B-A switch rejects stale result by generation")

    // Failed changed-note reads must not keep old searchable text; explicit recovery retries.
    source.notes[0].sequence += 1; updater.refresh()
    let (_, failed) = waiting.removeFirst(); failed(.failure(ViewerError.unavailable))
    try check(publications.last?.isEmpty == true, "read failure does not retain stale entry")
    updater.refresh(force: true); finish("Recovered", "recovered")
    try check(publications.last?.first?.text == "recovered", "explicit recovery rebuilds")
    source.notes = [a, b]; updater.refresh()
    let beforeRecovery = reads.count
    updater.refresh(force: true); updater.refresh(force: true)
    finish("Alpha"); finish("Beta")
    // Exactly one pending recovery, not one full pass per refresh.
    finish("Alpha"); finish("Beta")
    try check(reads.count == beforeRecovery + 3 && waiting.isEmpty, "forced recovery during a pass is coalesced")
    source.notes = (0..<64).map { Revision(id: "bulk-\($0)", sequence: 1, title: "Note \($0)", writable: true) }
    let beforeBulk = reads.count
    updater.refresh()
    for i in 0..<64 { finish("Note \(i)", "body \(i)") }
    try check(reads.count == beforeBulk + 64 && waiting.isEmpty, "64-note initial load reads 64 snapshots")
    source.notes[17].sequence += 1
    updater.refresh(); finish("Note 17", "changed")
    try check(reads.count == beforeBulk + 65 && publications.last?[17].text == "changed", "64-note library: one-note change reads 1, not 64 snapshots")
    source.notes.reverse(); updater.refresh()
    try check(reads.count == beforeBulk + 65 && publications.last?.first?.id == "bulk-63", "enumeration reorder reuses all snapshots")
    print("Incremental index: OK (64-note load 64 reads; unchanged 0; one-note change 1; rename/delete/writability, stale/in-flight, library generations, failure/recovery)")
}

@MainActor func notebookCoreN1Checks() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-notebook-n1-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    var id = "", exact = ""
    do {
        let model = LibraryModel(folder: dir), workspace = Workspace(model: model)
        let notebook = NotebookController(model: model, workspace: workspace)
        id = try workspace.newNote(); try model.open(id: id)
        let doc = notebook.document(note: id)
        // Every save here stands for its own pause (the default groups saves a keystroke apart into one undo step).
        TextSession.runGap = 0; defer { TextSession.runGap = 0.3 }
        try check(try storedSnapshot(model, id).textBlocks.isEmpty, "opening empty note does not migrate/create text")
        try save(doc, "# Café 🦉\nhello")
        var s = try storedSnapshot(model, id)
        try check(s.textBlocks.count == 1 && s.textBlocks[0].role == .document && s.textBlocks[0].text == doc.text, "real core document persisted")
        let seq = s.localSequence
        try save(doc, "# Café 🦉\nhello world")
        s = try storedSnapshot(model, id)
        try check(s.localSequence == seq + 1, "one pause is one splice operation")
        var undone = false
        notebook.onHistory = { undone = true }
        doc.history(redo: false); try pump("text undo") { undone }
        try check(try storedSnapshot(model, id).textBlocks[0].text == "# Café 🦉\nhello", "core text undo")
        undone = false; doc.history(redo: true); try pump("text redo") { undone }
        try check(try storedSnapshot(model, id).textBlocks[0].text == "# Café 🦉\nhello world", "core text redo")
        // The same undo stack includes an ink mark between two text edits.
        let sheet = s.sheets[0]
        var inkDone = false
        let channels = SampleChannels(x: [200, 250], y: [200, 260], pressure: [0.5, 0.5], elapsedMs: [0, 8], tilt: nil, orientation: nil)
        let commit = StrokeCommit(noteId: id, sheetId: sheet.id, strokeId: newId(), brush: Brush(family: .pen, size: .medium, colour: .blue), samples: try encodeSamples(channels: channels))
        model.appendLiveStroke(commit) { result in if case .success = result { inkDone = true } }
        try pump("ink commit") { inkDone }
        try save(doc, doc.text + "!")
        undone = false; doc.history(redo: false); try pump("undo after ink") { undone }
        try check(try storedSnapshot(model, id).strokes.filter { !$0.tombstone }.count == 1, "first undo changes text, not ink")
        undone = false; doc.history(redo: false); try pump("undo ink") { undone }
        try check(try storedSnapshot(model, id).strokes.filter { !$0.tombstone }.isEmpty, "second undo crosses to ink")
        undone = false; doc.history(redo: true); try pump("redo ink") { undone }
        undone = false; doc.history(redo: true); try pump("redo text") { undone }
        s = try storedSnapshot(model, id)
        try check(s.strokes.filter { !$0.tombstone }.count == 1 && s.textBlocks[0].text.hasSuffix("!"), "redo crosses ink and text")
        exact = s.textBlocks[0].text
        notebook.setWidth(note: id, width: 1250)
        var drained = false; model.drainNotebookWork { drained = true }; try pump("width") { drained }
        try check(try storedSnapshot(model, id).textBlocks[0].width == 1250, "document width persisted")
        // The Mac's column goes into the block only with a text edit made here, and one undo takes both back.
        let column = Float((DocumentLayout.columnWidth() + 200).rounded())
        let beforeOpen = try storedSnapshot(model, id).localSequence
        var flushed = false; notebook.document(note: id).flush { _ in flushed = true }; try pump("flush with nothing typed") { flushed }
        try check(try storedSnapshot(model, id).localSequence == beforeOpen, "opening and flushing write no width")
        let typedBefore = try storedSnapshot(model, id).textBlocks[0].text
        try save(doc, typedBefore + " wide")
        s = try storedSnapshot(model, id)
        try check(s.textBlocks[0].width == column && s.localSequence == beforeOpen + 2, "a text edit carries the column's width (\(s.textBlocks[0].width))")
        undone = false; doc.history(redo: false); try pump("undo edit with width") { undone }
        s = try storedSnapshot(model, id)
        try check(s.textBlocks[0].width == 1250 && s.textBlocks[0].text == typedBefore, "one undo takes the edit and its width back")
        undone = false; doc.history(redo: true); try pump("redo edit with width") { undone }
        s = try storedSnapshot(model, id)
        try check(s.textBlocks[0].width == column && s.textBlocks[0].text == typedBefore + " wide", "and one redo brings both back")
        exact = s.textBlocks[0].text
        notebook.addFree(note: id, x: 1800, y: 300, text: "free")
        drained = false; model.drainNotebookWork { drained = true }; try pump("free add") { drained }
        s = try storedSnapshot(model, id)
        let free = s.textBlocks.first { $0.role == .free }!
        notebook.moveFree(note: id, block: free, x: 1900, y: 450)
        drained = false; model.drainNotebookWork { drained = true }; try pump("free move") { drained }
        s = try storedSnapshot(model, id)
        try check(s.textBlocks[1].transform.tx == 100 && s.textBlocks[1].transform.ty == 150, "free handle move uses core transform")
        try save(notebook.document(note: id, block: free), "")
        try check(!(try storedSnapshot(model, id).textBlocks[1].tombstone), "an emptied free box stays while it is being typed in")
        notebook.deleteEmptyFree(note: id, block: free)
        drained = false; model.drainNotebookWork { drained = true }; try pump("emptied free left") { drained }
        try check(try storedSnapshot(model, id).textBlocks[1].tombstone, "empty free text deleted when left")
        notebook.addFree(note: id, x: 3400, y: 100)
        drained = false; model.drainNotebookWork { drained = true }; try pump("empty free add") { drained }
        let emptyFree = try storedSnapshot(model, id).textBlocks.last!
        notebook.deleteEmptyFree(note: id, block: emptyFree)
        drained = false; model.drainNotebookWork { drained = true }; try pump("empty free left") { drained }
        try check(try storedSnapshot(model, id).textBlocks.last!.tombstone, "leaving a never-typed free block deletes it")
        let editor = DocumentEditor()
        editor.show(document: doc, title: "Pause", width: 1250)
        let beforePause = try storedSnapshot(model, id).localSequence, started = Date()
        editor.debugSetText(doc.text + "\ndebounced")
        try pump("half-second pause save") { !doc.dirty && !doc.saving }
        let milliseconds = Date().timeIntervalSince(started) * 1000
        try check(milliseconds < 500, "pause saved within half a second (\(milliseconds) ms)")
        try check(try storedSnapshot(model, id).localSequence == beforePause + 1, "editor pause stores exactly one splice")
        exact = doc.text
        print(String(format: "Notebook debounce: %.1f ms from input to core acknowledgement", milliseconds))
        workspace.saveSession()
        try check(model.readState("slash.json") == nil, "the built-in slash commands are no longer written to slash.json")
    }
    do {
        let model = LibraryModel(folder: dir), workspace = Workspace(model: model)
        workspace.restoreSession(); try model.open(id: id)
        try check(workspace.active == id && model.drawing?.textBlocks.first?.text == exact, "restart restores session and exact saved text")
    }
    // An exported copy imported on another Mac is writable there (link v1), including the text API seam.
    let copyFolder = dir.appendingPathComponent("read-only")
    let lib = try openLibrary(rootPath: dir.path)
    let note = try lib.openNote(noteId: id), export = dir.appendingPathComponent("export.snote")
    _ = try note.exportCopy(destinationPath: export.path); try note.closeNote()
    let copyModel = LibraryModel(folder: copyFolder), w = Workspace(model: copyModel)
    let imported = try copyModel.importCopy(from: export)
    try copyModel.open(id: imported.id)
    let adapter = NotebookController(model: copyModel, workspace: w)
    let session = adapter.document(note: imported.id, block: copyModel.drawing?.textBlocks.first)
    try check(session.writable && session.text == exact, "a phone copy is writable on the Mac (link v1: the Mac is primary)")
    var refused = false
    copyModel.editNote(id: newId(), work: { _ in }) { if case .failure = $0 { refused = true } }
    try check(refused, "the core adapter refuses a note that is not in the library")
    print("Notebook N1 core checks: OK (pause splice, restart, mixed ink/text undo/redo, width, free move/delete, imported copy writable)")
}

/// Latency-v1 T.2: text is committed every ~150 ms while typing, but one undo takes back the whole run and one redo restores it.
/// A sync merges a phone edit into the stored text; the Mac's buffer has not seen it, and a key is pressed (finding 2).
@MainActor func notebookMergeChecks() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-notebook-merge-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    TextSession.runGap = 0; defer { TextSession.runGap = 0.3 }
    let model = LibraryModel(folder: dir), workspace = Workspace(model: model)
    let notebook = NotebookController(model: model, workspace: workspace)
    let id = try workspace.newNote(); try model.open(id: id)
    let doc = notebook.document(note: id)
    let start = "🦉 one two three"
    try save(doc, start)
    // The phone's edit goes straight to the stored text, as a merge does.
    func phone(_ at: Int, _ insert: String) throws {
        var done = false
        model.editNote(id: id, work: { handle in
            let mark = try handle.snapshot().textBlocks.first { $0.role == .document && !$0.tombstone }!
            _ = try handle.submit(command: NotebookController.command(mark.head, .spliceText(markId: mark.id, base: NotebookController.base(mark.head), offset: UInt32(at), delete: 0, insert: insert)))
        }, completion: { _ in done = true })
        try pump("phone edit") { done }
    }
    func stored() throws -> String { try storedSnapshot(model, id).textBlocks[0].text }
    let emoji = "🦉".utf8.count
    // Phone at the start, Mac types in the middle; phone in the middle, Mac at the end; phone at the end, Mac at the start.
    try phone(0, "A "); try save(doc, "🦉 one X two three")
    try check(try stored() == "A 🦉 one X two three" && doc.text == "A 🦉 one X two three", "phone edit at the start survives a key in the middle: \(try stored())")
    try phone(emoji + 2 + 3 + 1, " P"); try save(doc, doc.text + "!")
    try check(try stored().hasSuffix("two three!") && (try stored()).contains(" P") && doc.text == (try stored()), "phone edit in the middle survives a key at the end: \(try stored())")
    let before = try stored()
    try phone(before.utf8.count, " Z"); try save(doc, "> " + doc.text)
    try check(try stored() == "> " + before + " Z" && doc.text == (try stored()), "phone edit at the end survives a key at the start: \(try stored())")
    // Overlap: the phone changed the same place; both texts stay.
    let base = doc.text, at = base.utf8.count - 1
    try phone(at, "PHONE")
    try save(doc, String(base.dropLast()) + "MAC")
    try check(try stored().contains("PHONE") && (try stored()).contains("MAC"), "overlapping edits keep both texts: \(try stored())")
    print("Notebook merge checks: OK")
}

/// Undo from the window goes to the box that was typed in, so one press takes back its whole run (finding 10).
@MainActor func notebookFreeUndoChecks() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-notebook-free-undo-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir), workspace = Workspace(model: model)
    let notebook = NotebookController(model: model, workspace: workspace)
    let id = try workspace.newNote(); try model.open(id: id)
    try save(notebook.document(note: id), "document")
    notebook.addFree(note: id, x: 400, y: 300)
    var drained = false; model.drainNotebookWork { drained = true }; try pump("free add") { drained }
    let free = try storedSnapshot(model, id).textBlocks.first { $0.role == .free }!
    let box = notebook.document(note: id, block: free)
    for text in ["a", "ab", "abc"] { try save(box, text) }
    var undone = false
    notebook.onHistory = { undone = true }
    notebook.undoStep(note: id, redo: false); try pump("undo in the box") { undone }
    func freeText() throws -> String { try storedSnapshot(model, id).textBlocks.first { $0.id == free.id }!.text }
    try check(try freeText() == "", "one undo takes back the whole run typed in a free box (\(try freeText()))")
    undone = false; notebook.undoStep(note: id, redo: true); try pump("redo in the box") { undone }
    try check(try freeText() == "abc", "and one redo brings it back (\(try freeText()))")
}

@MainActor func notebookRunChecks() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-notebook-run-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir), workspace = Workspace(model: model)
    let notebook = NotebookController(model: model, workspace: workspace)
    let id = try workspace.newNote(); try model.open(id: id)
    let doc = notebook.document(note: id)
    var undone = false
    notebook.onHistory = { undone = true }
    func text() throws -> String { try storedSnapshot(model, id).textBlocks[0].text }
    func undo(_ redo: Bool, _ name: String) throws { undone = false; doc.history(redo: redo); try pump(name) { undone } }
    func pause(_ s: Double) { RunLoop.current.run(until: Date(timeIntervalSinceNow: s)) }
    func type(_ words: [String]) throws { for w in words { try save(doc, doc.text + w); pause(0.02) } }
    try type(["hello"])
    pause(0.4)
    let seq = try storedSnapshot(model, id).localSequence
    try type([" one", " two", " three"])
    try check(try storedSnapshot(model, id).localSequence == seq + 3, "three commits of one run are three operations")
    try undo(false, "run undo")
    try check(try text() == "hello", "one undo takes back the whole typing run (\(try text()))")
    try undo(true, "run redo")
    try check(try text() == "hello one two three", "one redo brings the run back (\(try text()))")
    pause(0.4)
    try type([" four"])
    try undo(false, "second run undo")
    try check(try text() == "hello one two three", "a run after a pause is a step of its own (\(try text()))")
    try undo(false, "first run again")
    try check(try text() == "hello", "and the run before it is the next step (\(try text()))")
    try undo(true, "redo one"); try undo(true, "redo two")
    try check(try text() == "hello one two three four", "redo brings both back (\(try text()))")
    // An ink mark after a run is a step of its own: undo takes the ink first, then the run.
    let sheet = try storedSnapshot(model, id).sheets[0]
    var inkDone = false
    let channels = SampleChannels(x: [200, 250], y: [200, 260], pressure: [0.5, 0.5], elapsedMs: [0, 8], tilt: nil, orientation: nil)
    let commit = StrokeCommit(noteId: id, sheetId: sheet.id, strokeId: newId(), brush: Brush(family: .pen, size: .medium, colour: .blue), samples: try encodeSamples(channels: channels))
    model.appendLiveStroke(commit) { result in if case .success = result { inkDone = true } }
    try pump("ink commit") { inkDone }
    try undo(false, "undo ink")
    try check(try storedSnapshot(model, id).strokes.filter { !$0.tombstone }.isEmpty && (try text()) == "hello one two three four", "undo after ink takes the ink only")
    try undo(false, "undo run after ink")
    try check(try text() == "hello one two three", "then one step of the run before it (\(try text()))")

    // The editor's commit timing: at once for the first key, then no more than every 150 ms and no key waits over 250 ms.
    try check(TypingThrottle.delay(now: 10, dirtySince: 10, lastCommit: 0) == 0, "the first keystroke after a quiet spell commits at once")
    try check(abs(TypingThrottle.delay(now: 10.05, dirtySince: 10.05, lastCommit: 10.0) - 0.10) < 1e-9, "a key 50 ms after a commit waits for the 150 ms gap")
    try check(abs(TypingThrottle.delay(now: 10.2, dirtySince: 10.0, lastCommit: 10.19) - 0.05) < 1e-9, "no key waits more than 250 ms")
    try check(TypingThrottle.delay(now: 10.5, dirtySince: 10.0, lastCommit: 10.4) == 0, "an overdue commit is not delayed again")
    print("Notebook typing-run checks: OK (one undo per run, redo, run after a pause, ink between)")
}

@MainActor func notebookCoreN2N3Checks() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-notebook-n23-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let vault = dir.appendingPathComponent("Vault"), nested = vault.appendingPathComponent("Projects/Work")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let text = "# Outline\n\n[[Target|shown]] #project/work\nbytes é e\u{301} 🦉\n"
    try Data(text.utf8).write(to: vault.appendingPathComponent("Source.md"))
    try Data("# Target\nbody\n".utf8).write(to: nested.appendingPathComponent("Target.md"))
    try Data().write(to: vault.appendingPathComponent("Empty.md"))
    try Data([1, 2, 3]).write(to: vault.appendingPathComponent("picture.jpg"))
    let model = LibraryModel(folder: dir.appendingPathComponent("lib")), workspace = Workspace(model: model)
    let notebook = NotebookController(model: model, workspace: workspace)
    var imported: Result<MarkdownImport, Error>?
    notebook.importMarkdown(vault) { imported = $0 }
    try pump("vault import") { imported != nil }
    let mapped = try imported!.get()
    try check(mapped.entries.count == 3 && mapped.skipped == ["picture.jpg"], "vault import counts/skips")
    let source = model.notes.first { $0.title == "Source" }!, target = model.notes.first { $0.title == "Target" }!
    try check(target.notebook == "Vault › Projects › Work" && source.notebook == "Vault", "core notebooks match source paths")
    try check(try storedSnapshot(model, source.id).textBlocks[0].text.utf8.elementsEqual(text.utf8), "vault core exact bytes")
    try check(try storedSnapshot(model, model.notes.first { $0.title == "Empty" }!.id).textBlocks.count == 1, "empty file has document")
    notebook.refreshIndex(force: true)
    try pump("index rebuilt") { model.notebookIndex.notes.count == 3 }
    try check(model.notebookIndex.backlinks(to: "target").first?.id == source.id && model.notebookIndex.tags.first?.0 == "project/work", "derived backlinks and tags")
    var renamed: Bool?
    notebook.rename(target.id, to: "Renamed") { renamed = $0 }
    try pump("rename links") { renamed != nil }
    try check(renamed == true && storedSnapshot(model, source.id).textBlocks[0].text.contains("[[Renamed|shown]]"), "rename rewrites links via undoable splice")
    var undone = false; notebook.onHistory = { undone = true }; notebook.history(note: source.id, redo: false)
    try pump("undo rename rewrite") { undone }
    try check(try storedSnapshot(model, source.id).textBlocks[0].text.utf8.elementsEqual(text.utf8), "rewrite has ordinary core undo")
    // Two notes titled "Target": links open the first, so renaming the second leaves them alone.
    renamed = nil; notebook.rename(target.id, to: "Target") { renamed = $0 }
    try pump("rename back") { renamed != nil }
    let twin = try model.createNote(title: "Target", notebook: nil)
    notebook.refreshIndex(force: true)
    try pump("index with twin") { model.notebookIndex.notes.count == model.notes.count && model.notebookIndex.resolve("Target")?.id == target.id }
    try check(model.notebookIndex.resolve("Target")?.id == target.id, "links to the title open the first note")
    renamed = nil; notebook.rename(twin, to: "Budget") { renamed = $0 }
    try pump("rename twin") { renamed != nil }
    try check(renamed == true && storedSnapshot(model, source.id).textBlocks[0].text.utf8.elementsEqual(text.utf8), "renaming the other note of a title keeps links to the first")
    try notebook.openLink("Missing")
    try check(workspace.title(of: workspace.active!) == "Missing", "missing wikilink creates and opens")
    workspace.selectNotebook("Vault")
    try notebook.openToday(); let today = workspace.active!
    try check(workspace.title(of: today) == NotebookIndex.dailyTitle() && workspace.note(today)?.notebook == "Vault", "today's note is made in the selected notebook")
    workspace.open(source.id)
    try notebook.openToday()
    try check(workspace.active == today, "and only once")
    try workspace.delete(today)
    try notebook.openToday()
    try check(workspace.active != today && workspace.title(of: workspace.active!) == NotebookIndex.dailyTitle(), "a deleted one is not opened: a new one is made")
    model.notebookIndex = NotebookIndex(); notebook.refreshIndex(force: true)
    try pump("index rebuild from nothing") { model.notebookIndex.notes.count == model.notes.count }
    try check(model.notebookIndex.search("bytes").first?.id == source.id, "full text search rebuilt")
    let out = dir.appendingPathComponent("out.md")
    var exported: Result<Void, Error>?
    notebook.exportMarkdown(note: source.id, to: out) { exported = $0 }
    try pump("export") { exported != nil }; try exported!.get()
    try check(try Data(contentsOf: out) == Data(text.utf8), "core export byte for byte")
    imported = nil; notebook.importMarkdown(out) { imported = $0 }; try pump("reimport") { imported != nil }; _ = try imported!.get()
    let again = model.notes.first { $0.title == "out" }!
    try check(try storedSnapshot(model, again.id).textBlocks[0].text.utf8.elementsEqual(text.utf8), "export reimport core byte roundtrip")
    try check(try Data(contentsOf: vault.appendingPathComponent("Source.md")) == Data(text.utf8), "vault source unchanged")
    print("Notebook N2/N3 core checks: OK (wikilinks, rename/undo, tags/backlinks/search rebuild, today, vault/core/export roundtrip)")
}

@MainActor let notebookCoreSuite: [Check] = [
    Check("notebook.core-n1") { try notebookCoreN1Checks() },
    Check("notebook.merge") { try notebookMergeChecks() },
    Check("notebook.editor-follows") { try notebookEditorFollowsChecks() },
    Check("notebook.free-undo") { try notebookFreeUndoChecks() },
    Check("notebook.run") { try notebookRunChecks() },
    Check("notebook.index-incremental") { try incrementalIndexChecks() },
    Check("notebook.core-n2-n3") { try notebookCoreN2N3Checks() },
]

/// The window's editors against a real library: a merged edit reaches the field being typed in, a canvas keeps nothing of the
/// note before it, and Add to Note leaves what is selected alone.
@MainActor func notebookEditorFollowsChecks() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-follow-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir), workspace = Workspace(model: model)
    let controller = MainWindowController(model: model, workspace: workspace) { _ in NSMenu() }
    defer { controller.quit(); controller.window.close() }
    let id = try workspace.newNote()
    func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap { all($0) } }
    let content = controller.window.contentView!
    func fields() -> [MarkdownTextView] {
        content.layoutSubtreeIfNeeded()
        return all(content).compactMap { $0 as? MarkdownTextView }.filter { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }
    }
    func pause(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    func type(_ view: MarkdownTextView, _ text: String) { view.insertText(text, replacementRange: NSRange(location: view.string.utf16.count, length: 0)) }
    func block(_ role: TextRole) throws -> TextBlockView? { try storedSnapshot(model, id).textBlocks.first { $0.role == role && !$0.tombstone } }

    /// The phone's words land in the stored text while the Mac's save waits behind them on the same queue.
    func merge(_ view: MarkdownTextView, _ role: TextRole) throws {
        type(view, "one two"); pause(1)
        var phoneDone = false
        model.editNote(id: id, work: { handle in
            let mark = try handle.snapshot().textBlocks.first { $0.role == role && !$0.tombstone }!
            _ = try handle.submit(command: NotebookController.command(mark.head, .spliceText(markId: mark.id, base: NotebookController.base(mark.head), offset: 0, delete: 0, insert: "PHONE ")))
        }, completion: { _ in phoneDone = true })
        type(view, " three")
        try pump("phone") { phoneDone }; pause(1)
        try check(view.string == "PHONE one two three", "the field shows the merge: \(view.string)")
        type(view, "!"); pause(1)
        try check(try block(role)?.text == "PHONE one two three!", "the next keystroke keeps the merged words: \(try block(role)?.text ?? "")")
    }
    let toggle = NSMenuItem(); toggle.representedObject = AppCommand.toggleDrawType.rawValue
    controller.runMenu(toggle) // a note opens in Draw, which takes no typing
    try pump("page") { fields().count == 1 }
    let page = fields()[0]
    try merge(page, .document)
    controller.notebook.addFree(note: id, x: 100, y: 900)
    try pump("box") { fields().count == 2 }
    try merge(fields().first { $0 !== page }!, .free)

    // Add to Note leaves the selected words, and goes after them on a line of its own.
    let commands = controller.companionCommands as! CompanionController
    page.setSelectedRange((page.string as NSString).range(of: "one two")); commands.addToNote("Answer")
    try check(page.string == "PHONE one two\nAnswer\n three!", "Add to Note after a selection: \(page.string)")
    page.setSelectedRange(NSRange(location: page.string.utf16.count, length: 0)); commands.addToNote("End")
    try check(page.string == "PHONE one two\nAnswer\n three!\nEnd", "Add to Note at the end: \(page.string)")
    pause(1)
    let kept = try block(.document)?.text

    _ = try workspace.newCanvas(title: "C")
    try pump("canvas") { model.drawing?.geometry.isCanvas == true && page.string.isEmpty }
    try check(!page.isEditable, "the field of a canvas takes no typing")
    controller.editorShortcut("bold"); commands.addToNote("Stray"); pause(1)
    try check(try block(.document)?.text == kept, "the note before the canvas is left alone")
}
