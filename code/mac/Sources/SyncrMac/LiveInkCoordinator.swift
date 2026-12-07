import CoreGraphics
import Foundation
import Metal
import os
import SyncrCore

/// What the Mac tells the phone about a pad stroke: it is in the note, send it again later, or it will never be taken (`why`: `gone`,
/// `readonly`, `unplaceable` or `invalid`).
package enum StrokeAnswer: Equatable, Sendable {
    case saved, later, refused(String)
    /// The `why` of a `stroke_ack` that is not ok.
    var why: String? {
        switch self {
        case .saved: nil
        case .later: "later"
        case .refused(let why): why
        }
    }
}

/// Main-thread glue between the live-ink engine, the open note and the library: what the target is,
/// how a commit is written and swapped in, the status line and the debug replay. No window needed.
@MainActor package final class LiveInkCoordinator {
    package let engine: LiveInk
    let debug: Bool
    private let model: LibraryModel
    private let workspace: Workspace
    #if SYNCR_DEBUG_CONTROL
    private let driver: ReplayDriver
    #endif
    private let wakePending = OSAllocatedUnfairLock(initialState: false)
    /// The current viewport of the note view (it owns scrolling and zoom).
    package var viewport: () -> Viewport = { Viewport() }
    /// Something live to draw, or the wet layer changed: the view starts or keeps its display link.
    var onWake: (() -> Void)?
    /// The status line changed (nil clears it).
    var onStatus: ((String?) -> Void)?
    private var statusRefresh: DispatchWorkItem?
    /// The viewport changed (main thread). The phone link republishes its Stream target from it.
    var onViewport: ((Viewport) -> Void)?
    /// A live stroke was written into a Mac note (main thread).
    var onStrokeSaved: ((_ noteId: String, _ strokeId: String) -> Void)?
    /// A stroke is in the note but its mesh could not be made; the note is read again to draw it (main thread).
    var onStrokeNotDrawn: ((_ noteId: String, _ strokeId: String, _ why: String) -> Void)?
    /// The Mac's answer to a pad stroke (link K.4, deepen-link S.3.3): exactly one per reassembled commit, sent once the outcome is known.
    package var onStrokeResolved: ((_ strokeId: String, _ answer: StrokeAnswer) -> Void)?
    /// The pad (rework-v1 §V): what the note view shows in canvas units, scrolling it by canvas units, the pen frame's
    /// outline (nil hides it) and the page's lowest content.
    package var visibleRect: () -> CGRect = { .zero }
    package var scrollBy: (CGFloat, CGFloat) -> Void = { _, _ in }
    /// Multiplies the view's zoom (Read on the pad).
    package var zoomBy: (CGFloat) -> Void = { _ in }
    package var showPadFrame: (CGRect?) -> Void = { _ in }
    package var pageBottom: () -> CGFloat = { 0 }
    /// How far across the shown bare page the view may go; nil for any other note.
    package var sidewaysSpan: () -> ClosedRange<Float>? = { nil }
    /// A phone is connected: previews for the shown read-only phone copy are drawn (mirror mode).
    package var mirrorEnabled = false { didSet { if mirrorEnabled != oldValue { syncTarget() } } }

    /// `SYNCR_MAC_DEBUG_REPLAY=1` or `--debug-replay` on the command line. Never in a plain release build.
    static var debugRequested: Bool {
        #if SYNCR_DEBUG_CONTROL
        return ProcessInfo.processInfo.environment["SYNCR_MAC_DEBUG_REPLAY"] == "1" || CommandLine.arguments.contains("--debug-replay")
        #else
        return false
        #endif
    }

    package init(model: LibraryModel, workspace: Workspace, device: MTLDevice, debug: Bool = LiveInkCoordinator.debugRequested) {
        self.model = model; self.workspace = workspace; self.debug = debug
        engine = LiveInk(device: device)
        #if SYNCR_DEBUG_CONTROL
        driver = ReplayDriver(engine: engine)
        #endif
        engine.onWake = { [weak self] in
            guard let self, !self.wakePending.withLock({ let was = $0; $0 = true; return was }) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self.wakePending.withLock { $0 = false }; self.onWake?() } }
        }
        engine.onCommit = { [weak self] commit, frozen in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.commit(commit, frozen) } }
        }
        engine.onStatus = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.statusChanged() } }
        }
        engine.onCommitDropped = { [weak self] id, why in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onStrokeResolved?(id, why == "later" ? .later : .refused(why)) } }
        }
        engine.onCommitDuplicate = { [weak self] id in
            // Saved before: the phone lost the answer, say it again.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onStrokeResolved?(id, .saved) } }
        }
        workspace.debugCommands = debug
        syncTarget()
    }

    /// Call whenever the shown note or its writability may have changed.
    package func syncTarget() { engine.setTarget(noteId: workspace.active, writable: workspace.activeIsWritable, mirror: mirrorEnabled) }
    package func viewChanged(_ v: Viewport) { view = v; placeView(); onViewport?(v) }
    /// The Ink in margins setting changed: the next stroke is placed by it, and the phone is told.
    func marginsChanged() { viewChanged(view) }
    /// The Mac's view as last told, and whether the shown note is one auto-height page.
    private var view = Viewport(), barePage = false
    /// What view-relative ink is placed with: on a canvas, and on a bare page with ink in its margins, there is no left edge for
    /// a point to land on.
    private func placeView() {
        var placed = view
        placed.unbounded = placed.unbounded || (barePage && AppPreferences.shared.values.inkInMargins)
        engine.setView(placed)
    }
    /// The shown note or its pages changed: live ink sent for a later page is placed on that page.
    package func sheetsChanged(first: String?, geometry: NoteGeometry) {
        let places = Dictionary(geometry.pages.map { ($0.sheetId, SIMD2(Float($0.rect.minX), Float($0.rect.minY))) }, uniquingKeysWith: { a, _ in a })
        engine.setSheets(first: first, places: geometry.drawsPaper ? places : [:])
        if barePage != geometry.isBarePage { barePage = geometry.isBarePage; placeView() }
    }

    // MARK: Commit

    private func commit(_ commit: StrokeCommit, _ frozen: Viewport?) {
        // The live target decides only what is drawn as live ink. A commit is judged against the library: the note must exist, not be in
        // the trash and be writable. Then it is written into that note, whichever note is shown.
        if let why = refusalWhy(for: commit.noteId) {
            engine.finishCommit(strokeId: commit.strokeId, .refused); onWake?()
            onStrokeResolved?(commit.strokeId, .refused(why))
            return
        }
        let generation = model.generation
        model.appendLiveStroke(commit, view: frozen ?? viewport()) { [weak self] result in
            guard let self else { return }
            let committing = PenProbe.begin()
            defer { PenProbe.end("commit", committing) }
            switch result {
            case .success(let write):
                // The note holds the stroke: it is answered saved at once. Whether it is drawn is a separate matter, settled here.
                // One main-thread block puts it in the drawing (unless it is there) and removes the preview, so no draw can show both
                // or neither. A note that is not on screen has nothing to insert into: opening it reads the stroke from disk.
                var mesh: DrawStroke?
                if case .saved(let made, let why) = write {
                    mesh = made
                    if let why { self.onStrokeNotDrawn?(commit.noteId, commit.strokeId, why) }
                }
                let installed = self.model.install(noteId: commit.noteId, markId: commit.strokeId, mesh, writtenAt: generation)
                if installed == .needsReload {
                    // Keep the preview on screen until the reread note, which holds the stroke, is swapped in.
                    self.model.reloadInPlace(id: commit.noteId) { [weak self] _ in self?.engine.finishCommit(strokeId: commit.strokeId, .saved) }
                } else {
                    self.engine.finishCommit(strokeId: commit.strokeId, .saved)
                }
                self.engine.commitStored(strokeId: commit.strokeId)
                if case .saved = write { self.onStrokeSaved?(commit.noteId, commit.strokeId) }
                self.onStrokeResolved?(commit.strokeId, .saved)
            case .failure(let error):
                // Nothing was written, failed or refused: `finishCommit` forgets the stroke, so the phone's resend is judged again.
                let answer = self.answer(for: error, noteId: commit.noteId)
                self.engine.finishCommit(strokeId: commit.strokeId, answer == .later ? .failed(error.localizedDescription) : .refused)
                self.onStrokeResolved?(commit.strokeId, answer)
            }
            self.onWake?()
        }
    }

    /// Why the library will not take a stroke for this note before even trying: it is in the trash, or not a note here.
    private func refusalWhy(for noteId: String) -> String? {
        if model.library == nil { return nil } // unavailable: the write fails and the answer is "later"
        if model.isWritable(noteId) { return nil }
        if model.deleted.contains(where: { $0.id == noteId }) { return "gone" }
        // A read-only copy is one the Mac shows without owning it in its library; anything else is not a note here.
        return workspace.active == noteId ? "readonly" : "gone"
    }

    private func answer(for error: Error, noteId: String) -> StrokeAnswer {
        if let e = error as? ViewerError {
            switch e {
            case .readOnly: return .refused(refusalWhy(for: noteId) ?? "gone")
            case .invalidSource: return .refused("invalid")
            // The sheet may arrive with the next sync: keep the stroke on the phone and ask again.
            case .unavailable, .unknownSheet: return .later
            default: return .later
            }
        }
        if let e = error as? CoreError {
            switch e {
            case .NotFound: return .refused("gone")
            case .InvalidInput, .UnsupportedVersion, .InvalidText, .InvalidTextRange: return .refused("invalid")
            default: return .later
            }
        }
        return .later
    }

    // MARK: Status

    package func statusText() -> String? {
        let s = engine.stats
        if let error = s.lastError { return "Live ink: could not save a stroke (\(error))" }
        if let why = s.lastRefusal, Double(monotonicNs() &- s.lastRefusalNs) / 1e9 < 8 {
            switch why {
            case .noNote: return "Live ink ignored: no note is open (\(s.refusedNoNote))"
            case .readOnly: return "Live ink ignored: this note is read-only (\(s.refusedReadOnly))"
            case .wrongNote: return "Live ink ignored: it is for a different note (\(s.refusedWrongNote))"
            }
        }
        #if SYNCR_DEBUG_CONTROL
        guard debug else { return nil }
        let latency = engine.latency.summary()
        guard latency.count > 0 else { return "Live ink debug: ready" }
        return String(format: "Live ink debug: p50 %.1f / p95 %.1f / max %.1f ms, software side (received to presented), %d frames",
                      latency.p50, latency.p95, latency.max, latency.count)
        #else
        return nil
        #endif
    }

    func statusChanged() {
        onStatus?(statusText())
        // A refusal message fades by itself: look again once it has aged out.
        statusRefresh?.cancel()
        guard engine.stats.lastRefusal != nil else { return }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.onStatus?(self?.statusText()) } }
        statusRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.2, execute: work)
    }

    #if SYNCR_DEBUG_CONTROL
    // MARK: Debug replay

    func replay(_ kind: ReplayKind) {
        guard debug else { return }
        guard let note = workspace.active, let sheet = model.drawing?.sheetId else {
            onStatus?("Replay: open a note first"); return
        }
        engine.resetLatency()
        let plan: ReplayPlan
        do { plan = try ReplayGenerator.plan(kind: kind, noteId: note, sheetId: sheet, epoch: engine.epoch, view: viewport()) }
        catch { onStatus?("Replay failed: \(error.localizedDescription)"); return }
        driver.play(plan) { [weak self] failure in
            // Presented handlers trail the last frame by a refresh or two.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let line = "live-ink replay \(kind.rawValue): \(failure ?? "ok"); \(self.engine.latency.describe())\n\(self.engine.describeStages())\n"
                    FileHandle.standardError.write(Data(line.utf8))
                    self.statusChanged()
                }
            }
        }
    }

    /// Simulated disconnect.
    func disconnect() { engine.reset() }
    #endif
}
