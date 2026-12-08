import AppKit
import CryptoKit
import SyncrCore
import SyncrCompanion
import SyncrMacKit

/// A picture as a build before ink stored it: the core's filtered source.
private let storedSVG = #"<svg viewBox="0 0 320 200"><g data-caption="One" data-step="1"><line stroke="var(--ink)" x1="10" x2="100" y1="20" y2="20"/><text x="10" y="40">Label</text></g></svg>"#

/// A note with a stored picture, image storage and "seen".
@MainActor func companionV2Checks() throws {
    // Storage: a stored picture stays and is not shown, image bytes immutable, seen monotone, relaunch keeps both.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-v2-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let original = "A passage to explain.\nSecond line.\n"
    var id = "", imageID = "", seenHead = ""
    var sourceBytes = Data()
    do {
        let model = LibraryModel(folder: dir)
        id = try model.createNote(notebook: nil)
        _ = try editAndWait(model, id) { note in
            let sheet = try note.snapshot().sheets[0]
            _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [.addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: original, style: TextStyle(size: .medium, colour: .ink))])))
        }
        // The owner's own submit stands in for the older build that stored it.
        let anchor = newId(), picture = newId()
        var s = try editAndWait(model, id) { note in
            var block = try note.snapshot().textBlocks[0]
            _ = try note.submit(command: Command(operationId: newId(), dependencies: [block.head.operationId], body: .companionMarks(mutations: [
                CompanionMutation(id: anchor, base: .absent, tombstone: false, body: .anchor(target: .text(blockId: block.id, start: 0, end: 21, detached: false))),
                CompanionMutation(id: picture, base: .absent, tombstone: false, body: .picture(anchorId: anchor, title: "Two steps", svg: storedSVG))])))
            block = try note.snapshot().textBlocks[0]
            _ = try note.submit(command: Command(operationId: newId(), dependencies: [block.head.operationId], body: .marks(mutations: [
                .spliceText(markId: block.id, base: .operation(operationId: block.head.operationId), offset: 21, delete: 0, insert: "\n![[syncr-drawing:\(picture)]]\n")])))
        }
        try check(s.companionItems.contains { $0.id == picture && !$0.tombstone }, "a stored picture stays in the note")
        let block = s.textBlocks.first { $0.role == .document }!
        try check(block.text.contains("![[syncr-drawing:\(picture)]]"), "and so does its embed line")
        let editor = DocumentEditor()
        editor.show(document: MemoryTextDocument(block.text), title: "Old", width: 1600)
        let layer = CompanionCardLayer(editor: editor)
        layer.show(items: s.companionItems, colour: .systemRed, controller: RecordingCompanionActions())
        try check(layer.rects.isEmpty && editor.imageGaps.isEmpty, "a stored picture has no card and takes no space")

        let canvas = NSImage(size: CGSize(width: 3000, height: 900), flipped: false) { rect in NSColor.systemTeal.setFill(); rect.fill(); return true }
        let source = NSBitmapImageRep(data: canvas.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        let prepared = try NoteImages.prepare(source)
        sourceBytes = prepared.data
        s = try editAndWait(model, id) { note in try NoteImageStore.place(prepared, atUTF8: 5, in: note) }
        let marks = s.images.filter { !$0.tombstone }
        try check(marks.count == 1 && marks[0].pixelWidth == 2400 && !marks[0].seenByCompanion, "pasted image stored through the core, unseen")
        if case .text = marks[0].placement {} else { throw CheckFailure(description: "image has a text placement") }
        imageID = marks[0].id; seenHead = marks[0].head.operationId
        let target = imageID
        s = try editAndWait(model, id) { note in try NoteImageStore.markSeen([target], in: note) }
        let seen = s.images.first { $0.id == imageID }!
        try check(seen.seenByCompanion && seen.head.operationId == seenHead, "MarkSeen sets seen without moving the placement head")
        _ = try editAndWait(model, id) { note in try NoteImageStore.markSeen([target], in: note) }
    }
    do {
        let model = LibraryModel(folder: dir)
        try model.open(id: id)
        let box = WorkerBox<Data>(Data()), wanted = imageID
        let s = try editAndWait(model, id) { note in box.set(try note.getImageBytes(imageId: wanted)) }
        let bytes = box.get()
        try check(s.images.first?.seenByCompanion == true && s.images.first?.id == imageID, "image and seen mark survive relaunch")
        try check(Data(SHA256.hash(data: bytes)) == Data(SHA256.hash(data: sourceBytes)), "stored image bytes unchanged after seen and reopen")
    }
    // The engine's request carries the scaled copy, not the stored original.
    let copy = try NoteImages.prepare(sourceBytes, longSide: 1280)
    try check(copy.width == 1280 && copy.data != sourceBytes, "provider copy is scaled, original untouched")
    print("Companion v2 checks: OK (stored picture kept and not shown, image bytes immutable, seen monotone, relaunch)")
}

