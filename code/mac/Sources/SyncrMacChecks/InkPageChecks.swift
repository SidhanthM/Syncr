import AppKit
import SyncrCore
import SyncrMacKit
import SyncrCheckKit

// Ink that keeps its words: the Mac's page through its real text layout.

/// A note open in the note view as the window has it: its real text session, the pen's commits coming through the engine.
@MainActor private final class PageRig {
    private let rig: InkRig
    let view: NoteDetailView
    let notebook: NotebookController
    let noteId: String
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 768), styleMask: [.titled], backing: .buffered, defer: true)
    var model: LibraryModel { rig.model }
    var dir: URL { rig.dir }
    var drawing: Drawing { model.drawing! }
    var text: NSTextView { view.documentEditor.textView }

    init(_ initial: String, old: [[CGPoint]] = []) throws {
        rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
        noteId = try rig.workspace.newNote()
        _ = try editAndWait(rig.model, noteId) { note in
            let sheet = try note.snapshot().sheets[0]
            var marks: [MarkMutation] = [.addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: initial,
                                                  style: TextStyle(size: .medium, colour: .ink))]
            for points in old { marks.append(.addStroke(markId: newId(), sheetId: sheet.id, samples: try pageSamples(points), brush: pagePen)) }
            _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: marks)))
        }
        notebook = NotebookController(model: rig.model, workspace: rig.workspace)
        view = NoteDetailView(model: rig.model)
        view.frame = window.contentRect(forFrameRect: window.frame); window.contentView = view; view.layoutSubtreeIfNeeded()
        view.attach(rig.live)
        try open()
    }
    func open() throws {
        rig.workspace.open(noteId)
        model.clearDrawing(); try model.open(id: noteId)
        model.onChange = { [weak self] in self?.view.noteChanged() }
        view.showDocument(nil, title: "")
        let block = drawing.textBlocks.first { $0.role == .document && !$0.tombstone }
        view.showDocument(notebook.document(note: noteId, block: block), title: "Ink", opening: true)
        view.noteChanged()
        rig.live.syncTarget(); rig.engine.waitIdle()
    }
    /// The pen draws through `points` and lifts.
    @discardableResult func draw(_ points: [CGPoint]) throws -> String {
        let id = newId()
        let commit = StrokeCommit(noteId: noteId, sheetId: drawing.sheetId!, strokeId: id, brush: pagePen, samples: try pageSamples(points))
        for frame in try encodeStrokeCommit(commit: commit) { rig.engine.receive(frame, at: monotonicNs()) }
        try spinMainLoop("the stroke", timeout: 20) { model.drawing?.strokes.contains { $0.markId == id } == true }
        try spinMainLoop("its home", timeout: 20) { model.drawing?.homes.ties.contains { $0.stroke == id } == true }
        return id
    }
    func type(_ words: String, at: Int) throws {
        text.insertText(words, replacementRange: NSRange(location: at, length: 0))
        try saved()
    }
    /// Waits for what was typed to be stored and read back.
    func saved() throws {
        view.flushText()
        try spinMainLoop("the text saved", timeout: 20) { model.drawing?.homes.stored == text.string }
    }
    var stored: NoteSnapshot { get throws { try storedSnapshot(model, noteId) } }
    /// A stroke's box as it is shown.
    func shown(_ id: String) throws -> CGRect {
        guard let s = drawing.strokes.first(where: { $0.markId == id }) else { throw CheckFailure(description: "no stroke \(id)") }
        return CGRect(x: CGFloat(s.originX + s.mesh.minX), y: CGFloat(s.originY + s.mesh.minY), width: CGFloat(s.mesh.maxX - s.mesh.minX), height: CGFloat(s.mesh.maxY - s.mesh.minY))
    }
    /// The box of each word, in canvas units, as TextKit has it.
    var words: [CGRect] {
        let manager = text.layoutManager!, container = text.textContainer!, all = text.string as NSString
        var out: [CGRect] = [], from: Int?
        for i in 0...all.length {
            let space = i == all.length || [9, 10, 32].contains(all.character(at: i))
            if !space { from = from ?? i }
            else if let start = from {
                let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: start, length: i - start), actualCharacterRange: nil)
                var box = manager.boundingRect(forGlyphRange: glyphs, in: container)
                box.size.height = manager.lineFragmentUsedRect(forGlyphAt: glyphs.location, effectiveRange: nil).height
                out.append(box.offsetBy(dx: text.frame.minX, dy: text.frame.minY)); from = nil
            }
        }
        return out
    }
    /// The visual line holding `word`, the first time it is in the text.
    func line(of word: String) throws -> CGRect {
        let at = (text.string as NSString).range(of: word)
        guard at.location != NSNotFound, let manager = text.layoutManager else { throw CheckFailure(description: "no \(word)") }
        return manager.lineFragmentUsedRect(forGlyphAt: manager.glyphIndexForCharacter(at: at.location), effectiveRange: nil).offsetBy(dx: text.frame.minX, dy: text.frame.minY)
    }
}
private let pagePen = Brush(family: .pen, size: .medium, colour: .blue)
private func pageSamples(_ p: [CGPoint]) throws -> Data {
    try encodeSamples(channels: SampleChannels(x: p.map { Float($0.x) }, y: p.map { Float($0.y) }, pressure: Array(repeating: 0.5, count: p.count),
                                               elapsedMs: p.indices.map { UInt32($0 * 4) }, tilt: nil, orientation: nil))
}
private func segment(_ a: CGPoint, _ b: CGPoint) -> [CGPoint] { (0...8).map { CGPoint(x: a.x + (b.x - a.x) * CGFloat($0) / 8, y: a.y + (b.y - a.y) * CGFloat($0) / 8) } }
/// Five strokes of a little tree, `top` to `top + 190`.
private func tree(_ x: CGFloat, _ top: CGFloat) -> [[CGPoint]] {
    [segment(CGPoint(x: x + 120, y: top), CGPoint(x: x + 120, y: top + 100)), segment(CGPoint(x: x + 120, y: top + 40), CGPoint(x: x + 40, y: top + 110)),
     segment(CGPoint(x: x + 120, y: top + 40), CGPoint(x: x + 200, y: top + 110)), segment(CGPoint(x: x + 40, y: top + 120), CGPoint(x: x + 40, y: top + 185)),
     segment(CGPoint(x: x + 200, y: top + 120), CGPoint(x: x + 200, y: top + 190))]
}
private func near(_ a: CGFloat, _ b: CGFloat, _ slack: CGFloat = 1.5) -> Bool { abs(a - b) <= slack }
private func homed(_ s: NoteSnapshot) -> Set<String> {
    Set(s.companionItems.flatMap { item -> [String] in if !item.tombstone, case .ink(_, let strokes, _, _, _) = item.body { return strokes }; return [] })
}

