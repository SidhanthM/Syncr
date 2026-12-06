import Foundation
import Metal
import SyncrCore
import SyncrMacKit
import SyncrCheckKit

// Live-ink checks. Everything runs against disposable libraries in temp folders, through the same
// engine, coordinator, renderer and core calls as the app, with the in-process replay as the source.
// The main-thread callbacks (commit swap, status) are driven by spinning the main run loop.

private let identity = Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)

@MainActor private func pump(_ what: String, timeout: Double = 10, until condition: () -> Bool) throws {
    try spinMainLoop(what, timeout: timeout, until: condition)
}

/// A writable note open in the rig's workspace.
@MainActor private final class LiveRig: InkRig {
    private(set) var noteId = ""
    var sheetId: String { model.drawing?.sheetId ?? "" }
    /// The Mac's answers to pad strokes, once `watchAnswers` was called.
    var answers: [(id: String, answer: StrokeAnswer)] = []

    init(debug: Bool = false) throws {
        try super.init(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: debug)
        noteId = try workspace.newNote()
        try model.open(id: noteId)
        live.syncTarget(); live.viewChanged(viewport)
        live.engine.waitIdle()
    }

    func plan(_ kind: ReplayKind, noteId: String? = nil, sheetId: String? = nil, samples: Int? = nil,
              custom: (brush: Brush, channels: SampleChannels)? = nil) throws -> ReplayPlan {
        try ReplayGenerator.plan(kind: kind, noteId: noteId ?? self.noteId, sheetId: sheetId ?? self.sheetId,
                                 epoch: engine.epoch, view: viewport, samples: samples, custom: custom)
    }

    var strokesOnDisk: Int { get throws { try model.open(id: noteId); return model.drawing?.strokes.count ?? -1 } }

    func watchAnswers() { live.onStrokeResolved = { [unowned self] in answers.append(($0, $1)) } }
    /// The newest answer for a stroke, waiting for the first one.
    func answer(_ id: String, _ what: String) throws -> StrokeAnswer {
        try pump(what) { answers.contains { $0.id == id } }
        return answers.last { $0.id == id }!.answer
    }
    func commit(_ note: String, _ sheet: String, space: CoordinateSpace = .canvas, _ channels: SampleChannels) throws -> StrokeCommit {
        StrokeCommit(noteId: note, sheetId: sheet, strokeId: newId(), brush: Brush(family: .pen, size: .medium, colour: .blue), space: space,
                     samples: try encodeSamples(channels: channels))
    }
    /// A commit's frames straight into the engine, processed.
    func send(_ c: StrokeCommit) throws {
        for frame in try encodeStrokeCommit(commit: c) { engine.receive(frame, at: monotonicNs()) }
        engine.waitIdle()
    }
    func snapshot(_ id: String) throws -> NoteSnapshot {
        let note = try model.library!.openNote(noteId: id)
        defer { try? note.closeNote() }
        return try note.snapshot()
    }
}

/// A straight run of `n` samples from (x, y).
private func line(_ n: Int = 30, x: Float, y: Float) -> SampleChannels {
    SampleChannels(x: (0..<n).map { x + Float($0) * 3 }, y: (0..<n).map { y + Float($0) }, pressure: [Float](repeating: 0.5, count: n),
                   elapsedMs: (0..<n).map { UInt32($0 * 4) }, tilt: nil, orientation: nil)
}

private func pixel(_ bytes: [UInt8], _ x: Int, _ y: Int) -> [UInt8] {
    let i = (y * rigWidth + x) * 4
    return Array(bytes[i..<i + 4])
}

private func commitStep(_ plan: ReplayPlan) -> ReplayStep { plan.steps.last! }

@MainActor private func liveInkEndToEnd() throws {
    let (folder, id, dir) = try liveInkEndToEndBody()   // the rig is gone: its library handle is closed
    defer { try? FileManager.default.removeItem(at: dir) }
    let reopened = LibraryModel(folder: folder)
    try reopened.open(id: id)
    try check(reopened.drawing?.strokes.count == 1, "a fresh library on the same folder reads one stroke")
}

@MainActor private func liveInkEndToEndBody() throws -> (URL, String, URL) {
    let rig = try LiveRig(debug: true)
    try check(rig.workspace.availableCommands().contains(.replayTestStroke), "debug flag lists replay commands")
    try check(AppCommand.matching("replay", available: rig.workspace.availableCommands()).count == 4, "four replay commands")
    try check(rig.sheetId != "", "sheet known")
    try check(inkPixels(try rig.render()) == 0, "empty note renders paper only")

    // Partial stroke is visible mid-replay, before any commit; the drawing is untouched.
    let plan = try rig.plan(.pen)
    let previews = previewSteps(plan)
    let half = previews.prefix(previews.count / 2)
    try rig.feed(half)
    try check(rig.engine.currentFrame.strokes.count == 1, "one wet stroke mid-replay")
    try check(rig.model.drawing?.strokes.isEmpty == true, "nothing committed mid-replay")
    let partial = inkPixels(try rig.render())
    try check(partial > 500, "partial stroke has ink offscreen (\(partial))")
    // The same frame, taken for display, records software-side latency per merged frame.
    let taken = rig.engine.take()
    try check(!taken.times.isEmpty, "take returns the receive times of the frames it merges")
    try rig.renderer.render(rig.model.drawing, wet: taken.frame, viewport: rig.viewport, dark: false, target: rig.texture,
                            stage: rig.engine.stageSink(taken.times))
    let summary = rig.engine.latency.summary()
    try check(summary.count == taken.times.count && summary.p50 >= 0 && summary.max >= summary.p50, "latency recorded per frame")
    // More samples extend the ink.
    try rig.feed(previews.dropFirst(previews.count / 2))
    let full = inkPixels(try rig.render())
    try check(full > partial, "full preview has more ink than the partial one")

    // Commit: observe the main thread between run-loop turns. At no turn may the stroke be in neither
    // the drawing nor the wet layer, or in both.
    var both = 0, neither = 0, sawBoth = false
    try rig.feed([commitStep(plan)])
    try pump("commit saved") {
        let inDrawing = !(rig.model.drawing?.strokes.isEmpty ?? true), inWet = !rig.engine.currentFrame.strokes.isEmpty
        if inDrawing && inWet { both += 1 }
        if !inDrawing && !inWet { neither += 1 }
        sawBoth = sawBoth || inWet
        return rig.engine.stats.commitsSaved == 1
    }
    try check(both == 0 && neither == 0, "swap has no frame with both or neither (both \(both), neither \(neither))")
    try check(rig.model.drawing?.strokes.count == 1 && rig.engine.currentFrame.strokes.isEmpty, "exactly one committed stroke, no wet ink")
    let committed = try rig.render()
    try check(inkPixels(committed) > 0, "committed stroke draws")
    try check(rig.engine.stats.commitsReassembled == 1, "one commit reassembled")
    // Late preview frames of a committed stroke cannot resurrect it.
    try rig.feed(previews.suffix(3))
    try check(rig.engine.currentFrame.strokes.isEmpty, "late preview does not resurrect a committed stroke")

    // Reopen from disk: one stroke, pixel-equal.
    try check(try rig.strokesOnDisk == 1, "one stroke on disk")
    try check(try rig.render() == committed, "committed stroke is pixel-equal after reopen")
    // Retransmitted commit is counted, not written twice.
    try rig.feed([commitStep(plan)])
    try pump("duplicate counted") { rig.engine.stats.duplicateCommits == 1 }
    try check(try rig.strokesOnDisk == 1, "duplicate commit wrote nothing")

    rig.cleanup = false
    return (rig.model.folder, rig.noteId, rig.dir)
}

