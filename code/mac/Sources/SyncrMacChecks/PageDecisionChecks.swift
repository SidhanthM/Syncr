import Foundation
import SyncrCore

/// What a person does to pages: the shared flip and strip vectors (`code/shared/layout/flip-v1.json`, `strip-v1.json`), the Mac's own
/// pull (resisted, no flick), the geometry the Mac builds from the core's placing, and add and rotate through `PageActions`. The Mac's
/// first flip test.
@MainActor func pageDecisionChecks() throws {
    func file(_ name: String) throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../shared/layout/\(name)").standardizedFileURL
        return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    }
    func num(_ any: Any?) -> Float { Float((any as! NSNumber).doubleValue) }
    func close(_ a: Float, _ b: Float) -> Bool { abs(a - b) < 1e-3 }
    func input(_ kind: String) -> PullInput { kind == "scroll" ? .scroll : .touch }

    let flip = try file("flip-v1.json")
    let numbers = flip["thresholds"] as! [[String: Any]]
    try check(numbers.count >= 8, "threshold vectors present")
    for v in numbers {
        let i = v["input"] as! [String: Any], e = v["expected"] as! [String: Any]
        let t = pullThresholds(viewWidth: num(i["view_width"]), zoomPercent: num(i["zoom_percent"]), input: input(i["kind"] as! String), density: num(i["density"]))
        try check(close(t.flip, num(e["flip"])) && close(t.add, num(e["add"])) && close(t.flickFlip, num(e["flick_flip"])) && close(t.flickSpeed, num(e["flick_speed"]))
                  && close(t.vetoSpeed, num(e["veto_speed"])) && close(t.verticalAdd, num(e["vertical_add"])) && close(t.stretchCap, num(e["stretch_cap"])),
                  "thresholds: \(v["name"] as! String)")
    }
    let decisions = flip["decisions"] as! [[String: Any]]
    try check(decisions.count >= 25, "decision vectors present")
    for v in decisions {
        let i = v["input"] as! [String: Any]
        let t = pullThresholds(viewWidth: num(i["view_width"]), zoomPercent: num(i["zoom_percent"]), input: input(i["kind"] as! String), density: num(i["density"]))
        let got = flipDecision(t: t, axis: (i["axis"] as! String) == "vertical" ? .vertical : .horizontal, pull: num(i["pull"]), velocity: num(i["velocity"]),
                               ageMs: (i["age_ms"] as! NSNumber).int64Value, last: i["last"] as! Bool)
        let want: PageFlip = switch v["expected"] as! String { case "next": .next; case "previous": .previous; case "add": .add; default: .stay }
        try check(got == want, "decision: \(v["name"] as! String) gave \(got)")
    }

    // The Mac's own pull: the pull is held already resisted by half, capped at 0.4 of the width, with no flick and no veto.
    let pull = PagePull(width: 1000, zoomPercent: 100)
    try check(pull.sideways(0, by: 200) == 100 && pull.sideways(0, by: 2000) == 400 && pull.sideways(0, by: -2000) == -400, "a sideways pull is resisted by half and capped at 0.4 of the width")
    try check(pull.sideways(60, by: -200) == 0 && pull.sideways(-60, by: 200) == 0, "a pull that reverses through nothing is nothing")
    try check(pull.down(0, by: 100) == 50 && pull.down(0, by: 10_000) == 320 && pull.down(0, by: -5) == 0, "a downward pull is resisted by half, up to 320")
    try check(!pull.armed(down: 249) && pull.armed(down: 250), "a downward pull arms at 250")
    try check(pull.ending(x: 0, y: 250, row: 0, rows: 1) == .init(addPage: true), "a pull past the end of a scrolled note adds a page")
    try check(pull.ending(x: 0, y: 249, row: 0, rows: 1) == .init(), "a short pull adds nothing")
    try check(pull.ending(x: 91, y: 0, row: 0, rows: 3) == .init(showRow: 1) && pull.ending(x: 89, y: 0, row: 0, rows: 3) == .init(), "past max(75, 9%) of the width flips to the next row")
    try check(pull.ending(x: -91, y: 0, row: 2, rows: 3) == .init(showRow: 1) && pull.ending(x: -91, y: 0, row: 0, rows: 3) == .init(), "a pull back flips to the previous row, and nothing before the first")
    try check(pull.ending(x: 221, y: 0, row: 2, rows: 3) == .init(addPage: true) && pull.ending(x: 219, y: 0, row: 2, rows: 3) == .init(), "past the last row 22% of the width adds a page")
    try check(close(PagePull(width: 1000, zoomPercent: 150).numbers.flip, 108) && close(PagePull(width: 600, zoomPercent: 100).numbers.flip, 75), "the flip pull is 75 or 9% of the width, 1.2 times that between 125% and 250%")

    // The strip and the note layout: the geometry the Mac builds is the core's placing.
    let strips = try file("strip-v1.json")
    func rects(_ any: Any?) -> [PageRect] {
        (any as! [[String: Any]]).map { PageRect(sheetId: $0["sheet_id"] as! String, row: UInt32(truncating: $0["row"] as! NSNumber), x: num($0["x"]), y: num($0["y"]), width: num($0["width"]), height: num($0["height"])) }
    }
    func same(_ a: [PageRect], _ b: [PageRect]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { $0.sheetId == $1.sheetId && $0.row == $1.row && close($0.x, $1.x) && close($0.y, $1.y) && close($0.width, $1.width) && close($0.height, $1.height) }
    }
    let stripVectors = strips["strips"] as! [[String: Any]]
    try check(stripVectors.count >= 6, "strip vectors present")
    for v in stripVectors {
        let i = v["input"] as! [String: Any]
        try check(same(layoutStrip(rects: rects(i["rects"]), gap: num(i["gap"])), rects(v["expected"])), "strip: \(v["name"] as! String)")
    }
    let style = ResolvedPageStyle(pattern: .none, paper: nil, patternColour: Rgba(r: 150, g: 150, b: 150, a: 128), spacing: 82.6)
    func view(_ p: [String: Any]) -> PageView {
        PageView(sheetId: p["sheet_id"] as! String, width: num(p["width"]), height: num(p["height"]), autoHeight: p["auto_height"] as! Bool, tombstone: false,
                 head: EntityHead(operationId: "h", confirmedRevision: nil), style: nil, styleHead: EntityHead(operationId: "s", confirmedRevision: nil), resolvedStyle: style)
    }
    let layouts = strips["note_layouts"] as! [[String: Any]]
    try check(layouts.count >= 5, "note layout vectors present")
    for v in layouts {
        let i = v["input"] as! [String: Any]
        let mode: NoteGeometry.LayoutMode = switch i["mode"] as! String { case "double": .double; case "cover": .cover; default: .single }
        let geometry = NoteGeometry(kind: .note, pages: (i["pages"] as! [[String: Any]]).map(view), view: .init(mode: mode, flip: i["flip"] as! Bool))
        let want = rects(v["expected"])
        let got = geometry.pages.map { PageRect(sheetId: $0.sheetId, row: UInt32($0.row), x: Float($0.rect.minX), y: Float($0.rect.minY), width: Float($0.rect.width), height: Float($0.rect.height)) }
        try check(same(got, want), "the Mac's geometry places pages as the core: \(v["name"] as! String)")
    }

    // Add and rotate through PageActions, on a real note.
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-page-decisions-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temp) }
    let library = try openLibrary(rootPath: temp.path)
    let id = newId(), first = newId()
    _ = try library.createNote(request: CreateNoteRequest(operationId: newId(), noteId: id, firstSheetId: first, title: "Pages", notebook: nil, kind: .note))
    let note = try library.openNote(noteId: id)
    defer { try? note.closeNote() }
    let second = try PageActions.add(note, after: nil)
    var pages = try note.snapshot().pages.filter { !$0.tombstone }
    try check(pages.map(\.sheetId) == [first, second] && pages[0].autoHeight && close(pages[1].width, PageNumbers.rules.newPageWidth) && close(pages[1].height, PageNumbers.rules.newPageHeight),
              "a page added after the old page is A4 and goes last")
    let wide = try PageActions.add(note, after: second, size: (2000, 900))
    let third = try PageActions.add(note, after: wide)
    pages = try note.snapshot().pages.filter { !$0.tombstone }
    try check(pages.map(\.sheetId) == [first, second, wide, third] && pages[3].width == 2000 && pages[3].height == 900, "a page added after a sized page is its size")

    func sheetCreation(_ sheet: String) throws -> String { try note.snapshot().sheets.first { $0.id == sheet }!.creationOperationId }
    let stroke = newId(), text = newId()
    let samples = try encodeSamples(channels: SampleChannels(x: [10, 20], y: [30, 31], pressure: [0.5, 0.6], elapsedMs: [0, 4], tilt: nil, orientation: nil))
    _ = try note.submit(command: Command(operationId: newId(), dependencies: [try sheetCreation(second)], body: .marks(mutations: [
        .addStroke(markId: stroke, sheetId: second, samples: samples, brush: Brush(family: .pen, size: .medium, colour: .ink)),
        .addText(markId: text, sheetId: second, role: .free, originX: 100, originY: 50, width: 400, text: "hello", style: TextStyle(size: .medium, colour: .ink))])))
    let head = try note.snapshot().textBlocks.first { $0.id == text }!.head.operationId
    _ = try note.submit(command: Command(operationId: newId(), dependencies: [head], body: .marks(mutations: [
        .transformText(markId: text, base: .operation(operationId: head), transform: Affine(a: 2, b: 0, c: 0, d: 2, tx: 10, ty: 20))])))
    try PageActions.rotate(note, sheet: second, quarters: 1)
    var snap = try note.snapshot()
    let turned = snap.pages.first { $0.sheetId == second }!
    try check(close(turned.width, PageNumbers.rules.newPageHeight) && close(turned.height, PageNumbers.rules.newPageWidth), "a quarter turn swaps the page's size")
    let t = snap.strokes.first { $0.id == stroke }!.transform
    try check(t.a == 0 && t.b == 1 && t.c == -1 && t.d == 0 && abs(t.tx - Double(PageNumbers.rules.newPageHeight)) < 1e-3 && t.ty == 0, "the ink turns clockwise with the page")
    let block = snap.textBlocks.first { $0.id == text }!
    try check(block.transform.a == 2 && block.transform.d == 2 && block.transform.b == 0 && block.transform.c == 0, "a text block keeps its scale through a turn")
    try check(abs(Double(block.originX) + block.transform.tx - (Double(PageNumbers.rules.newPageHeight) - 70)) < 1e-3 && abs(Double(block.originY) + block.transform.ty - 110) < 1e-3,
              "its corner follows the page")
    try PageActions.rotate(note, sheet: second, quarters: 0)
    let before = try note.snapshot().localSequence
    try PageActions.rotate(note, sheet: second, quarters: 4)
    snap = try note.snapshot()
    try check(snap.localSequence == before, "a whole turn writes nothing")
    do { _ = try PageActions.add(note, after: "no-such-page"); throw CheckFailure(description: "a page was added after a missing page") }
    catch let error as CoreError { try check(error.localizedDescription.contains("That page no longer exists"), "a missing page is refused with the core's words: \(error)") }
}