@MainActor func inkKeepsWordsChecks() throws {
    let text = "Alpha line of words to mark\n" + String(repeating: "\n", count: 7) + "Beta paragraph follows the drawing\nGamma closes the page"
    let rig = try PageRig(text)
    defer { rig.window.contentView = nil }
    let alpha = try rig.line(of: "Alpha"), beta = try rig.line(of: "Beta")
    var strokes: [String] = []
    for points in tree(200, alpha.maxY + 40) + [segment(CGPoint(x: alpha.minX, y: alpha.maxY - 4), CGPoint(x: alpha.minX + 120, y: alpha.maxY - 4))] {
        let before = try strokes.map(rig.shown), words = rig.words
        strokes.append(try rig.draw(points))
        try check(try strokes.dropLast().map(rig.shown) == before && rig.words == words, "lifting the pen moves nothing")
        let box = try rig.shown(strokes.last!)
        try check(near(box.midX, (points.map(\.x).min()! + points.map(\.x).max()!) / 2, 3), "the stroke stays where it was drawn")
    }
    try check(try homed(rig.stored) == Set(strokes), "each stroke is saved with its home")
    let underline = strokes[5], drawn = Array(strokes[0..<5])
    // One Undo takes the stroke and what ties it.
    var undone: Bool?
    rig.notebook.history(note: rig.noteId, redo: false) { undone = $0 }
    try spinMainLoop("undo", timeout: 20) { undone != nil && rig.model.drawing?.strokes.count == 5 && !rig.model.loading }
    try check(try homed(rig.stored) == Set(drawn), "one Undo takes the stroke and its record")
    var redone: Bool?
    rig.notebook.history(note: rig.noteId, redo: true) { redone = $0 }
    try spinMainLoop("redo", timeout: 20) { redone != nil && rig.model.drawing?.strokes.count == 6 && !rig.model.loading }

    // Two lines typed above everything.
    let was = try strokes.map(rig.shown), lineWas = try rig.line(of: "Alpha")
    try rig.type("One new line\nAnd another\n", at: 0)
    let moved = try rig.line(of: "Alpha").minY - lineWas.minY
    try check(moved > 40, "the text moved down")
    for (id, old) in zip(strokes, was) {
        let now = try rig.shown(id)
        try check(near(now.minY - old.minY, moved) && near(now.minX, old.minX), "ink goes where its words go: \(now.minY - old.minY) for \(moved)")
    }
    for id in drawn { try check(!rig.words.contains { try rig.shown(id).intersects($0) }, "no words run through the drawing") }
    try check(try rig.line(of: "Beta").minY > drawn.map { try rig.shown($0).maxY }.max()!, "what follows stands below the drawing")
    try check(try rig.line(of: "Beta").minY - rig.line(of: "Alpha").minY > beta.minY - alpha.minY - 1, "the drawing keeps its room")

    // Typing on a blank line under the drawing opens room, and the caret never rests there.
    rig.window.makeFirstResponder(rig.text)
    let blank = (rig.text.string as NSString).range(of: "Alpha line of words to mark\n")
    rig.text.setSelectedRange(NSRange(location: NSMaxRange(blank) + 2, length: 0))
    let caret = rig.text.selectedRange().location
    // How far under Alpha's line a character's line starts; the drawing need not fill every blank line down to Beta.
    func under(_ at: Int) -> CGFloat {
        let layout = rig.text.layoutManager!
        func top(_ i: Int) -> CGFloat { layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: i), effectiveRange: nil).minY }
        return top(at) - top((rig.text.string as NSString).range(of: "Alpha").location)
    }
    let foot = try drawn.map { try rig.shown($0).maxY }.max()! - rig.line(of: "Alpha").minY
    try check(under(caret) >= foot && under(caret - 1) < foot, "the caret goes to the first line below the drawing, not to \(caret)")
    try rig.type("\n\n", at: (rig.text.string as NSString).range(of: "Alpha").location)
    for id in drawn { try check(!rig.words.contains { try rig.shown(id).intersects($0) }, "still no words through the drawing") }
    let word = try rig.line(of: "Alpha"), line = try rig.shown(underline)
    try check(near(line.midY - word.minY, was[5].midY - lineWas.minY, 2), "the underline stays under its word")

    // Opened again, it all stands where it stood.
    let kept = try strokes.map(rig.shown)
    try rig.open()
    for (id, old) in zip(strokes, kept) { let now = try rig.shown(id); try check(near(now.minY, old.minY) && near(now.minX, old.minX), "a reopened note shows the same: \(now) \(old)") }
}

