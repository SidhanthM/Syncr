import AppKit
import Foundation
import Metal
import SyncrCore

// Tablet tools v1, part E: the phone's selection tests (SelectionTest, SelectionBoxTest, ThicknessTest, SelectionClipTest,
// SheetGeometryTest, CanvasSceneTest's eraser, CanvasSelectionTest, TapRouterTest) re-expressed with the same numbers, then the same
// rules run through the Mac's engine on a real note in a temporary library: erase live and as one undo step, lasso, move, handles,
// restyle, delete, copy, paste, duplicate, typing taps, history, read mode, and the renderer showing hidden and moving ink.

private let id = InkAffine.identity
private let square: [Pt] = [Pt(0, 0), Pt(100, 0), Pt(100, 100), Pt(0, 100)]
private func samples(_ points: (Float, Float)...) -> InkSamples { InkSamples(x: points.map(\.0), y: points.map(\.1)) }
private func near(_ a: Float, _ b: Float, _ eps: Float = 1e-3) -> Bool { abs(a - b) <= eps }
private func near(_ a: Double, _ b: Double, _ eps: Double = 1e-6) -> Bool { abs(a - b) <= eps }
private func same(_ a: Affine, _ b: Affine, _ eps: Double = 1e-6) -> Bool {
    near(a.a, b.a, eps) && near(a.b, b.b, eps) && near(a.c, b.c, eps) && near(a.d, b.d, eps) && near(a.tx, b.tx, eps) && near(a.ty, b.ty, eps)
}
private let pen = Brush(family: .pen, size: .medium, colour: .ink)