@MainActor private func liveInkCancelExpiryReset() throws {
    let rig = try LiveRig()
    // Cancel leaves nothing, in the view or on disk.
    let cancelled = try rig.plan(.cancelled)
    try rig.feed(cancelled.steps.dropLast())
    try check(rig.engine.currentFrame.strokes.count == 1 && inkPixels(try rig.render()) > 0, "stroke visible before cancel")
    try rig.feed([cancelled.steps.last!])
    try check(rig.engine.currentFrame.strokes.isEmpty && inkPixels(try rig.render()) == 0, "cancel clears the wet layer")
    try check(rig.engine.stats.droppedCancelled == 1, "cancel counted")
    try check(try rig.strokesOnDisk == 0, "cancelled stroke saved nothing")

    // Expiry: a live stroke with no frame for more than 5 s goes away.
    let pen = try rig.plan(.pen)
    try rig.feed(previewSteps(pen).prefix(14))
    try check(rig.engine.currentFrame.strokes.count == 1, "live stroke present")
    rig.engine.tick(atNs: monotonicNs() + 4_000_000_000); rig.engine.waitIdle()
    try check(rig.engine.currentFrame.strokes.count == 1, "not expired after 4 s")
    rig.engine.tick(atNs: monotonicNs() + 6_000_000_000); rig.engine.waitIdle()
    try check(rig.engine.currentFrame.strokes.isEmpty && rig.engine.stats.droppedExpired == 1, "idle expiry clears the wet layer")
    try check(inkPixels(try rig.render()) == 0, "expired ink is gone from the pixels")

    // An ended preview is held until commit or 10 s.
    let ended = try rig.plan(.pen)
    try rig.feed(previewSteps(ended))
    rig.engine.tick(atNs: monotonicNs() + 6_000_000_000); rig.engine.waitIdle()
    try check(rig.engine.currentFrame.strokes.count == 1, "ended preview held for 6 s")
    rig.engine.tick(atNs: monotonicNs() + 11_000_000_000); rig.engine.waitIdle()
    try check(rig.engine.currentFrame.strokes.isEmpty, "ended preview expires after 10 s")

    // Reset (simulated disconnect) clears wet ink and hover, adopts a new epoch and ignores the old one.
    let before = rig.engine.epoch
    let third = try rig.plan(.pen)
    try rig.feed(third.steps.prefix(12))
    try check(!rig.engine.currentFrame.isEmpty, "live content before reset")
    rig.engine.reset(); rig.engine.waitIdle()
    try check(rig.engine.currentFrame.isEmpty && rig.engine.epoch == before + 1 && rig.engine.stats.resets == 1, "reset clears everything")
    try rig.feed(third.steps.suffix(from: 12).prefix(6))
    try check(rig.engine.currentFrame.strokes.isEmpty, "frames from the old epoch are ignored")
    let next = try rig.plan(.pen)
    try rig.feed(previewSteps(next).prefix(10))
    try check(rig.engine.currentFrame.strokes.count == 1, "the new epoch draws")
    // A connection that ended must not reset what a newer one is drawing (the phone reconnects at once: the old close arrives late).
    let live = rig.engine.epoch
    rig.engine.reset(onlyIfEpoch: live &- 1); rig.engine.waitIdle()
    try check(rig.engine.epoch == live && rig.engine.currentFrame.strokes.count == 1, "a reset for an older epoch changes nothing")
    rig.engine.reset(onlyIfEpoch: live); rig.engine.waitIdle()
    try check(rig.engine.epoch == live &+ 1 && rig.engine.currentFrame.strokes.isEmpty, "a reset for the current epoch clears and moves on")
}

@MainActor private func liveInkRefusals() throws {
    let rig = try LiveRig()
    // No preview: a commit alone saves.
    let solo = try rig.plan(.pen)
    try rig.feed([commitStep(solo)])
    try pump("solo commit saved") { rig.engine.stats.commitsSaved == 1 }
    try check(rig.model.drawing?.strokes.count == 1 && inkPixels(try rig.render()) > 0, "commit with no preview saves and draws")
    try check(try rig.strokesOnDisk == 1, "commit with no preview is on disk")

    // A different note: dropped and counted, the note unchanged, the UI says why.
    let other = try rig.plan(.pen, noteId: newId())
    try rig.feed(other.steps)
    try pump("wrong-note commit refused") { rig.engine.stats.commitsRefused == 1 }
    try check(rig.engine.stats.refusedWrongNote > 0 && rig.engine.currentFrame.isEmpty, "wrong note counted, nothing drawn")
    try check(try rig.strokesOnDisk == 1, "wrong note left the note unchanged")
    try check(rig.live.statusText()?.contains("different note") == true, "status explains a wrong note")

    // A write that fails: unknown sheet. Note unchanged, no ghost ink, error surfaced.
    let broken = try rig.plan(.pen, sheetId: newId())
    try rig.feed(broken.steps)
    try pump("failed write reported") { rig.engine.stats.commitsFailed == 1 }
    try check(rig.engine.currentFrame.strokes.isEmpty, "a failed write leaves no ghost ink")
    try check(try rig.strokesOnDisk == 1, "a failed write left the note unchanged")
    try check(rig.live.statusText()?.contains("could not save") == true, "status surfaces the write error")
    // The failure is not sticky for the next good stroke.
    let good = try rig.plan(.pen)
    try rig.feed(good.steps)
    try pump("good stroke after failure") { rig.engine.stats.commitsSaved == 2 }
    try check(rig.live.statusText()?.contains("could not save") != true, "error clears after a successful save")

    // A read-only imported copy as the active note.
    let phone = try openLibrary(rootPath: rig.dir.appendingPathComponent("phone").path)
    let importedId = newId()
    _ = try phone.createNote(request: CreateNoteRequest(operationId: newId(), noteId: importedId, firstSheetId: newId(), title: "Phone", notebook: nil, kind: .note))
    let source = try phone.openNote(noteId: importedId)
    let file = rig.dir.appendingPathComponent("export.snote")
    _ = try source.exportCopy(destinationPath: file.path)
    try source.closeNote()
    try rig.model.importCopy(from: file)
    rig.workspace.libraryChanged()
    rig.workspace.open(importedId)
    try rig.model.open(id: importedId)
    rig.live.syncTarget(); rig.engine.waitIdle()
    try check(rig.workspace.activeIsWritable, "an imported copy is writable on the Mac (link v1)")
    // A target the app marks non-writable stops live ink being drawn; the commit is judged against the library, which says the copy is writable.
    rig.engine.setTarget(noteId: importedId, writable: false, mirror: false)
    let sheet = rig.sheetId
    let ro = try rig.plan(.pen, noteId: importedId, sheetId: sheet)
    try rig.feed(ro.steps)
    try pump("commit judged by the library") { rig.engine.stats.commitsSaved == 3 }
    try check(rig.engine.stats.refusedReadOnly > 0 && rig.engine.currentFrame.isEmpty, "read-only target: counted, no live ink drawn")
    try check(rig.live.statusText()?.contains("read-only") == true, "status explains a read-only target")
    try rig.model.open(id: importedId)
    try check(rig.model.drawing?.strokes.count == 1, "the library's verdict decides: the stroke is in the note")

    // No note open at all.
    rig.workspace.closeNote()
    rig.live.syncTarget(); rig.engine.waitIdle()
    let fresh = try rig.plan(.pen, noteId: importedId, sheetId: sheet)
    try rig.feed(previewSteps(fresh).prefix(10))
    try check(rig.engine.stats.refusedNoNote > 0 && rig.engine.currentFrame.isEmpty, "no open note: dropped and counted")
    try check(rig.live.statusText()?.contains("no note is open") == true, "status explains no open note")
}

@MainActor private func liveInkSwitchingNotes() throws {
    let rig = try LiveRig()
    let first = rig.noteId
    let pen = try rig.plan(.pen)
    try rig.feed(previewSteps(pen).prefix(14))
    try check(rig.engine.currentFrame.strokes.count == 1, "stroke live in the first note")
    let second = try rig.workspace.newNote()
    try rig.model.open(id: second); rig.live.syncTarget(); rig.engine.waitIdle()
    try check(rig.engine.currentFrame.strokes.isEmpty, "switching notes drops wet ink")
    try rig.feed(previewSteps(pen).suffix(4))
    try check(rig.engine.currentFrame.strokes.isEmpty, "samples for the first note are not drawn into the second")
    // The commit is for the first note: it is written there although the second is shown (deepen-link S.3.1).
    try rig.feed([commitStep(pen)])
    try pump("commit for first note saved") { rig.engine.stats.commitsSaved == 1 }
    try rig.model.open(id: second)
    try check(rig.model.drawing?.strokes.isEmpty == true, "second note unchanged")
    try rig.model.open(id: first)
    try check(rig.model.drawing?.strokes.count == 1, "the stroke landed in the first note")
}