@MainActor func inkOldNoteChecks() throws {
    let text = "Alpha line\n\n\n\n\n\n\n\nBeta paragraph follows\nGamma closes"
    let old = tree(200, 420) + tree(700, 430)
    let rig = try PageRig(text, old: old)
    defer { rig.window.contentView = nil }
    let ids = rig.drawing.strokes.compactMap(\.markId)
    try check(try homed(rig.stored).isEmpty && ids.allSatisfy { id in rig.drawing.strokes.first { $0.markId == id }?.originY == 0 }, "an old note opens as it was")
    for id in ids { try check(!rig.words.contains { try rig.shown(id).intersects($0) }, "the old drawings stand clear of the words") }
    let was = try ids.map(rig.shown), line = try rig.line(of: "Alpha")
    try rig.type("Typed above\n", at: 0)
    try spinMainLoop("the homes saved", timeout: 20) { (try? homed(rig.stored)) == Set(ids) }
    let moved = try rig.line(of: "Alpha").minY - line.minY
    for (id, before) in zip(ids, was) { try check(near(try rig.shown(id).minY - before.minY, moved), "old ink follows its words from the first edit") }
}

/// Random typing and deleting round three drawings and two marks: no words run through a drawing, none comes apart.
@MainActor func inkRandomChecks() throws {
    var state: UInt64 = 7
    func roll(_ n: Int) -> Int { state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return Int((state >> 33) % UInt64(n)) }
    func sentence() -> String { (0..<(1 + roll(9))).map { _ in ["a", "word", "longer", "syllables", "ink", "page"][roll(6)] }.joined(separator: " ") }
    let gap = String(repeating: "\n", count: 7)
    let rig = try PageRig("First paragraph here\n\(gap)Second paragraph here\n\(gap)Third paragraph here\n\(gap)Last words")
    defer { rig.window.contentView = nil }
    var drawings: [[String]] = []
    for (i, name) in ["First", "Second", "Third"].enumerated() {
        let under = try rig.line(of: name).maxY
        drawings.append(try tree(160 + CGFloat(i) * 260, under + 40).map { try rig.draw($0) })
    }
    var marks: [(id: String, word: String, offset: CGFloat)] = []
    for word in ["Second", "Last"] {
        let line = try rig.line(of: word)
        let id = try rig.draw(segment(CGPoint(x: line.minX, y: line.maxY - 4), CGPoint(x: line.minX + 90, y: line.maxY - 4)))
        marks.append((id, word, try rig.shown(id).midY - line.minY))
    }
    try rig.saved()
    let keep = ["First", "Second", "Third", "Last"]
    for round in 0..<300 {
        let all = rig.text.string as NSString
        let at = roll(all.length + 1)
        if roll(3) == 0, all.length > 200 {
            let range = NSRange(location: at, length: min(1 + roll(12), all.length - at))
            // The words the marks sit on stay.
            if keep.allSatisfy({ NSIntersectionRange(range, all.range(of: $0)).length == 0 && range.location != all.range(of: $0).location }) {
                rig.text.insertText("", replacementRange: range)
            }
        } else if keep.allSatisfy({ let r = all.range(of: $0); return at <= r.location || at >= NSMaxRange(r) }) {
            rig.text.insertText(roll(4) == 0 ? "\n" : sentence() + " ", replacementRange: NSRange(location: at, length: 0))
        }
        // As the app does, which saves every 150 to 250 ms. Many edits saved as one splice would cover the words between them,
        // and the core lets an anchor inside a replaced passage go.
        try rig.saved()
        let words = rig.words
        for (d, drawing) in drawings.enumerated() {
            let boxes = try drawing.map(rig.shown)
            for (n, box) in boxes.enumerated() {
                try check(!words.contains { box.insetBy(dx: 1, dy: 1).intersects($0) }, "round \(round): words run through drawing \(d), stroke \(n)")
                try check(near(box.minY - boxes[0].minY, CGFloat(0) + [0, 40, 40, 120, 120][n], 4), "round \(round): drawing \(d) came apart")
            }
        }
        for mark in marks {
            let line = try rig.line(of: mark.word)
            try check(near(try rig.shown(mark.id).midY - line.minY, mark.offset, 2), "round \(round): the mark left \(mark.word)")
        }
    }
}