@MainActor func inkEditChecks() throws {
    var count = 0
    func ok(_ condition: @autoclosure () throws -> Bool, _ message: String) throws { count += 1; try check(condition(), message) }

    // ---- SelectionTest ----
    try ok(InkGeometry.pointInPolygon(50, 50, square) && !InkGeometry.pointInPolygon(150, 50, square), "point in polygon")
    let u: [Pt] = [Pt(0, 0), Pt(30, 0), Pt(30, 70), Pt(70, 70), Pt(70, 0), Pt(100, 0), Pt(100, 100), Pt(0, 100)]
    try ok(!InkGeometry.pointInPolygon(50, 30, u), "inside the U's notch")
    try ok(InkGeometry.pointInPolygon(15, 30, u) && InkGeometry.pointInPolygon(50, 85, u), "concave shape")
    try ok(!InkGeometry.pointInPolygon(1, 1, [Pt(0, 0), Pt(10, 10)]), "fewer than three vertices encloses nothing")
    try ok(InkGeometry.lassoSelects(samples((10, 50), (90, 50), (110, 50), (190, 50)), id, square), "half of the points inside takes a stroke")
    try ok(!InkGeometry.lassoSelects(samples((10, 50), (110, 50), (150, 50)), id, square), "a third inside does not")
    let outside = samples((200, 50), (250, 50))
    try ok(!InkGeometry.lassoSelects(outside, id, square), "outside")
    try ok(InkGeometry.lassoSelects(outside, InkAffine.translation(-180, 0), square), "the stored transform moves it inside")
    try ok(!InkGeometry.lassoSelects(InkSamples(x: [], y: []), id, square), "no samples")
    let inner = Affine(a: 2, b: 0, c: 0, d: 3, tx: 5, ty: 7), outer = InkAffine.translation(10, -4)
    let composed = InkAffine.compose(outer, inner)
    let at = InkAffine.apply(composed, 1, 1)
    try ok(near(at.x, 1 * 2 + 5 + 10) && near(at.y, 1 * 3 + 7 - 4), "composition applies the inner first")
    try ok(!same(InkAffine.compose(inner, outer), composed), "order matters")
    let rotation = Affine(a: 0, b: 1, c: -1, d: 0, tx: 3, ty: 4)
    try ok(same(id, InkAffine.compose(InkAffine.invert(rotation)!, rotation)) && same(id, InkAffine.compose(composed, InkAffine.invert(composed)!)), "inversion round trips")
    try ok(InkAffine.invert(Affine(a: 1, b: 2, c: 2, d: 4, tx: 0, ty: 0)) == nil, "a singular transform has no inverse")
    try ok(!InkAffine.isValid(InkAffine.scaleAbout(0, 1, 1)) && !InkAffine.isValid(Affine(a: .nan, b: 0, c: 0, d: 1, tx: 0, ty: 0)), "invalid transforms")
    try ok(InkAffine.isIdentity(InkAffine.compose(InkAffine.translation(1, 2), InkAffine.translation(-1, -2))), "identity")
    let anchored = InkAffine.scaleAbout(2.5, 100, 50)
    try ok(InkAffine.apply(anchored, 100, 50) == Pt(100, 50) && InkAffine.apply(anchored, 200, 50) == Pt(350, 50), "scale about keeps the anchor fixed")
    try ok(near(InkGeometry.handleScale(anchor: Pt(0, 0), handleStart: Pt(100, 100), handleNow: Pt(200, 200)), 2), "handle drag scales 2")
    try ok(near(InkGeometry.handleScale(anchor: Pt(0, 0), handleStart: Pt(100, 100), handleNow: Pt(200, 100)), 1.5), "projected on the diagonal")
    try ok(near(InkGeometry.handleScale(anchor: Pt(0, 0), handleStart: Pt(100, 100), handleNow: Pt(-50, -50)), 0.1), "never collapses")
    try ok(InkGeometry.handleScale(anchor: Pt(0, 0), handleStart: Pt(0, 0), handleNow: Pt(10, 10)) == 1, "a degenerate handle scales nothing")
    let b50 = InkBounds(left: 0, top: 0, right: 100, bottom: 50)
    try ok(InkGeometry.handleAt(b50, 98, 52, radius: 10) == 2 && InkGeometry.handleAt(b50, 50, 25, radius: 10) == nil, "corner handle")

    // ---- SelectionBoxTest ----
    let rect = InkBounds(left: 100, top: 100, right: 300, bottom: 200)
    let offset: Float = 56
    func apply(_ g: Affine, _ p: Pt) -> Pt { InkAffine.apply(g, p) }
    try ok(SelectionBox.point(rect, .topLeft, rotateOffset: offset) == Pt(100, 100) && SelectionBox.point(rect, .bottomRight, rotateOffset: offset) == Pt(300, 200)
           && SelectionBox.point(rect, .top, rotateOffset: offset) == Pt(200, 100) && SelectionBox.point(rect, .right, rotateOffset: offset) == Pt(300, 150)
           && SelectionBox.point(rect, .rotate, rotateOffset: offset) == Pt(200, 44), "handle places")
    try ok(SelectionBox.hit(rect, 105, 95, reach: 20, rotateOffset: offset) == .topLeft && SelectionBox.hit(rect, 296, 150, reach: 20, rotateOffset: offset) == .right
           && SelectionBox.hit(rect, 210, 50, reach: 20, rotateOffset: offset) == .rotate && SelectionBox.hit(rect, 150, 140, reach: 20, rotateOffset: offset) == .move
           && SelectionBox.hit(rect, 500, 500, reach: 20, rotateOffset: offset) == nil && SelectionBox.hit(rect, 200, 300, reach: 20, rotateOffset: offset) == nil, "hit testing")
    try ok(SelectionBox.hit(InkBounds(left: 0, top: 0, right: 10, bottom: 10), 1, 1, reach: 20, rotateOffset: 28) == .topLeft, "a corner wins a tie on a tiny box")
    try ok(SelectionBox.gesture(rect, .move, start: Pt(150, 150), now: Pt(180, 140)).affine == InkAffine.translation(30, -10), "a move is a translation")
    let scaled = SelectionBox.gesture(rect, .bottomRight, start: Pt(300, 200), now: Pt(500, 300)).affine
    try ok(apply(scaled, Pt(100, 100)) == Pt(100, 100) && apply(scaled, Pt(300, 200)) == Pt(500, 300), "a corner scales about the opposite corner")
    try ok(near(SelectionBox.gesture(rect, .bottomRight, start: Pt(300, 200), now: Pt(90, 90)).affine.a, 0.1), "clamped at 0.1")
    try ok(near(SelectionBox.gesture(rect, .topLeft, start: Pt(100, 100), now: Pt(-9000, -9000)).affine.a, 20), "clamped at 20")
    let right = SelectionBox.gesture(rect, .right, start: Pt(300, 150), now: Pt(500, 170)).affine
    try ok(near(right.a, 2) && near(right.d, 1) && apply(right, Pt(100, 123)) == Pt(100, 123), "an edge stretches one axis")
    let top = SelectionBox.gesture(rect, .top, start: Pt(200, 100), now: Pt(210, 0)).affine
    try ok(near(top.d, 2) && near(top.a, 1) && apply(top, Pt(150, 200)) == Pt(150, 200), "the opposite edge stays")
    try ok(near(SelectionBox.gesture(rect, .left, start: Pt(100, 150), now: Pt(400, 150)).affine.a, 0.1), "an edge clamps")
    let quarter = SelectionBox.gesture(rect, .rotate, start: Pt(200, 44), now: Pt(400, 150))
    let turned = apply(quarter.affine, Pt(200, 100))
    try ok(quarter.snapped && near(turned.x, 250) && near(turned.y, 150), "a quarter turn about the centre")
    func deg(_ d: Double) -> Double { d * .pi / 180 }
    try ok(near(SelectionBox.snapAngle(deg(48.9)).0, deg(45)) && SelectionBox.snapAngle(deg(48.9)).1, "snaps within four degrees")
    try ok(near(SelectionBox.snapAngle(deg(51)).0, deg(51)) && !SelectionBox.snapAngle(deg(51)).1, "not beyond")
    try ok(near(SelectionBox.snapAngle(deg(-3.5)).0, 0) && near(SelectionBox.snapAngle(deg(-93.9)).0, deg(-90)) && !SelectionBox.snapAngle(deg(20)).1, "negative angles")
    let quad = SelectionBox.quad(rect, scaled)
    try ok(quad[0] == Pt(100, 100) && quad[2] == Pt(500, 300), "the quad follows the gesture")
    let both = InkAffine.compose(InkAffine.translation(10, 0), SelectionBox.rotateAbout(.pi / 2, 200, 150))
    let bothAt = apply(both, Pt(200, 100))
    try ok(near(bothAt.x, 260) && near(bothAt.y, 150), "a move after a turn is one affine")
    let screen = InkBounds(left: 0, top: 0, right: 1000, bottom: 2000)
    let sbox = InkBounds(left: 400, top: 600, right: 600, bottom: 800)
    try ok(PillPlacement.place(box: sbox, width: 300, height: 50, screen: screen, gap: 8, margin: 8) == Pt(350, 542), "the pill sits above the box, centred")
    try ok(PillPlacement.place(box: InkBounds(left: 0, top: 600, right: 40, bottom: 800), width: 300, height: 50, screen: screen, gap: 8, margin: 8).x == 8
           && PillPlacement.place(box: InkBounds(left: 960, top: 600, right: 1000, bottom: 800), width: 300, height: 50, screen: screen, gap: 8, margin: 8).x == 692, "held inside the margin")
    try ok(PillPlacement.place(box: InkBounds(left: 400, top: 20, right: 600, bottom: 300), width: 300, height: 50, screen: screen, gap: 8, margin: 8).y == 308, "below when there is no room above")
    try ok(PillPlacement.place(box: screen, width: 300, height: 50, screen: screen, gap: 8, margin: 8).y == 8, "inside the top edge when neither fits")
    try ok(PillPlacement.place(box: sbox, width: 300, height: 50, screen: screen, gap: 8, margin: 8, gapAbove: 41).y == 600 - 41 - 50, "room for the turn handle")
    try ok(PillPlacement.pasteAt(Pt(500, 1000), width: 300, height: 50, screen: screen, margin: 8) == Pt(350, 975)
           && PillPlacement.pasteAt(Pt(0, 0), width: 300, height: 50, screen: screen, margin: 8) == Pt(8, 8), "the Paste pill is centred on the tap and kept on screen")

    // ---- ThicknessTest ----
    try ok(near(Thickness.factor(0), 0.25, 1e-5) && near(Thickness.factor(0.5), 1, 1e-5) && near(Thickness.factor(1), 4, 1e-5)
           && near(Thickness.factor(0.25), 0.5, 1e-5) && near(Thickness.factor(0.75), 2, 1e-5) && near(Thickness.factor(-3), 0.25, 1e-5) && near(Thickness.factor(9), 4, 1e-5), "the slider runs a quarter to four by ratio")
    for t: Float in [0, 0.1, 0.5, 0.9, 1] { try ok(near(Thickness.position(Thickness.factor(t)), t, 1e-4), "position inverts factor") }
    try ok(Thickness.sizeFor(.medium, 1) == .medium && Thickness.sizeFor(.medium, 2) == .large && Thickness.sizeFor(.medium, 4) == .large
           && Thickness.sizeFor(.medium, 0.5) == .small && Thickness.sizeFor(.medium, 0.25) == .small && Thickness.sizeFor(.large, 0.25) == .small
           && Thickness.sizeFor(.small, 2) == .medium && Thickness.sizeFor(.small, 4) == .large && Thickness.sizeFor(.small, 1.2) == .small, "nearest brush size by ratio")
    var red = pen; red.colour = .red
    var large = red; large.size = .large
    try ok(StyleRules.brush(red, .scale(2)) == large && StyleRules.brush(red, .scale(1)) == red, "the scale change touches only the size")

    // ---- SelectionClipTest: restyle rules ----
    var ballpoint = Brush(family: .pen, size: .large, colour: .ink); ballpoint.look = .ballpoint
    var redBall = ballpoint; redBall.colour = .red
    try ok(StyleRules.brush(ballpoint, .ink(.named(.red))) == redBall, "colour changes only the ink")
    let teal = Oklch(l: 0.6, c: 0.1, h: 200)
    let custom = StyleRules.brush(ballpoint, .ink(.custom(teal)))
    try ok(custom.customInk == teal && custom.size == .large && custom.look == .ballpoint, "a custom ink keeps size and look")
    try ok(StyleRules.brush(custom, .ink(.named(.green))).colour == .green && StyleRules.brush(custom, .ink(.named(.green))).customInk == nil, "a named ink clears the custom one")
    var small = pen; small.size = .small
    var largePen = pen; largePen.size = .large
    try ok(StyleRules.brush(small, .thicker).size == .medium && StyleRules.brush(pen, .thicker).size == .large && StyleRules.brush(largePen, .thicker).size == .large
           && StyleRules.brush(pen, .thinner).size == .small && StyleRules.brush(small, .thinner) == small, "thickness steps once each way within the limits")
    var blueLarge = largePen; blueLarge.colour = .blue
    let marker = StyleRules.brush(blueLarge, .pen(.highlighter))
    try ok(marker.family == .highlighter && marker.look == nil && marker.colour == .blue && marker.size == .large, "the pen change touches family and look")
    try ok(StyleRules.brush(marker, .pen(.fineliner)).look == .fineliner && StyleRules.brush(marker, .pen(.fineliner)).family == .pen, "a pen from a highlighter")
    var ballpen = pen; ballpen.look = .ballpoint
    try ok(StyleRules.brush(ballpen, .pen(.fountain)).look == nil, "fountain is the absence of a look")
    let words = TextStyle(size: .medium, colour: .ink)
    var redWords = words; redWords.colour = .red
    try ok(StyleRules.text(words, .ink(.named(.red))) == redWords && StyleRules.text(words, .thicker) == words && StyleRules.text(words, .thinner) == words
           && StyleRules.text(words, .pen(.highlighter)) == words && StyleRules.text(words, .ink(.custom(teal))) == words, "text takes colour only")
    let converted = PadInkColour.oklch(from: NSColor(srgbRed: 0.2, green: 0.5, blue: 0.7, alpha: 1))!
    let back = oklchToSrgb(ink: converted)
    try ok(abs(Int((back >> 16) & 255) - 51) <= 1 && abs(Int((back >> 8) & 255) - 128) <= 1 && abs(Int(back & 255) - 179) <= 1, "a picked colour goes to OKLCH and back")

    // ---- SheetGeometryTest and CanvasSceneTest: the eraser and the hit rules ----
    let affine = Affine(a: 2, b: 1, c: 3, d: 4, tx: 5, ty: 6)
    try ok(InkAffine.apply(affine, 1, 2) == Pt(13, 15), "affine convention")
    let vertical = samples((50, 0), (50, 100))
    try ok(InkGeometry.hitsSweep(Pt(0, 50), Pt(100, 50), radius: 1, vertical, id), "the sweep hits between sparse samples")
    try ok(!InkGeometry.hitsSweep(Pt(0, 200), Pt(100, 200), radius: 1, vertical, id), "and misses a stroke far from it")
    try ok(InkGeometry.hitsStroke(50, 60, radius: 1, vertical, id), "a point on the line")
    try ok(InkGeometry.hitsSweep(Pt(36, 50), Pt(36, 60), radius: InkGeometry.eraserRadius + InkGeometry.brushWidth(pen) / 2, vertical, id), "reach is 12 beyond the half-width: 14 for a medium pen")
    try ok(!InkGeometry.hitsSweep(Pt(35, 50), Pt(35, 60), radius: InkGeometry.eraserRadius + InkGeometry.brushWidth(pen) / 2, vertical, id), "and no more")
    try ok(InkGeometry.brushWidth(pen) == 4 && InkGeometry.brushWidth(Brush(family: .highlighter, size: .large, colour: .ink)) == 40, "brush widths")
    try ok(InkGeometry.intersects(InkBounds(left: 0, top: 0, right: 10, bottom: 10), InkAffine.translation(100, 0), InkBounds(left: 95, top: 0, right: 120, bottom: 20)), "bounds placed by a transform meet the view")

    // ---- TapRouterTest: the paste offer ----
    try ok(PadTap.route(tool: "lasso", selection: false, pill: false, onStroke: false, clipboard: true) == .paste, "lasso with something copied offers Paste")
    try ok(PadTap.route(tool: "lasso", selection: false, pill: false, onStroke: false, clipboard: false) == .none
           && PadTap.route(tool: "eraser", selection: false, pill: false, onStroke: false, clipboard: true) == .none, "no offer with an empty clipboard or another tool")
    try ok(PadTap.route(tool: "lasso", selection: true, pill: false, onStroke: false, clipboard: true) == .dismiss
           && PadTap.route(tool: "lasso", selection: false, pill: true, onStroke: false, clipboard: true) == .dismiss
           && PadTap.route(tool: "lasso", selection: false, pill: false, onStroke: true, clipboard: true) == .none, "a selection or a pill come before the offer; a stroke under the pen is no empty paper")
    try ok(PadTap.route(tool: "typing", selection: true, pill: true, onStroke: true, clipboard: true) == .type, "Typing is what the tap is for")

    // ---- The engine, on real notes ----
    try inkEngineChecks(ok)
    try inkRendererChecks(ok)
    print("Ink edit checks: OK (\(count) checks: ports of the phone's selection, box, thickness, restyle, eraser and tap tests; the engine on real notes; the renderer)")
}