/// Deepen-link S.3: a pad stroke is judged against the library, written into its own note whichever tab is open, and answered once.
@MainActor private func liveInkDelivery() throws {
    let rig = try LiveRig()
    rig.watchAnswers()
    func count(_ id: String) -> Int { rig.answers.filter { $0.id == id }.count }

    // A commit for a note in another tab is saved there and answered; the shown note is untouched; sent again it is confirmed, not doubled.
    let first = rig.noteId, firstSheet = rig.sheetId
    let second = try rig.workspace.newNote()
    try rig.model.open(id: second); rig.live.syncTarget(); rig.engine.waitIdle()
    let other = try rig.commit(first, firstSheet, line(30, x: 400, y: 600))
    try rig.send(other)
    try check(try rig.answer(other.strokeId, "stroke for another tab") == .saved, "a stroke for a note in another tab is saved and confirmed")
    try check(rig.model.shownNote == second && rig.model.drawing?.strokes.isEmpty == true, "the shown note is untouched")
    try check(try rig.snapshot(first).strokes.filter { $0.id == other.strokeId }.count == 1, "the stroke is in its own note")
    try rig.send(other)
    try pump("the second answer") { count(other.strokeId) == 2 }
    try check(rig.answers.allSatisfy { $0.answer == .saved } && (try rig.snapshot(first)).strokes.count == 1, "sent again, it is confirmed and still there once")

    // A trashed note and one that never was: gone. Nothing is written, the stroke is answered.
    let doomed = try rig.model.createNote(title: "Doomed", notebook: nil)
    let doomedSheet = try rig.snapshot(doomed).sheets[0].id
    try rig.model.deleteNote(id: doomed); try rig.model.refresh()
    let trashed = try rig.commit(doomed, doomedSheet, line(10, x: 100, y: 100))
    try rig.send(trashed)
    try check(try rig.answer(trashed.strokeId, "stroke for a trashed note") == .refused("gone"), "a stroke for a trashed note is answered gone")
    let unknown = try rig.commit(newId(), newId(), line(10, x: 100, y: 100))
    try rig.send(unknown)
    try check(try rig.answer(unknown.strokeId, "stroke for an unknown note") == .refused("gone"), "a stroke for a note that is not here is answered gone")

    // A failed write answers "later" and forgets the shortcut: the same stroke sent again once the cause is gone is saved.
    let future = newId()
    let later = try rig.commit(first, future, line(12, x: 300, y: 300))
    try rig.send(later)
    try check(try rig.answer(later.strokeId, "write for a sheet that is not there yet") == .later, "a failed write answers later")
    try check(rig.engine.stats.commitsFailed == 1, "and is counted as failed")
    let head = try rig.snapshot(first)
    let creation = head.sheets[0].creationOperationId
    let writer = try rig.model.library!.openNote(noteId: first)
    _ = try writer.submit(command: Command(operationId: newId(), dependencies: [creation], body: .marks(mutations: [
        .addPage(sheetId: future, after: head.sheets[0].id, width: 1600, height: 2263)])))
    try writer.closeNote()
    try rig.send(later)
    try pump("the resend is answered") { count(later.strokeId) == 2 }
    try check(rig.answers.last { $0.id == later.strokeId }?.answer == .saved, "the resend is saved, not swallowed as a duplicate")
    try check(try rig.snapshot(first).strokes.filter { $0.id == later.strokeId }.count == 1, "it is in the note once")

    // A refused transfer is answered "later", not dropped: a second stroke's first chunk while another transfer is open.
    let big = try rig.commit(first, firstSheet, line(25_000, x: 100, y: 100))
    let small = try rig.commit(first, firstSheet, line(5, x: 900, y: 900))
    let bigFrames = try encodeStrokeCommit(commit: big)
    try check(bigFrames.count > 1, "the big stroke takes more than one chunk")
    let probe = InkIn(epoch: 1)
    _ = probe.acceptStream(frame: bigFrames[0], nowMs: 0)
    try check(probe.acceptStream(frame: try encodeStrokeCommit(commit: small)[0], nowMs: 0) == [.commitRefused(strokeId: small.strokeId)],
              "a refused chunk names its stroke, read from its header")
    rig.engine.receive(bigFrames[0], at: monotonicNs())
    try rig.send(small)
    try check(try rig.answer(small.strokeId, "stroke refused while a transfer is open") == .later, "a stroke whose transfer is refused is answered later")
    for f in bigFrames.dropFirst() { rig.engine.receive(f, at: monotonicNs()) }
    rig.engine.waitIdle()
    try check(try rig.answer(big.strokeId, "the open transfer finishes") == .saved, "the open transfer still completes")
    try rig.send(small)
    try pump("the small stroke's resend") { count(small.strokeId) == 2 }
    try check(rig.answers.last { $0.id == small.strokeId }?.answer == .saved, "and the refused stroke is saved when sent again")
}

/// C1 (improve-v1 slice 1): a stroke the note holds is answered saved and ends up drawn, whatever fails after it was stored.
@MainActor private func liveInkSavedButNotDrawn() throws {
    typealias Fail = PrepareStroke
    let failures: [(String, Fail)] = [
        ("samples unreadable (retryable)", { _, _, _, _ in throw CoreError.StorageIo(detail: "injected", retryable: true) }),
        ("samples not found", { _, _, _, _ in throw CoreError.NotFound(detail: "injected", retryable: false) }),
        ("mesh refused", { _, _, _, _ in throw CoreError.InvalidInput(detail: "injected", retryable: false) }),
        ("mesh over its budget", { _, _, _, _ in throw CoreError.ResourceLimit(detail: "injected", retryable: false) }),
        ("renderer version differs", { _, _, _, _ in throw ViewerError.invalidSource }),
    ]
    for (what, fail) in failures {
        let rig = try LiveRig()
        rig.watchAnswers()
        rig.model.prepareStroke = fail
        let plan = try rig.plan(.pen)
        let id = commitStep(plan).commit!.strokeId
        try rig.feed(previewSteps(plan))
        try check(rig.engine.currentFrame.strokes.count == 1, "\(what): the stroke is live before its commit")
        try rig.feed([commitStep(plan)])
        let first = try rig.answer(id, what)
        try check(first == .saved, "\(what): a stroke the note holds is answered saved (it was answered \(first))")
        rig.model.worker.sync {}
        try check(try rig.snapshot(rig.noteId).strokes.filter { $0.id == id }.count == 1, "\(what): it is in the note once")
        var neither = 0
        try pump("\(what): it is drawn", timeout: 5) {
            let inDrawing = rig.model.drawing?.strokes.contains { $0.markId == id } == true
            if !inDrawing && rig.engine.currentFrame.strokes.isEmpty { neither += 1 }
            return inDrawing && rig.engine.currentFrame.strokes.isEmpty
        }
        try check(neither == 0, "\(what): no turn had the stroke in neither the drawing nor the wet layer (\(neither))")
        try check(rig.answers.filter { $0.id == id }.allSatisfy { $0.answer == .saved }, "\(what): never answered anything but saved")
    }
}