/// One device types while the other draws, apart; merged, the drawing stands under its paragraph and clear of the words.
@MainActor func inkTwoDeviceChecks() throws {
    let text = "Alpha line\n\n\n\n\n\n\n\nBeta paragraph follows"
    let rig = try PageRig(text)
    defer { rig.window.contentView = nil }
    let other = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    let dir = rig.dir.deletingLastPathComponent()
    let out = dir.appendingPathComponent("there.snote"), back = dir.appendingPathComponent("back.snote")
    defer { for url in [out, back] { try? FileManager.default.removeItem(at: url) } }
    var exported: Result<Void, Error>?
    rig.model.exportCopy(id: rig.noteId, to: out) { exported = $0 }
    try spinMainLoop("export", timeout: 20) { exported != nil }
    try exported!.get()
    _ = try other.model.importCopy(from: out)
    _ = try editAndWait(other.model, rig.noteId) { note in
        let block = try note.snapshot().textBlocks[0]
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [block.head.operationId],
            body: .marks(mutations: [.spliceText(markId: block.id, base: NotebookController.base(block.head), offset: 0, delete: 0, insert: "Typed far away\nAnd more\n")])))
    }
    let under = try rig.line(of: "Alpha").maxY
    let drawn = try tree(200, under + 40).map { try rig.draw($0) }
    let was = try drawn.map(rig.shown), line = try rig.line(of: "Alpha")
    exported = nil
    other.model.exportCopy(id: rig.noteId, to: back) { exported = $0 }
    try spinMainLoop("export back", timeout: 20) { exported != nil }
    try exported!.get()
    _ = try editAndWait(rig.model, rig.noteId) { _ = try $0.mergeCopy(copyPath: back.path) }
    try rig.open()
    let moved = try rig.line(of: "Alpha").minY - line.minY
    try check(moved > 40, "the other device's lines are there")
    for (id, before) in zip(drawn, was) { try check(near(try rig.shown(id).minY - before.minY, moved, 2), "the drawing came with its paragraph") }
    for id in drawn { try check(!rig.words.contains { try rig.shown(id).intersects($0) }, "and no words run through it") }
}