// MARK: The rig

@MainActor private func pump(_ what: String, timeout: Double = 10, until condition: () -> Bool) throws {
    let end = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > end { throw CheckFailure(description: "ink edit timed out: " + what) }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
    }
}

private struct FixtureStroke { var id: String; var points: [(Float, Float)]; var transform = InkAffine.identity; var brush = pen }

@MainActor private final class Rig {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-ink-edit-\(UUID().uuidString)")
    let model: LibraryModel
    let noteId: String
    let session: InkEditSession
    var banners: [String] = [], typed: [CGPoint] = [], histories: [Bool] = [], errors: [String] = []
    var readOnly = false, tool = "pen", box = false
    var texts: [String: InkBounds] = [:]
    /// Labels the checks use for marks, and the ULIDs the core wants.
    private var real: [String: String] = [:]
    func id(_ label: String) -> String { if let r = real[label] { return r }; if label.count == 26 { return label }; let n = newId(); real[label] = n; return n }
    func label(_ id: String) -> String { real.first { $0.value == id }?.key ?? id }
    func labels(_ ids: Set<String>) -> Set<String> { Set(ids.map(label)) }
    var sel: Set<String>? { session.selection.map { labels($0.ids) } }
    var hidden: Set<String> { labels(model.drawing?.overlay.hidden ?? []) }
    var moving: Set<String> { labels(model.drawing?.overlay.moving ?? []) }
    /// Canvas units of the first sheet's corner: sample coordinates are sheet-local.
    var o: Pt { let p = model.drawing?.geometry.origin(ofSheet: model.drawing?.sheetId ?? "") ?? .zero; return Pt(Float(p.x), Float(p.y)) }