/// C1: a stroke stored while a reload that predates it is in flight, and one saved earlier whose commit comes again, are drawn once.
@MainActor private func liveInkInstallAfterReload() throws {
    // The reload's snapshot predates the write; its swap runs before the write's completion and bumps `generation`.
    let rig = try LiveRig()
    rig.watchAnswers()
    let gate = DispatchSemaphore(value: 0)
    rig.model.worker.async { gate.wait() }
    rig.model.reloadInPlace(id: rig.noteId)
    let c = try rig.commit(rig.noteId, rig.sheetId, line(30, x: 300, y: 300))
    try rig.send(c)
    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))   // the commit reaches the coordinator and queues behind the reload
    gate.signal()
    try check(try rig.answer(c.strokeId, "write behind a reload") == .saved, "a write queued behind a reload is answered saved")
    rig.model.worker.sync {}
    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.3))
    try check(rig.model.drawing?.strokes.filter { $0.markId == c.strokeId }.count == 1, "a reload that predates the write does not leave the stroke undrawn, or draw it twice")

    // Already in the note, not in the drawing: the answer is saved and the stroke appears, the preview leaving with it.
    let rig2 = try LiveRig()
    rig2.watchAnswers()
    let plan = try rig2.plan(.pen)
    let stored = commitStep(plan).commit!
    let writer = try rig2.model.library!.openNote(noteId: rig2.noteId)
    let sheet = try writer.snapshot().sheets[0]
    _ = try writer.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId],
        body: .marks(mutations: [.addStroke(markId: stored.strokeId, sheetId: sheet.id, samples: stored.samples, brush: stored.brush)])))
    try writer.closeNote()
    try rig2.feed(previewSteps(plan))
    try rig2.feed([commitStep(plan)])
    try check(try rig2.answer(stored.strokeId, "already in the note") == .saved, "a stroke already in the note is answered saved")
    try pump("already-saved stroke drawn", timeout: 5) {
        rig2.model.drawing?.strokes.contains { $0.markId == stored.strokeId } == true && rig2.engine.currentFrame.strokes.isEmpty
    }

    // Resends of strokes the drawing already holds start no reload (a reload bumps `generation`).
    let rig3 = try LiveRig()
    rig3.watchAnswers()
    var commits: [StrokeCommit] = []
    for i in 0..<50 {
        let c = try rig3.commit(rig3.noteId, rig3.sheetId, line(8, x: 100 + Float(i) * 20, y: 100))
        try rig3.send(c); _ = try rig3.answer(c.strokeId, "stroke \(i)"); commits.append(c)
    }
    try check(rig3.model.drawing?.strokes.count == 50, "fifty strokes are drawn")
    let before = rig3.model.generation
    for c in commits {
        rig3.engine.finishCommit(strokeId: c.strokeId, .refused)   // forget it was seen, as a restart would, so the write sees it again
        rig3.engine.waitIdle()
        try rig3.send(c)
    }
    try pump("fifty resends answered", timeout: 20) { rig3.answers.count >= 100 }
    rig3.model.worker.sync {}
    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
    try check(rig3.model.generation == before, "fifty resends of strokes that are drawn start no reload")
    try check(rig3.model.drawing?.strokes.count == 50, "and none is drawn twice")
}

/// A stroke in a paged note lands on the same page whether the note is shown or not (S.3.1); a view-relative resend is placed by the
/// phone's echoed placement when the Mac has forgotten the view, and is refused as unplaceable when nothing places it (S.3.2).
@MainActor private func liveInkPlacement() throws {
    let rig = try LiveRig()
    rig.watchAnswers()

    // A note with two pages. The pen came down on the second; the phone only knows the first sheet.
    let paged = try rig.model.createNote(title: "Paged", notebook: nil)
    var edited = false
    rig.model.editNote(id: paged, work: { note in
        guard let page = try note.snapshot().pages.first(where: { !$0.tombstone }) else { throw ViewerError.unknownSheet }
        try PageActions.resize(note, sheet: page.sheetId, width: 1600, height: 2263)
        try PageActions.add(note, after: page.sheetId, size: (1600, 2263))
    }, completion: { _ in edited = true })
    try pump("pages added") { edited }
    let snap = try rig.snapshot(paged)
    let geometry = NoteGeometry(snapshot: snap, view: rig.model.pageView(for: paged))
    try check(geometry.pages.count == 2, "the note has two pages")
    let page2 = geometry.pages[1]
    let channels = line(x: Float(page2.rect.minX) + 200, y: Float(page2.rect.minY) + 300)

    // Shown.
    try rig.model.open(id: paged); rig.live.syncTarget(); rig.engine.waitIdle()
    let shown = try rig.commit(paged, geometry.pages[0].sheetId, channels)
    try rig.send(shown)
    try check(try rig.answer(shown.strokeId, "stroke in the shown paged note") == .saved, "the stroke is saved in the shown note")
    // Not shown: another note is open.
    let elsewhere = try rig.workspace.newNote()
    try rig.model.open(id: elsewhere); rig.live.syncTarget(); rig.engine.waitIdle()
    let hidden = try rig.commit(paged, geometry.pages[0].sheetId, channels)
    try rig.send(hidden)
    try check(try rig.answer(hidden.strokeId, "stroke in a paged note that is not shown") == .saved, "the stroke is saved in a note that is not shown")
    let after = try rig.snapshot(paged)
    let a = after.strokes.first { $0.id == shown.strokeId }, b = after.strokes.first { $0.id == hidden.strokeId }
    try check(a?.sheetId == page2.sheetId && b?.sheetId == page2.sheetId, "both land on the page the pen came down on, shown or not")
    let note = try rig.model.library!.openNote(noteId: paged)
    defer { try? note.closeNote() }
    let ax = try decodeSamples(blob: note.getSamples(markId: shown.strokeId)), bx = try decodeSamples(blob: note.getSamples(markId: hidden.strokeId))
    try check(ax.x == bx.x && ax.y == bx.y, "with the same page-relative samples")
    try note.closeNote()

    // A note written before pages, with ink far down it and a page added after: the old page's height comes from its ink, and
    // decides where the second page sits, shown or not.
    let old = try rig.workspace.newNote()
    try rig.model.open(id: old); rig.live.syncTarget(); rig.engine.waitIdle()
    let deep = try rig.commit(old, rig.sheetId, line(x: 600, y: 4200))
    try rig.send(deep)
    try check(try rig.answer(deep.strokeId, "ink far down the old page") == .saved, "the old page's ink is saved")
    var grown = false
    rig.model.editNote(id: old, work: { note in
        guard let page = try note.snapshot().pages.first(where: { !$0.tombstone }) else { throw ViewerError.unknownSheet }
        try PageActions.add(note, after: page.sheetId, size: (1600, 2263))
    }, completion: { _ in grown = true })
    try pump("page added to the old note") { grown }
    let grownSnapshot = try rig.snapshot(old)
    let grownGeometry = NoteGeometry(snapshot: grownSnapshot, view: rig.model.pageView(for: old))
    try check(grownSnapshot.pages.first?.autoHeight == true && grownGeometry.pages.count == 2 && grownGeometry.pages[0].rect.height > 4200,
              "an old page grown to its ink, and a page after it (\(grownGeometry.pages.map(\.rect)))")
    let second = grownGeometry.pages[1]
    let below = line(x: Float(second.rect.minX) + 200, y: Float(second.rect.minY) + 300)
    try rig.model.open(id: old); rig.live.syncTarget(); rig.engine.waitIdle()
    let oldShown = try rig.commit(old, grownGeometry.pages[0].sheetId, below)
    try rig.send(oldShown)
    try check(try rig.answer(oldShown.strokeId, "stroke on page 2 of the old note, shown") == .saved, "saved shown")
    try rig.model.open(id: elsewhere); rig.live.syncTarget(); rig.engine.waitIdle()
    let oldHidden = try rig.commit(old, grownGeometry.pages[0].sheetId, below)
    try rig.send(oldHidden)
    try check(try rig.answer(oldHidden.strokeId, "stroke on page 2 of the old note, not shown") == .saved, "saved not shown")
    let placedOld = try rig.snapshot(old).strokes
    try check(placedOld.first { $0.id == oldShown.strokeId }?.sheetId == second.sheetId && placedOld.first { $0.id == oldHidden.strokeId }?.sheetId == second.sheetId,
              "both land on the second page of the old note")
    do {
        let handle = try rig.model.library!.openNote(noteId: old)
        defer { try? handle.closeNote() }
        let sx = try decodeSamples(blob: handle.getSamples(markId: oldShown.strokeId)), hx = try decodeSamples(blob: handle.getSamples(markId: oldHidden.strokeId))
        try check(sx.x == hx.x && sx.y == hx.y, "with the same page-relative samples")
    }

    // View-relative: the echoed placement places a resend after the Mac forgot every view.
    try rig.model.open(id: rig.noteId); rig.live.syncTarget(); rig.engine.waitIdle()
    let sheet = rig.sheetId
    rig.viewport = Viewport(left: 200, top: 100, zoom: 1)
    let relative = try rig.commit(rig.noteId, sheet, space: .viewRelative, line(x: 700, y: 1100))
    rig.engine.clearRecordedViews()
    rig.engine.expectResend(strokeId: relative.strokeId, rev: 7, vp: [1000, 500, 2, 0])
    try rig.send(relative)
    try check(try rig.answer(relative.strokeId, "placed by the echo") == .saved, "a view-relative resend with an echoed placement is saved")
    let placed = try rig.snapshot(rig.noteId).strokes.first { $0.id == relative.strokeId }
    try check(placed != nil, "it is in the note")
    try rig.model.open(id: rig.noteId)
    let mesh = rig.model.drawing!.strokes.first { $0.markId == relative.strokeId }!.mesh
    try check(abs(mesh.minX - (1000 + 700 / 2)) < 80, "placed by the echoed view, not the current one (\(mesh.minX))")
    // Nothing places the next one.
    let lost = try rig.commit(rig.noteId, sheet, space: .viewRelative, line(x: 700, y: 1100))
    rig.engine.clearRecordedViews()
    rig.engine.expectResend(strokeId: lost.strokeId, rev: 8, vp: nil)
    try rig.send(lost)
    try check(try rig.answer(lost.strokeId, "unplaceable") == .refused("unplaceable"), "with no view to place it by, a view-relative resend is refused as unplaceable")
}

