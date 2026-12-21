import AppKit
import SyncrCore
import SyncrMacKit
import SyncrCompanion
import SyncrCheckKit

/// Structure and latency C3: with the shown note's companion off there is no engine and no half-second timer, and a pen stroke reads
/// no snapshot; turning it on makes both, and off again drops them.
@MainActor func companionOffChecks() throws {
    let rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    let view = NoteDetailView(model: rig.model)
    let notebook = NotebookController(model: rig.model, workspace: rig.workspace)
    let companion = CompanionController(model: rig.model, workspace: rig.workspace, notebook: notebook, detail: view)
    // Recorded, so that no provider process is started by the engines made here.
    companion.debugProvider = RecordedStreamProvider(passes: [])
    var changes = 0
    rig.model.onChange = { [unowned companion] in changes += 1; companion.observe() }
    func settle(_ seconds: Double = 0.4) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
    }
    try check(!companion.readingAlong && companion.engineCount == 0, "no note shown: no timer and no engine")
    let id = try rig.workspace.newNote()
    _ = try editAndWait(rig.model, id) { try CompanionStore.saveSettings(CompanionSettings(tell: "", mode: SyncrCore.CompanionMode.off, web: false, activeReader: "staff-engineer", colour: .ink), note: $0) }
    try rig.model.open(id: id)
    companion.observe(); settle()
    try check(companion.snapshotReads == 1, "showing the note reads it once, for its mode and its stored items (\(companion.snapshotReads))")
    try check(!companion.readingAlong && companion.engineCount == 0, "off: no timer and no engine (\(companion.engineCount))")

    rig.live.syncTarget(); rig.live.viewChanged(rig.viewport); rig.engine.waitIdle()
    let before = changes
    for i in 0..<3 {
        let y = Float(400 + i * 200)
        let samples = try encodeSamples(channels: SampleChannels(x: [100, 140, 180], y: [y, y + 5, y + 10], pressure: [0.5, 0.5, 0.5], elapsedMs: [0, 8, 16], tilt: nil, orientation: nil))
        let commit = StrokeCommit(noteId: id, sheetId: rig.model.drawing!.sheetId!, strokeId: newId(),
                                  brush: Brush(family: .pen, size: .medium, colour: .blue), space: .canvas, samples: samples)
        for frame in try encodeStrokeCommit(commit: commit) { rig.engine.receive(frame, at: monotonicNs()) }
        rig.engine.waitIdle()
        try spinMainLoop("stroke \(i) saved", timeout: 10) { rig.model.drawing?.strokes.count == i + 1 }
    }
    settle()
    try check(changes >= before + 3, "each stroke told the companion the note changed (\(changes - before))")
    try check(companion.snapshotReads == 1 && companion.engineCount == 0 && !companion.readingAlong,
              "off: three strokes read no snapshot and made nothing (\(companion.snapshotReads) reads, \(companion.engineCount) engines)")

    companion.debugMode(1)
    try check(companion.readingAlong && companion.engineCount == 1, "turned on: the engine and the timer are there at once")
    try spinMainLoop("the mode is stored", timeout: 10) { companion.snapshotReads >= 2 }
    settle()
    try check(companion.readingAlong && companion.engineCount == 1, "on, after the setting is stored: one engine, and the timer")

    companion.debugMode(0); settle()
    try check(!companion.readingAlong && companion.engineCount == 0, "turned off again: the engine and the timer are gone")
    try check(companion.isCompanionOffForActiveNote, "active note reports companion off")

    // The user-facing toggle flips the open note back on and off again without debug controls.
    companion.toggleCompanionOff()
    try check(companion.readingAlong && companion.engineCount == 1, "toggleCompanionOff turns the companion back on")
    try spinMainLoop("toggled on stored", timeout: 10) { !companion.isCompanionOffForActiveNote }
    companion.toggleCompanionOff(); settle()
    try check(!companion.readingAlong && companion.engineCount == 0, "toggleCompanionOff turns the companion off again")
    try spinMainLoop("toggled off stored", timeout: 10) { companion.isCompanionOffForActiveNote }

    // A note as it is made (When you ask) has what it always had.
    let other = try rig.workspace.newNote()
    try rig.model.open(id: other)
    companion.observe()
    try spinMainLoop("the new note's companion", timeout: 10) { companion.engineCount == 1 }
    try check(companion.readingAlong, "a new note has its engine and timer")
    rig.model.onChange = nil
}

/// Structure and latency C3: a pass that is still gathering what it sends when the mode goes off (a phone's merge turns it off)
/// sends nothing.
@MainActor func companionOffInFlightChecks() throws {
    let rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    let view = NoteDetailView(model: rig.model)
    let notebook = NotebookController(model: rig.model, workspace: rig.workspace)
    let companion = CompanionController(model: rig.model, workspace: rig.workspace, notebook: notebook, detail: view)
    let quiet = RecordedStreamPass(frames: [RecordedStreamFrame(.usage(Usage(input: 1, output: 1)))])
    let provider = RecordedStreamProvider(passes: [quiet, quiet, quiet])
    companion.debugProvider = provider
    // Ask All Readers with one reader is one pass with no thread to store first, so it starts at once.
    try companion.saveReaders([Reader.starters[0]])
    func settle(_ seconds: Double = 0.5) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
    }
    // A stored picture beside the passage: a pass reads it on the note worker before it sends, which is where the check holds it.
    let text = "A passage to ask about, with a picture under it."
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let picture = try NoteImages.prepare(bitmap.representation(using: .png, properties: [:])!)
    let id = try rig.workspace.newNote()
    _ = try editAndWait(rig.model, id) { note in
        let sheet = try note.snapshot().sheets[0]
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [
            .addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: text,
                     style: TextStyle(size: .medium, colour: .ink))])))
        try NoteImageStore.place(picture, atUTF8: 0, in: note)
    }
    try rig.model.open(id: id)
    view.showDocument(MemoryTextDocument(text), title: "In flight", opening: true)
    companion.observe()
    try spinMainLoop("the companion is on", timeout: 10) { companion.engineCount == 1 }
    settle()

    /// Asks, holds the note worker so the pass waits for its picture, does `meanwhile`, lets it go, and returns how many
    /// requests the provider got.
    func ask(meanwhile: () throws -> Void) throws -> Int {
        let before = provider.attempts
        let gate = DispatchSemaphore(value: 0)
        rig.model.worker.async { gate.wait() }
        var released = false
        defer { if !released { gate.signal() } }
        companion.ask(all: true)
        settle(0.3)
        try check(companion.passInFlight && provider.attempts == before, "the pass is waiting for its picture")
        try meanwhile()
        gate.signal(); released = true
        settle(1)
        return provider.attempts - before
    }

    let sent = try ask {}
    try check(sent == 1, "left on, the held pass sends its one request (\(sent))")
    try spinMainLoop("the first pass ends", timeout: 10) { !companion.passInFlight }
    settle()
    let afterOff = try ask {
        // What a phone's merge brings: the stored note now says off, and its read reaches the companion.
        let note = try rig.model.library!.openNote(noteId: id)
        try CompanionStore.saveSettings(CompanionSettings(tell: "", mode: SyncrCore.CompanionMode.off, web: false, activeReader: "staff-engineer", colour: .ink), note: note)
        let off = try note.snapshot()
        try note.closeNote()
        companion.adopt(off)
        try check(companion.engineCount == 0 && !companion.readingAlong, "the merge turned the companion off")
    }
    try check(afterOff == 0, "turned off while the pass waited: the provider got no request (\(afterOff))")
    try check(!companion.passInFlight, "and the pass in flight is gone")
}
