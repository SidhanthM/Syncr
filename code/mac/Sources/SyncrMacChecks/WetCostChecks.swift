import Foundation
import Metal
import SyncrCore
import SyncrMacKit

// improve-v1 S3: what the live-ink drain does again between two screen frames, on a long replayed stroke. A published frame is one
// `frame.version`; its pieces are what `publish` copies (`WetEntry.stroke` joins the frozen pieces and the tail into a new array); a
// piece not in the frame before is one whose two GPU buffers were built for it. The numbers are printed; what is asserted is only
// what has to hold whatever the machine.

private struct WetRun {
    var frames = 0, published = 0, taken = 0, builtPieces = 0, copiedPieces = 0, mostPieces = 0
    /// Per sample frame fed alone: from handing it to the engine to its published frame (queue hop, core, tail mesh, buffers, publish), µs.
    var costs: [(pieces: Int, us: Double)] = []
}

@MainActor private func replayLong(samples: Int, framesPerTake: Int, finishedBefore: Int = 0) throws -> (WetRun, [WetPiece]) {
    let rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    let note = try rig.workspace.newNote()
    try rig.model.open(id: note)
    rig.live.syncTarget(); rig.live.viewChanged(rig.viewport); rig.engine.waitIdle()
    // Strokes already finished on this engine: it remembers the last 256, so a late preview cannot bring one back.
    for _ in 0..<finishedBefore { rig.engine.finishCommit(strokeId: newId(), .saved) }
    rig.engine.waitIdle()
    let plan = try ReplayGenerator.plan(kind: .pen, noteId: note, sheetId: rig.model.drawing!.sheetId!, epoch: rig.engine.epoch,
                                        view: rig.viewport, samples: samples)
    var run = WetRun()
    var version = rig.engine.currentFrame.version, lastTaken = version
    var held = Set<ObjectIdentifier>()
    var pieces: [WetPiece] = []
    for step in previewSteps(plan) {
        guard let frame = step.preview, case .samples = frame.body else { try rig.feed([step]); version = rig.engine.currentFrame.version; continue }
        let start = monotonicNs()
        try rig.driver.feed(step, at: start); rig.engine.waitIdle()
        let end = monotonicNs()
        let current = rig.engine.currentFrame
        run.frames += 1
        run.published += Int(current.version - version); version = current.version
        pieces = current.strokes.first?.pieces ?? []
        run.copiedPieces += pieces.count; run.mostPieces = max(run.mostPieces, pieces.count)
        let now = Set(pieces.map(ObjectIdentifier.init))
        run.builtPieces += now.subtracting(held).count; held = now
        run.costs.append((pieces.count, Double(end - start) / 1000))
        // The display: one take for every `framesPerTake` sample frames, which gets the newest frame only.
        if run.frames % framesPerTake == 0 {
            let got = rig.engine.take().frame.version
            if got != lastTaken { run.taken += 1; lastTaken = got }
        }
    }
    return (run, pieces)
}

/// The median of `us` over the sample frames whose stroke held a number of pieces in `range`.
private func median(_ run: WetRun, _ range: Range<Int>) -> String {
    let v = run.costs.filter { range.contains($0.pieces) }.map(\.us).sorted()
    return v.isEmpty ? "-" : String(format: "%.0f", v[v.count / 2])
}

/// The list of finished strokes keeps the newest 256, each once.
func removedStrokesChecks() throws {
    var removed = RemovedStrokes()
    let ids = (0..<300).map { "s\($0)" }
    removed.add(ids[0..<200]); removed.add(ids[0..<200]); removed.add(ids[200...])
    try check(ids[..<44].allSatisfy { !removed.contains($0) } && ids[44...].allSatisfy { removed.contains($0) }, "removed strokes: the newest 256 are held, one slot each")
    removed.removeAll()
    try check(!removed.contains(ids[299]), "removed strokes: cleared")
}

