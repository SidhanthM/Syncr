import AppKit
import SyncrCore
import SyncrCompanion
import SyncrMacKit

@MainActor private func wait(_ done: () -> Bool) throws {
    let end = Date().addingTimeInterval(15)
    while !done() {
        guard Date() < end else { throw CheckFailure(description: "round 2 worker timed out") }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
    }
}

/// Notebook round 2: the text column, formatted companion text, ask threads.
@MainActor func notebookRound2Checks() throws {
    // Formatted text: paragraphs, lists, inline code, fenced blocks (also unterminated while streaming).
    let sample = "Use a hash map.\n\n1. Walk the list.\n2. Look up `target - n`.\n\n- fast\n- simple\n\n```python\ndef two_sum(nums, target):\n    seen = {}\n    return []\n```\nDone."
    let blocks = CompanionMarkup.blocks(sample)
    try check(blocks == [.paragraph("Use a hash map."), .numbered(1, "Walk the list."), .numbered(2, "Look up `target - n`."), .bullet("fast"), .bullet("simple"),
                         .code(language: "python", text: "def two_sum(nums, target):\n    seen = {}\n    return []"), .paragraph("Done.")], "blocks: paragraph, ordered, unordered, fenced code")
    if case .code(_, let streaming)? = CompanionMarkup.blocks("Intro\n\n```swift\nlet x = 1\nlet y").last { try check(streaming == "let x = 1\nlet y", "unterminated fence is code to the end") }
    else { throw CheckFailure(description: "unterminated fence kept as code") }
    let attributed = CompanionMarkup.attributed(sample, size: 40)
    var mono = 0, tagged = 0, inlineCode = false
    attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attrs, range, _ in
        if let font = attrs[.font] as? NSFont, font.isFixedPitch { mono += range.length; if attrs[CompanionMarkup.codeBlock] != nil { tagged += range.length } else if (attributed.string as NSString).substring(with: range) == "target - n" { inlineCode = true } }
    }
    try check(tagged >= 50 && inlineCode && mono > tagged, "code block lines and inline code are monospaced (\(tagged) block chars)")
    let rich = RichTextView(); let height = rich.show(sample, size: 40, width: 800)
    let rects = rich.codeRects()
    try check(height > 300 && rects.count == 1 && rects[0].width == 800 && rects[0].height > 100, "code block gets one fill rectangle; text laid out at width (height \(Int(height)))")
    let copy = rich.attributedSubstring(forProposedRange: NSRange(location: 0, length: rich.string.utf16.count), actualRange: nil)?.string ?? ""
    try check(copy.contains("def two_sum(nums, target):") && rich.isSelectable && !rich.isEditable, "text selectable and copyable")
    let card = AnswerCard(text: String(repeating: "A long sentence about the approach. ", count: 120), step: nil, width: 1400, writeBack: {}, open: {})
    try check(card.truncated && card.fittedHeight < AnswerCard.maxText + 400, "long answer is cut to a block that opens larger (\(Int(card.fittedHeight)))")
    let short = AnswerCard(text: "Short.", step: "Writing", width: 1400)
    try check(!short.truncated && short.fittedHeight < 300, "short answer shows whole, with its step")

    AnswerPopup.show(id: "check", title: "Syncr", messages: [("You", "Question"), ("Syncr", sample)], writeBack: {})
    try check(NSApplication.shared.windows.contains { $0.title == "Syncr" && $0.isVisible }, "long answer opens in a popup window")
    NSApplication.shared.windows.filter { $0.title == "Syncr" }.forEach { $0.close() }

    // Text column: readable line length, on by default; the left edge stays and only the right one moves.
    let editor = DocumentEditor(frame: .zero)
    let memory = MemoryTextDocument("One line of text.")
    editor.show(document: memory, title: "T", width: 1600)
    try check(AppPreferenceValues().readableLineLength, "readable line length is on by default")
    try check(editor.columnLeft == 100 && editor.columnRight == 2200 && editor.pageWidth == 2300 && editor.textWidth == 2100, "on: 43.75 body sizes, 2100 units (got \(editor.textWidth))")
    try check(editor.textView.frame.minX == 100 && editor.textView.frame.minY == 260 && editor.textView.frame.width == 2100 && editor.title.frame.width == 2100, "text and title follow the column")
    let window = DocumentLayout.viewWidth
    defer { DocumentLayout.viewWidth = window }
    DocumentLayout.viewWidth = 1000
    try AppPreferences.shared.update { $0.readableLineLength = false }
    try check(editor.columnLeft == 100 && abs(editor.columnRight - (3000 - 2 * 48)) < 0.01 && abs(editor.textView.frame.width - editor.textWidth) < 0.01,
              "off: to the window's right edge less 2 em, at normal size (got \(editor.columnRight))")
    DocumentLayout.viewWidth = 600
    try AppPreferences.shared.update { $0.lineSpacing = .compact }
    try check(abs(editor.columnRight - (1800 - 2 * 48)) < 0.01, "a narrower window, a narrower column (got \(editor.columnRight))")
    try AppPreferences.shared.update { $0.lineSpacing = .standard }
    try AppPreferences.shared.update { $0.readableLineLength = true; $0.textSize = .large }
    try check(abs(editor.textWidth - 43.75 * 48 * 1.15) < 0.01, "the column scales with the text (got \(editor.textWidth))")
    try AppPreferences.shared.update { $0.textSize = .standard }
    let decoded = try JSONDecoder().decode(AppPreferenceValues.self, from: Data(#"{"appearance":"system","columnLeft":400,"columnRight":2000}"#.utf8))
    try check(decoded == AppPreferenceValues(), "old dragged column edges are ignored")
    for query in ["margin", "bounded", "page edge", "ink edge"] {
        try check(SettingsCatalog.results(query).contains { $0.id == .inkInMargins }, "\(query) finds Ink in margins")
    }
    try check(AppPreferenceValues().inkInMargins && decoded.inkInMargins, "ink in margins is on by default")
    for query in ["line width", "column", "readable", "wide"] {
        try check(SettingsCatalog.results(query).contains { $0.id == .readableLineLength }, "\(query) finds Readable line length")
    }

    // Ask threads: stored with what the core has, shown under the passage, not in the margin.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-r2-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir)
    let id = try model.createNote(notebook: nil)
    let text = "Run me through two sum.\nSecond line.\n"
    func edit(_ work: @escaping @Sendable (Note) throws -> Void) throws -> NoteSnapshot {
        var result: Result<NoteSnapshot, Error>?
        model.editNote(id: id, work: work) { result = $0 }
        try wait { result != nil }; return try result!.get()
    }
    _ = try edit { note in
        let sheet = try note.snapshot().sheets[0]
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [.addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: text, style: TextStyle(size: .medium, colour: .ink))])))
    }
    let thread = newId()
    var s = try edit { try CompanionStore.addAsk(threadID: thread, span: ByteSpan(start: 0, end: 23), ask: "Run me through two sum.", note: $0) }
    let askItem = s.companionItems.first { $0.id == thread }
    try check(askItem.map(CompanionStore.isAsk) == true, "the ask is a question thread by You")
    let first = s.companionItems.first { if case .threadMessage(thread, 0, .you, "Run me through two sum.", _) = $0.body { return true }; return false }
    try check(first != nil, "the owner's ask is message 0 from You")
    s = try edit { note in try CompanionStore.apply([.reply(threadID: thread, text: "Use a hash map.\n\n```python\nprint(1)\n```")], note: note, reader: "Editor", expectedText: text) }
    let answers = s.companionItems.compactMap { v -> String? in if case .threadMessage(thread, _, .companion, let t, _) = v.body { return t }; return nil }
    try check(answers.count == 1 && answers[0].contains("```python"), "the answer is a Companion message on the thread")
    try check(s.textBlocks.first { $0.role == .document }?.text == text, "the note's own text is untouched by the ask and the answer")
    // The thread is the owner's, so pinning and dismissing it are the owner's edits, undone with theirs.
    func state(_ s: NoteSnapshot) -> MarginState? {
        if case .marginNote(_, _, _, _, let value, _) = s.companionItems.first(where: { $0.id == thread })?.body { return value }
        return nil
    }
    for wanted in [MarginState.pinned, .dismissed] {
        s = try edit { try CompanionStore.setState(thread, wanted, note: $0) }
        try check(state(s) == wanted, "the owner's ask thread is \(wanted)")
        s = try edit { note in
            let user = try note.snapshot()
            _ = try note.submit(command: Command(operationId: newId(), dependencies: user.undoDependencies, body: .undo(targetOperationId: user.undoTarget!)))
        }
        try check(state(s) == .open, "the owner's undo takes back \(wanted)")
    }

    print("Notebook round 2 checks: OK (formatted text, code blocks, column borders as preferences, ask thread storage)")
}
