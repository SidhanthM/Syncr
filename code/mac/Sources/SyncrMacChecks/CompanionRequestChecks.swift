import Foundation
import SyncrCore
import SyncrCompanion
import SyncrCheckKit
import SyncrMacKit

@MainActor let companionRequestSuite: [Check] = [
    Check("companion-request.text", "companion-request") { try companionRequestTextChecks() },
    Check("companion-request.inputs", "companion-request") { try companionRequestInputChecks() },
    Check("companion-request.threads", "companion-request") { try companionRequestThreadChecks() },
]

private func same(_ span: ByteSpan?, _ start: Int, _ end: Int) -> Bool { span?.start == start && span?.end == end }

/// Spans are bytes of UTF-8; selections and the answer's place are UTF-16.
@MainActor private func companionRequestTextChecks() throws {
    // "Café 🦉\n" is 11 bytes and 8 UTF-16 units.
    let text = "Café 🦉\nsecond line\nthird"
    let owl = (text as NSString).range(of: "🦉")
    try check(same(CompanionRequestBuilder.selection(owl, in: text), 6, 10), "a selection becomes its bytes")
    try check(same(CompanionRequestBuilder.selection(NSRange(location: 10, length: 0), in: text), 11, 23), "an empty selection takes its paragraph")
    try check(CompanionRequestBuilder.selection(NSRange(location: 999, length: 0), in: text) == nil, "a selection past the text is none")
    try check(CompanionRequestBuilder.passage(ByteSpan(start: 6, end: 10), in: text) == "🦉", "the passage is the span's words")
    try check(CompanionRequestBuilder.passage(ByteSpan(start: 23, end: 999), in: text) == "third", "a span past the end stops at it")
    try check(CompanionRequestBuilder.passageEnd(ByteSpan(start: 6, end: 10), in: text) == 7, "the passage ends at its UTF-16 offset")
    try check(CompanionRequestBuilder.passageEnd(ByteSpan(start: 0, end: 999), in: text) == (text as NSString).length, "never past the text")
    try check(CompanionRequestBuilder.changedSpan(from: text, to: text) == nil, "the same text has no changed span")
    try check(same(CompanionRequestBuilder.changedSpan(from: "Café\n", to: "Café 🦉\n"), 5, 10), "the changed span covers what was put in")
}

/// What each kind of request carries. The instructions are what the model reads, so they are pinned word for word.
@MainActor private func companionRequestInputChecks() throws {
    let readers = Reader.starters
    try check(readers.count > 1, "there are readers to choose between")
    try check(CompanionRequestBuilder.reader(readers, active: readers[1].id).id == readers[1].id, "the note's active reader")
    try check(CompanionRequestBuilder.reader(readers, active: readers[1].id, explicit: readers[0]).id == readers[0].id, "a reader asked by name wins")
    try check(CompanionRequestBuilder.reader([], active: "gone").id == Reader.starters[0].id, "else the first starter")

    func instruction(_ kind: CompanionPassKind, askThread: String? = nil, draw: Bool = false, named: Bool = false, pictures: Bool = true) -> String {
        CompanionRequestBuilder.instruction(kind, askThread: askThread, draw: draw, namedReader: named, pictures: pictures)
    }
    try check(instruction(.reply(thread: "t1")) == "Reply to thread_id t1, using reply.", "reply")
    try check(instruction(.pause) == "Read along quietly. Only speak if it sharpens this thought; at most one margin note.", "pause")
    try check(instruction(.ask, askThread: "t2", draw: true, named: true) == "Answer the owner's question in the selected passage on thread_id t2, using reply.", "an ask on its thread comes first")
    try check(instruction(.ask, draw: true, named: true) == "Explain the selected passage with a step-by-step picture, then two or three sentences on how to read it.", "then a drawing")
    try check(instruction(.ask, named: true) == "Return one margin note on the selected passage as this reader.", "then a named reader")
    try check(instruction(.ask) == "Respond to the selected passage with one margin note.", "else one margin note")
    try check(instruction(.ask, pictures: false) == "Respond to the selected passage with one margin note. Answer in words only; do not draw a picture.", "pictures off is said")

    let settings = SyncrCore.CompanionSettings(tell: "Be brutal", mode: .whenAsked, web: true, activeReader: readers[1].id, colour: .green)
    let thread = Conversation(id: "t", quote: "q", kind: "question", text: "why", reader: "Editor", state: "open", messages: [])
    let input = CompanionRequestBuilder.pass(.ask, text: "words", selection: ByteSpan(start: 0, end: 5), settings: settings, reader: readers[1],
                                             threads: [thread], askThread: "t", pictures: false)
    try check(input.tell == "Be brutal" && input.web && input.reader.id == readers[1].id && input.markdown == "words", "the pass carries the settings, reader and text")
    try check(same(input.selection, 0, 5) && input.threads.map(\.id) == ["t"] && input.askThreadID == "t" && !input.pictures, "and the selection, threads, ask thread and picture choice")
    try check(input.instruction.hasPrefix("Answer the owner's question") && input.instruction.hasSuffix("do not draw a picture."), "with its instruction")
    try check(input.changed == nil && input.pagePNG == nil && input.pageRegion == nil && input.images.isEmpty, "what needs the page or the library is added later")

    let ink = CompanionRequestBuilder.handwriting(settings: settings, reader: readers[0])
    try check(ink.tell == "Be brutal" && ink.web && ink.markdown.isEmpty && ink.selection == nil && ink.threads.isEmpty && ink.askThreadID == nil
              && ink.pictures && ink.instruction == "Respond to the handwriting with one margin note.", "handwriting asks about the page alone")
    let pause = CompanionRequestBuilder.scriptedPause(text: "words", changed: ByteSpan(start: 1, end: 2))
    try check(pause.markdown == "words" && same(pause.changed, 1, 2) && pause.selection == nil && pause.instruction == "Read along quietly.", "the scripted pause")
}

/// Threads and quotes as read from a stored note.
@MainActor private func companionRequestThreadChecks() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-request-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let text = "Café 🦉 needs a cache.\nWho clears it?\n"
    let model = LibraryModel(folder: dir)
    let id = try model.createNote(notebook: nil)
    let margin = newId()
    let snapshot = try editAndWait(model, id) { note in
        let sheet = try note.snapshot().sheets[0]
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [.addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: text, style: TextStyle(size: .medium, colour: .ink))])))
        try CompanionStore.addAsk(threadID: margin, span: ByteSpan(start: 0, end: 25), ask: "Which cache?", note: note)
        try CompanionStore.userReply(margin, text: "The read cache.", note: note)
    }
    let threads = CompanionRequestBuilder.threads(snapshot, text: text)
    try check(threads.count == 1, "one thread per margin note")
    let thread = threads[0]
    try check(thread.id == margin && thread.quote == "Café 🦉 needs a cache." && thread.kind == "question" && thread.reader == CompanionStore.askReader
              && thread.state == "open" && thread.text == "Question", "the thread quotes its passage")
    try check(thread.messages.map(\.text) == ["Which cache?", "The read cache."] && thread.messages.allSatisfy { $0.who == "you" }, "its messages are in order")
    let anchor = snapshot.companionItems.first { if case .anchor = $0.body { return true }; return false }!.id
    try check(CompanionRequestBuilder.quote(of: anchor, in: snapshot, text: text) == thread.quote, "an anchor quotes its passage")
    try check(CompanionRequestBuilder.quote(of: anchor, in: snapshot, text: "short") == "" && CompanionRequestBuilder.quote(of: margin, in: snapshot, text: text) == "",
              "past the text, or not an anchor, quotes nothing")
}