/// `swift run SyncrMacChecks --wet-cost`: a 60 s stroke at 240 samples a second.
@MainActor func wetCostReport(samples: Int = 14_400) throws {
    try removedStrokesChecks()
    // 4 samples a frame is the replay's batch (60 frames a second): the pen's own pace against a 60 Hz display, one take a frame. The
    // phone sends as often as its link thread wakes, up to one frame a sample (240 a second): four publishes to a 60 Hz take.
    let (run, pieces) = try replayLong(samples: samples, framesPerTake: 4)
    try check(run.frames == (samples + 3) / 4, "wet cost: every sample frame was fed (\(run.frames))")
    try check(run.published == run.frames, "wet cost: a sample frame that arrives alone is published once (\(run.published) of \(run.frames))")
    try check(run.taken == run.frames / 4, "wet cost: the display took the newest frame once per four (\(run.taken))")
    // A frozen window is built once and kept; each publish builds only the tail and the windows that froze since the last.
    try check(run.builtPieces <= run.published + run.mostPieces, "wet cost: only the tail and newly frozen pieces get buffers (\(run.builtPieces) for \(run.published) publishes, \(run.mostPieces) pieces)")
    print("wet cost, one stroke of \(samples) samples in frames of 4, one take per 4 frames:")
    print("  published \(run.published), taken \(run.taken), superseded \(run.published - run.taken); pieces at the end \(run.mostPieces); buffers built for \(run.builtPieces) pieces (\(String(format: "%.2f", Double(run.builtPieces) / Double(run.published))) a publish)")
    print("  pieces copied by publish: mean \(run.copiedPieces / max(1, run.published)), most \(run.mostPieces)")
    let step = max(1, run.mostPieces / 4)
    let buckets = (0..<4).map { i in (i * step)..<(i == 3 ? run.mostPieces + 1 : (i + 1) * step) }
    print("  one frame, handed in to published (debug build, waited on), median µs by pieces held: " + buckets.map { "\($0.lowerBound)-\($0.upperBound - 1): \(median(run, $0))" }.joined(separator: ", "))
    // The two copies a publish makes that grow with what came before, on their own: the stroke's pieces, and the set of removed IDs.
    func each(_ n: Int, _ work: () -> Int) -> Double {
        var sink = 0
        let start = monotonicNs()
        for _ in 0..<n { sink &+= work() }
        let ns = monotonicNs() - start
        precondition(sink != Int.min)
        return Double(ns) / Double(n) / 1000
    }
    let frozen = Array(pieces.dropLast()), tail = pieces.last
    let copy = each(20_000) { (frozen + (tail.map { [$0] } ?? [])).count }
    // What a publish builds on the GPU: two buffers for a tail of the largest size (a whole window).
    let tailMesh = try tessellateStroke(samples: encodeSamples(channels: ReplayGenerator.channels(kind: .pen, origin: (500, 1100), scale: 0.3, samples: 64)),
                                        style: defaultStrokeStyle(brush: Brush(family: .pen, size: .medium, colour: .blue)), transform: InkAffine.identity)
    let device = MTLCreateSystemDefaultDevice()!
    let buffers = each(5_000) { WetPiece(mesh: tailMesh, device: device)?.indexCount ?? 0 }
    print(String(format: "  copying %d piece references (WetEntry.stroke): %.2f µs; a tail's two Metal buffers (%d + %d bytes): %.2f µs", pieces.count, copy,
                 tailMesh.vertices.count, tailMesh.indices.count, buffers))
    // The same stroke on an engine that has finished many strokes before it, a short run each way, alternating.
    var fresh: [Double] = [], used: [Double] = []
    for _ in 0..<3 {
        fresh += try replayLong(samples: 1_600, framesPerTake: 4).0.costs.map(\.us)
        used += try replayLong(samples: 1_600, framesPerTake: 4, finishedBefore: 300).0.costs.map(\.us)
    }
    fresh.sort(); used.sort()
    print(String(format: "  one frame, median µs over %d each: on a fresh engine %.0f, after 300 finished strokes %.0f", fresh.count, fresh[fresh.count / 2], used[used.count / 2]))
    // Frames that are already waiting are drained together: one publish for the lot.
    let rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    let note = try rig.workspace.newNote(); try rig.model.open(id: note)
    rig.live.syncTarget(); rig.live.viewChanged(rig.viewport); rig.engine.waitIdle()
    let burst = previewSteps(try ReplayGenerator.plan(kind: .pen, noteId: note, sheetId: rig.model.drawing!.sheetId!, epoch: rig.engine.epoch, view: rig.viewport, samples: 2_000))
    let before = rig.engine.currentFrame.version
    try rig.feed(burst)
    let publishes = rig.engine.currentFrame.version - before
    print("  \(burst.count) frames handed in with no wait between them: \(publishes) publishes")
    try check(publishes < UInt64(burst.count) / 2 && rig.engine.currentFrame.strokes.count == 1, "wet cost: frames that are waiting are published together (\(publishes) for \(burst.count))")
}
