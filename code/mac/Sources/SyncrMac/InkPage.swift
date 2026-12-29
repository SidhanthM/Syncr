import AppKit
import SyncrCore

// Ink keeps its words: the core decides what a stroke belongs to, and this measures the text, places the strokes and opens
// room. Nothing here runs between the pen and the screen.

/// The note's page as far as its ink is concerned.
@MainActor package final class InkPage {
    private let model: LibraryModel
    private let editor: DocumentEditor
    /// The note's text is on the page (a canvas has none).
    var shown: () -> Bool = { false }
    /// The room the page keeps under paragraphs for ink, by the UTF-16 offset of the paragraph, and the way to change it.
    var rooms: () -> [Int: CGFloat] = { [:] }
    var setRooms: ([Int: CGFloat]) -> Void = { _ in }
    /// Strokes are shown somewhere else than before.
    var onMoved: () -> Void = {}
    /// The answers dragged into the text, which take room as a drawing does, and where that room moved them.
    var inside: () -> [InkInside] = { [] }
    var onInsideMoved: () -> Void = {}
    private(set) var insideShifts: [String: SIMD2<Float>] = [:]
    package func insideChanged() { last = nil; update() }

    /// One visual line: its paragraph, its characters and its box as shown.
    private struct Line { let paragraph: Int; let chars: NSRange; let box: CGRect; let at8: Int; let at16: Int }
    private struct Page {
        var text = ""
        /// The paragraphs as they show, and without ink's room.
        var shown: [InkParagraph] = [], base: [InkParagraph] = []
        /// Where each paragraph starts, in UTF-16.
        var starts: [Int] = []
        var lines: [Line] = []
    }
    /// The strokes of one drawing as shown, and the box round them.
    private struct Near { var anchor: MarkId; var box: CGRect; var held: [InkHeld] }
    /// The page as last laid out, which the pen's lift reads instead of measuring.
    private struct Laid {
        let drawing: UUID, styles: Int, width: CGFloat
        var revision: Int
        var page: Page
        var rooms: [Float]
        var near: [Near]
        /// Homes given on the writing thread that the page has not taken yet.
        let recent = WorkerBox<[InkHeld]>([])
    }
    private var last: Laid?
    private var updating = false
    /// The text the rooms' offsets count in.
    private var roomText = ""
    /// The blank paragraphs under a drawing, and whether a drawing was made since they were worked out.
    private var covered: Set<Int> = []
    private var coveredStale = false

    init(model: LibraryModel, editor: DocumentEditor) { self.model = model; self.editor = editor }

    /// The text was laid out, or the drawing changed. Nothing is done when neither moved anything that places ink: a stroke that
    /// only just landed gets its home from `lift`.
    package func update() {
        guard !updating, shown(), let drawing = model.drawing, !model.loading, drawing.homes.block != nil else { return }
        if let last, last.drawing == drawing.id, last.styles == editor.styles, last.width == editor.textWidth, last.revision == drawing.homes.revision { return }
        updating = true
        defer { updating = false }
        followRooms()
        let text = editor.textView.string
        drawing.homes.follow(text)
        var untied = self.untied(drawing)
        // An old note: ink without a home gets one just before its text is first edited, by the page it was shown on.
        if let last, last.drawing == drawing.id, last.page.text != text, last.page.text == drawing.homes.stored, !untied.isEmpty, model.isWritable(model.shownNote ?? "") {
            home(untied, text: last.page.text, on: Self.pushed(last.page.base, by: last.rooms), in: drawing)
            untied = self.untied(drawing)
        }
        let answers = inside()
        guard !drawing.homes.ties.isEmpty || !untied.isEmpty || !answers.isEmpty else {
            last = nil; covered = []
            setRooms([:])
            if drawing.place([:]) { onMoved() }
            return
        }
        let bounds = boundsByStroke(drawing), boxes = shownBoxes(drawing)
        guard var page = measure(ink: boxes) else { return }
        let utf8 = Array(page.text.utf8)
        let tied: [InkTied] = drawing.homes.ties.compactMap { tie in
            guard tie.blockId == drawing.homes.block, let box = bounds[tie.stroke] else { return nil }
            let point = tie.room == nil ? self.point(at: Int(tie.at), page, utf8) : .zero
            return InkTied(tie: tie, bounds: box, pointX: Float(point.x), pointY: Float(point.y))
        }
        let placed = layoutInk(input: InkLayoutInput(columnLeft: Float(editor.columnLeft), columnRight: Float(editor.columnLeft + editor.textWidth),
                                                     paragraphs: page.base, ties: tied, inside: answers))
        covered = Set(placed.covered.map(Int.init)); coveredStale = false
        let asked = Set(answers.map(\.id))
        let moved = Dictionary(placed.shifts.filter { asked.contains($0.id) }.map { ($0.id, SIMD2($0.dx, $0.dy)) }, uniquingKeysWith: { a, _ in a })
        if moved != insideShifts { insideShifts = moved; DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.onInsideMoved() } } }
        var next: [Int: CGFloat] = [:]
        for (i, room) in placed.rooms.enumerated() where room > 0.01 { next[page.starts[i]] = CGFloat(room) }
        let styles = editor.styles
        setRooms(next)
        // The rooms moved lines: the lift reads them where they now are.
        if editor.styles != styles, let again = measure(ink: boxes) { page = again }
        if drawing.place(Dictionary(placed.shifts.map { ($0.id, SIMD2($0.dx, $0.dy)) }, uniquingKeysWith: { a, _ in a })) { onMoved() }
        last = Laid(drawing: drawing.id, styles: editor.styles, width: editor.textWidth, revision: drawing.homes.revision, page: page, rooms: placed.rooms,
                    near: near(drawing, bounds))
        updating = false
        keepCaretOff()
    }

    /// The caret never rests on a blank line under a drawing: it goes to the first line below, or above when it was going up.
    package func keepCaretOff() {
        let view = editor.textView
        // Inside an edit the page is still the old one; the layout that follows moves the caret.
        guard !updating, view.textStorage?.editedMask.isEmpty != false, view.window?.firstResponder === view, view.selectedRange().length == 0, !view.hasMarkedText() else { return }
        if coveredStale { coveredStale = false; last?.revision = 0; update() }
        guard !covered.isEmpty, let starts = last?.page.starts else { return }
        let at = view.selectedRange().location
        guard let here = starts.lastIndex(where: { $0 <= at }), covered.contains(here) else { return }
        let below = (here + 1..<starts.count).first { !covered.contains($0) }
        let above = (0..<here).reversed().first { !covered.contains($0) }
        let event = NSApp.currentEvent
        let up = event?.type == .keyDown && (event?.keyCode == 126 || event?.keyCode == 123)
        // A line's end is just before the next one's start.
        let target = up ? above.map { starts[$0 + 1] - 1 } ?? below.map { starts[$0] } : below.map { starts[$0] }
        if let target { view.setSelectedRange(NSRange(location: target, length: 0)) }
    }

    // MARK: The pen's lift

    /// On pen lift, the stroke is saved first and nothing waits for its home. The returned work runs on the writing thread and
    /// saves the home in its own command, which one undo takes back with the stroke (`NotebookController.history`).
    package func lift(_ commit: StrokeCommit) -> (@Sendable (SyncrLibrary, DrawStroke) -> Void)? {
        guard shown(), model.shownNote == commit.noteId, !model.loading, let drawing = model.drawing, commit.sheetId == drawing.sheetId,
              let block = drawing.homes.block, !drawing.homes.full else { return nil }
        let noteId = commit.noteId, strokeId = commit.strokeId
        guard let last, last.drawing == drawing.id, last.styles == editor.styles, last.width == editor.textWidth,
              last.page.text == editor.textView.string, let writing = drawing.homes.writing,
              let channels = try? decodeSamples(blob: commit.samples), let left = channels.x.min(), let right = channels.x.max(),
              let top = channels.y.min(), let bottom = channels.y.max() else {
            // The page as it stands was never measured (its first stroke, a letter being composed): measure once the stroke is shown.
            return { [weak self] _, _ in DispatchQueue.main.async { MainActor.assumeIsolated { self?.homeNow(strokeId, note: noteId) } } }
        }
        let half = CGFloat(InkGeometry.brushWidth(commit.brush) / 2)
        let box = CGRect(x: CGFloat(left), y: CGFloat(top), width: CGFloat(right - left), height: CGFloat(bottom - top)).insetBy(dx: -half, dy: -half)
        // Only a drawing near enough to take the stroke in matters to it.
        let near = last.near.filter { $0.box.insetBy(dx: -100, dy: -100).intersects(box) }
        let input = InkHomeInput(columnLeft: Float(editor.columnLeft), columnRight: Float(editor.columnLeft + editor.textWidth), blockId: block,
                                 paragraphs: words(of: last.page, on: [box] + near.map(\.box)), held: near.flatMap(\.held), strokes: [], items: UInt32(drawing.homes.count))
        let recent = last.recent
        return { [weak self] library, made in
            var input = input
            let mesh = made.mesh
            input.strokes = [InkDrawn(stroke: strokeId, bounds: SketchRect(x: mesh.minX, y: mesh.minY, width: mesh.maxX - mesh.minX, height: mesh.maxY - mesh.minY), dx: 0, dy: 0)]
            let just = recent.get(), newer = Set(just.map(\.tie.stroke))
            input.held = input.held.filter { !newer.contains($0.tie.stroke) } + just
            var records = writing
            records.mutations = inkHome(input: input)
            do {
                let note = try library.openNote(noteId: noteId)
                defer { try? note.closeNote() }
                if records.mutations.isEmpty { return }
                let (mutations, head) = try records.against(note)
                _ = try note.submit(command: Command(operationId: newId(), dependencies: [head], body: .companionMarks(mutations: mutations)))
            } catch { return }   // The stroke is safe: it gets its home before the text is next edited.
            // The next stroke's home, asked before the page has taken this one, still joins the same drawing.
            var anchors: InkAnchors = [:]
            for held in input.held { anchors[held.tie.anchorId] = (held.tie.blockId, held.tie.at, held.tie.at) }
            for record in records.mutations { if case .anchor(.text(let block, let start, let end, _), _) = record.body { anchors[record.id] = (block, start, end) } }
            var ties = input.held.map(\.tie)
            take(records.mutations, over: &ties, anchors: anchors)
            let before = Dictionary(input.held.map { ($0.tie.stroke, $0) }, uniquingKeysWith: { a, _ in a })
            let drawn = input.strokes[0]
            let changed: [InkHeld] = ties.filter { $0.room != nil && before[$0.stroke]?.tie != $0 }.compactMap { tie in
                if tie.stroke == drawn.stroke { return InkHeld(tie: tie, bounds: drawn.bounds, dx: 0, dy: 0) }
                return before[tie.stroke].map { InkHeld(tie: tie, bounds: $0.bounds, dx: $0.dx, dy: $0.dy) }
            }
            let held = just.filter { old in !changed.contains { $0.tie.stroke == old.tie.stroke } } + changed
            recent.set(Array(held.suffix(200)))
            let written = records
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.adopt(written, changed: changed, note: noteId) } }
        }
    }

    /// A home saved after its stroke, made known to the page without laying anything out again.
    private func adopt(_ records: InkWrite, changed: [InkHeld], note: String) {
        model.homed(note)
        guard model.shownNote == note, let drawing = model.drawing else { return }
        let text = drawing.homes.text
        // The records count in the text the page showed at the lift.
        drawing.homes.follow(records.text)
        let before = drawing.homes.revision
        drawing.homes.take(records.mutations)
        drawing.homes.follow(text)
        coveredStale = true
        guard var laid = last, laid.drawing == drawing.id, laid.revision == before else { return }
        laid.revision = drawing.homes.revision
        for held in changed {
            for i in laid.near.indices { laid.near[i].held.removeAll { $0.tie.stroke == held.tie.stroke } }
            let box = Self.rect(held.bounds, held.dx, held.dy)
            if let i = laid.near.firstIndex(where: { $0.anchor == held.tie.anchorId }) { laid.near[i].held.append(held); laid.near[i].box = laid.near[i].box.union(box) }
            else { laid.near.append(Near(anchor: held.tie.anchorId, box: box, held: [held])) }
        }
        laid.near.removeAll { $0.held.isEmpty }
        last = laid
    }

    /// Strokes about to be moved by `gesture` (canvas units) get new homes where they land, to be saved with the move.
    package func rehome(_ ids: Set<String>, by gesture: Affine) -> InkWrite? {
        guard shown(), !model.loading, let drawing = model.drawing, drawing.homes.block != nil, !drawing.homes.full else { return nil }
        let drawn: [InkDrawn] = drawing.strokes.compactMap { s in
            guard let id = s.markId, ids.contains(id), s.sheetId == drawing.sheetId else { return nil }
            let corners = [(s.mesh.minX, s.mesh.minY), (s.mesh.maxX, s.mesh.minY), (s.mesh.minX, s.mesh.maxY), (s.mesh.maxX, s.mesh.maxY)]
                .map { InkAffine.apply(gesture, $0.0 + s.originX, $0.1 + s.originY) }
            let left = corners.map(\.x).min()!, top = corners.map(\.y).min()!
            return InkDrawn(stroke: id, bounds: SketchRect(x: left - s.originX, y: top - s.originY, width: corners.map(\.x).max()! - left, height: corners.map(\.y).max()! - top),
                            dx: s.originX, dy: s.originY)
        }
        guard !drawn.isEmpty, let page = measure(ink: shownBoxes(drawing) + drawn.map { Self.rect($0.bounds, $0.dx, $0.dy) }) else { return nil }
        return drawing.homes.write(homes(drawn, on: page.shown, in: drawing))
    }

    // MARK: Homes

    private func untied(_ drawing: Drawing) -> [DrawStroke] {
        let tied = Set(drawing.homes.ties.map(\.stroke))
        return drawing.strokes.filter { s in s.sheetId == drawing.sheetId && s.markId.map { !tied.contains($0) } == true }
    }
    private static func bounds(_ m: StrokeMesh) -> SketchRect { SketchRect(x: m.minX, y: m.minY, width: m.maxX - m.minX, height: m.maxY - m.minY) }
    private static func rect(_ b: SketchRect, _ dx: Float, _ dy: Float) -> CGRect {
        CGRect(x: CGFloat(b.x + dx), y: CGFloat(b.y + dy), width: CGFloat(b.width), height: CGFloat(b.height))
    }
    private func boundsByStroke(_ drawing: Drawing) -> [String: SketchRect] {
        var out: [String: SketchRect] = [:]
        for s in drawing.strokes where s.sheetId == drawing.sheetId { if let id = s.markId { out[id] = Self.bounds(s.mesh) } }
        return out
    }
    private func shownBoxes(_ drawing: Drawing) -> [CGRect] { drawing.strokes.map { Self.rect(Self.bounds($0.mesh), $0.originX, $0.originY) } }
    private func held(_ drawing: Drawing, _ bounds: [String: SketchRect]) -> [InkHeld] {
        let origins = Dictionary(drawing.strokes.compactMap { s in s.markId.map { ($0, SIMD2(s.originX, s.originY)) } }, uniquingKeysWith: { a, _ in a })
        return drawing.homes.ties.compactMap { tie in
            guard let box = bounds[tie.stroke] else { return nil }
            let at = origins[tie.stroke] ?? .zero
            return InkHeld(tie: tie, bounds: box, dx: at.x, dy: at.y)
        }
    }
    private func near(_ drawing: Drawing, _ bounds: [String: SketchRect]) -> [Near] {
        var out: [Near] = [], places: [MarkId: Int] = [:]
        for held in held(drawing, bounds) where held.tie.room != nil {
            let box = Self.rect(held.bounds, held.dx, held.dy)
            if let i = places[held.tie.anchorId] { out[i].held.append(held); out[i].box = out[i].box.union(box) }
            else { places[held.tie.anchorId] = out.count; out.append(Near(anchor: held.tie.anchorId, box: box, held: [held])) }
        }
        return out
    }
    private func homes(_ strokes: [InkDrawn], on page: [InkParagraph], in drawing: Drawing) -> [CompanionMutation] {
        guard let block = drawing.homes.block else { return [] }
        return inkHome(input: InkHomeInput(columnLeft: Float(editor.columnLeft), columnRight: Float(editor.columnLeft + editor.textWidth), blockId: block,
                                           paragraphs: page, held: held(drawing, boundsByStroke(drawing)), strokes: strokes, items: UInt32(drawing.homes.count)))
    }
    private func homeNow(_ stroke: String, note: String) {
        guard model.shownNote == note, let drawing = model.drawing, untied(drawing).contains(where: { $0.markId == stroke }) else { return }
        homeLoose()
    }
    /// Loose ink gets its home now, by the page as shown: room is about to open under a paragraph, and ink without one
    /// would stay where it is.
    package func homeLoose() {
        guard let loose = loose() else { return }
        home(loose.strokes, text: loose.page.text, on: loose.page.shown, in: loose.drawing)
        update()
    }
    /// The ties as `homeLoose` would leave them, with nothing stored and nothing changed on the page.
    package func tiesOnceHomed() -> [InkTie] {
        guard let loose = loose() else { return model.drawing?.homes.ties ?? [] }
        let was = loose.drawing.homes
        defer { loose.drawing.homes = was }
        _ = record(loose.strokes, text: loose.page.text, on: loose.page.shown, in: loose.drawing)
        return loose.drawing.homes.ties
    }
    /// The ink without a home and the page it stands on; nil when there is none.
    private func loose() -> (strokes: [DrawStroke], page: Page, drawing: Drawing)? {
        guard shown(), !model.loading, let drawing = model.drawing else { return nil }
        let untied = self.untied(drawing)
        guard !untied.isEmpty, let page = measure(ink: shownBoxes(drawing)) else { return nil }
        return (untied, page, drawing)
    }
    /// Homes for ink already stored, as their own command; `paragraphs` are the page as it showed `text`.
    private func home(_ strokes: [DrawStroke], text: String, on paragraphs: [InkParagraph], in drawing: Drawing) {
        guard let note = model.shownNote else { return }
        guard let write = record(strokes, text: text, on: paragraphs, in: drawing) else { drawing.homes.full = true; return }
        model.editNote(id: note, work: { handle in
            let (records, head) = try write.against(handle)
            // One command takes 1,024 changes; an anchor comes before every record that hangs from it.
            for from in stride(from: 0, to: records.count, by: 1024) {
                _ = try handle.submit(command: Command(operationId: newId(), dependencies: [head], body: .companionMarks(mutations: Array(records[from..<min(from + 1024, records.count)]))))
            }
        }) { _ in }
    }
    /// The records take those homes; what is to be written, or nil when the core takes no more.
    private func record(_ strokes: [DrawStroke], text: String, on paragraphs: [InkParagraph], in drawing: Drawing) -> InkWrite? {
        let now = drawing.homes.text
        // The records count in the text the page showed.
        drawing.homes.follow(text)
        defer { drawing.homes.follow(now) }
        let drawn = strokes.compactMap { s in s.markId.map { InkDrawn(stroke: $0, bounds: Self.bounds(s.mesh), dx: s.originX, dy: s.originY) } }
        guard let write = drawing.homes.write(homes(drawn, on: paragraphs, in: drawing)) else { return nil }
        drawing.homes.take(write.mutations)
        return write
    }

    // MARK: The page

    /// The rooms stay under the words they were given to while text is typed above them.
    private func followRooms() {
        let text = editor.textView.string
        guard text != roomText else { return }
        let held = rooms()
        if !held.isEmpty {
            let shift = TextShift(Array(roomText.utf16), Array(text.utf16))
            var next: [Int: CGFloat] = [:]
            for (at, room) in held { next[shift.start(at), default: 0] += room }
            roomText = text
            setRooms(next)
        }
        roomText = text
    }

    private static func pushed(_ base: [InkParagraph], by rooms: [Float]) -> [InkParagraph] {
        var above: Float = 0, out = base
        for i in out.indices {
            out[i].top += above; out[i].bottom += above
            if above != 0 { for w in out[i].words.indices { out[i].words[w].rect.y += above } }
            if i < rooms.count { above += rooms[i] }
        }
        return out
    }

    /// Merged heights, to ask of each line whether any ink is level with it.
    private struct Spans {
        private var spans: [(top: CGFloat, bottom: CGFloat)] = []
        init(_ boxes: [CGRect]) {
            for box in boxes.sorted(by: { $0.minY < $1.minY }) {
                if let last = spans.last, box.minY <= last.bottom { spans[spans.count - 1].bottom = max(last.bottom, box.maxY) }
                else { spans.append((box.minY, box.maxY)) }
            }
        }
        func meet(_ line: CGRect) -> Bool {
            var low = 0, high = spans.count
            while low < high { let mid = (low + high) / 2; if spans[mid].bottom < line.minY { low = mid + 1 } else { high = mid } }
            // An underline is drawn just below its line.
            return low < spans.count && spans[low].top <= line.maxY + 30
        }
    }

    /// The boxes of one line's words: each its own, or one round them all.
    private func words(_ line: Line, each: Bool, _ all: NSString) -> [InkWord] {
        let view = editor.textView
        guard let manager = view.layoutManager, let container = view.textContainer else { return [] }
        var runs: [NSRange] = [], start: Int?
        for i in line.chars.location..<NSMaxRange(line.chars) {
            let unit = all.character(at: i)
            if unit != 32 && unit != 9 { start = start ?? i }
            else if let from = start { runs.append(NSRange(location: from, length: i - from)); start = nil }
        }
        if let from = start { runs.append(NSRange(location: from, length: NSMaxRange(line.chars) - from)) }
        if !each, let first = runs.first, let end = runs.last { runs = [NSUnionRange(first, end)] }
        var at8 = line.at8, at16 = line.at16
        return runs.map { run in
            at8 += all.substring(with: NSRange(location: at16, length: run.location - at16)).utf8.count
            let from = at8
            at8 += all.substring(with: run).utf8.count; at16 = NSMaxRange(run)
            let r = manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: run, actualCharacterRange: nil), in: container)
            return InkWord(start: UInt32(from), end: UInt32(at8),
                           rect: SketchRect(x: Float(r.minX + view.frame.minX), y: Float(line.box.minY), width: Float(r.width), height: Float(line.box.height)))
        }
    }

    /// The page's paragraphs with a box for each word on the lines level with `boxes`, one box a line elsewhere.
    private func words(of page: Page, on boxes: [CGRect]) -> [InkParagraph] {
        let spans = Spans(boxes), all = page.text as NSString
        var out = page.shown
        var i = 0
        while i < page.lines.count {
            let paragraph = page.lines[i].paragraph
            var end = i
            while end < page.lines.count && page.lines[end].paragraph == paragraph { end += 1 }
            let lines = page.lines[i..<end]
            if lines.contains(where: { spans.meet($0.box) }) { out[paragraph].words = lines.flatMap { words($0, each: spans.meet($0.box), all) } }
            i = end
        }
        return out
    }

    /// The text's paragraphs in canvas units.
    private func measure(ink: [CGRect]) -> Page? {
        let view = editor.textView
        guard let manager = view.layoutManager, let container = view.textContainer else { return nil }
        manager.ensureLayout(for: container)
        var page = Page()
        page.text = view.string
        let all = page.text as NSString
        let origin = view.frame.origin
        var at16 = 0, at8 = 0
        for line in page.text.split(separator: "\n", omittingEmptySubsequences: false) {
            let length16 = line.utf16.count, length8 = line.utf8.count, paragraph = page.shown.count
            var top: CGFloat?, bottom: CGFloat = 0
            if at16 < all.length {
                let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: at16, length: max(length16, 1)), actualCharacterRange: nil)
                manager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, fragment, _ in
                    let box = used.offsetBy(dx: origin.x, dy: origin.y)
                    top = top ?? box.minY; bottom = box.maxY
                    let chars = NSIntersectionRange(manager.characterRange(forGlyphRange: fragment, actualGlyphRange: nil), NSRange(location: at16, length: length16))
                    if chars.length > 0 { page.lines.append(Line(paragraph: paragraph, chars: chars, box: box, at8: at8, at16: at16)) }
                }
            }
            if top == nil {
                let box = manager.extraLineFragmentUsedRect.offsetBy(dx: origin.x, dy: origin.y)
                top = box.minY; bottom = box.maxY
            }
            page.shown.append(InkParagraph(start: UInt32(at8), end: UInt32(at8 + length8), top: Float(top!), bottom: Float(bottom), words: []))
            page.starts.append(at16)
            at16 += length16 + 1; at8 += length8 + 1
        }
        let spans = Spans(ink)
        for line in page.lines { page.shown[line.paragraph].words += words(line, each: spans.meet(line.box), all) }
        // What ink's room has pushed down is taken back off.
        let under = { (gaps: [Int: CGFloat]) -> [Float] in
            var out = [Float](repeating: 0, count: page.starts.count)
            for (at, gap) in gaps {
                let folded = max(0, min(at, all.length - 1))
                if let i = page.starts.lastIndex(where: { $0 <= folded }) { out[i] += Float(gap) }
            }
            return out
        }
        let rooms = under(self.rooms()), taken = under(editor.imageGaps)
        page.base = Self.pushed(page.shown, by: rooms.map { -$0 })
        // An answer's or a picture's room under a paragraph is part of its foot: a drawing goes below it, and comes back up when it goes.
        for i in page.shown.indices {
            let foot = max(0, taken[i] - rooms[i])
            page.shown[i].bottom += foot; page.base[i].bottom += foot
        }
        return page
    }

    /// Where the character at byte `at` of the text is, on the page without ink's room.
    private func point(at: Int, _ page: Page, _ utf8: [UInt8]) -> CGPoint {
        let view = editor.textView
        var low = 0, high = page.base.count
        while low < high { let mid = (low + high) / 2; if page.base[mid].start <= at { low = mid + 1 } else { high = mid } }
        let i = low - 1
        guard i >= 0, let manager = view.layoutManager, let container = view.textContainer else { return .zero }
        let from = Int(page.base[i].start)
        let at16 = page.starts[i] + String(decoding: utf8[from..<max(from, min(at, Int(page.base[i].end)))], as: UTF8.self).utf16.count
        guard at16 < view.string.utf16.count else { return CGPoint(x: view.frame.minX, y: CGFloat(page.base[i].top)) }
        let glyph = manager.glyphIndexForCharacter(at: at16)
        let r = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        let used = manager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
        let room = CGFloat(page.shown[i].top - page.base[i].top)
        return CGPoint(x: r.minX + view.frame.minX, y: used.minY + view.frame.minY - room)
    }
}
