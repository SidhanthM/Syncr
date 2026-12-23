import Foundation
import Metal
import SyncrCore
import SyncrMacKit

// A reload swaps in a new drawing. Whatever the renderer keeps from the one before, the frame after the swap must be the frame a
// renderer that has seen nothing draws, with the dry-ink cache on or off.

@MainActor private final class ReloadRig: InkRig {
    private(set) var noteId = ""
    /// Each stroke's operation, for the next edit of it.
    private var heads: [String: String] = [:]

    init() throws {
        try super.init(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
        noteId = try workspace.newNote()
        try model.open(id: noteId)
        live.syncTarget(); live.viewChanged(viewport)
    }

    static func samples(_ row: Int) throws -> Data {
        let y = 300 + Float(row) * 220
        return try encodeSamples(channels: SampleChannels(x: (0..<40).map { 400 + Float($0) * 30 }, y: (0..<40).map { y + Float($0 % 7) * 6 },
            pressure: [Float](repeating: 0.7, count: 40), elapsedMs: (0..<40).map { UInt32($0 * 4) }, tilt: nil, orientation: nil))
    }

    /// One command on the shown note, without a reload.
    func submit(_ mutations: @escaping @Sendable (SheetView) throws -> [MarkMutation], dependencies: [String] = []) throws -> String {
        let op = newId()
        _ = try editAndWait(model, noteId) { note in
            let sheet = try note.snapshot().sheets[0]
            _ = try note.submit(command: Command(operationId: op, dependencies: [sheet.creationOperationId] + dependencies, body: .marks(mutations: try mutations(sheet))))
        }
        return op
    }
    func add(_ id: String, row: Int, highlighter: Bool = false) throws {
        let blob = try Self.samples(row)
        heads[id] = try submit { [.addStroke(markId: id, sheetId: $0.id, samples: blob,
            brush: Brush(family: highlighter ? .highlighter : .pen, size: .large, colour: highlighter ? .orange : .blue))] }
    }
    func edit(_ id: String, _ mutation: @escaping @Sendable (Base) -> MarkMutation) throws {
        let head = heads[id]!
        heads[id] = try submit({ _ in [mutation(.operation(operationId: head))] }, dependencies: [head])
    }
    func reload() throws {
        var done = false
        model.reloadInPlace(id: noteId) { _ in done = true }
        try spinMainLoop("reload", timeout: 15) { done }
    }

    private func bytes(_ renderer: MeshRenderer, _ drawing: Drawing, cacheDry: Bool) throws -> [UInt8] {
        try renderer.render(drawing, viewport: viewport, dark: false, target: texture, cacheDry: cacheDry)
        var out = [UInt8](repeating: 0, count: rigWidth * rigHeight * 4)
        texture.getBytes(&out, bytesPerRow: rigWidth * 4, from: MTLRegionMake2D(0, 0, rigWidth, rigHeight), mipmapLevel: 0)
        return out
    }
    /// The long-lived renderer's frame of `drawing`, which must be what a new renderer draws, still and moving.
    @discardableResult
    func frame(_ drawing: Drawing, _ what: String) throws -> [UInt8] {
        let fresh = try MeshRenderer(device: renderer.device, dryCache: true)
        let still = try bytes(renderer, drawing, cacheDry: true)
        try check(still == bytes(fresh, drawing, cacheDry: true), "reload: \(what): the still frame is a new renderer's")
        let moving = try bytes(renderer, drawing, cacheDry: false)
        try check(moving == bytes(MeshRenderer(device: renderer.device, dryCache: true), drawing, cacheDry: false), "reload: \(what): the moving frame is a new renderer's")
        // The cache is rebuilt from this drawing for the next still frame.
        try check(try bytes(renderer, drawing, cacheDry: true) == still, "reload: \(what): and still again")
        return still
    }
    func shown(_ what: String) throws -> [UInt8] { try frame(model.drawing!, what) }
}

@MainActor func renderReloadPixelChecks() throws {
    let rig = try ReloadRig()
    let ids = (0..<6).map { _ in newId() }
    for (row, id) in ids.enumerated() { try rig.add(id, row: row, highlighter: row == 5) }
    try rig.reload()
    try check(rig.model.drawing?.strokes.count == 6, "reload: six strokes")
    var last = try rig.shown("first load")
    try check(inkPixels(last) > 500, "reload: the strokes draw")
    func changed(_ what: String) throws {
        try rig.reload()
        let next = try rig.shown(what)
        try check(next != last, "reload: \(what) shows on screen")
        last = next
    }
    try rig.edit(ids[1]) { .restyleStroke(markId: ids[1], base: $0, brush: Brush(family: .pen, size: .large, colour: .red)) }
    try changed("one stroke restyled")
    try rig.edit(ids[2]) { .transformStroke(markId: ids[2], base: $0, transform: Affine(a: 1, b: 0, c: 0, d: 1, tx: 900, ty: 60)) }
    try changed("one stroke moved")
    try rig.edit(ids[3]) { .deleteStroke(markId: ids[3], base: $0) }
    try changed("one stroke deleted")
    try check(rig.model.drawing?.strokes.count == 5, "reload: five left")
    try rig.add(newId(), row: 7)
    try changed("one stroke added")
    // The same strokes in another order (an overlapping highlighter and pen stack by it), then fewer, then none.
    let current = rig.model.drawing!
    let reversed = Drawing(title: current.title, strokes: current.strokes.reversed(), lowestInk: current.lowestInk)
    _ = try rig.frame(reversed, "the strokes reversed")
    _ = try rig.frame(Drawing(title: current.title, strokes: Array(current.strokes.dropFirst(3)), lowestInk: current.lowestInk), "the first three gone")
    _ = try rig.frame(Drawing(title: current.title, strokes: [], lowestInk: 0), "no strokes")
    _ = try rig.frame(current, "all of them back")
}

/// A load or reload that a command cuts short starts again, and a drawing about to be replaced is never remembered as the note's.
@MainActor func renderReloadInterruptChecks() throws {
    let rig = try ReloadRig()
    let ids = (0..<6).map { _ in newId() }
    for (row, id) in ids.enumerated() { try rig.add(id, row: row) }
    let model = rig.model, note = rig.noteId
    func settled(_ what: String) throws {
        try spinMainLoop("reload: " + what, timeout: 15) { !model.loading && model.drawing != nil }
    }
    // A rename while the note is still loading.
    model.openAsync(id: note)
    try model.renameNote(id: note, title: "Renamed")
    try settled("load after a rename")
    try check(model.drawing?.strokes.count == 6, "a rename during the load does not leave the note half drawn (\(model.drawing?.strokes.count ?? -1))")
    // An undone stroke published, then the reload cut short by leaving the note: coming back shows the note as it is.
    try settled("open")
    try rig.edit(ids[0]) { .deleteStroke(markId: ids[0], base: $0) }
    let snapshot = try storedSnapshot(model, note)
    model.publishText(snapshot); model.reloadInPlace(id: note)
    model.clearDrawing(); model.openAsync(id: note)
    try settled("reopen")
    try check(model.drawing?.strokes.count == 5, "a stroke taken back is not on screen when the note is opened again (\(model.drawing?.strokes.count ?? -1))")
}

/// A reload uploads only the meshes it made: one for one changed stroke, none for text or a deletion, and none again for a stroke that
/// was added live.
@MainActor func renderReloadUploadChecks() throws {
    let rig = try ReloadRig()
    let ids = (0..<8).map { _ in newId() }
    for (row, id) in ids.enumerated() { try rig.add(id, row: row) }
    try rig.reload()
    var counted = rig.renderer.bufferBuildCount
    /// Meshes uploaded (a vertex and an index buffer each) since the last call, after drawing the shown note.
    func uploads() throws -> Int {
        try rig.renderer.render(rig.model.drawing, viewport: rig.viewport, dark: false, target: rig.texture, cacheDry: true)
        defer { counted = rig.renderer.bufferBuildCount }
        return (rig.renderer.bufferBuildCount - counted) / 2
    }
    try check(try uploads() == 8, "uploads: the first frame uploads every stroke")
    try rig.reload()
    try check(try uploads() == 0, "uploads: a reload with nothing changed uploads nothing")
    _ = try editAndWait(rig.model, rig.noteId) { note in
        let sheet = try note.snapshot().sheets[0]
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [
            .addText(markId: newId(), sheetId: sheet.id, role: .free, originX: 240, originY: 200, width: 520, text: "typed", style: TextStyle(size: .medium, colour: .ink))])))
    }
    try rig.reload()
    try check(try uploads() == 0, "uploads: typed text uploads no stroke")
    try rig.edit(ids[1]) { .restyleStroke(markId: ids[1], base: $0, brush: Brush(family: .pen, size: .large, colour: .red)) }
    try rig.reload()
    try check(try uploads() == 1, "uploads: one restyled stroke is one upload")
    try rig.edit(ids[2]) { .transformStroke(markId: ids[2], base: $0, transform: Affine(a: 1, b: 0, c: 0, d: 1, tx: 900, ty: 60)) }
    try rig.reload()
    try check(try uploads() == 1, "uploads: one moved stroke is one upload")
    weak var gone = rig.model.drawing?.strokes.first { $0.markId == ids[3] }?.meshIdentity
    try check(gone != nil, "uploads: the stroke to delete is shown")
    try rig.edit(ids[3]) { .deleteStroke(markId: ids[3], base: $0) }
    try rig.reload()
    try check(try uploads() == 0, "uploads: a deletion uploads nothing")
    try check(gone == nil, "uploads: nothing keeps a deleted stroke's mesh or buffers")
    try rig.add(newId(), row: 9)
    try rig.reload()
    try check(try uploads() == 1, "uploads: one added stroke is one upload")

    // A stroke the pad wrote while the note was open: drawn from the mesh its save made, which the next reload keeps. The stroke that
    // mesh and its samples describe is the one a fresh open reads.
    let channels = try ReplayGenerator.channels(kind: .pen, origin: (500, 2300), scale: 0.3, samples: 80)
    let brush = Brush(family: .pen, size: .medium, colour: .ink, customInk: Oklch(l: 0.6123, c: 0.14237, h: 211.37))
    let commit = StrokeCommit(noteId: rig.noteId, sheetId: rig.model.drawing!.sheetId!, strokeId: newId(), brush: brush, space: .canvas,
                              samples: try encodeSamples(channels: channels))
    var written: LiveWrite?
    let generation = rig.model.generation
    rig.model.appendLiveStroke(commit, view: rig.viewport) { written = try? $0.get() }
    try spinMainLoop("live stroke stored", timeout: 15) { written != nil }
    guard case .saved(let made?, _) = written else { throw CheckFailure(description: "uploads: the live stroke was not saved with a mesh") }
    try check(rig.model.install(noteId: rig.noteId, markId: commit.strokeId, made, writtenAt: generation) == .inserted, "uploads: the live stroke is drawn")
    try check(try uploads() == 1, "uploads: a live stroke is one upload")
    let live = rig.model.drawing!.strokes.last!
    try rig.reload()
    try check(try uploads() == 0, "uploads: the reload after a live stroke uploads nothing")
    try check(rig.model.drawing!.strokes.last!.meshIdentity === live.meshIdentity, "uploads: it keeps the live stroke's mesh")
    _ = try rig.shown("a live stroke kept")
    try rig.model.open(id: rig.noteId)
    let stored = rig.model.drawing!.strokes.first { $0.markId == commit.strokeId }!
    try check(stored.head == live.head && stored.mesh == live.mesh && stored.brush == live.brush && stored.custom == live.custom
              && stored.transform == live.transform && stored.sheetId == live.sheetId && stored.originX == live.originX && stored.originY == live.originY,
              "uploads: what a reload keeps of a live stroke is what a fresh open reads")
    try check(stored.samples?.x == live.samples?.x && stored.samples?.y == live.samples?.y, "uploads: and its samples are the stored ones")
    // The note opened afresh holds new meshes: all of them go up, none of the old drawing's is taken over by mistake.
    try check(try uploads() == rig.model.drawing!.strokes.count, "uploads: a fresh open uploads its own meshes")
    _ = try rig.shown("a fresh open")
}