    init(_ strokes: [FixtureStroke], texts blocks: [(String, Float, Float)] = [], canvas: Bool = false) throws {
        model = LibraryModel(folder: dir)
        try check(model.error == nil, "library")
        var made: [String: String] = [:]
        for l in strokes.map(\.id) + blocks.map(\.0) { made[l] = newId() }
        real = made
        let labels = made
        noteId = canvas ? try model.createCanvas(title: "Canvas", notebook: nil) : try model.createNote(title: "Ink", notebook: nil)
        var done = false
        model.editNote(id: noteId, work: { h in
            let sheet = try h.snapshot().sheets[0]
            for s in strokes {
                let samples = SampleChannels(x: s.points.map(\.0), y: s.points.map(\.1), pressure: s.points.map { _ in 1 }, elapsedMs: s.points.indices.map { UInt32($0) }, tilt: nil, orientation: nil)
                _ = try h.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [
                    .addStroke(markId: labels[s.id]!, sheetId: sheet.id, samples: try encodeSamples(channels: samples), brush: s.brush)])))
                if !InkAffine.isIdentity(s.transform) {
                    let head = try h.snapshot().strokes.first { $0.id == labels[s.id]! }!.head
                    _ = try h.submit(command: Command(operationId: newId(), dependencies: [head.operationId], body: .marks(mutations: [
                        .transformStroke(markId: labels[s.id]!, base: NotebookController.base(head), transform: s.transform)])))
                }
            }
            for (tid, x, y) in blocks {
                _ = try h.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [
                    .addText(markId: labels[tid]!, sheetId: sheet.id, role: .free, originX: x, originY: y, width: 300, text: "words", style: TextStyle(size: .medium, colour: .ink))])))
            }
        }, completion: { r in if case .failure(let e) = r { fputs("fixture failed: \(e)\n", stderr) }; done = true })
        try pump("fixture") { done }
        try model.open(id: noteId)
        session = InkEditSession(model: model)
        session.noteId = { [unowned self] in noteId }
        session.readOnly = { [unowned self] in readOnly }
        // Screen = canvas x 2, so 8 pt of padding is 4 units, the turn handle sits 14 units above the box and a 20 pt reach is 10 units.
        session.unitsPerPoint = { 0.5 }
        session.freeTexts = { [unowned self] in Dictionary(uniqueKeysWithValues: self.texts.map { (self.id($0.key), $0.value) }) }
        session.banner = { [unowned self] in banners.append($0) }
        session.onError = { [unowned self] in errors.append($0.localizedDescription) }
        session.tool = { [unowned self] in tool }
        session.lassoBox = { [unowned self] in box }
        session.typeAt = { [unowned self] in typed.append($0) }
        session.runHistory = { [unowned self] in histories.append($0) }
        session.groupHistory = { [unowned self] in notebook.groupHistory($0) }
    }
    /// One for the rig's life, as the window has: it remembers which operations go back as one step.
    lazy var notebook = NotebookController(model: model, workspace: Workspace(model: model))
    deinit { try? FileManager.default.removeItem(at: dir) }

    func snapshot() throws -> NoteSnapshot {
        var result: Result<NoteSnapshot, Error>?
        model.readSnapshot(id: noteId) { result = $0 }
        try pump("snapshot") { result != nil }
        return try result!.get()
    }
    func live() throws -> Set<String> { labels(Set(try snapshot().strokes.filter { !$0.tombstone }.map(\.id))) }
    func stroke(_ label: String) throws -> StrokeView { let i = id(label); return try snapshot().strokes.first { $0.id == i }! }
    func text(_ label: String) throws -> TextBlockView { let i = id(label); return try snapshot().textBlocks.first { $0.id == i }! }
    func samples(_ label: String) throws -> SampleChannels {
        let i = id(label)
        var result: Result<SampleChannels, Error>?
        model.readNote(id: noteId, work: { try decodeSamples(blob: $0.getSamples(markId: i)) }) { result = $0 }
        try pump("samples") { result != nil }
        return try result!.get()
    }

    /// One `path` message in canvas units of the sheet (the sheet's own corner is added, so the numbers are the phone tests').
    func path(_ kind: String, _ phase: String, _ points: [(Float, Float)], gesture: String = "g1") {
        let place = o
        let flat = points.flatMap { [Double($0.0 + place.x), Double($0.1 + place.y)] }
        session.pad(PadPath(kind: kind, id: gesture, note: noteId, sheet: "sheet", space: "canvas", pts: flat, phase: phase))
    }
    /// A whole gesture: begin at the first point, the rest as moves, end at the last.
    func gesture(_ kind: String, _ points: [(Float, Float)], id: String = "g1") {
        path(kind, "begin", [points[0]], gesture: id)
        if points.count > 2 { path(kind, "move", Array(points[1..<(points.count - 1)]), gesture: id) }
        path(kind, "end", [points.last!], gesture: id)
    }
    /// Waits until the note has been written and read again.
    func settle() throws {
        _ = try snapshot()
        try pump("busy", timeout: 8) { !session.isBusy }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        session.drawingChanged()
    }
    func undo() throws {
        var finished = false
        notebook.history(note: noteId, redo: false) { _ in finished = true }
        try pump("undo") { finished }
        try settle()
    }
    func redo() throws {
        var finished = false
        notebook.history(note: noteId, redo: true) { _ in finished = true }
        try pump("redo") { finished }
        try settle()
    }
    func world(_ x: Float, _ y: Float) -> Pt { Pt(x + o.x, y + o.y) }
}

