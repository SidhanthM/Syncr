import Foundation
import SyncrCore

/// The page commands of a Note, each one command (so one undo step) unless it says otherwise. They run on the library's worker with a note handle,
/// read the note fresh, and throw the core's own message when it refuses (the last page cannot be deleted).
package enum PageActions {
    /// A4 portrait, short side first, in note units: the core's new-page size.
    static var a4: (width: Float, height: Float) { (PageNumbers.rules.newPageWidth, PageNumbers.rules.newPageHeight) }

    private static func base(_ head: EntityHead) -> Base { NotebookController.base(head) }
    private static func submit(_ note: Note, _ dependencies: [String], _ mutations: [MarkMutation]) throws {
        _ = try note.submit(command: Command(operationId: newId(), dependencies: Array(Set(dependencies)), body: .marks(mutations: mutations)))
    }
    private static func live(_ snapshot: NoteSnapshot) -> [PageView] { snapshot.pages.filter { !$0.tombstone } }

    /// Adds a blank page after `after` (the last page when nil), sized like it (A4 after the old page) unless `size` says. The core
    /// composes the command. Returns its sheet ID.
    @discardableResult package static func add(_ note: Note, after: String?, size: (width: Float, height: Float)? = nil) throws -> String {
        let plan = try note.planAddPage(slot: after.map { .after(sheetId: $0) } ?? .last,
                                        size: size.map { PageDims(width: $0.width, height: $0.height) }, operationId: newId(), sheetId: newId())
        _ = try note.submit(command: plan.command)
        return plan.sheetId
    }

    /// Resizes without moving or scaling the content.
    package static func resize(_ note: Note, sheet: String, width: Float, height: Float) throws {
        guard let page = live(try note.snapshot()).first(where: { $0.sheetId == sheet }) else { throw ViewerError.unknownSheet }
        try submit(note, [page.head.operationId], [.resizePage(sheetId: sheet, base: base(page.head), width: width, height: height)])
    }

    /// Moves the pages (in the order given) to just after `after` (the first place when nil), as one step.
    static func move(_ note: Note, sheets: [String], after: String?) throws {
        let pages = try note.snapshot().pages
        var deps: [String] = [], mutations: [MarkMutation] = []
        var previous = after
        for id in sheets {
            guard let page = pages.first(where: { $0.sheetId == id }) else { throw ViewerError.unknownSheet }
            deps.append(page.head.operationId)
            mutations.append(.movePage(sheetId: id, base: base(page.head), after: previous))
            previous = id
        }
        try submit(note, deps, mutations)
    }

    /// Deletes the pages; the core refuses to leave none.
    static func delete(_ note: Note, sheets: [String]) throws {
        let pages = try note.snapshot().pages
        var deps: [String] = [], mutations: [MarkMutation] = []
        for id in sheets {
            guard let page = pages.first(where: { $0.sheetId == id && !$0.tombstone }) else { continue }
            deps.append(page.head.operationId)
            mutations.append(.deletePage(sheetId: id, base: base(page.head)))
        }
        guard !mutations.isEmpty else { return }
        try submit(note, deps, mutations)
    }

    private static func apply(_ t: Affine, _ x: Double, _ y: Double) -> (Double, Double) { (t.a * x + t.c * y + t.tx, t.b * x + t.d * y + t.ty) }
    /// Copies of the pages, with their ink and free text, placed after the last of them. The copies are added in reverse so each
    /// lands right after the last picked page and they keep their order. The core cannot add content to a sheet created in the
    /// same command (a command cannot depend on itself), so this is two commands: the pages, then what is on them.
    static func duplicate(_ note: Note, sheets picked: [String]) throws {
        let snapshot = try note.snapshot()
        let chosen = live(snapshot).filter { picked.contains($0.sheetId) }
        guard let last = chosen.last, let lastSheet = snapshot.sheets.first(where: { $0.id == last.sheetId }) else { return }
        var copies: [(copy: String, from: PageView)] = []
        for page in chosen.reversed() { copies.append((newId(), page)) }
        try submit(note, [lastSheet.creationOperationId], copies.map { .addPage(sheetId: $0.copy, after: last.sheetId, width: $0.from.width, height: $0.from.height) })
        let made = Dictionary(uniqueKeysWithValues: try note.snapshot().sheets.map { ($0.id, $0.creationOperationId) })
        var content: [MarkMutation] = []
        var deps: [String] = []
        for (copy, page) in copies {
            guard let creation = made[copy] else { throw ViewerError.unknownSheet }
            var any = false
            for stroke in snapshot.strokes where stroke.sheetId == page.sheetId && !stroke.tombstone {
                var channels = try decodeSamples(blob: note.getSamples(markId: stroke.id))
                let identity = stroke.transform == Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
                if !identity {
                    for i in 0..<channels.x.count {
                        let p = apply(stroke.transform, Double(channels.x[i]), Double(channels.y[i]))
                        channels.x[i] = Float(p.0); channels.y[i] = Float(p.1)
                    }
                }
                content.append(.addStroke(markId: newId(), sheetId: copy, samples: identity ? try note.getSamples(markId: stroke.id) : try encodeSamples(channels: channels), brush: stroke.brush))
                any = true
            }
            for text in snapshot.textBlocks where text.sheetId == page.sheetId && !text.tombstone && text.role == .free {
                content.append(.addText(markId: newId(), sheetId: copy, role: .free, originX: text.originX + Float(text.transform.tx), originY: text.originY + Float(text.transform.ty),
                                        width: text.width, text: text.text, style: text.style))
                any = true
            }
            if any { deps.append(creation) }
        }
        if !content.isEmpty { try submit(note, deps, content) }
    }

    /// A quarter turn (`quarters` 1 clockwise, 3 anticlockwise, 2 half): the page's size swaps and the ink turns with it. Text boxes
    /// and pictures keep upright and keep their scale; they move with the page. The core composes the commands, none for a whole
    /// turn. Returns the operations submitted: more than one is to be undone as one step.
    @discardableResult package static func rotate(_ note: Note, sheet: String, quarters: Int) throws -> [String] {
        try note.planRotatePages(sheetIds: [sheet], quarters: Int32(quarters), operationId: newId()).map { command in
            _ = try note.submit(command: command)
            return command.operationId
        }
    }

    /// The note's page style (ruling, paper) for every page that has no style of its own.
    static func setStyle(_ note: Note, template: PagePattern, paper: Rgba?, patternColour: Rgba?, spacing: Float?) throws {
        guard let style = try note.snapshot().pageStyle else { throw ViewerError.unavailable }
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [style.head.operationId],
            body: .setPageStyle(sheetId: nil, template: template, paper: paper, patternColour: patternColour, spacing: spacing, base: base(style.head))))
    }
}
