import AppKit
import SyncrCore

/// What goes wrong with an ink edit, in words the window can show.
enum InkEditError: Error, LocalizedError {
    case tooMany, stale, badTransform
    var errorDescription: String? {
        switch self {
        case .tooMany: "That's too many marks at once (1,024 at most). Nothing changed."
        case .stale: "Some of those marks changed or are gone. Nothing changed."
        case .badTransform: "That move couldn't be applied, so nothing changed."
        }
    }
}

/// What is selected: the marks' ids, the upright bounds of their content, where each text block's box is, and the one ink they are
/// written in (nil when mixed).
package struct InkSelectionState: Equatable {
    package var ids: Set<String>
    var strokes: Set<String>
    var content: InkBounds
    var texts: [String: InkBounds]
    package var ink: InkChoice?
}

/// What the overlay draws: the resting box and the transform a gesture in progress puts on it.
package struct InkSelectionFrame {
    var resting: InkBounds
    var affine: Affine
    package var quad: [Pt]
    package var texts: [[Pt]]
    var rotateOffset: Float
    package var dragging: Bool
    package var snapped: Bool
    var ink: InkChoice?
}

/// One selected stroke as the Style panel's slider would leave it, drawn by the overlay in its place while the slider is held: the
/// stroke's line in canvas units, the width it would have there, and its ink.
package struct ThicknessPreview {
    var points: [Pt]
    package var width: Float
    var colour: InkColour
    var custom: Oklch?
    var highlighter: Bool
}