/// One lift's cost (100 paragraphs, 2,000 strokes): commit reaching the engine to stroke in the drawing.
@MainActor func inkLiftCost() throws {
    let rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    let id = try rig.workspace.newNote()
    let text = (0..<100).map { "Paragraph \($0) has a handful of plain words in it for the pen to write beside." }.joined(separator: "\n")
    _ = try editAndWait(rig.model, id) { note in
        let sheet = try note.snapshot().sheets[0]
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [
            .addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: text,
                     style: TextStyle(size: .medium, colour: .ink))])))
        for half in 0..<2 {
            let strokes: [MarkMutation] = try (0..<1000).map { i in
                let n = half * 1000 + i
                // Two hundred little drawings of ten strokes down the right of the column.
                let x = 1200 + Float(n % 10) * 24, y = 300 + Float(n / 10) * 70 + Float(n % 10) * 4
                let samples = try encodeSamples(channels: SampleChannels(x: (0..<8).map { x + Float($0) * 3 }, y: (0..<8).map { y + Float($0) * 5 },
                    pressure: [Float](repeating: 0.6, count: 8), elapsedMs: (0..<8).map { UInt32($0 * 4) }, tilt: nil, orientation: nil))
                return .addStroke(markId: newId(), sheetId: sheet.id, samples: samples, brush: Brush(family: .pen, size: .medium, colour: .blue))
            }
            _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: strokes)))
        }
    }
    try rig.model.open(id: id)
    let view = NoteDetailView(model: rig.model)
    view.frame = NSRect(x: 0, y: 0, width: 1200, height: 768); view.layoutSubtreeIfNeeded()
    view.attach(rig.live)
    rig.model.onChange = { [weak view] in view?.noteChanged() }
    let document = MemoryTextDocument(text)
    view.showDocument(document, title: "Cost", opening: true); view.noteChanged()
    // The first typed letter gives the old ink its homes.
    _ = document.onAdopt?("A " + text)
    settle(1)
    rig.live.syncTarget(); rig.engine.waitIdle()
    guard let sheet = rig.model.drawing?.sheetId else { throw CheckFailure(description: "no sheet") }
    var times: [Double] = []
    var homedAtOnce = 0
    for n in 0..<100 {
        let y = 600 + Float(n) * 27
        let commit = StrokeCommit(noteId: id, sheetId: sheet, strokeId: newId(), brush: Brush(family: .pen, size: .medium, colour: .blue),
            samples: try encodeSamples(channels: SampleChannels(x: (0..<40).map { 700 + Float($0) * 4 }, y: (0..<40).map { y + Float($0 % 7) * 4 },
                pressure: [Float](repeating: 0.6, count: 40), elapsedMs: (0..<40).map { UInt32($0 * 4) }, tilt: nil, orientation: nil)))
        let frames = try encodeStrokeCommit(commit: commit)
        settle(0.15)
        let start = monotonicNs()
        for frame in frames { rig.engine.receive(frame, at: monotonicNs()) }
        try spinMainLoop("lift", timeout: 30) { rig.model.drawing?.strokes.contains { $0.markId == commit.strokeId } == true }
        times.append(Double(monotonicNs() - start) / 1e6)
        rig.model.drawing.map { if $0.homes.ties.contains(where: { $0.stroke == commit.strokeId }) { homedAtOnce += 1 } }
    }
    times.sort()
    let at = { (share: Double) in times[min(times.count - 1, Int(Double(times.count) * share))] }
    print(String(format: "ink lift, 2000 strokes and 100 paragraphs: p50 %.1f ms, p95 %.1f ms, max %.1f ms (n=%d)", at(0.5), at(0.95), times.last!, times.count))
    settle(1)
    let tied = Set(rig.model.drawing?.homes.ties.map(\.stroke) ?? [])
    print("homes: \(rig.model.drawing?.strokes.filter { $0.markId.map(tied.contains) == true }.count ?? 0) of \(rig.model.drawing?.strokes.count ?? 0) strokes tied, \(homedAtOnce) before the stroke was on screen")
}