@MainActor private func inkEngineChecks(_ ok: (@autoclosure () throws -> Bool, String) throws -> Void) throws {
    let line = [(50.0 as Float, 0.0 as Float), (50, 100)]
    func rig(_ strokes: [FixtureStroke] = [], texts: [(String, Float, Float)] = []) throws -> Rig { try Rig(strokes, texts: texts) }
    let a = FixtureStroke(id: "a", points: [(20, 20), (80, 80)])
    let far = FixtureStroke(id: "b", points: [(500, 500), (510, 500)])

    // E.1 erase: shown at once, one command, one undo step.
    do {
        let r = try rig([FixtureStroke(id: "a", points: line), FixtureStroke(id: "b", points: line), FixtureStroke(id: "c", points: [(500, 500), (510, 500)])])
        r.path("erase", "begin", [(0, 50)])
        r.path("erase", "move", [(100, 50)])
        try ok(r.hidden == ["a", "b"], "the erased strokes leave the picture as the points arrive")
        try ok(try r.live() == ["a", "b", "c"], "nothing is written until the gesture ends")
        let before = try r.snapshot().localSequence
        r.path("erase", "end", [(100, 50)])
        try r.settle()
        try ok(try r.live() == ["c"], "the erase deleted exactly the strokes it passed")
        try ok(try r.snapshot().localSequence == before + 1, "the whole gesture is one command")
        try ok(r.hidden.isEmpty && r.model.drawing?.strokes.contains { r.label($0.markId ?? "") == "a" } == false, "after the commit the view reads the saved note: the strokes are gone, not hidden")
        try r.undo()
        try ok(try r.live() == ["a", "b", "c"], "one undo brings back everything the gesture erased")
        try ok(r.hidden.isEmpty, "and the view shows it")
        try r.redo()
        try ok(try r.live() == ["c"], "redo erases again")
    }
    do { // reach: 12 beyond the half-width; a single point erases; cancel restores; Read refuses; an unsaved note never erases twice.
        let r = try rig([FixtureStroke(id: "a", points: line)])
        r.gesture("erase", [(35, 50), (35, 60)])
        try r.settle()
        try ok(try r.live() == ["a"], "35 units away is out of reach")
        r.gesture("erase", [(36, 50), (36, 60)], id: "g2")
        try r.settle()
        try ok(try r.live().isEmpty, "36 units away is within the reach of a medium pen")
        try r.undo()
        r.path("erase", "begin", [(50, 50)], gesture: "g3")
        try ok(r.hidden == ["a"], "a single point erases what it touches")
        r.path("erase", "cancel", [], gesture: "g3")
        try ok(r.hidden.isEmpty && (try r.live()) == ["a"], "cancel restores the view and writes nothing")
        r.readOnly = true
        r.gesture("erase", [(0, 50), (100, 50)], id: "g4")
        try r.settle()
        try ok(try r.live() == ["a"] && r.hidden.isEmpty, "Read mode refuses erasing")
        let other = PadPath(kind: "erase", id: "g5", note: "someone-else", sheet: "sheet", space: "canvas", pts: [0, 50, 100, 50], phase: "begin")
        r.readOnly = false
        r.session.pad(other)
        try ok(r.hidden.isEmpty, "a path for another note does nothing")
    }
    do { // a view-relative path is placed with the viewport it was taken at
        let r = try rig([a])
        let view = Viewport(left: 40, top: 10, zoom: 2)
        r.session.viewForRev = { rev in rev == 7 ? view : Viewport() }
        let (cx, cy) = view.canvasPoint(100, 100)
        let mapped = r.session.canvasPoints(PadPath(kind: "erase", id: "v", note: r.noteId, sheet: "s", space: "view", rev: 7, pts: [100, 100], phase: "begin"))
        try ok(mapped == [Pt(cx, cy)] && near(cx, 90) && near(cy, 60), "view points are placed with the revision's viewport")
        try ok(r.session.canvasPoints(PadPath(kind: "erase", id: "v", note: r.noteId, sheet: "s", space: "canvas", pts: [100, 100], phase: "begin")) == [Pt(100, 100)], "canvas points are as they are")
    }

    // E.2 select: lasso, box, the box's numbers.
    do {
        let r = try rig([a, far])
        r.gesture("select", [(0, 0), (100, 0), (100, 100), (0, 100), (0, 0)])
        try ok(r.sel == Set(["a"]), "a lasso takes the stroke whose points are mostly inside")
        let box = r.session.box()!
        let o = r.o
        try ok(near(box.left, 14 + o.x) && near(box.right, 86 + o.x) && near(box.top, 14 + o.y) && near(box.bottom, 86 + o.y), "the box is the content padded 8 pt: 14 to 86 for a 20 to 80 stroke of half-width 2")
        let frame = r.session.frame()!
        try ok(!frame.dragging && frame.quad.count == 4 && frame.texts.isEmpty, "the frame to draw")
        r.gesture("select", [(1000, 1000), (1000, 1001)], id: "g2")
        try ok(r.session.selection == nil, "a path that begins outside ends the selection")
        try ok(r.session.lasso.isEmpty, "(and its tiny lasso took nothing)")
        r.gesture("select", [(300, 300), (400, 300), (400, 400)], id: "g3")
        try ok(r.session.selection == nil, "an empty lasso clears and takes nothing")
    }
    do { // box lasso
        let r = try rig([a, far])
        r.box = true
        r.path("select", "begin", [(0, 0)])
        r.path("select", "move", [(100, 100)])
        try ok(r.session.lassoIsBox && r.session.lasso.count == 2, "a box lasso is the corner to corner of the drag")
        r.path("select", "end", [(100, 100)])
        try ok(r.sel == Set(["a"]), "a dragged rectangle takes what is inside")
    }
    do { // half a stroke
        let r = try rig([FixtureStroke(id: "two", points: [(10, 10), (20, 10), (150, 10), (160, 10)]), FixtureStroke(id: "three", points: [(10, 60), (20, 60), (30, 60), (160, 60)]),
                         FixtureStroke(id: "one", points: [(10, 80), (150, 80), (160, 80), (170, 80)])])
        r.gesture("select", [(0, 0), (100, 0), (100, 100), (0, 100)])
        try ok(r.sel == Set(["two", "three"]), "a whole stroke only when half its points are inside (two of four, three of four; one of four is not)")
    }
    do { // free text is taken when its centre is inside
        let r = try rig([], texts: [("t1", 10, 10), ("t2", 90, 10)])
        let o = r.o
        r.texts = ["t1": InkBounds(left: 10 + o.x, top: 10 + o.y, right: 60 + o.x, bottom: 40 + o.y), "t2": InkBounds(left: 90 + o.x, top: 10 + o.y, right: 190 + o.x, bottom: 40 + o.y)]
        r.gesture("select", [(0, 0), (100, 0), (100, 100), (0, 100)])
        try ok(r.sel == Set(["t1"]), "free text is taken when its centre is inside (t2's centre is at 140)")
    }

    // Move: live, one command, one undo step; from the pen and from the mouse.
    do {
        let r = try rig([a, far])
        r.gesture("select", [(0, 0), (100, 0), (100, 100), (0, 100), (0, 0)])
        let before = try r.snapshot().localSequence
        r.path("select", "begin", [(50, 50)], gesture: "m1")
        r.path("select", "move", [(51, 50)], gesture: "m1")
        try ok(r.moving.isEmpty && r.session.frame()?.dragging == true, "a drag within the slop makes no gesture")
        r.path("select", "move", [(100, 80)], gesture: "m1")
        try ok(same(r.model.drawing!.overlay.affine, InkAffine.translation(50, 30)) && r.moving == ["a"], "the stroke moves with the pen as the points arrive")
        let frame = r.session.frame()!
        try ok(frame.dragging && frame.quad[0] == Pt(64 + r.o.x, 44 + r.o.y), "the box moves with it: (14, 14) by (50, 30)")
        try ok(try r.snapshot().localSequence == before, "nothing is written while the pen is down")
        r.path("select", "end", [(100, 80)], gesture: "m1")
        try r.settle()
        let moved = try r.stroke("a")
        try ok(same(moved.transform, InkAffine.translation(50, 30)), "the move is one transform of the stroke")
        try ok(try r.snapshot().localSequence == before + 1, "one command for the whole drag")
        try ok(near(r.session.box()!.left, 64 + r.o.x), "the box follows the saved stroke")
        try ok(r.sel == Set(["a"]) && r.model.drawing?.overlay.isEmpty == true, "the selection stays and the view reads the saved note")
        try r.undo()
        try ok(same(try r.stroke("a").transform, id), "one undo takes the move back")
        try ok(r.sel == Set(["a"]) && near(r.session.box()!.left, 14 + r.o.x), "and the box follows it back")
        try r.redo()
        try ok(same(try r.stroke("a").transform, InkAffine.translation(50, 30)), "redo moves again")
    }
    do { // the mouse does the same
        let r = try rig([a, far])
        r.gesture("select", [(0, 0), (100, 0), (100, 100), (0, 100), (0, 0)])
        let before = try r.snapshot().localSequence
        try ok(!r.session.mouseDown(r.world(1000, 1000)), "a click outside is not the selection's")
        try ok(r.session.mouseDown(r.world(50, 50)), "a press inside takes hold")
        r.session.mouseDragged(r.world(200, 160))
        try ok(same(r.model.drawing!.overlay.affine, InkAffine.translation(150, 110)), "dragging moves")
        r.session.mouseUp()
        try r.settle()
        try ok(same(try r.stroke("a").transform, InkAffine.translation(150, 110)) && (try r.snapshot().localSequence) == before + 1, "the mouse's drag is one command")
        r.session.clearSelection()
        try ok(r.session.selection == nil && !r.session.mouseDown(r.world(50, 50)), "a click outside ends the selection and nothing is taken")
    }
    do { // a refused drag within slop commits nothing
        let r = try rig([a])
        r.gesture("select", [(0, 0), (100, 0), (100, 100), (0, 100), (0, 0)])
        let before = try r.snapshot().localSequence
        _ = r.session.mouseDown(r.world(50, 50)); r.session.mouseDragged(r.world(51, 50)); r.session.mouseUp()
        try ok(try r.snapshot().localSequence == before && !r.session.isDragging, "a drag within the slop commits nothing")
    }
    // Handles.
    do {
        let r = try rig([a])
        r.gesture("select", [(0, 0), (100, 0), (100, 100), (0, 100), (0, 0)])
        let before = try r.snapshot().localSequence
        try ok(r.session.mouseDown(r.world(86, 86)), "the bottom-right handle")
        r.session.mouseDragged(r.world(158, 158))
        try ok(same(r.model.drawing!.overlay.affine, InkAffine.scaleAbout(2, Double(14 + r.o.x), Double(14 + r.o.y))), "a corner scales uniformly about the opposite corner: 72 further along the diagonal is x2")
        r.session.mouseUp()
        try r.settle()
        let t = try r.stroke("a").transform
        try ok(near(t.a, 2) && near(t.d, 2) && near(t.b, 0) && (try r.snapshot().localSequence) == before + 1, "stored as one transform")
        try r.undo()
        try ok(same(try r.stroke("a").transform, id), "undone as one step")
        // the box is 14 to 86 again: an edge handle stretches one axis
        try ok(r.session.mouseDown(r.world(86, 50)), "the right edge's midpoint")
        r.session.mouseDragged(r.world(158, 65))
        let g = r.model.drawing!.overlay.affine
        try ok(near(g.a, 2) && near(g.d, 1) && near(g.b, 0) && near(Double(InkAffine.apply(g, Float(14 + r.o.x), 50 + r.o.y).x), Double(14 + r.o.x), 1e-3), "an edge stretches along one axis and the other edge stays")
        r.session.mouseUp()
        try r.settle()
        try r.undo()
        // rotate: 14 units above the top edge, a quarter turn snaps and ticks
        try ok(r.session.mouseDown(r.world(50, 0)), "the turn handle sits 28 pt above the top edge")
        r.session.mouseDragged(r.world(80, 50))
        try ok(r.session.frame()?.snapped == true, "a quarter turn snaps")
        let q = r.model.drawing!.overlay.affine
        try ok(near(q.a, 0, 1e-6) && near(q.b, 1, 1e-6), "a quarter turn clockwise")
        r.session.mouseUp()
        try r.settle()
        let turned = try r.stroke("a").transform
        try ok(near(turned.b, 1, 1e-6) && near(turned.c, -1, 1e-6), "stored as one rotation")
        try ok(r.session.frame()?.snapped == false, "the tick goes when the turn is over")
    }

    // Actions: restyle, delete, copy, cut, duplicate, paste.
    do {
        let r = try rig([a, far])
        r.gesture("select", [(0, 0), (100, 0), (100, 100), (0, 100), (0, 0)])
        let before = try r.snapshot().localSequence
        r.session.style(.ink(.named(.blue)))
        try r.settle()
        try ok(try r.stroke("a").brush.colour == .blue && (try r.stroke("b")).brush.colour == .ink && (try r.snapshot().localSequence) == before + 1, "a colour is one command on what is selected only")
        r.session.style(.scale(2))
        try r.settle()
        try ok(try r.stroke("a").brush.size == .large && (try r.stroke("a")).brush.colour == .blue, "the thickness touches only the size")
        r.session.style(.pen(.highlighter))
        try r.settle()
        try ok(try r.stroke("a").brush.family == .highlighter && (try r.stroke("a")).brush.size == .large, "the pen touches only the family")
        let steps = try r.snapshot().localSequence
        r.session.style(.pen(.highlighter))
        try r.settle()
        try ok(try r.snapshot().localSequence == steps, "a change that changes nothing stages nothing")
        try r.undo()
        try ok(try r.stroke("a").brush.family == .pen, "each change is one undo step")
        try ok(r.sel == Set(["a"]) && r.session.selection?.ink == .named(.blue), "the selection stays and keeps its ink for the pill")
        r.session.deleteSelection()
        try ok(r.hidden == ["a"] && r.session.selection == nil, "delete takes the marks out of the picture at once and clears")
        try r.settle()
        try ok(try r.live() == ["b"] && r.hidden.isEmpty, "delete is one command, and the view reads the saved note")
        try r.undo()
        try ok(try r.live() == ["a", "b"], "and one undo step")
    }
    do { // copy, cut, paste, duplicate
        InkClipboard.clip = nil
        let r = try rig([FixtureStroke(id: "a", points: [(20, 20), (80, 80)], transform: InkAffine.translation(5, 0)), far])
        r.gesture("select", [(0, 0), (200, 0), (200, 200), (0, 200), (0, 0)])
        r.session.copySelection()
        try pump("copy") { InkClipboard.hasContent }
        guard case .stroke(let item)? = InkClipboard.clip?.items.first else { throw CheckFailure(description: "the clipboard holds a stroke") }
        try ok(item.samples.x.count == 2 && same(item.canvas, InkAffine.translation(Double(5 + r.o.x), Double(r.o.y))) && item.brush == pen, "copy holds the samples, the brush and the transform into canvas space")
        try ok(try r.live() == ["a", "b"] || (try r.live()) == ["a"], "copy changes nothing")
        let strokeCount = try r.snapshot().strokes.count
        r.session.paste(at: r.world(500, 400))
        try r.settle()
        let afterPaste = try r.snapshot()
        try ok(afterPaste.strokes.count == strokeCount + 1, "a paste adds the mark with a fresh id")
        let pasted = afterPaste.strokes.last!
        try ok(pasted.id != "a" && !pasted.tombstone, "(a fresh id)")
        let channels = try r.samples(pasted.id)
        // The clip's centre (a 25..85 box plus the stroke's 5 move) lands on the point; the samples are the original's and the transform
        // carries the placement, as on the phone.
        try ok(channels.x == [20, 80] && channels.y == [20, 80], "a paste keeps the samples as stored")
        let placed = [InkAffine.apply(pasted.transform, 20, 20), InkAffine.apply(pasted.transform, 80, 80)]
        let cx = (placed[0].x + placed[1].x) / 2 + r.o.x, cy = (placed[0].y + placed[1].y) / 2 + r.o.y
        try ok(near(cx, 500, 0.6) && near(cy, 400, 0.6), "the paste is centred on the point: (\(cx), \(cy))")
        try ok(r.sel == Set([pasted.id]), "the copy becomes the selection once the note has it")
        try ok(try r.snapshot().localSequence == afterPaste.localSequence, "(nothing else was written)")
        try r.undo()
        try ok(try r.snapshot().strokes.filter { !$0.tombstone }.count == strokeCount, "a paste (an add and its transform) is one undo step")
        try r.redo()
        try ok(try r.snapshot().strokes.filter { !$0.tombstone }.count == strokeCount + 1 && same(try r.stroke(pasted.id).transform, pasted.transform), "and one redo step")
        try r.undo()
        // duplicate: 24 right and down
        r.gesture("select", [(0, 0), (200, 0), (200, 200), (0, 200), (0, 0)], id: "g9")
        let dupBefore = try r.snapshot().strokes.filter { !$0.tombstone }.count
        r.session.duplicateSelection()
        try pump("duplicate") { (try? r.snapshot().strokes.filter { !$0.tombstone }.count) == dupBefore + 1 }
        try r.settle()
        let dup = try r.snapshot().strokes.last!
        let dupStart = InkAffine.apply(dup.transform, 20, 20)
        try ok(near(dupStart.x, 20 + 5 + 24) && near(dupStart.y, 20 + 24), "a duplicate is the copy shifted 24 right and down (\(dupStart.x), \(dupStart.y))")
        try ok(r.sel == Set([dup.id]), "and becomes the selection")
        // cut = copy, then delete: one command and one undo step
        InkClipboard.clip = nil
        let beforeCut = try r.snapshot().localSequence
        r.session.cutSelection()
        try ok(r.hidden.contains(dup.id) && r.session.selection == nil, "cut takes the marks out of the picture at once")
        try pump("cut") { InkClipboard.hasContent }
        try r.settle()
        try ok(try r.live().contains(dup.id) == false && InkClipboard.hasContent, "cut copies, then deletes")
        try ok(try r.snapshot().localSequence == beforeCut + 1, "a cut is one command")
        try r.undo()
        try ok(try r.live().contains(dup.id), "and one undo step")
        InkClipboard.clip = nil
    }
    do { // a scaled stroke's copy keeps the scaled width: its transform goes with it
        InkClipboard.clip = nil
        let r = try rig([FixtureStroke(id: "a", points: [(20, 20), (80, 80)], transform: InkAffine.scaleAbout(2, 0, 0))])
        r.gesture("select", [(0, 0), (300, 0), (300, 300), (0, 300), (0, 0)])
        r.session.duplicateSelection()
        try pump("scaled duplicate") { (try? r.snapshot().strokes.filter { !$0.tombstone }.count) == 2 }
        try r.settle()
        let copy = try r.snapshot().strokes.last!
        try ok(near(copy.transform.a, 2) && near(copy.transform.d, 2) && (try r.samples(copy.id)).x == [20, 80], "the copy is the same samples under the same scale, so it is as wide as the original looks")
        InkClipboard.clip = nil
    }
    do { // the thickness slider previews in place of the strokes and commits once
        let r = try rig([a, far])
        r.gesture("select", [(0, 0), (100, 0), (100, 100), (0, 100), (0, 0)])
        r.session.previewThickness(1)
        try ok(r.session.thicknessPreview.isEmpty && r.hidden.isEmpty, "1x changes no size: nothing to preview")
        r.session.previewThickness(2.2)
        try ok(r.labels(Set(r.session.thicknessPreview.keys)) == ["a"] && r.hidden == ["a"], "a stroke whose size would change is drawn as it would be, in place of itself")
        try ok(near(r.session.thicknessPreview.values.first!.width, 8), "a medium pen at 2.2x previews as large (8 units)")
        let before = try r.snapshot().localSequence
        r.session.drawingChanged()
        try ok(r.sel == Set(["a"]), "a note change meanwhile keeps the selection (the stroke is hidden for the preview, not gone)")
        r.session.previewThickness(nil)
        try ok(r.session.thicknessPreview.isEmpty && r.hidden.isEmpty, "let go without a change: the strokes come back")
        r.session.previewThickness(2.2)
        r.session.style(.scale(2.2))
        try r.settle()
        try ok(try r.stroke("a").brush.size == .large && (try r.snapshot().localSequence) == before + 1 && r.session.thicknessPreview.isEmpty && r.hidden.isEmpty,
               "letting go commits once, and the saved note replaces the preview")
    }
    do { // the pad going away mid-gesture, and a reload mid-erase
        let r = try rig([FixtureStroke(id: "a", points: line), FixtureStroke(id: "b", points: [(500, 500), (510, 500)])])
        r.path("erase", "begin", [(0, 50)]); r.path("erase", "move", [(100, 50)])
        try ok(r.hidden == ["a"], "(erasing)")
        var reloaded = false
        r.model.reloadInPlace(id: r.noteId) { _ in reloaded = true }
        try pump("reload") { reloaded }
        r.session.drawingChanged()
        try ok(r.hidden == ["a"], "a reload in the middle of an erase keeps the erased stroke out of the picture")
        r.session.padEnded()
        try ok(r.hidden.isEmpty && (try r.live()) == ["a", "b"], "the pad going away puts back what its gesture took and writes nothing")
        r.path("erase", "end", [(100, 50)])
        try r.settle()
        try ok(try r.live() == ["a", "b"], "and a late end for that gesture does nothing")
        r.gesture("select", [(0, 0), (100, 0), (100, 100), (0, 100), (0, 0)], id: "s1")
        r.path("select", "begin", [(500, 500)], gesture: "s2"); r.path("select", "move", [(600, 600)], gesture: "s2")
        r.session.padEnded()
        try ok(r.session.lasso.isEmpty && r.session.selection == nil, "a lasso in progress is dropped")
    }
    do { // text: moved and restyled with the strokes; text takes colour only
        let r = try rig([a], texts: [("t1", 200, 10)])
        let o = r.o
        r.texts = ["t1": InkBounds(left: 200 + o.x, top: 10 + o.y, right: 300 + o.x, bottom: 40 + o.y)]
        r.gesture("select", [(0, 0), (320, 0), (320, 120), (0, 120), (0, 0)])
        try ok(r.sel == Set(["a", "t1"]), "strokes and text are taken together")
        _ = r.session.mouseDown(r.world(100, 60)); r.session.mouseDragged(r.world(130, 80)); r.session.mouseUp()
        try r.settle()
        let moved = try r.text("t1")
        try ok(near(moved.transform.tx, 30) && near(moved.transform.ty, 20), "the text's corner follows the gesture")
        r.session.style(.scale(2))
        try r.settle()
        try ok(try r.text("t1").style.size == .medium, "text takes colour only")
        r.session.style(.ink(.named(.red)))
        try r.settle()
        try ok(try r.text("t1").style.colour == .red && (try r.stroke("a")).brush.colour == .red, "a colour reaches both")
    }

    do { // a canvas takes the same erase, lasso and move
        let r = try Rig([a, far], canvas: true)
        r.gesture("erase", [(0, 50), (100, 50)])
        try r.settle()
        try ok(try r.live() == ["b"], "on a canvas the eraser takes the stroke it passed")
        try r.undo()
        r.gesture("select", [(0, 0), (100, 0), (100, 100), (0, 100), (0, 0)], id: "c1")
        try ok(r.sel == Set(["a"]), "a canvas lasso takes it")
        let took = r.session.mouseDown(r.world(50, 50)); r.session.mouseDragged(r.world(90, 70)); r.session.mouseUp()
        try r.settle()
        let t = try r.stroke("a").transform
        try ok(took && same(t, InkAffine.translation(40, 20)), "a canvas move is one transform")
    }

    // E.3 typing, taps and the paste offer
    do {
        InkClipboard.clip = nil
        let r = try rig([a])
        r.tool = "typing"
        r.path("tap", "end", [(300, 300)], gesture: "t1")
        try ok(r.typed == [CGPoint(x: CGFloat(300 + r.o.x), y: CGFloat(300 + r.o.y))], "a tap with the Typing tool puts the caret there")
        r.readOnly = true
        r.path("tap", "end", [(10, 10)], gesture: "t2")
        try ok(r.typed.count == 1, "Read mode refuses")
        r.readOnly = false
        r.tool = "lasso"
        r.path("tap", "end", [(300, 300)], gesture: "t3")
        try ok(r.session.pastePrompt == nil, "nothing to paste: no offer")
        InkClipboard.clip = Clip(items: [.stroke(ClipStroke(sheetId: "sheet", samples: SampleChannels(x: [0, 100], y: [0, 100], pressure: [1, 1], elapsedMs: [0, 1], tilt: nil, orientation: nil), brush: pen, canvas: id, bounds: InkBounds(left: 0, top: 0, right: 100, bottom: 100)))])
        r.path("tap", "end", [(300, 300)], gesture: "t4")
        try ok(r.session.pastePrompt == Pt(300 + r.o.x, 300 + r.o.y), "a tap on empty paper with the Lasso tool and something copied offers Paste there")
        r.path("tap", "end", [(320, 320)], gesture: "t5")
        try ok(r.session.pastePrompt == nil, "another tap dismisses it")
        r.path("tap", "end", [(300, 300)], gesture: "t6")
        let n = try r.snapshot().strokes.count
        r.session.paste(at: r.session.pastePrompt)
        try r.settle()
        let pasted = try r.snapshot().strokes.last!
        let ch = try r.samples(pasted.id)
        let ends = [InkAffine.apply(pasted.transform, ch.x.min()!, 0), InkAffine.apply(pasted.transform, ch.x.max()!, 0)]
        try ok(try r.snapshot().strokes.count == n + 1 && near((ends[0].x + ends[1].x) / 2, 300 + r.o.x - (r.model.drawing?.geometry.origin(ofSheet: pasted.sheetId).x.f ?? 0), 1), "the Paste pill places the content centred on the tap")
        InkClipboard.clip = nil
    }

    // E.4 history
    do {
        let r = try rig([a])
        r.session.padHistory(redo: false); r.session.padHistory(redo: true)
        try ok(r.histories == [false, true], "the pad's Undo and Redo run the window's own")
    }
}