/// Erasing, selecting, moving and restyling ink on the Mac, from the pad's pen (`path`) and the mouse (part E of tablet-tools-v1).
/// The pure rules are in `InkSelection.swift`; this holds the state (view state only: it is never sent to the phone), reads what it
/// tests from the strokes already in memory, shows each change at once through the drawing's overlay, and makes every finished
/// gesture one command (one undo step) through `LibraryModel.editNote`, the path page actions already use.
@MainActor package final class InkEditSession {
    weak var model: LibraryModel?

    // MARK: Wiring (the note view and the window set these)
    package var noteId: () -> String? = { nil }
    /// Read mode, or a note that is not the Mac's to change: every edit is refused.
    package var readOnly: () -> Bool = { true }
    /// Something covers the note (Settings): a selection takes no keys.
    var covered = false
    /// Canvas units per view point at the zoom on screen.
    package var unitsPerPoint: () -> Float = { 1 }
    var visibleRect: () -> CGRect = { .zero }
    /// Free text boxes on screen, by block id, in canvas units.
    package var freeTexts: () -> [String: InkBounds] = { [:] }
    /// The viewport a view-relative path was taken at (the revision the phone was told about), or the current one.
    package var viewForRev: (UInt32?) -> Viewport = { _ in Viewport() }
    var redraw: () -> Void = {}
    /// The selection, the lasso or a pill changed: the overlay draws again.
    var changed: () -> Void = {}
    package var banner: (String) -> Void = { _ in }
    package var onError: (Error) -> Void = { _ in }
    /// The pad's tool (`pen`, `highlighter`, `eraser`, `lasso`, `typing`) and whether the lasso is a rectangle.
    package var tool: () -> String = { "pen" }
    package var lassoBox: () -> Bool = { false }
    /// A pen tap with the Typing tool: the Mac puts its text caret there.
    package var typeAt: (CGPoint) -> Void = { _ in }
    /// Operations submitted together as one gesture (a paste of moved ink is two): the window's undo takes them back as one step.
    package var groupHistory: ([String]) -> Void = { _ in }

    // MARK: State
    package private(set) var selection: InkSelectionState? { didSet { if (selection == nil) != (oldValue == nil) { updateMonitors() } } }
    /// The lasso in progress, in canvas units, and whether it is a dragged rectangle.
    package private(set) var lasso: [Pt] = []
    package private(set) var lassoIsBox = false
    /// A tap on empty paper offered Paste here (canvas units).
    package private(set) var pastePrompt: Pt?
    /// The selected strokes as the thickness slider would leave them, while it is held (their own ink is hidden meanwhile).
    package private(set) var thicknessPreview: [String: ThicknessPreview] = [:]
    private var drag: Drag?
    private var erase: Erase?
    private var padGesture: String?
    /// Copies just added: they are selected as soon as the note shows them.
    private var waiting: Set<String> = []
    /// The note everything here belongs to; another note shown starts afresh.
    private var shownNote: String?
    /// An edit is saving and the note is being read again: a new gesture waits for it, as on the phone.
    private var busy = false
    /// Rises with each edit that reads the note again.
    private var reads = 0
    /// Up while there is a selection. Changed only on the main actor; `deinit` takes off what is still up.
    private nonisolated(unsafe) var keyMonitor: Any?, mouseMonitor: Any?
    /// Set by the overlay: whether a point in the window (the pill, the Style panel) belongs to the selection's own controls.
    var ownsWindowPoint: (NSEvent) -> Bool = { _ in false }

    package static let pad: Float = 8, reach: Float = 20, rotateOffset: Float = 28, slop: Float = 3, duplicateShift: Float = 24

    private struct Drag {
        var handle: BoxHandle
        var rect: InkBounds
        var start: Pt
        var startPoint: Pt
        var affine = InkAffine.identity
        var snapped = false
        var moved = false
        var unit: Float
    }

    private struct Erase {
        var id: String
        var targets: [EraseTarget]
        var hit: [String] = []
        var last: Pt?
    }
    private struct EraseTarget { let id: String; let samples: InkSamples; let affine: Affine; let reach: Float; let box: InkBounds }

    package init(model: LibraryModel? = nil) { self.model = model }
    deinit {
        for monitor in [keyMonitor, mouseMonitor] { if let monitor { NSEvent.removeMonitor(monitor) } }
    }

    private var drawing: Drawing? { model?.drawing }

    // MARK: Input from the link (tablet-tools W.2 and W.3)

    /// One `path` message; `points` are its points in canvas units already (`canvasPoints`).
    package func pad(_ path: PadPath, points: [Pt]) {
        guard let note = noteId(), path.note == note else { return }
        if shownNote == nil { shownNote = note }
        switch path.kind {
        case .erase: padErase(path, points)
        case .select: padSelect(path, points)
        case .tap: if path.phase == .end, let p = points.first { padTap(p) }
        }
    }

    /// Maps a `path`'s points to canvas units with the code that places a stroke's samples: `canvas` points are canvas units, `view` points
    /// are the 4800 x 3000 reference window at the viewport of the revision named.
    package func canvasPoints(_ path: PadPath) -> [Pt] {
        let view = path.space == .view ? viewForRev(path.rev.map { UInt32(clamping: $0) }) : nil
        return stride(from: 0, to: path.pts.count - 1, by: 2).map { i in
            let x = Float(path.pts[i]), y = Float(path.pts[i + 1])
            return view.map { let (px, py) = $0.canvasPoint(x, y); return Pt(px, py) } ?? Pt(x, y)
        }
    }

    package func pad(_ path: PadPath) { pad(path, points: canvasPoints(path)) }

    // MARK: Erase (E.1)

    private func padErase(_ path: PadPath, _ points: [Pt]) {
        switch path.phase {
        case .begin:
            if erase != nil { cancelErase() }
            guard !readOnly(), let drawing else { return }
            erase = Erase(id: path.id, targets: eraseTargets(drawing))
            feedErase(points)
        case .move:
            guard erase?.id == path.id else { return }
            feedErase(points)
        case .end:
            guard erase?.id == path.id else { return }
            feedErase(points)
            finishErase()
        case .cancel:
            if erase?.id == path.id { cancelErase() }
        }
    }

    private func eraseTargets(_ drawing: Drawing) -> [EraseTarget] {
        let geometry = drawing.geometry
        var out: [EraseTarget] = []
        let ink = drawing.inkStrokes
        out.reserveCapacity(ink.count)
        for s in ink {
            guard let id = s.markId, let samples = s.samples, let local = samples.bounds, !drawing.overlay.hidden.contains(id),
                  !geometry.hidden.contains(s.sheetId) else { continue }
            let o = drawing.origin(of: s)
            let affine = InkAffine.canvas(stroke: s.transform, origin: (Double(o.x), Double(o.y)))
            let reach = InkGeometry.eraserRadius + (s.brush.map(InkGeometry.brushWidth) ?? 4) / 2
            out.append(EraseTarget(id: id, samples: samples, affine: affine, reach: reach, box: Self.placed(local, affine)))
        }
        return out
    }

    /// The smallest upright rectangle holding `local` after `affine`.
    static func placed(_ local: InkBounds, _ affine: Affine) -> InkBounds {
        InkBounds.of(local.corners.map { InkAffine.apply(affine, $0) }) ?? local
    }

    private func feedErase(_ points: [Pt]) {
        guard var e = erase, let drawing else { return }
        var fresh: [String] = []
        for p in points {
            let from = e.last ?? p
            e.last = p
            let sweep = InkBounds(left: min(from.x, p.x), top: min(from.y, p.y), right: max(from.x, p.x), bottom: max(from.y, p.y))
            for t in e.targets where !e.hit.contains(t.id) && !fresh.contains(t.id) {
                let box = t.box.inflated(t.reach)
                if box.right < sweep.left || box.left > sweep.right || box.bottom < sweep.top || box.top > sweep.bottom { continue }
                if InkGeometry.hitsSweep(from, p, radius: t.reach, t.samples, t.affine) { fresh.append(t.id) }
            }
        }
        e.hit += fresh
        erase = e
        if !fresh.isEmpty {
            // The stroke leaves the picture as the point arrives; nothing here waits for the core.
            drawing.setOverlay { $0.hidden.formUnion(fresh) }
            redraw()
        }
    }

    private func finishErase() {
        guard let e = erase, let note = noteId() else { erase = nil; return }
        erase = nil
        guard !e.hit.isEmpty else { return }
        if Self.storedMarks(e.hit) > InkGeometry.maxItemsPerGesture { unhide(e.hit); banner(InkEditError.tooMany.localizedDescription); return }
        // A selected stroke that was erased leaves the selection.
        if let s = selection, !s.ids.isDisjoint(with: e.hit) { clearSelection() }
        commitDelete(note: note, ids: Set(e.hit), alreadyHidden: true)
    }

    /// The pad went away (off, Trackpad, disconnected) in the middle of a gesture: what it was doing is put back. A selection stays; the
    /// mouse can still use it.
    package func padEnded() {
        if erase != nil { cancelErase() }
        if padGesture != nil { padGesture = nil; cancelGesture() }
    }

    /// The marks of `ids` that a command changes one by one: a sketch's strokes are one change to its record, however many.
    private static func storedMarks(_ ids: some Sequence<String>) -> Int { ids.count { !$0.contains(":") } }

    private func cancelErase() {
        guard let e = erase else { return }
        erase = nil
        unhide(e.hit)
    }

    private func unhide(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        drawing?.setOverlay { $0.hidden.subtract(ids) }
        redraw()
    }

    // MARK: Select (E.2)

    private func padSelect(_ path: PadPath, _ points: [Pt]) {
        switch path.phase {
        case .begin:
            if padGesture != nil { cancelGesture() }
            guard !readOnly(), drawing != nil, !busy else { return }
            padGesture = path.id
            beginSelect(points.first, rest: points.dropFirst())
        case .move:
            guard padGesture == path.id else { return }
            continueSelect(points)
        case .end:
            guard padGesture == path.id else { return }
            continueSelect(points)
            padGesture = nil
            endSelect()
        case .cancel:
            if padGesture == path.id { padGesture = nil; cancelGesture() }
        }
    }

    private func beginSelect(_ first: Pt?, rest: ArraySlice<Pt>) {
        guard let first else { return }
        pastePrompt = nil
        if selection != nil, boxBegin(first) {
            continueSelect(Array(rest))
            return
        }
        // Outside any selection: that ends it and starts a lasso.
        clearSelection()
        lasso = [first]
        lassoIsBox = lassoBox()
        continueSelect(Array(rest))
        changed()
    }

    private func continueSelect(_ points: [Pt]) {
        if drag != nil { if let p = points.last { boxMove(p) }; return }
        guard !lasso.isEmpty, !points.isEmpty else { return }
        lasso += points
        changed()
    }

    private func endSelect() {
        if drag != nil { boxEnd(); return }
        guard !lasso.isEmpty else { return }
        let path = lasso
        let wasBox = lassoIsBox
        lasso = []
        let polygon: [Pt]
        if wasBox, let a = path.first, let b = path.last {
            polygon = [Pt(a.x, a.y), Pt(b.x, a.y), Pt(b.x, b.y), Pt(a.x, b.y)]
        } else { polygon = path }
        selectLasso(polygon)
        changed()
    }

    private func cancelGesture() {
        if drag != nil { drag = nil; drawing?.setOverlay { $0.moving = []; $0.affine = InkAffine.identity }; redraw() }
        lasso = []
        changed()
    }

    /// Selects what the lasso `polygon` encloses, or clears: strokes with at least half their points inside, and free text whose centre is.
    func selectLasso(_ polygon: [Pt]) {
        guard let drawing, polygon.count >= 3 else { clearSelection(); return }
        let geometry = drawing.geometry
        let around = InkBounds.of(polygon)!
        var strokes = Set<String>()
        for s in drawing.inkStrokes {
            guard let id = s.markId, let samples = s.samples, let local = samples.bounds, !drawing.overlay.hidden.contains(id),
                  !geometry.hidden.contains(s.sheetId) else { continue }
            let affine = canvasAffine(s, drawing)
            guard InkGeometry.intersects(local, affine, around), InkGeometry.lassoSelects(samples, affine, polygon) else { continue }
            strokes.insert(id)
        }
        let rects = freeTexts()
        var texts = Set<String>()
        for block in drawing.shownFreeBlocks {
            guard let r = rects[block.id], InkGeometry.pointInPolygon(r.centre.x, r.centre.y, polygon) else { continue }
            texts.insert(block.id)
        }
        if Self.storedMarks(strokes.union(texts)) > InkGeometry.maxItemsPerGesture {
            banner(InkEditError.tooMany.localizedDescription); clearSelection(); return
        }
        select(strokes.union(texts))
    }

    private func canvasAffine(_ s: DrawStroke, _ drawing: Drawing) -> Affine {
        let o = drawing.origin(of: s)
        return InkAffine.canvas(stroke: s.transform, origin: (Double(o.x), Double(o.y)))
    }

    private func select(_ ids: Set<String>) {
        guard !ids.isEmpty, let drawing else { clearSelection(); return }
        let rects = freeTexts()
        let texts = ids.reduce(into: [String: InkBounds]()) { if let r = rects[$1] { $0[$1] = r } }
        let ink = Set(drawing.inkStrokes.compactMap(\.markId))
        let strokes = ids.intersection(ink)
        guard let content = contentBounds(ids, texts: texts, transform: InkAffine.identity) else { clearSelection(); return }
        selection = InkSelectionState(ids: ids, strokes: Set(strokes), content: content, texts: texts, ink: inkOf(ids))
        changed()
    }

    /// The upright bounds of the marks (a stroke's brush radius included) after `transform`.
    private func contentBounds(_ ids: Set<String>, texts: [String: InkBounds], transform: Affine) -> InkBounds? {
        guard let drawing else { return nil }
        var boxes: [Pt] = []
        for s in drawing.inkStrokes {
            guard let id = s.markId, ids.contains(id), let samples = s.samples else { continue }
            let affine = InkAffine.compose(transform, canvasAffine(s, drawing))
            guard let b = InkBounds.of(InkGeometry.strokePoints(samples, affine)) else { continue }
            let radius = (s.brush.map(InkGeometry.brushWidth) ?? 4) / 2 * Float(hypot(affine.b, affine.d))
            boxes += b.inflated(radius).corners
        }
        for (id, r) in texts where ids.contains(id) {
            let moved = InkAffine.apply(transform, r.left, r.top)
            let dx = moved.x - r.left, dy = moved.y - r.top
            boxes += InkBounds(left: r.left + dx, top: r.top + dy, right: r.right + dx, bottom: r.bottom + dy).corners
        }
        return InkBounds.of(boxes)
    }

    /// The one ink everything selected is written in, or nil when the selection is mixed.
    private func inkOf(_ ids: Set<String>) -> InkChoice? {
        guard let drawing else { return nil }
        var found: InkChoice?
        var first = true
        func take(_ ink: InkChoice) -> Bool {
            if first { found = ink; first = false; return true }
            return found == ink
        }
        for s in drawing.inkStrokes {
            guard let id = s.markId, ids.contains(id), let brush = s.brush else { continue }
            if !take(brush.customInk.map(InkChoice.custom) ?? .named(brush.colour)) { return nil }
        }
        for b in drawing.textBlocks where ids.contains(b.id) && !b.tombstone { if !take(.named(b.style.colour)) { return nil } }
        return found
    }

    package func clearSelection() {
        selection = nil
        waiting = []
        if !thicknessPreview.isEmpty { previewThickness(nil) }
        if drag != nil { drag = nil; drawing?.setOverlay { $0.moving = []; $0.affine = InkAffine.identity }; redraw() }
        changed()
    }

    /// Back to nothing: the note changed.
    func reset() {
        erase = nil; padGesture = nil; lasso = []; pastePrompt = nil; busy = false; thicknessPreview = [:]
        clearSelection()
    }

    // MARK: The box, for the pad's pen and the mouse (E.2)

    /// The resting box (content padded), in canvas units.
    package func box() -> InkBounds? { selection.map { SelectionBox.around($0.content, pad: Self.pad * unitsPerPoint()) } }

    /// What a point takes hold of (a handle, the inside), or nil.
    func hit(_ p: Pt) -> BoxHandle? {
        guard let rect = box() else { return nil }
        let unit = drag?.unit ?? unitsPerPoint()
        return SelectionBox.hit(rect, p.x, p.y, reach: Self.reach * unit, rotateOffset: Self.rotateOffset * unit)
    }

    /// Starts a gesture on a handle or inside the box. False (and nothing started) when the point is not on the box.
    @discardableResult func boxBegin(_ p: Pt) -> Bool {
        guard selection != nil, !readOnly(), !busy, let handle = hit(p), let rect = box() else { return false }
        pastePrompt = nil
        drag = Drag(handle: handle, rect: rect, start: p, startPoint: p, unit: unitsPerPoint())
        changed()
        return true
    }

    func boxMove(_ p: Pt) {
        guard var d = drag else { return }
        if !d.moved && hypot(p.x - d.startPoint.x, p.y - d.startPoint.y) < Self.slop * d.unit { return }
        let g = SelectionBox.gesture(d.rect, d.handle, start: d.start, now: p)
        d.moved = true; d.snapped = g.snapped; d.affine = g.affine
        drag = d
        if let s = selection {
            drawing?.setOverlay { $0.moving = s.strokes; $0.affine = g.affine }
            redraw()
        }
        changed()
    }

    /// Ends the gesture with one atomic command, or nothing if it did not move.
    func boxEnd() {
        guard let d = drag else { return }
        drag = nil
        guard d.moved, !InkAffine.isIdentity(d.affine), let s = selection, let note = noteId() else {
            drawing?.setOverlay { $0.moving = []; $0.affine = InkAffine.identity }
            redraw(); changed(); return
        }
        commitTransform(note: note, selection: s, gesture: d.affine)
    }

    /// The box and what a gesture in progress does to it, for the overlay.
    package func frame() -> InkSelectionFrame? {
        // During a gesture the box is the one it began on, so a zoom meanwhile does not make it disagree with the transform.
        guard let s = selection, let rest = drag?.rect ?? box() else { return nil }
        let affine = drag?.affine ?? InkAffine.identity
        let unit = drag?.unit ?? unitsPerPoint()
        return InkSelectionFrame(resting: rest, affine: affine, quad: SelectionBox.quad(rest, affine), texts: s.texts.values.map { SelectionBox.quad($0, affine) },
                                 rotateOffset: Self.rotateOffset * unit, dragging: drag != nil, snapped: drag?.snapped ?? false, ink: s.ink)
    }
    package var isDragging: Bool { drag != nil }
    package var isBusy: Bool { busy }

    // MARK: Mouse

    /// A click or drag start at a point in canvas units: true when the selection takes it (a handle or the inside).
    package func mouseDown(_ p: Pt) -> Bool { boxBegin(p) }
    package func mouseDragged(_ p: Pt) { boxMove(p) }
    package func mouseUp() { boxEnd() }

    // MARK: Taps

    private func padTap(_ p: Pt) {
        guard !readOnly() else { return }
        let overStroke = strokeAt(p) != nil
        let inside = selection != nil && hit(p) != nil
        switch PadTap.route(tool: tool(), selection: selection != nil && !inside, pill: pastePrompt != nil, onStroke: overStroke, clipboard: InkClipboard.hasContent) {
        case .dismiss:
            clearSelection(); pastePrompt = nil; changed()
        case .paste:
            pastePrompt = p; changed()
        case .type:
            clearSelection(); pastePrompt = nil
            typeAt(CGPoint(x: CGFloat(p.x), y: CGFloat(p.y)))
        case .none: break
        }
    }

    /// The topmost stroke within the eraser's reach of a canvas point.
    private func strokeAt(_ p: Pt) -> String? {
        guard let drawing else { return nil }
        let geometry = drawing.geometry
        for s in drawing.inkStrokes.reversed() {
            guard let id = s.markId, let samples = s.samples, !drawing.overlay.hidden.contains(id), !geometry.hidden.contains(s.sheetId) else { continue }
            if InkGeometry.hitsStroke(p.x, p.y, radius: 6 * unitsPerPoint(), samples, canvasAffine(s, drawing)) { return id }
        }
        return nil
    }

    // MARK: The note changed under the selection

    /// Call whenever the shown note or its marks may have changed (a reload, a merge, an undo).
    package func drawingChanged() {
        let note = noteId()
        if note != shownNote {
            let switched = shownNote != nil
            shownNote = note
            if switched { reset(); return }
        }
        guard let drawing else { return }
        // A reload replaces the drawing and its overlay: a gesture still in progress keeps showing what it does.
        if let e = erase, !e.hit.isEmpty { drawing.setOverlay { $0.hidden.formUnion(e.hit) } }
        if let d = drag, d.moved, let s = selection { drawing.setOverlay { $0.moving = s.strokes; $0.affine = d.affine } }
        if !thicknessPreview.isEmpty { drawing.setOverlay { $0.hidden.formUnion(thicknessPreview.keys) } }
        // An edit of ours is still being saved and read again: the strokes here are the old ones, so nothing is refitted from them.
        if busy { return }
        if !waiting.isEmpty {
            let live = liveIds(drawing)
            if waiting.isSubset(of: live) { let ids = waiting; waiting = []; select(ids) }
            return
        }
        guard let s = selection, drag == nil else { return }
        let live = liveIds(drawing)
        if !s.ids.isSubset(of: live) { clearSelection(); return }
        // The saved note has caught up with a move: fit the box to what is there now.
        let rects = freeTexts()
        let texts = s.texts.reduce(into: [String: InkBounds]()) { $0[$1.key] = rects[$1.key] ?? $1.value }
        if let content = contentBounds(s.ids, texts: texts, transform: InkAffine.identity), content != s.content || texts != s.texts {
            selection = InkSelectionState(ids: s.ids, strokes: s.strokes, content: content, texts: texts, ink: inkOf(s.ids))
            changed()
        }
    }

    /// The marks the note holds, less strokes hidden on their way out (erased or deleted, not yet read again); a stroke hidden only
    /// for the thickness preview is still there.
    private func liveIds(_ drawing: Drawing) -> Set<String> {
        var ids = Set<String>()
        for s in drawing.inkStrokes { if let id = s.markId, !drawing.overlay.hidden.contains(id) || thicknessPreview[id] != nil { ids.insert(id) } }
        for b in drawing.textBlocks where !b.tombstone { ids.insert(b.id) }
        return ids
    }

    // MARK: Commands (each one a single command, so one undo step)

    /// Runs `work` on the library's worker against the note's fresh snapshot and submits the commands it makes (one gesture: more than
    /// one is grouped as one undo step), then publishes the snapshot (text) and, with `reload`, reads the note again so the view shows
    /// the saved state. A new gesture waits for that read.
    private func submit(note: String, reload: Bool, work: @escaping @Sendable (Note, NoteSnapshot) throws -> [Command],
                        failed: @escaping @MainActor () -> Void = {}, done: @escaping @MainActor () -> Void = {}) {
        guard let model else { failed(); return }
        if reload { busy = true; reads += 1 }
        let read = reads
        let made = WorkerBox<[String]>([])
        model.editNote(id: note, work: { handle in
            var submitted: [String] = []
            for command in try work(handle, try handle.snapshot()) {
                _ = try handle.submit(command: command)
                submitted.append(command.operationId)
            }
            made.set(submitted)
        }, completion: { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let snapshot):
                if made.get().count > 1 { groupHistory(made.get()) }
                model.publishText(snapshot)
                if reload {
                    model.reloadInPlace(id: note) { [weak self] _ in
                        guard let self else { return }
                        // An overdue read leaves a newer edit waiting for its own.
                        if reads == read { busy = false; thicknessPreview = [:] }
                        drawingChanged(); changed()
                    }
                }
                done()
            case .failure(let error):
                if self.reads == read { self.busy = false }
                failed()
                self.onError(error)
            }
        })
        // A read that never answers must not hold the pen off for good. A newer edit has its own wait, which this one leaves alone.
        if reload { DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in MainActor.assumeIsolated { if self?.reads == read { self?.busy = false } } } }
    }

    private func placement(_ drawing: Drawing) -> [String: CGPoint] {
        var out: [String: CGPoint] = [:]
        for page in drawing.geometry.pages { out[page.sheetId] = page.rect.origin }
        return out
    }

    private func commitTransform(note: String, selection s: InkSelectionState, gesture: Affine) {
        guard let drawing else { return }
        let ids = s.ids
        let place = placement(drawing)
        let first = CGPoint.zero
        // What the box will be once saved, so it does not jump while the note is read again.
        let rects = s.texts
        if let content = contentBounds(ids, texts: rects, transform: gesture) {
            let moved = rects.mapValues { r -> InkBounds in
                let p = InkAffine.apply(gesture, r.left, r.top)
                return InkBounds(left: p.x, top: p.y, right: p.x + r.width, bottom: p.y + r.height)
            }
            selection = InkSelectionState(ids: ids, strokes: s.strokes, content: content, texts: moved, ink: s.ink)
        }
        changed()
        let places = drawing.sketchPlaces
        submit(note: note, reload: true, work: { _, stored in
            let sketch = try SketchInk(stored, ids: ids, places: places)
            var snapshot = stored; snapshot.strokes += sketch.strokes
            let strokes = snapshot.strokes.filter { ids.contains($0.id) && !$0.tombstone }
            let texts = snapshot.textBlocks.filter { ids.contains($0.id) && !$0.tombstone }
            guard strokes.count + texts.count == ids.count else { throw InkEditError.stale }
            var mutations: [MarkMutation] = [], deps = Set<String>()
            for stroke in strokes {
                guard snapshot.sheets.contains(where: { $0.id == stroke.sheetId }) else { throw InkEditError.stale }
                let p = place[stroke.sheetId] ?? first
                let local = InkAffine.local(gesture: gesture, origin: (Double(p.x), Double(p.y)))
                let next = InkAffine.compose(local, stroke.transform)
                guard InkAffine.isValid(next) else { throw InkEditError.badTransform }
                mutations.append(.transformStroke(markId: stroke.id, base: NotebookController.base(stroke.head), transform: next))
                deps.insert(stroke.head.operationId)
            }
            for block in texts {
                // Free text is drawn upright at its corner: the corner follows the gesture, the words stay as they are.
                let p = place[block.sheetId] ?? first
                let x = Double(block.originX) + block.transform.tx + Double(p.x), y = Double(block.originY) + block.transform.ty + Double(p.y)
                let moved = InkAffine.apply(gesture, Float(x), Float(y))
                let next = InkAffine.compose(InkAffine.translation(Double(moved.x) - x, Double(moved.y) - y), block.transform)
                guard InkAffine.isValid(next) else { continue }
                mutations.append(.transformText(markId: block.id, base: NotebookController.base(block.head), transform: next))
                deps.insert(block.head.operationId)
            }
            return try sketch.commands(mutations, after: deps)
        }, failed: { [weak self] in
            self?.drawing?.setOverlay { $0.moving = []; $0.affine = InkAffine.identity }
            self?.redraw(); self?.drawingChanged()
        })
    }

    /// One Style-panel change on everything selected: one command, one undo step.
    package func style(_ change: StyleChange) {
        guard let s = selection, !readOnly(), !busy, let note = noteId() else { previewThickness(nil); return }
        let ids = s.ids
        let places = drawing?.sketchPlaces ?? [:]
        submit(note: note, reload: true, work: { _, stored in
            let sketch = try SketchInk(stored, ids: ids, places: places)
            var snapshot = stored; snapshot.strokes += sketch.strokes
            var mutations: [MarkMutation] = [], deps = Set<String>()
            for stroke in snapshot.strokes where ids.contains(stroke.id) && !stroke.tombstone {
                let brush = StyleRules.brush(stroke.brush, change)
                if brush == stroke.brush { continue }
                mutations.append(.restyleStroke(markId: stroke.id, base: NotebookController.base(stroke.head), brush: brush))
                deps.insert(stroke.head.operationId)
            }
            for block in snapshot.textBlocks where ids.contains(block.id) && !block.tombstone {
                let style = StyleRules.text(block.style, change)
                if style == block.style { continue }
                mutations.append(.restyleText(markId: block.id, base: NotebookController.base(block.head), style: style))
                deps.insert(block.head.operationId)
            }
            return try sketch.commands(mutations, after: deps)
        }, failed: { [weak self] in self?.previewThickness(nil) })
    }

    /// The thickness slider held at `factor` (nil: let go without a change): each selected stroke whose stored size would change is
    /// drawn as it would be, in place of itself. Nothing is written; `style(.scale(_))` commits, and the preview stays until the note is read again.
    package func previewThickness(_ factor: Float?) {
        guard let drawing else { thicknessPreview = [:]; return }
        let before = Set(thicknessPreview.keys)
        var next: [String: ThicknessPreview] = [:]
        if let factor, let s = selection {
            for stroke in drawing.inkStrokes {
                guard let id = stroke.markId, s.strokes.contains(id), let samples = stroke.samples, let brush = stroke.brush else { continue }
                let size = Thickness.sizeFor(brush.size, factor)
                if size == brush.size { continue }
                var thicker = brush; thicker.size = size
                let affine = canvasAffine(stroke, drawing)
                next[id] = ThicknessPreview(points: InkGeometry.strokePoints(samples, affine), width: InkGeometry.brushWidth(thicker) * Float(hypot(affine.b, affine.d)),
                                            colour: brush.colour, custom: brush.customInk, highlighter: brush.family == .highlighter)
            }
        }
        thicknessPreview = next
        let shown = Set(next.keys)
        if shown != before {
            drawing.setOverlay { $0.hidden.subtract(before.subtracting(shown)); $0.hidden.formUnion(shown) }
            redraw()
        }
        changed()
    }

    /// Delete: as one command; the marks leave the picture at once.
    package func deleteSelection() {
        guard let s = selection, !readOnly(), !busy, let note = noteId() else { return }
        let ids = s.ids
        clearSelection()
        commitDelete(note: note, ids: ids, alreadyHidden: false)
    }

    /// Deletes `ids` in one command and reads the note again, so the view shows the saved state rather than hiding strokes. With `copy`
    /// (Cut: the selection's text boxes), the same snapshot is first put on Syncr's clipboard, so a cut is one hop and one undo step.
    private func commitDelete(note: String, ids: Set<String>, alreadyHidden: Bool, copy textRects: [String: InkBounds]? = nil) {
        let strokeIds = ids.intersection(drawing?.inkStrokes.compactMap(\.markId) ?? [])
        if !alreadyHidden && !strokeIds.isEmpty { drawing?.setOverlay { $0.hidden.formUnion(strokeIds) }; redraw() }
        let place = drawing.map(placement) ?? [:]
        let clip = WorkerBox<Clip?>(nil)
        let places = drawing?.sketchPlaces ?? [:]
        submit(note: note, reload: true, work: { handle, stored in
            let sketch = try SketchInk(stored, ids: ids, places: places)
            var snapshot = stored; snapshot.strokes += sketch.strokes
            if let textRects {
                clip.set(try SelectionCommands.clip(snapshot: snapshot, ids: ids, placement: { place[$0] ?? .zero }, textRects: textRects,
                                                    samples: { try decodeSamples(blob: sketch.samples[$0] ?? handle.getSamples(markId: $0)) }))
            }
            var mutations: [MarkMutation] = [], deps = Set<String>()
            for stroke in snapshot.strokes where ids.contains(stroke.id) && !stroke.tombstone {
                mutations.append(.deleteStroke(markId: stroke.id, base: NotebookController.base(stroke.head)))
                deps.insert(stroke.head.operationId)
            }
            for block in snapshot.textBlocks where ids.contains(block.id) && !block.tombstone {
                mutations.append(.deleteText(markId: block.id, base: NotebookController.base(block.head)))
                deps.insert(block.head.operationId)
            }
            return try sketch.commands(mutations, after: deps)
        }, failed: { [weak self] in
            self?.drawing?.setOverlay { $0.hidden.subtract(strokeIds) }
            self?.redraw()
        }, done: {
            if let c = clip.get(), !c.isEmpty { InkClipboard.clip = c }
        })
    }

    // MARK: Clipboard (E.2)

    /// The selection's marks as a clip: samples, brush, transform and text, in canvas units. Reads the samples on the worker.
    private func makeClip(_ s: InkSelectionState, note: String, done: @escaping @MainActor (Clip?) -> Void) {
        guard let model, let drawing else { done(nil); return }
        let ids = s.ids, texts = s.texts, place = placement(drawing), places = drawing.sketchPlaces
        model.readNote(id: note, work: { handle -> Clip in
            var snapshot = try handle.snapshot()
            let sketch = try SketchInk(snapshot, ids: ids, places: places)
            snapshot.strokes += sketch.strokes
            return try SelectionCommands.clip(snapshot: snapshot, ids: ids, placement: { place[$0] ?? .zero }, textRects: texts,
                                              samples: { try decodeSamples(blob: sketch.samples[$0] ?? handle.getSamples(markId: $0)) })
        }, completion: { [weak self] result in
            switch result {
            case .success(let clip): done(clip.isEmpty ? nil : clip)
            case .failure(let error): self?.onError(error); done(nil)
            }
        })
    }

    package func copySelection() {
        guard let s = selection, let note = noteId() else { return }
        makeClip(s, note: note) { clip in if let clip { InkClipboard.clip = clip } }
    }

    package func cutSelection() {
        guard let s = selection, !readOnly(), !busy, let note = noteId() else { return }
        clearSelection()
        commitDelete(note: note, ids: s.ids, alreadyHidden: false, copy: s.texts)
    }

    /// A copy 24 units right and down, which becomes the selection.
    package func duplicateSelection() {
        guard let s = selection, !readOnly(), !busy, let note = noteId() else { return }
        makeClip(s, note: note) { [weak self] clip in
            guard let self, let clip else { return }
            self.add(clip, shift: Pt(Self.duplicateShift, Self.duplicateShift), sheet: nil, note: note)
        }
    }

    /// Pastes the clipboard centred at `at` (canvas units), or at the middle of the view; kept on the page that was tapped when it fits.
    package func paste(at point: Pt? = nil) {
        guard !readOnly(), !busy, let note = noteId(), let clip = InkClipboard.clip, !clip.isEmpty, let bounds = clip.bounds, let drawing else { return }
        let rect = visibleRect()
        let at = point ?? Pt(Float(rect.midX), Float(rect.midY))
        var dx = at.x - (bounds.left + bounds.right) / 2, dy = at.y - (bounds.top + bounds.bottom) / 2
        var sheet: String?
        let geometry = drawing.geometry
        if geometry.drawsPaper, let page = geometry.page(at: CGPoint(x: CGFloat(at.x), y: CGFloat(at.y))) ?? geometry.pages.first {
            sheet = page.sheetId
            let clamp = InkBounds(page.rect)
            // A bare page with ink in its margins has no sides to be pushed back inside.
            if !(geometry.isBarePage && AppPreferences.shared.values.inkInMargins), bounds.width <= clamp.width { dx = min(max(dx, clamp.left - bounds.left), clamp.right - bounds.right) }
            if bounds.height <= clamp.height { dy = min(max(dy, clamp.top - bounds.top), clamp.bottom - bounds.bottom) }
        }
        pastePrompt = nil
        add(clip, shift: Pt(dx, dy), sheet: sheet, note: note)
    }

    private func add(_ clip: Clip, shift: Pt, sheet: String?, note: String) {
        guard let drawing else { return }
        if clip.items.count > InkGeometry.maxItemsPerGesture { banner(InkEditError.tooMany.localizedDescription); return }
        let ids = clip.items.map { _ in newId() }
        let place = placement(drawing)
        let skipped = WorkerBox(0)
        waiting = Set(ids)
        submit(note: note, reload: true, work: { _, snapshot in
            let plan = try SelectionCommands.add(note: snapshot, clip: clip, shift: shift, sheetOf: { item in
                sheet ?? (snapshot.sheets.contains { $0.id == item.sheetId } ? item.sheetId : snapshot.sheets.first?.id)
            }, placement: { place[$0] ?? .zero }, ids: ids, operation: { newId() }, encode: { try encodeSamples(channels: $0) })
            skipped.set(plan.skipped)
            return plan.commands
        }, failed: { [weak self] in self?.waiting = [] }, done: { [weak self] in
            let left = skipped.get()
            if left > 0 { self?.banner(left == 1 ? "One item could not be placed here and was left out." : "\(left) items could not be placed here and were left out.") }
        })
        clearSelectionKeepingWaiting()
    }

    private func clearSelectionKeepingWaiting() {
        let keep = waiting
        clearSelection()
        waiting = keep
    }

    // MARK: Keys and clicks that end a selection

    private func updateMonitors() {
        if selection != nil {
            guard keyMonitor == nil else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let used = MainActor.assumeIsolated { self?.key(event) == true }
                return used ? nil : event
            }
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                MainActor.assumeIsolated {
                    // A click anywhere else ends the selection and goes on to whatever it was aimed at.
                    if let self, self.selection != nil, !self.ownsWindowPoint(event) { self.clearSelection() }
                }
                return event
            }
        } else {
            if let m = keyMonitor { NSEvent.removeMonitor(m) }
            if let m = mouseMonitor { NSEvent.removeMonitor(m) }
            keyMonitor = nil; mouseMonitor = nil
        }
    }

    /// Escape, Delete and ⌘C, ⌘X, ⌘D while a box is up; while text is being edited only Escape is the box's.
    private func key(_ event: NSEvent) -> Bool {
        guard !covered, selection != nil, let window = event.window, window.isKeyWindow else { return false }
        let typing = (window.firstResponder as? NSTextView)?.isEditable == true
        switch event.keyCode {
        case 53: clearSelection(); return true
        // A `where` binds only the pattern before it, so each key carries its own.
        case 51 where !typing, 117 where !typing: deleteSelection(); return true
        default: break
        }
        guard !typing, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, let chars = event.charactersIgnoringModifiers else { return false }
        switch chars {
        case "c": copySelection(); return true
        case "x": cutSelection(); return true
        case "d": duplicateSelection(); return true
        default: return false
        }
    }

    /// ⌘V on ink: the first responder is not text being edited, or a selection is up.
    func pasteFromKeyboard(responder: NSResponder?) -> Bool {
        guard InkClipboard.hasContent, !readOnly() else { return false }
        if (responder as? NSTextView)?.isEditable == true && selection == nil { return false }
        paste()
        return true
    }

}

