import AppKit
import SyncrCore
import SyncrMacKit
import SyncrCheckKit

/// Structure and latency C3: with the shown note's companion off there is no engine and no half-second timer, and a pen stroke reads
/// no snapshot; turning it on makes both, and off again drops them.
@MainActor func companionOffChecks() throws {
    let rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    let view = NoteDetailView(model: rig.model)
    let notebook = NotebookController(model: rig.model, workspace: rig.workspace)
    let companion = CompanionController(model: rig.model, workspace: rig.workspace, notebook: notebook, detail: view)
    var changes = 0
    rig.model.onChange = { [unowned companion] in changes += 1; companion.observe() }
    func settle(_ seconds: Double = 0.4) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
    }
    try check(!companion.readingAlong && companion.engineCount == 0, "no note shown: no timer and no engine")
    let id = try rig.workspace.newNote()
    _ = try editAndWait(rig.model, id) { try CompanionStore.saveSettings(CompanionSettings(tell: "", mode: .off, web: false, activeReader: "staff-engineer", colour: .ink), note: $0) }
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

    // A note as it is made (When you ask) has what it always had.
    let other = try rig.workspace.newNote()
    try rig.model.open(id: other)
    companion.observe()
    try spinMainLoop("the new note's companion", timeout: 10) { companion.engineCount == 1 }
    try check(companion.readingAlong, "a new note has its engine and timer")
    rig.model.onChange = nil
}
