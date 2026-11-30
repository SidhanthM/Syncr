#if SYNCR_HITCH
import Foundation
import SyncrCore
import SyncrMacKit

/// What the live-ink engine tells the hitch recorder as a stroke goes through it: every samples frame, the publishes, the takes, the
/// stroke's end with what it holds, and the stall the joined test injects.
@MainActor func penPathRecordingChecks() throws {
    let rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    let note = try rig.workspace.newNote()
    try rig.model.open(id: note)
    rig.live.syncTarget(); rig.live.viewChanged(rig.viewport); rig.engine.waitIdle()
    HitchRecorder.shared.clearResults()
    let plan = try ReplayGenerator.plan(kind: .pen, noteId: note, sheetId: rig.model.drawing!.sheetId!, epoch: rig.engine.epoch, view: rig.viewport, samples: 160)
    HitchStall.arm(place: "ingest", ms: 60, after: 0)
    let start = monotonicNs()
    for step in previewSteps(plan) {
        try rig.feed([step])
        _ = rig.engine.take()
    }
    try check(monotonicNs() - start >= 60_000_000, "pen path: the injected stall on the ingest queue happens")
    var found: HitchStroke?
    try spinMainLoop("the stroke is analysed", timeout: 10) {
        found = HitchRecorder.shared.analysed().first { $0.stroke == plan.strokeId }
        return found != nil
    }
    let frames = previewSteps(plan).filter { if case .samples? = $0.preview?.body { return true } else { return false } }.count
    try check(found!.samples == 160 && found!.paths == [frames, 0, 0], "pen path: every samples frame is recorded, with its path (\(found!.samples) samples, \(found!.paths))")
    // A stroke that is dropped is forgotten.
    let cancelled = try ReplayGenerator.plan(kind: .cancelled, noteId: note, sheetId: rig.model.drawing!.sheetId!, epoch: rig.engine.epoch, view: rig.viewport)
    try rig.feed(cancelled.steps)
    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    try check(!HitchRecorder.shared.analysed().contains { $0.stroke == cancelled.strokeId }, "pen path: a cancelled stroke is not analysed")
    HitchRecorder.shared.clearResults()
}
#endif