/// What a reload costs the first frame after it on a large note, with the meshes shared and with none shared (as every reload was).
@MainActor func renderReloadCost() throws {
    let rig = try ReloadRig()
    let channels = try ReplayGenerator.channels(kind: .pen, origin: (300, 300), scale: 0.2, samples: 60)
    let brush = Brush(family: .pen, size: .medium, colour: .blue)
    let mesh = try tessellateStroke(samples: encodeSamples(channels: channels), style: defaultStrokeStyle(brush: brush), transform: InkAffine.identity)
    func strokes() -> [DrawStroke] {
        (0..<5000).map { DrawStroke(mesh: mesh, originX: Float($0 % 70) * 55, originY: Float($0 / 70) * 38, colour: .blue, highlighter: false) }
    }
    let first = strokes()
    var shared: [Double] = [], none: [Double] = []
    for _ in 0..<7 {
        try rig.renderer.render(Drawing(title: "before", strokes: first, lowestInk: 3000), viewport: rig.viewport, dark: false, target: rig.texture)
        func time(_ next: [DrawStroke]) throws -> Double {
            let drawing = Drawing(title: "after", strokes: next, lowestInk: 3000)
            var encoded: UInt64 = 0
            let start = monotonicNs()
            final class At: @unchecked Sendable { var ns: UInt64 = 0 }
            let at = At()
            try rig.renderer.render(drawing, viewport: rig.viewport, dark: false, target: rig.texture, stage: { name, ns in if name == "encoded" { at.ns = ns } })
            encoded = at.ns
            return Double(encoded - start) / 1e6
        }
        shared.append(try time(first))
        try rig.renderer.render(Drawing(title: "before", strokes: first, lowestInk: 3000), viewport: rig.viewport, dark: false, target: rig.texture)
        none.append(try time(strokes()))
    }
    shared.sort(); none.sort()
    print(String(format: "reload, 5000 strokes of %d + %d bytes, first frame's upload and encode (debug build, median of 7): buffers kept %.1f ms, all uploaded %.1f ms",
                 mesh.vertices.count, mesh.indices.count, shared[3], none[3]))
}