private extension CGFloat { var f: Float { Float(self) } }

// MARK: The renderer shows hidden and moving ink

@MainActor private func inkRendererChecks(_ ok: (@autoclosure () throws -> Bool, String) throws -> Void) throws {
    guard let device = MTLCreateSystemDefaultDevice() else { return }
    let renderer = try MeshRenderer(device: device)
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 480, height: 300, mipmapped: false)
    desc.usage = [.renderTarget, .shaderRead]; desc.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: desc) else { throw CheckFailure(description: "texture") }
    func pixel(_ x: Int, _ y: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        texture.getBytes(&bytes, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return bytes
    }
    let samples = try encodeSamples(channels: SampleChannels(x: [100], y: [100], pressure: [0.5], elapsedMs: [0], tilt: nil, orientation: nil))
    let brush = Brush(family: .pen, size: .large, colour: .red)
    let mesh = try tessellateStroke(samples: samples, style: defaultStrokeStyle(brush: brush), transform: InkAffine.identity)
    let drawing = Drawing(title: "Overlay", strokes: [DrawStroke(mesh: mesh, originX: 0, originY: 0, colour: .red, highlighter: false, markId: "s", sheetId: "")], lowestInk: mesh.maxY)
    let view = Viewport(zoom: 8)
    try renderer.render(drawing, viewport: view, dark: false, target: texture)
    let ink = pixel(80, 80)
    try ok(ink[2] > ink[0], "the stroke is drawn")
    // Hidden: an erased stroke leaves the picture without the mesh being rebuilt, and the dry cache knows.
    drawing.setOverlay { $0.hidden = ["s"] }
    try renderer.render(drawing, viewport: view, dark: false, target: texture, cacheDry: true)
    try ok(pixel(80, 80) == pixel(0, 0), "a hidden stroke is not drawn")
    drawing.setOverlay { $0.hidden = [] }
    try renderer.render(drawing, viewport: view, dark: false, target: texture, cacheDry: true)
    try ok(pixel(80, 80) == ink, "and shows again when it is shown")
    // Moving: drawn through a canvas-space transform, wherever that puts it.
    drawing.setOverlay { $0.moving = ["s"]; $0.affine = InkAffine.translation(30, 0) }
    try renderer.render(drawing, viewport: view, dark: false, target: texture)
    try ok(pixel(80, 80) == pixel(0, 0), "a moving stroke has left its place")
    try ok(pixel(104, 80)[2] > pixel(104, 80)[0], "and is drawn 30 units along: 24 pixels at this zoom")
    drawing.setOverlay { $0.moving = []; $0.affine = InkAffine.identity }
    try renderer.render(drawing, viewport: view, dark: false, target: texture)
    try ok(pixel(80, 80) == ink, "and comes back when the gesture is over")
}