extension SelectionCommands {
    /// The selection as a clip (copy, cut, duplicate): each stroke's samples as stored with its brush and its transform to canvas
    /// space, each free text block with its words, style, corner and the box it fills. `samples` reads a stroke's saved samples.
    static func clip(snapshot: NoteSnapshot, ids: Set<String>, placement: (String) -> CGPoint, shifts: [String: SIMD2<Float>] = [:], textRects: [String: InkBounds],
                     samples: (String) throws -> SampleChannels) throws -> Clip {
        var items: [ClipItem] = []
        for stroke in snapshot.strokes where ids.contains(stroke.id) && !stroke.tombstone {
            guard snapshot.sheets.contains(where: { $0.id == stroke.sheetId }) else { continue }
            let p = placement(stroke.sheetId), shift = shifts[stroke.id] ?? .zero
            let canvas = InkAffine.canvas(stroke: stroke.transform, origin: (Double(p.x) + Double(shift.x), Double(p.y) + Double(shift.y)))
            let channels = try samples(stroke.id)
            guard let b = InkBounds.of(InkGeometry.strokePoints(InkSamples(channels), canvas)) else { continue }
            let radius = InkGeometry.brushWidth(stroke.brush) / 2 * Float(hypot(canvas.b, canvas.d))
            items.append(.stroke(ClipStroke(sheetId: stroke.sheetId, samples: channels, brush: stroke.brush, canvas: canvas, bounds: b.inflated(radius))))
        }
        for block in snapshot.textBlocks where ids.contains(block.id) && !block.tombstone && block.role == .free {
            guard let rect = textRects[block.id] else { continue }
            let p = placement(block.sheetId)
            items.append(.text(ClipText(sheetId: block.sheetId, text: block.text, width: block.width, style: block.style,
                                        x: block.originX + Float(block.transform.tx) + Float(p.x), y: block.originY + Float(block.transform.ty) + Float(p.y), bounds: rect)))
        }
        return Clip(items: items)
    }
}
