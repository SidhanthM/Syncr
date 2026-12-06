import AppKit
import Foundation
import SyncrCore
import SyncrCheckKit
import SyncrMacKit

/// Open pages v1 (P3): a note whose pages are not one auto-height sheet is refused on open, listed by Delete Notes with Fixed Pages, and
/// moved to Recently deleted only when that is called after the owner agrees.
@MainActor let fixedPagesSuite: [Check] = [
    Check("fixed-pages.refusal", "fixed-pages") { try fixedPagesRefusalChecks() },
    Check("fixed-pages.command", "fixed-pages") { try fixedPagesCommandChecks() },
]

/// A note made as a fixed-pages one: `.sized` makes its only page A4, `.second` adds a page after it, `.second` then deleted leaves it open.
enum FixedKind { case sized, second, secondDeleted }

/// Makes a note with fixed pages the way the old app did, with the core's own commands (the app has no tool for it any more).
@MainActor func makeFixedPagesNote(_ model: LibraryModel, title: String, _ kind: FixedKind) throws -> String {
    let id = try model.createNote(title: title, notebook: nil)
    _ = try editAndWait(model, id) { note in
        guard let first = try note.snapshot().pages.first(where: { !$0.tombstone }) else { throw ViewerError.unknownSheet }
        switch kind {
        case .sized:
            _ = try note.submit(command: Command(operationId: newId(), dependencies: [first.head.operationId],
                body: .marks(mutations: [.resizePage(sheetId: first.sheetId, base: NotebookController.base(first.head), width: 1600, height: 2263)])))
        case .second, .secondDeleted:
            let added = newId()
            let plan = try note.planAddPage(slot: .after(sheetId: first.sheetId), size: PageDims(width: 1600, height: 2263), operationId: newId(), sheetId: added)
            _ = try note.submit(command: plan.command)
            if kind == .secondDeleted, let page = try note.snapshot().pages.first(where: { $0.sheetId == added }) {
                _ = try note.submit(command: Command(operationId: newId(), dependencies: [page.head.operationId],
                    body: .marks(mutations: [.deletePage(sheetId: added, base: NotebookController.base(page.head))])))
            }
        }
    }
    return id
}

@MainActor private func disposableModel(_ name: String) -> (LibraryModel, Workspace, URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-\(name)-\(UUID().uuidString)")
    let model = LibraryModel(folder: dir)
    let workspace = Workspace(model: model)
    workspace.restoreSession()
    return (model, workspace, dir)
}

@MainActor private func fixedPagesRefusalChecks() throws {
    let (model, workspace, dir) = disposableModel("fixed-refusal")
    defer { try? FileManager.default.removeItem(at: dir) }
    let open = try workspace.newNote()
    let canvas = try workspace.newCanvas(title: "Board")
    let sized = try makeFixedPagesNote(model, title: "Sized", .sized)
    let paged = try makeFixedPagesNote(model, title: "Two pages", .second)
    let trimmed = try makeFixedPagesNote(model, title: "Back to one", .secondDeleted)
    for (id, fixed, what) in [(open, false, "a new note"), (canvas, false, "a canvas"), (sized, true, "a note with a fixed-size page"),
                              (paged, true, "a note with two pages"), (trimmed, false, "a note whose extra page was deleted")] {
        try check(try storedSnapshot(model, id).hasFixedPages == fixed, "\(what) \(fixed ? "has" : "has no") fixed pages")
    }

    // The synchronous open used by checks refuses without drawing, and a note that opens clears it again.
    try model.open(id: sized)
    try check(model.refusedNote == sized && model.drawing == nil, "a fixed-size note is refused: nothing is drawn")
    try model.open(id: open)
    try check(model.refusedNote == nil && model.drawing != nil, "an open page opens")
    try model.open(id: paged)
    try check(model.refusedNote == paged && model.drawing == nil, "a two-page note is refused")
    try model.open(id: trimmed)
    try check(model.refusedNote == nil && model.drawing != nil, "a note back to one page opens")

    // The app's own path (asynchronous), through the note view: the notice takes the canvas's place and Delete is wired.
    let rig = try InkRig(dir: dir.appendingPathComponent("rig"), debug: false)
    let view = NoteDetailView(model: rig.model)
    view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
    view.layoutSubtreeIfNeeded()
    let fixed = try makeFixedPagesNote(rig.model, title: "Meeting notes", .sized)
    let plain = try rig.workspace.newNote()
    var asked: [String] = []
    view.onDeleteRefused = { asked.append($0) }
    rig.model.openAsync(id: fixed)
    try spinMainLoop("refusal", timeout: 10) { rig.model.refusedNote == fixed }
    view.show(title: "Meeting notes", readOnly: false); view.noteChanged()
    try check(view.showsFixedPagesNotice && !rig.model.loading && rig.model.drawing == nil, "the notice is up for a fixed-page note, and nothing is loading")
    rig.model.openAsync(id: plain)
    try spinMainLoop("plain note", timeout: 10) { rig.model.drawing != nil && !rig.model.loading }
    view.noteChanged()
    try check(rig.model.refusedNote == nil && !view.showsFixedPagesNotice, "an open page replaces the notice")
    rig.model.openAsync(id: fixed)
    try spinMainLoop("refusal again", timeout: 10) { rig.model.refusedNote == fixed }
    view.noteChanged()
    try check(view.showsFixedPagesNotice, "and a fixed-page note brings it back")
    try check(asked.isEmpty, "nothing is deleted by showing the notice")
    view.pressRefusedDelete()
    try check(asked == [fixed], "its Delete button asks for that note, and only on a click")
    try check(FixedPagesList.refusal == "This note has fixed pages, which Syncr no longer has.", "the notice says what the ticket says")
}