/// Typing beside a drawing: the caret moves by what the new layout says, never by the old one inside the edit.
@MainActor func inkCaretTypingChecks() throws {
    let rig = try PageRig("Alpha\n\n\n\n\n\n\n\nBeta")
    defer { rig.window.contentView = nil }
    let alpha = try rig.line(of: "Alpha")
    for points in tree(200, alpha.maxY + 5) { try rig.draw(points) }
    rig.window.makeFirstResponder(rig.text)
    rig.text.setSelectedRange(NSRange(location: 5, length: 0))
    rig.text.insertText("x", replacementRange: NSRange(location: 5, length: 0))
    try check(rig.text.selectedRange().location == 6, "the caret stays after the letter typed beside a drawing: \(rig.text.selectedRange().location)")
}

/// The same, deleting blank lines under a drawing from the end: where the drawing begins, the old line starts reach past the
/// new end of the text.
@MainActor func inkCaretDeleteChecks() throws {
    let rig = try PageRig("Alpha" + String(repeating: "\n", count: 12))
    defer { rig.window.contentView = nil }
    let alpha = try rig.line(of: "Alpha")
    for points in tree(200, alpha.maxY + 5) { try rig.draw(points) }
    rig.window.makeFirstResponder(rig.text)
    rig.text.setSelectedRange(NSRange(location: rig.text.string.utf16.count, length: 0))
    var deleted = 0
    while rig.text.string.utf16.count > 6, rig.text.selectedRange().location == rig.text.string.utf16.count {
        rig.text.deleteBackward(nil); deleted += 1
        try check(rig.text.selectedRange().location <= rig.text.string.utf16.count, "the caret stays in the text")
    }
    try check(deleted > 1, "lines under the drawing were deleted down to it: \(deleted)")
}

/// A drawing that comes to lie over the caret moves the caret off at once.
@MainActor func inkCaretLayoutChecks() throws {
    let rig = try PageRig("Alpha\n\n\n\n\n\n\n\nBeta")
    defer { rig.window.contentView = nil }
    let alpha = try rig.line(of: "Alpha")
    for points in tree(200, alpha.maxY + 5) { try rig.draw(points) }
    rig.window.makeFirstResponder(nil)
    rig.text.setSelectedRange(NSRange(location: 6, length: 0))
    rig.window.makeFirstResponder(rig.text)
    try check(rig.text.selectedRange().location == 6, "the caret is on the covered line before the layout")
    rig.view.inkPage.insideChanged()
    try check(rig.text.selectedRange().location > 6, "a new layout moves the caret off the drawing: \(rig.text.selectedRange().location)")
}