@MainActor private func liveInkMalformed() throws {
    let rig = try LiveRig()
    let plan = try rig.plan(.pen)
    let frames: [Data] = plan.steps.flatMap { step -> [Data] in
        (step.preview.flatMap { try? encodePreviewFrame(frame: $0) }.map { [$0] } ?? []) + ((step.commit.flatMap { try? encodeStrokeCommit(commit: $0) }) ?? [])
    }
    var hostile: [Data] = [Data(), Data([0x50]), Data([0x43]), Data([0xff, 1, 2, 3]), Data(repeating: 0x50, count: 200_000),
                           Data(repeating: 0, count: 68), Data(frames[10].dropLast(5)), frames[10] + [0]]
    var wrongVersion = frames[10]; wrongVersion[1] = 9; hostile.append(wrongVersion)
    var rng = SystemRandomNumberGenerator()
    for _ in 0..<400 {
        // Mutate preview frames anywhere, and commit chunks only in their payload: the CRC covers
        // that, while a rewritten header can legitimately be a different, valid commit.
        var f = frames[Int.random(in: 0..<frames.count, using: &rng)]
        let low = f[0] == 0x43 ? 36 : 0
        for _ in 0..<Int.random(in: 1...4, using: &rng) { f[Int.random(in: low..<f.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng) }
        hostile.append(f)
    }
    for bytes in hostile { rig.engine.receive(bytes, at: monotonicNs()) }
    rig.engine.waitIdle()
    try check(rig.engine.stats.malformed >= 8, "malformed frames counted (\(rig.engine.stats.malformed))")
    try check(rig.engine.stats.framesReceived == hostile.count, "every frame counted")
    try check(try rig.strokesOnDisk == 0, "hostile input wrote nothing")
    // The engine still works afterwards (after a reset, whatever the fuzz left behind is gone).
    rig.engine.reset(); rig.engine.waitIdle()
    let clean = try rig.plan(.pen)
    try rig.feed(clean.steps)
    try pump("clean stroke after fuzz") { rig.engine.stats.commitsSaved >= 1 }
    try check(try rig.strokesOnDisk == 1, "clean stroke saves after hostile input")
}

/// A bare page's margins are paper: view-relative ink left of x = 0 is drawn live, stored where it was written and read back so.
@MainActor private func liveInkMargins() throws {
    let rig = try LiveRig()
    let geometry = rig.model.drawing!.geometry
    try check(geometry.isBarePage, "a new note is one bare page")
    rig.live.sheetsChanged(first: rig.model.drawing!.sheetId, geometry: geometry)
    rig.viewport = Viewport(left: -1500, top: 0, zoom: 1)
    let plan = try rig.plan(.viewRelative)
    try rig.feed(previewSteps(plan))
    let wet = rig.engine.currentFrame.strokes.first?.pieces.map(\.minX).min() ?? .nan
    try check(abs(wet - (-1500 + plan.channels.x.min()!)) < 80 && wet < 0, "the live stroke goes left of the page's edge (\(wet))")
    try rig.feed([commitStep(plan)])
    try pump("margin commit") { rig.engine.stats.commitsSaved == 1 }
    try rig.model.open(id: rig.noteId)
    try pump("margin note read back") { !rig.model.loading && rig.model.drawing?.strokes.count == 1 }
    let stored = rig.model.drawing!.strokes[0].mesh
    try check(abs(stored.minX - (-1500 + plan.channels.x.min()!)) < 80 && abs(stored.maxX - (-1500 + plan.channels.x.max()!)) < 80,
              "and is stored whole (\(stored.minX)...\(stored.maxX))")
    try check(rig.model.drawing!.inkAcross.lowerBound == stored.minX, "the view knows how far out it went")

    // Ink in margins off: the next stroke is held to the page's left edge, and the one already out there stays.
    try AppPreferences.shared.update { $0.inkInMargins = false }
    defer { try? AppPreferences.shared.update { $0.inkInMargins = true } }
    rig.live.sheetsChanged(first: rig.model.drawing!.sheetId, geometry: rig.model.drawing!.geometry)
    rig.viewport = Viewport(left: -1500, top: 800, zoom: 1)
    let held = try rig.plan(.viewRelative)
    try rig.feed([commitStep(held)])
    try pump("bounded commit") { rig.engine.stats.commitsSaved == 2 }
    try rig.model.open(id: rig.noteId)
    try pump("both read back") { !rig.model.loading && rig.model.drawing?.strokes.count == 2 }
    let meshes = rig.model.drawing!.strokes.map(\.mesh)
    try check(meshes[0].minX == stored.minX, "the margin ink already written is not touched")
    try check(meshes[1].minX > -100, "a new stroke is held to the page (\(meshes[1].minX))")
}

@MainActor private func liveInkViewRelative() throws {
    let rig = try LiveRig()
    rig.viewport = Viewport(left: 1000, top: 500, zoom: 2)
    let plan = try rig.plan(.viewRelative)
    // The wet layer maps with the viewport at Begin, and scrolling mid-stroke does not shear it.
    let previews = previewSteps(plan)
    let begin = previews.firstIndex { if case .begin = $0.preview!.body { return true } else { return false } }!
    try rig.feed(previews.prefix(begin + 1 + 20))
    rig.viewport = Viewport(left: 3000, top: 900, zoom: 4)   // scroll and zoom mid-stroke
    try rig.feed(previews.dropFirst(begin + 1 + 20))
    let pieces = rig.engine.currentFrame.strokes.first?.pieces ?? []
    try check(!pieces.isEmpty, "view-relative stroke is live")
    let minX = pieces.map(\.minX).min()!, maxX = pieces.map(\.maxX).max()!, minY = pieces.map(\.minY).min()!
    let expectedMin = 1000 + plan.channels.x.min()! / 2, expectedMax = 1000 + plan.channels.x.max()! / 2
    try check(abs(minX - expectedMin) < 80 && abs(maxX - expectedMax) < 80, "wet stroke uses the viewport frozen at Begin (\(minX)...\(maxX) vs \(expectedMin)...\(expectedMax))")
    try check(abs(minY - (500 + plan.channels.y.min()! / 2)) < 80, "wet y uses the frozen viewport")

    // The commit is written with the same mapping, and equals tessellating the decoded commit's mapped samples directly.
    try rig.feed([commitStep(plan)])
    try pump("view-relative commit") { rig.engine.stats.commitsSaved == 1 }
    var mapped = try decodeSamples(blob: encodeSamples(channels: plan.channels))
    for i in 0..<mapped.x.count { mapped.x[i] = 1000 + mapped.x[i] / 2; mapped.y[i] = 500 + mapped.y[i] / 2 }
    let expected = try tessellateStroke(samples: encodeSamples(channels: mapped),
        style: defaultStrokeStyle(brush: Brush(family: .pen, size: .medium, colour: .green)), transform: identity)
    try check(try rig.strokesOnDisk == 1, "one view-relative stroke on disk")
    let stored = rig.model.drawing!.strokes[0].mesh
    try check(stored.minX == expected.minX && stored.maxX == expected.maxX && stored.minY == expected.minY && stored.maxY == expected.maxY
              && stored.vertices == expected.vertices, "stored stroke is the frozen-viewport mapping")

    // A commit with no preview maps with the viewport at receipt.
    rig.viewport = Viewport(left: 200, top: 100, zoom: 1)
    let solo = try rig.plan(.viewRelative)
    try rig.feed([commitStep(solo)])
    try pump("solo view-relative commit") { rig.engine.stats.commitsSaved == 2 }
    try check(try rig.strokesOnDisk == 2, "second stroke saved")
    let second = rig.model.drawing!.strokes[1].mesh
    try check(abs(second.minX - (200 + solo.channels.x.min()!)) < 80, "commit without a preview maps with the viewport at receipt")

    // A canvas stroke is used as it is, whatever the viewport.
    rig.viewport = Viewport(left: 1500, top: 0, zoom: 1)
    let canvasStroke = try rig.plan(.pen)
    try rig.feed([commitStep(canvasStroke)])
    try pump("canvas commit") { rig.engine.stats.commitsSaved == 3 }
    try check(try rig.strokesOnDisk == 3, "canvas stroke saved")
    let c = rig.model.drawing!.strokes[2].mesh
    try check(abs(c.minX - canvasStroke.channels.x.min()!) < 80, "canvas samples are not remapped")
}

@MainActor private func liveInkHighlighter() throws {
    let rig = try LiveRig()
    rig.viewport = Viewport()
    // The same straight line drawn once, and out and back over itself: multiple wet pieces overlap at
    // their joins and the whole second stroke overlaps itself. The stencil keeps one coverage either way.
    func line(_ samples: Int, back: Bool) -> SampleChannels {
        var c = SampleChannels(x: [], y: [], pressure: [], elapsedMs: [], tilt: nil, orientation: nil)
        for i in 0..<samples {
            let t = Float(i) / Float(samples - 1)
            c.x.append(600 + 3600 * (back ? (t < 0.5 ? t * 2 : 2 - 2 * t) : t)); c.y.append(1500)
            c.pressure.append(0.5); c.elapsedMs.append(UInt32(i * 4))
        }
        return c
    }
    let brush = Brush(family: .highlighter, size: .large, colour: .orange)
    var centre: [[UInt8]] = []
    for back in [false, true] {
        let plan = try rig.plan(.highlighter, samples: nil, custom: (brush, line(back ? 1440 : 720, back: back)))
        try rig.feed(previewSteps(plan))
        let strokes = rig.engine.currentFrame.strokes
        try check(strokes.count == 1 && strokes[0].highlighter && strokes[0].pieces.count > 2, "highlighter is live in several pieces (\(strokes.first?.pieces.count ?? 0))")
        let pixels = try rig.render()
        try check(inkPixels(pixels) > 1000, "highlighter has ink")
        // Pixels along the line, in the middle of its width, including where pieces overlap.
        centre.append(contentsOf: stride(from: 250, to: 950, by: 50).map { pixel(pixels, $0, 375) })
        rig.engine.reset(); rig.engine.waitIdle()
    }
    let single = Set(centre[0..<14].map { $0 }), double = Set(centre[14...].map { $0 })
    try check(single.count == 1 && double.count == 1 && single == double, "live highlighter does not darken where it overlaps itself (\(single) vs \(double))")
    try check(single.first! != [255, 255, 255, 255], "highlighter pixel is not paper")
}

@MainActor private func liveInkIncrementalBounded() throws {
    let rig = try LiveRig()
    let n = 9000
    var c = SampleChannels(x: [], y: [], pressure: [], elapsedMs: [], tilt: nil, orientation: nil)
    for i in 0..<n {
        let t = Float(i) / Float(n)
        c.x.append(300 + 4200 * t + 150 * sin(t * 90)); c.y.append(1500 + 500 * sin(t * 40))
        c.pressure.append(0.3 + 0.5 * abs(sin(t * 25))); c.elapsedMs.append(UInt32(Double(i) * 1000 / 240))
    }
    let plan = try rig.plan(.pen, samples: n, custom: (Brush(family: .pen, size: .medium, colour: .ink), c))
    var worst: [Int] = Array(repeating: 0, count: 10)   // largest update per 1000 samples
    var updates = 0
    for step in previewSteps(plan) {
        try driverFeed(rig, step)
        guard case .samples(let first, _)? = step.preview?.body else { continue }
        let w = rig.engine.work.last
        worst[min(9, Int(first) / 1000)] = max(worst[min(9, Int(first) / 1000)], w)
        updates += 1
    }
    let bound = 2 * 64 + 8  // the core's tail window is 64 samples
    try check(worst.allSatisfy { $0 <= bound }, "work per update stays within a window (\(worst), bound \(bound))")
    try check(worst[8] <= worst[1] + 8, "work per update at 8000 samples is not above work at 1000 (\(worst[8]) vs \(worst[1]))")
    try check(rig.engine.currentFrame.strokes[0].pieces.count > 200, "long stroke is many pieces")
    // Newest data wins: a burst of frames sent without waiting is merged into fewer published frames.
    let burst = try rig.plan(.pen, samples: 2000)
    let before = rig.engine.currentFrame.version
    let frames = previewSteps(burst).count
    for step in previewSteps(burst) { try rig.driver.feed(step, at: monotonicNs()) }
    rig.engine.waitIdle()
    let published = rig.engine.currentFrame.version - before
    try check(published < UInt64(frames), "burst of \(frames) frames merged into \(published) published frames")
}

@MainActor private func driverFeed(_ rig: LiveRig, _ step: ReplayStep) throws {
    try rig.driver.feed(step, at: monotonicNs()); rig.engine.waitIdle()
}

@MainActor private func liveInkHover() throws {
    let rig = try LiveRig()
    let plan = try rig.plan(.pen)
    let hovers = plan.steps.filter { if case .hover? = $0.preview?.body { return true } else { return false } }
    try rig.feed(hovers.prefix(3))
    try check(rig.engine.currentFrame.hover != nil && rig.engine.currentFrame.strokes.isEmpty, "hover shows a dot")
    try check(inkPixels(try rig.render()) > 20, "hover dot has pixels")
    try rig.feed(previewSteps(plan).drop(while: { if case .begin = $0.preview!.body { return false } else { return true } }).prefix(1))
    try check(rig.engine.currentFrame.hover == nil, "hover disappears when a stroke starts")
    // A late hover frame during the stroke is ignored.
    try rig.feed([hovers[4]])
    try check(rig.engine.currentFrame.hover == nil, "no hover while the stroke is live")
    rig.engine.reset(); rig.engine.waitIdle()
    // Idle: gone after a short time.
    var next = try rig.plan(.pen)
    try rig.feed(next.steps.filter { if case .hover? = $0.preview?.body { return true } else { return false } }.prefix(2))
    try check(rig.engine.currentFrame.hover != nil, "hover again")
    rig.engine.tick(atNs: monotonicNs() + 500_000_000); rig.engine.waitIdle()
    try check(rig.engine.currentFrame.hover != nil, "hover still shown after 0.5 s")
    rig.engine.tick(atNs: monotonicNs() + 1_500_000_000); rig.engine.waitIdle()
    try check(rig.engine.currentFrame.hover == nil, "hover hides after a short idle")
    try rig.feed(next.steps.filter { if case .hover? = $0.preview?.body { return true } else { return false } }.prefix(2))
    rig.engine.reset(); rig.engine.waitIdle()
    try check(rig.engine.currentFrame.hover == nil, "reset hides hover")
    // Hover for another note is refused.
    next = try rig.plan(.pen, noteId: newId())
    try rig.feed(next.steps.filter { if case .hover? = $0.preview?.body { return true } else { return false } }.prefix(2))
    try check(rig.engine.currentFrame.hover == nil && rig.engine.stats.refusedWrongNote > 0, "hover for another note is refused")
}

/// Stress: many strokes through the real pipeline, the replay driver in real time, then the logged numbers.
private final class DoneFlag: @unchecked Sendable {
    private let lock = NSLock(); private var done = false
    func set() { lock.lock(); done = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return done }
}

@MainActor private func liveInkRealtimeReplay() throws {
    let rig = try LiveRig()
    let plan = try rig.plan(.pen)
    let finished = DoneFlag()
    rig.driver.play(plan) { _ in finished.set() }
    var frames = 0
    let deadline = Date().addingTimeInterval(15)
    while !(finished.value && rig.engine.stats.commitsSaved == 1) {
        if Date() > deadline { throw CheckFailure(description: "timed out waiting for real-time replay and commit") }
        // Take frames like a display callback would, presenting offscreen.
        let taken = rig.engine.take()
        if !taken.times.isEmpty || taken.frame.version > 0 {
            try rig.renderer.render(rig.model.drawing, wet: taken.frame, viewport: rig.viewport, dark: false,
                                    target: rig.texture, stage: taken.times.isEmpty ? nil : rig.engine.stageSink(taken.times))
            frames += 1
        }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
    }
    try check(rig.model.drawing?.strokes.count == 1, "real-time replay committed one stroke")
    let s = rig.engine.latency.summary()
    try check(s.count > 50, "latency measured for the replayed frames (\(s.count))")
    print("live-ink offscreen replay, received to GPU-complete: \(rig.engine.latency.describe()); rendered \(frames) frames")
    print("live-ink offscreen replay stages:\n\(rig.engine.describeStages())")
}

/// `arrival-adaptive`: which frames go through the Core Animation transaction. (The view-level pan trace is in the
/// app: its replay prints the `pan-sync` line.)
@MainActor private func presentPolicyChecks() throws {
    var policy = PresentPolicy()
    let size = CGSize(width: 1200, height: 800)
    var view = Viewport(left: 10, top: 20, zoom: 1.5)
    try check(!policy.transaction(viewport: view, size: size, animating: false), "adaptive: the first frame is an ordinary arrival")
    for i in 0..<5 { try check(!policy.transaction(viewport: view, size: size, animating: false), "adaptive: stable frame \(i) presents like arrival") }
    // A pan: every frame that changes the viewport is a transaction frame, and so is the first still one after it.
    for i in 1...8 {
        view.top += 7; view.left -= 3
        try check(policy.transaction(viewport: view, size: size, animating: false), "adaptive: pan frame \(i) goes through the transaction")
    }
    try check(policy.transaction(viewport: view, size: size, animating: false), "adaptive: one frame after the pan still does")
    try check(!policy.transaction(viewport: view, size: size, animating: false), "adaptive: then back to arrival")
    view.zoom = 1.8
    try check(policy.transaction(viewport: view, size: size, animating: false), "adaptive: a zoom step goes through the transaction")
    try check(policy.transaction(viewport: view, size: size, animating: false) && !policy.transaction(viewport: view, size: size, animating: false), "adaptive: settles after a zoom")
    try check(policy.transaction(viewport: view, size: CGSize(width: 1100, height: 800), animating: false), "adaptive: a resize goes through the transaction")
    _ = policy.transaction(viewport: view, size: CGSize(width: 1100, height: 800), animating: false)
    try check(!policy.transaction(viewport: view, size: CGSize(width: 1100, height: 800), animating: false), "adaptive: and settles")
    try check(policy.transaction(viewport: view, size: CGSize(width: 1100, height: 800), animating: true), "adaptive: an animation in flight counts as moving even when this frame did not move")
    // Fresh pen ink is presented on arrival whatever the view does; the frames around it are still judged by the view's motion.
    view.top += 7
    try check(!policy.transaction(viewport: view, size: CGSize(width: 1100, height: 800), animating: false, ink: true), "adaptive: a frame with fresh ink never goes through the transaction, even on a moving view")
    try check(policy.inMotion, "adaptive: that view still counts as moving, so the dry-ink cache is left alone")
    try check(policy.transaction(viewport: view, size: CGSize(width: 1100, height: 800), animating: false), "adaptive: the frame after it, with no ink, settles through the transaction as after any move")
    try check(!policy.transaction(viewport: view, size: CGSize(width: 1100, height: 800), animating: false, ink: true)
              && !policy.transaction(viewport: view, size: CGSize(width: 1100, height: 800), animating: false), "adaptive: and a still view with ink presents like arrival")
}

@MainActor let liveInkSuite: [Check] = [
    Check("live-ink.present-policy", "live-ink") { try presentPolicyChecks() },
    Check("live-ink.end-to-end", "live-ink") { try liveInkEndToEnd() },
    Check("live-ink.cancel-expiry-reset", "live-ink") { try liveInkCancelExpiryReset() },
    Check("live-ink.refusals", "live-ink") { try liveInkRefusals() },
    Check("live-ink.switching-notes", "live-ink") { try liveInkSwitchingNotes() },
    Check("live-ink.delivery", "live-ink") { try liveInkDelivery() },
    Check("live-ink.saved-but-not-drawn", "live-ink") { try liveInkSavedButNotDrawn() },
    Check("live-ink.install-after-reload", "live-ink") { try liveInkInstallAfterReload() },
    Check("live-ink.placement", "live-ink") { try liveInkPlacement() },
    Check("live-ink.malformed", "live-ink") { try liveInkMalformed() },
    Check("live-ink.view-relative", "live-ink") { try liveInkViewRelative() },
    Check("live-ink.margins", "live-ink") { try liveInkMargins() },
    Check("live-ink.highlighter", "live-ink") { try liveInkHighlighter() },
    Check("live-ink.incremental-bounded", "live-ink") { try liveInkIncrementalBounded() },
    Check("live-ink.hover", "live-ink") { try liveInkHover() },
    Check("live-ink.realtime-replay", "live-ink") { try liveInkRealtimeReplay() },
    Check("live-ink.dry-cache", "live-ink", "dry-cache") { try dryCachePixelChecks() },
]


// MARK: - Dry-ink cache (contract mac-dry-cache-v1)

/// A drawing of `count` small pen scribbles (every 11th a highlighter) spread over the canvas, as a loaded note would hold them.
@MainActor private func dryDrawing(count: Int, samples: Int, scale: Float) throws -> Drawing {
    var strokes: [DrawStroke] = []
    var lowest: Float = 0
    for i in 0..<count {
        let highlighter = i % 11 == 10
        let brush = Brush(family: highlighter ? .highlighter : .pen, size: highlighter ? .large : .medium,
                          colour: [.ink, .blue, .red, .green][i % 4])
        let x = Float((i * 977) % 4300), y = Float((i * 613) % 2700)
        let c = try ReplayGenerator.channels(kind: highlighter ? .highlighter : .pen, origin: (x, y), scale: scale, samples: samples)
        let mesh = try tessellateStroke(samples: encodeSamples(channels: c), style: defaultStrokeStyle(brush: brush),
                                        transform: Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
        strokes.append(DrawStroke(mesh: mesh, originX: 0, originY: 0, colour: brush.colour, highlighter: highlighter))
        lowest = max(lowest, mesh.maxY)
    }
    return Drawing(title: "Dry cache", strokes: strokes, lowestInk: lowest)
}

private func readBack(_ texture: MTLTexture) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
    texture.getBytes(&bytes, bytesPerRow: texture.width * 4, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
    return bytes
}

/// Largest per-channel difference, and how many pixels differ by more than 8/255 (about 3%).
private func compare(_ a: [UInt8], _ b: [UInt8]) -> (max: Int, over: Int) {
    var m = 0, over = 0
    for i in stride(from: 0, to: a.count, by: 4) {
        var d = 0
        for k in 0..<4 { d = max(d, abs(Int(a[i + k]) - Int(b[i + k]))) }
        m = max(m, d); if d > 8 { over += 1 }
    }
    return (m, over)
}

@MainActor func dryCachePixelChecks() throws {
    let rig = try LiveRig()
    let on = try MeshRenderer(device: rig.renderer.device, dryCache: true)
    let off = try MeshRenderer(device: rig.renderer.device, dryCache: false)
    try check(!off.dryCacheEnabled && on.dryCacheEnabled, "dry cache: kill switch is a renderer setting")
    try check(rig.renderer.dryCacheEnabled == (ProcessInfo.processInfo.environment["SYNCR_MAC_DRY_CACHE"] != "0"), "dry cache: SYNCR_MAC_DRY_CACHE=0 switches it off")
    let drawing = try dryDrawing(count: 60, samples: 60, scale: 0.2)
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: rigWidth, height: rigHeight, mipmapped: false)
    desc.usage = [.renderTarget, .shaderRead]; desc.storageMode = .shared
    guard let cached = rig.renderer.device.makeTexture(descriptor: desc), let plain = rig.renderer.device.makeTexture(descriptor: desc) else {
        throw CheckFailure(description: "Metal texture unavailable")
    }
    func pair(_ drawing: Drawing, wet: WetFrame?, dark: Bool = false, _ label: String) throws -> [UInt8] {
        try off.render(drawing, wet: wet, viewport: rig.viewport, dark: dark, target: plain)
        try on.render(drawing, wet: wet, viewport: rig.viewport, dark: dark, target: cached, cacheDry: true)
        let (m, over) = compare(readBack(cached), readBack(plain))
        print("dry cache pixels, \(label): max channel diff \(m), pixels over 8/255: \(over)")
        try check(over <= 200 && m <= 128, "dry cache: \(label) matches the uncached render (max \(m), \(over) pixels over 8/255)")
        return readBack(cached)
    }
    // Committed ink only, light and dark.
    let still = try pair(drawing, wet: nil, "committed only")
    try check(inkPixels(still) > 3000, "dry cache: the drawing has ink")
    _ = try pair(drawing, wet: nil, dark: true, "committed only, dark")
    // Wet pen, then a wet highlighter that crosses committed ink, mid-stroke so pieces are frozen and a tail is live.
    let pen = try rig.plan(.pen)
    try rig.feed(previewSteps(pen).prefix(60))
    let wetPen = rig.engine.currentFrame
    try check(wetPen.strokes.count == 1 && !wetPen.strokes[0].highlighter, "dry cache: a wet pen stroke is live")
    _ = try pair(drawing, wet: wetPen, "wet pen")
    let builds = on.dryCacheBuilds, hits = on.dryCacheHits
    rig.engine.reset(); rig.engine.waitIdle()
    let marker = try rig.plan(.highlighter)
    try rig.feed(previewSteps(marker).prefix(90))
    let wetMarker = rig.engine.currentFrame
    try check(wetMarker.strokes.count == 1 && wetMarker.strokes[0].highlighter, "dry cache: a wet highlighter is live")
    _ = try pair(drawing, wet: wetMarker, "wet highlighter over committed ink")
    try check(on.dryCacheHits > hits && on.dryCacheBuilds == builds, "dry cache: wet frames on a still view reuse the cache (builds \(on.dryCacheBuilds), hits \(on.dryCacheHits))")
    try check(on.lastPassCount == 2 && off.lastPassCount == 1, "dry cache: cached frame is build-free copy + wet pass; the switch keeps one pass")
    // Hover dot.
    rig.engine.reset(); rig.engine.waitIdle()
    try rig.feed(rig.plan(.pen).steps.prefix(3))
    _ = try pair(drawing, wet: rig.engine.currentFrame, "hover dot")

    // Pen-up: the stroke's mesh joins the drawing and the wet layer drops it, in the same frame. The very next frame must
    // show the stroke exactly once: equal to the uncached render, different from the frame before it.
    rig.engine.reset(); rig.engine.waitIdle()
    let up = try rig.plan(.pen)
    try rig.feed(previewSteps(up))
    let beforeUp = try pair(drawing, wet: rig.engine.currentFrame, "pen-up, last wet frame")
    let c = up.channels
    let mesh = try tessellateStroke(samples: encodeSamples(channels: c), style: defaultStrokeStyle(brush: Brush(family: .pen, size: .medium, colour: .blue)),
                                    transform: Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
    drawing.strokes.append(DrawStroke(mesh: mesh, originX: 0, originY: 0, colour: .blue, highlighter: false))
    let rebuilds = on.dryCacheBuilds
    let afterUp = try pair(drawing, wet: nil, "pen-up, first frame without the wet stroke")
    try check(on.dryCacheBuilds == rebuilds + 1, "dry cache: pen-up rebuilds the cache once")
    try check(inkPixels(afterUp) >= inkPixels(beforeUp) * 95 / 100, "dry cache: the stroke does not vanish at pen-up (\(inkPixels(afterUp)) vs \(inkPixels(beforeUp)) ink pixels)")
    _ = try pair(drawing, wet: nil, "pen-up, second frame")
    try check(on.dryCacheBuilds == rebuilds + 1, "dry cache: and then it is reused")

    // A moving view takes today's path and leaves the cache stale; the next still frame rebuilds it.
    let moved = Viewport(left: 40, top: 30, zoom: 1)
    try on.render(drawing, wet: nil, viewport: moved, dark: false, target: cached, cacheDry: false)
    try off.render(drawing, wet: nil, viewport: moved, dark: false, target: plain)
    try check(readBack(cached) == readBack(plain) && on.lastPassCount == 1, "dry cache: a moving frame is the uncached render, byte for byte")
    let stale = on.dryCacheBuilds
    _ = try pair(drawing, wet: nil, "first still frame after moving")
    try check(on.dryCacheBuilds == stale + 1, "dry cache: it is rebuilt once the view settles")
    // Kill switch: with the cache off, `cacheDry: true` changes nothing at all.
    try off.render(drawing, wet: nil, viewport: rig.viewport, dark: false, target: plain)
    let reference = readBack(plain)
    try off.render(drawing, wet: nil, viewport: rig.viewport, dark: false, target: cached, cacheDry: true)
    try check(readBack(cached) == reference && off.lastPassCount == 1, "dry cache: switched off, cacheDry changes nothing (one pass, same bytes)")
    try check(off.dryCacheBuilds == 0, "dry cache: switched off, no cache is ever built")
}

/// `swift run -c release SyncrMacChecks --dry-bench`: wet-frame GPU time, CPU encode time and received-to-GPU-complete time
/// on a light (about 50 strokes) and a heavy (about 5,000 strokes) note, dry cache on and off. About 2,000 pen samples per
/// run go through the real engine (ingest, tessellation, publish) and are drawn offscreen at the drawable's size, still view.
@MainActor func dryCacheBench() throws {
    let width = Int(ProcessInfo.processInfo.environment["BENCH_WIDTH"] ?? "") ?? 2880, height = Int(ProcessInfo.processInfo.environment["BENCH_HEIGHT"] ?? "") ?? 1800
    let rig = try LiveRig()
    let device = rig.renderer.device
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
    desc.usage = [.renderTarget, .shaderRead]; desc.storageMode = .shared
    guard let target = device.makeTexture(descriptor: desc) else { throw CheckFailure(description: "Metal texture unavailable") }
    final class Samples: @unchecked Sendable {
        private let lock = NSLock(); private var gpu: [Double] = [], encode: [Double] = []
        func add(_ e: Double, _ g: Double) { lock.lock(); encode.append(e); gpu.append(g); lock.unlock() }
        var values: (gpu: [Double], encode: [Double]) { lock.lock(); defer { lock.unlock() }; return (gpu, encode) }
    }
    func pct(_ v: [Double], _ p: Double) -> Double { let s = v.sorted(); return s.isEmpty ? 0 : s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))] }
    print("dry cache bench: target \(width)x\(height)")
    print("| note | strokes | cache | wet frames | GPU p50 ms | GPU p95 ms | encode p50 ms | encode p95 ms | input-to-presented p50 ms | input-to-presented p95 ms |")
    print("|---|---|---|---|---|---|---|---|---|---|")
    for (name, count) in [("light", 50), ("heavy", 5000)] {
        let drawing = try dryDrawing(count: count, samples: 40, scale: count > 500 ? 0.09 : 0.2)
        for cache in [false, true] {
            let renderer = try MeshRenderer(device: device, dryCache: cache)
            let samples = Samples()
            renderer.frameTimes = { e, g, _ in samples.add(e, g) }
            rig.engine.reset(); rig.engine.waitIdle(); rig.engine.resetLatency()
            var frames = 0, penSamples = 0
            // One warm-up stroke (not counted), then five strokes of about 430 samples.
            for round in 0..<6 {
                let plan = try rig.plan(.pen)
                if round == 1 { rig.engine.resetLatency(); _ = samples.values }
                for step in plan.steps where step.preview != nil {
                    try rig.driver.feed(step, at: monotonicNs()); rig.engine.waitIdle()
                    let taken = rig.engine.take()
                    guard !taken.times.isEmpty else { continue }
                    try renderer.render(drawing, wet: taken.frame, viewport: rig.viewport, dark: false, target: target,
                                        stage: rig.engine.stageSink(taken.times), cacheDry: true)
                    if round > 0 { frames += 1; penSamples += 4 }
                }
                rig.engine.reset(); rig.engine.waitIdle()
                if round == 0 { rig.engine.resetLatency() }
            }
            let v = samples.values
            let skip = max(0, v.gpu.count - frames)
            let gpu = Array(v.gpu[skip...]), enc = Array(v.encode[skip...])
            let lat = rig.engine.latency.summary()
            print(String(format: "| %@ | %d | %@ | %d (%d samples) | %.2f | %.2f | %.2f | %.2f | %.2f | %.2f |", name, count, cache ? "on" : "off", frames, penSamples,
                         pct(gpu, 0.5), pct(gpu, 0.95), pct(enc, 0.5), pct(enc, 0.95), lat.p50, lat.p95))
        }
    }
}