@MainActor private func fixedPagesCommandChecks() throws {
    let (model, workspace, dir) = disposableModel("fixed-command")
    defer { try? FileManager.default.removeItem(at: dir) }
    let keep = try workspace.newNote()
    let canvas = try workspace.newCanvas(title: "Board")
    let sized = try makeFixedPagesNote(model, title: "Sized", .sized)
    let paged = try makeFixedPagesNote(model, title: "Two pages", .second)
    _ = try makeFixedPagesNote(model, title: "Back to one", .secondDeleted)
    try check(workspace.availableCommands().contains(.deleteFixedPages), "the command is always available, with no note open too")
    try check(AppCommand.deleteFixedPages.title == "Delete Notes with Fixed Pages…" && AppCommand.matching("fixed", available: workspace.availableCommands()) == [.deleteFixedPages],
              "and the palette finds it")

    var found: [(id: String, title: String)]?
    model.fixedPageNotes { found = try? $0.get() }
    try spinMainLoop("scan", timeout: 15) { found != nil }
    try check(Set(found!.map(\.id)) == [sized, paged] && Set(found!.map(\.title)) == ["Sized", "Two pages"], "it lists the fixed-page notes by title, and no other")
    try check(model.notes.count == 5 && model.deleted.isEmpty, "listing deletes nothing: no code deletes a note on its own")
    let detail = FixedPagesList.detail(found!.map(\.title))
    try check(detail.contains("• Sized") && detail.contains("• Two pages") && detail.contains("Recently deleted") && FixedPagesList.title(2) == "Delete 2 notes with fixed pages?",
              "the confirmation names each note and where they go")
    try check(FixedPagesList.detail((1...15).map { "N\($0)" }).contains("and 3 more"), "a long list is cut with a count")

    // Open one, then the owner agrees: both move to Recently deleted, the rest stay, and the shown note gives way.
    workspace.open(sized)
    try workspace.delete(ids: found!.map(\.id))
    try check(Set(model.deleted.map(\.id)) == [sized, paged] && Set(model.notes.map(\.id)).isSuperset(of: [keep, canvas]) && model.notes.count == 3,
              "the agreed notes are in Recently deleted, the others are left")
    try check(workspace.active != sized, "a shown note that was deleted gives way")
    try workspace.restore(paged, open: false)
    try check(model.notes.contains { $0.id == paged } && model.deleted.map(\.id) == [sized], "and they can be restored from there")
    var again: [(id: String, title: String)]?
    model.fixedPageNotes { again = try? $0.get() }
    try spinMainLoop("rescan", timeout: 15) { again != nil }
    try check(again!.map(\.id) == [paged], "a restored fixed-page note is listed again")
}

/// The refusal and the command's confirmation as pictures from a disposable library (`--fixed-pages-shots <folder>`). Nothing goes on screen.
@MainActor func fixedPagesScreenshots(into folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let dir = folder.appendingPathComponent("library")
    try? FileManager.default.removeItem(at: dir)
    let rig = try InkRig(dir: dir, debug: false)
    rig.cleanup = false
    let view = NoteDetailView(model: rig.model)
    view.frame = NSRect(x: 0, y: 0, width: 900, height: 560)
    view.layoutSubtreeIfNeeded()
    let titles = ["Meeting notes", "Sketchbook", "Dec 4th, 2026"]
    let ids = try titles.map { try makeFixedPagesNote(rig.model, title: $0, $0 == "Sketchbook" ? .second : .sized) }
    _ = try rig.workspace.newNote()
    rig.model.openAsync(id: ids[0])
    try spinMainLoop("refusal", timeout: 10) { rig.model.refusedNote == ids[0] }
    view.show(title: titles[0], readOnly: false); view.noteChanged()
    var found: [(id: String, title: String)]?
    rig.model.fixedPageNotes { found = try? $0.get() }
    try spinMainLoop("scan", timeout: 15) { found != nil }
    let confirm = SheetDialog.debugSurface(title: FixedPagesList.title(found!.count), detail: FixedPagesList.detail(found!.map(\.title)), field: nil, ok: "Move to Recently Deleted", destructive: true)
    for dark in [false, true] {
        for (name, shot) in [("refusal", view as NSView), ("confirmation", confirm)] {
            guard let rep = shot.map({ SheetKit.snapshot($0, dark: dark) }) ?? nil, let png = rep.representation(using: .png, properties: [:]) else { continue }
            try png.write(to: folder.appendingPathComponent("\(name)\(dark ? "-dark" : "").png"))
        }
    }
    print("fixed-pages screenshots written to \(folder.path) (\(found!.count) fixed-page notes found)")
}
