import Foundation
import SyncrCore

/// Which mesh a `DrawStroke` holds. It is made with the mesh and copied with the stroke, so two strokes share one only when they hold the
/// very same mesh: the renderer keeps a mesh's GPU buffers by it, from one drawing to the next.
package final class MeshIdentity: Sendable {}

package struct DrawStroke: Sendable {
    package let mesh: StrokeMesh
    package let meshIdentity = MeshIdentity()
    /// An offset added to the mesh, besides its page's place. Zero for stored ink; the render checks set it.
    package var originX: Float
    package var originY: Float
    let colour: InkColour
    let highlighter: Bool
    /// The writer's own OKLCH ink, when the stroke has one (`colour` is then only a fallback).
    package var custom: Oklch? = nil
    /// The stroke this was built from and the operation it was built at, when known: a reload keeps the mesh while both match.
    package var markId: String? = nil
    package var head: String? = nil
    /// The sheet (page) it is drawn on; the renderer places it by that page's rectangle.
    package var sheetId: String = ""
    /// What the eraser and the lasso test against, held with the mesh so a pen never waits on the core: the saved samples, the stroke's
    /// own transform and its brush (tablet-tools E).
    package var samples: InkSamples? = nil
    package var transform: Affine = InkAffine.identity
    package var brush: Brush? = nil

    package init(mesh: StrokeMesh, originX: Float = 0, originY: Float = 0, colour: InkColour, highlighter: Bool, custom: Oklch? = nil, markId: String? = nil,
                 head: String? = nil, sheetId: String = "", samples: InkSamples? = nil, transform: Affine = InkAffine.identity, brush: Brush? = nil) {
        self.mesh = mesh; self.originX = originX; self.originY = originY; self.colour = colour; self.highlighter = highlighter
        self.custom = custom; self.markId = markId; self.head = head; self.sheetId = sheetId
        self.samples = samples; self.transform = transform; self.brush = brush
    }
}

/// Synthesized strokes and bounds of a stored parametric sketch, cached per `(sketchID, head)` so
/// text reflows translate GPU buffers with zero re-synthesis or re-tessellation.
package struct CachedSketch: Sendable {
    package let id: String
    package let head: String
    package let bounds: SketchRect
    package let pinned: Bool
    package let captions: [String]
    package let strokes: [DrawStroke]
    package init(id: String, head: String, bounds: SketchRect, pinned: Bool, captions: [String], strokes: [DrawStroke]) {
        self.id = id; self.head = head; self.bounds = bounds; self.pinned = pinned; self.captions = captions; self.strokes = strokes
    }
}

/// What the note view shows differently from what is stored, while an edit is in flight: strokes hidden (erased, or deleted and not yet
/// reloaded) and strokes drawn through a canvas-space transform (a move, scale or turn being dragged or just committed). A reload replaces
/// the whole `Drawing`, and this with it. `revision` rises on every change so the renderer's dry cache knows.
package struct InkOverlay: Equatable {
    package var hidden: Set<String> = []
    package var moving: Set<String> = []
    package var affine: Affine = InkAffine.identity
    /// Live anchor offset `(columnLeft, paragraphBottom)` for each text-anchored parametric sketch, keyed by sketch item ID.
    package var sketchOffsets: [String: SIMD2<Float>] = [:]
    /// Parametric sketches temporarily hidden (e.g. while replaying on the wet-ink layer).
    package var hiddenSketches: Set<String> = []
    var revision = 0
    /// Rises when strokes are shown somewhere else (`Drawing.place`).
    var placed = 0
    package var isEmpty: Bool { hidden.isEmpty && moving.isEmpty }
}

/// Mutated only on the main thread; stable ID allows progressive GPU uploads.
package final class Drawing {
    let id = UUID()
    package let title: String
    package var strokes: [DrawStroke]
    /// Cached parametric companion sketches, synthesized in anchor-relative (or canvas-pinned) coordinates.
    package var sketches: [String: CachedSketch] = [:]
    package var lowestInk: Float
    /// How far left and right the ink goes (nil: none yet): what a bare page's view may be panned out to, past its width.
    package private(set) var inkAcross: ClosedRange<Float>?
    /// Counts new strokes into the ink's reach.
    func reach(_ added: [DrawStroke]) {
        for s in added {
            lowestInk = max(lowestInk, s.originY + s.mesh.maxY)
            let (lo, hi) = (s.originX + s.mesh.minX, s.originX + s.mesh.maxX)
            inkAcross = min(inkAcross?.lowerBound ?? lo, lo)...max(inkAcross?.upperBound ?? hi, hi)
        }
    }
    /// The sheet live ink lands on (the first sheet), once known.
    package var sheetId: String?
    /// Where the paper is; `.legacy` (which draws no paper) until the snapshot says otherwise.
    package private(set) var geometry = NoteGeometry.legacy
    private var pages: [PageView] = []
    private var background: (pattern: PagePattern, spacing: Float) = (.none, 0)
    private var kind = NoteKind.note
    /// A Canvas's saved views and waypoints, from the snapshot; nil for a Note.
    package var canvas: CanvasState?
    /// Takes the page of a snapshot.
    func adopt(_ snapshot: NoteSnapshot) {
        pages = snapshot.pages; kind = snapshot.kind
        homes = InkHomes(snapshot)
        canvas = CanvasState(snapshot: snapshot)
        if let c = snapshot.canvasBackground { background = (c.pattern, c.spacing) }
        else { let s = snapshot.pageStyle?.style; background = (s?.template ?? .none, s?.spacing ?? 82.6) }
        relayout()
    }
    func relayout() {
        var next = NoteGeometry(kind: kind, pages: pages)
        // The old page is as tall as its content really is, which only the editor knows.
        if let h = legacyHeight, next.isBarePage { next.setLegacyHeight(h) }
        next.pattern = background.pattern; next.spacing = CGFloat(background.spacing)
        geometry = next
    }
    /// The old page's real height (the text and ink below the core's estimate); nil until the editor says.
    private var legacyHeight: CGFloat?
    func setLegacyHeight(_ height: CGFloat) {
        guard legacyHeight != height else { return }
        legacyHeight = height
        var next = geometry; next.setLegacyHeight(height)
        if next != geometry { geometry = next }
    }
    package var textBlocks: [TextBlockView] = []
    /// The free text boxes that are shown: those of pages that were not deleted.
    var shownFreeBlocks: [TextBlockView] { textBlocks.filter { $0.role == .free && !$0.tombstone && !geometry.hidden.contains($0.sheetId) } }
    /// Which words the ink belongs to (answers-v1 A).
    package var homes = InkHomes()
    /// Where strokes with a home are shown; one that arrives later takes its own from here.
    private var shifts: [String: SIMD2<Float>] = [:]
    /// Strokes, at the end of the drawing.
    func add(_ added: [DrawStroke]) {
        var added = added
        for i in added.indices {
            guard let id = added[i].markId else { continue }
            if let at = shifts[id] { added[i].originX = at.x; added[i].originY = at.y }
        }
        strokes.append(contentsOf: added)
        reach(added)
    }
    /// Shows each stored stroke at its shift (none: where it is stored). True when one moved.
    package func place(_ next: [String: SIMD2<Float>]) -> Bool {
        shifts = next
        var moved = false
        for i in strokes.indices {
            guard let id = strokes[i].markId else { continue }
            let at = next[id] ?? .zero
            if strokes[i].originX != at.x || strokes[i].originY != at.y { strokes[i].originX = at.x; strokes[i].originY = at.y; moved = true }
        }
        guard moved else { return false }
        lowestInk = 0; inkAcross = nil; reach(strokes)
        setOverlay { $0.placed += 1 }
        return true
    }
    /// The shifts of those of `ids` that are shown away from where they are stored.
    func shifts(of ids: Set<String>) -> [String: SIMD2<Float>] { shifts.filter { ids.contains($0.key) } }
    package private(set) var overlay = InkOverlay()
    package func setOverlay(_ change: (inout InkOverlay) -> Void) {
        var next = overlay
        change(&next)
        guard next != overlay else { return }
        next.revision = overlay.revision + 1
        overlay = next
    }
    /// The ink the lasso and the eraser act on: the stored strokes, then every sketch on show, each at its live place. A sketch's
    /// strokes carry `SketchInk.id`s and are not stored ink.
    package var inkStrokes: [DrawStroke] {
        if sketches.isEmpty { return strokes }
        return strokes + sketches.keys.sorted().filter { !overlay.hiddenSketches.contains($0) }.flatMap { key -> [DrawStroke] in
            let at = overlay.sketchOffsets[key] ?? .zero
            return (sketches[key]?.strokes ?? []).map { var s = $0; s.originX = at.x; s.originY = at.y; return s }
        }
    }
    /// Where each anchored sketch is on show.
    var sketchPlaces: [String: CGPoint] { overlay.sketchOffsets.mapValues { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) } }
    /// Where a stroke is drawn from: its own offset (the page's corner is the origin). Drawing and every hit test use this.
    package func origin(of s: DrawStroke) -> SIMD2<Float> { SIMD2(s.originX, s.originY) }
    package init(title: String, strokes: [DrawStroke], lowestInk: Float) {
        self.title = title; self.strokes = strokes; self.lowestInk = lowestInk
        reach(strokes)
    }
}

/// What storing a live stroke came to. `saved`: the note holds it now; the mesh is nil, with the reason, when it could not be made.
/// `alreadyInNote`: an earlier write stored it (or it was deleted there on purpose); this one changed nothing.
package enum LiveWrite {
    case saved(DrawStroke?, renderError: String?)
    case alreadyInNote
}

package typealias PrepareStroke = @Sendable (Note, StrokeCommit, SheetView, SampleChannels) throws -> DrawStroke

/// UI-owned model. Tessellation is serial background work; callbacks are main-thread only.
/// Originals are never opened by core: copy, validate in staging, then publish.
@MainActor package final class LibraryModel {
    package var notebookIndex = NotebookIndex()
    package private(set) var notes: [NoteSummary] = []
    private(set) var notebooks: [NotebookSummary] = []
    /// Every note deleted here: sync never asks for one or takes it back.
    package private(set) var gone: Set<String> = []
    /// Notes the phone kept after they were deleted here, until each is opened or put away.
    package private(set) var kept: Set<String> = []
    /// A note was just deleted here for good, to be told to the phone.
    var onDelete: ((GoneNote) -> Void)?
    /// IDs of notes created on this Mac. An imported copy of one the library no longer holds is refused (`admit`).
    package private(set) var owned: Set<String> = []
    /// Every live note, archived ones included (`notes` leaves archived ones out). Sync and writability use this.
    private(set) var liveIds: Set<String> = []
    /// A note was committed on this Mac (typing, ink, companion, pad, rename, menu import). Main thread. Operations merged from a
    /// phone are not reported here: the phone already holds them, so nothing is announced back.
    var onCommit: ((String) -> Void)?
    /// A stroke made here (the mouse's pen, or the phone's on the pad) is in its note. Main thread; never for what sync brought.
    var onStroke: ((StrokeCommit) -> Void)?
    package private(set) var drawing: Drawing?
    /// The snapshot `openAsync` or `reloadInPlace` just loaded for `shownNote`, so observers do not reopen the same file.
    package private(set) var shownSnapshot: NoteSnapshot?
    package private(set) var loading = false
    /// A reload in place is reading the shown note: its drawing is not the note's yet and must not be remembered.
    private var reloading = false
    /// Bumped whenever the shown note is (re)opened or cleared; a live commit written under an older
    /// generation is already part of whatever reload followed it.
    package private(set) var generation = 0
    /// The note `drawing` belongs to (set as soon as it is opened, before its strokes arrive).
    package private(set) var shownNote: String?
    /// The shown note when it has fixed pages and so is not opened (`drawing` stays nil); the note view says so.
    package private(set) var refusedNote: String?
    private struct CachedDrawing { var sequence: UInt64; var snapshot: NoteSnapshot; var drawing: Drawing }
    private var drawingCache: [String: CachedDrawing] = [:]
    private var cacheOrder: [String] = []
    private static let cacheLimit = 12
    package var onChange: (() -> Void)?
    package var error: String?
    package private(set) var folder: URL
    package private(set) var library: SyncrLibrary?
    package let worker = DispatchQueue(label: "dev.syncr.mac.tessellation", qos: .userInitiated)
    /// Heavy import work (copy and validate a note) that must not wait behind, or hold up, live ink.
    let importQueue = DispatchQueue(label: "dev.syncr.mac.import", qos: .utility)
    /// The last pass over many notes asked for; the next starts when it ends (`inTurn`, in `LibraryModel+Sync`).
    var lastPass: Task<Void, Never>?
    private var loadToken: LoadToken?
    /// The step of a live stroke's write that follows the durable one: read it back and make its mesh. A property so the checks can make it
    /// fail after the stroke is stored, which the core's own failures cannot be made to do on demand.
    package var prepareStroke: PrepareStroke = LibraryModel.readBackStroke

    package init(folder: URL? = nil) {
        self.folder = folder ?? ProcessInfo.processInfo.environment["SYNCR_MAC_LIBRARY_FOLDER"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Syncr", isDirectory: true)
        do { try loadLibrary() } catch { self.error = error.localizedDescription }
    }

    package func setFolder(_ url: URL) {
        generation += 1
        cancelLoad(); worker.sync {} // drain closed handles before switching roots
        invalidateDrawingCache()
        library = nil; drawing = nil; shownSnapshot = nil; shownNote = nil; folder = url
        do { try loadLibrary() } catch { self.error = error.localizedDescription }
    }

    private func loadLibrary() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        library = try openLibrary(rootPath: folder.path)
        try library?.beginSession() // undo does not reach back past a quit
        owned = Self.loadOwned(appFolder)
        try refresh()
    }

    package func refresh() throws {
        guard let library else { adopt(Listing(notes: [], notebooks: [])); return }
        adopt(try Self.listing(library))
    }

    /// The library's lists. Reading them opens every note file: hundreds of milliseconds on a large library, so sync reads
    /// them on the worker and hands them to `adopt` (remaining-v1 L.5: an incoming merge must not stall the main thread).
    struct Listing: Sendable { var notes: [NoteSummary]; var notebooks: [NotebookSummary]; var gone: Set<String> = []; var kept: Set<String> = [] }
    nonisolated static func listing(_ library: SyncrLibrary) throws -> Listing {
        Listing(notes: try library.listNotes(), notebooks: try library.listNotebooks(),
                gone: Set(try library.goneNotes()), kept: Set(try library.keptNotes()))
    }
    func adopt(_ listing: Listing) {
        liveIds = Set(listing.notes.map(\.id))
        notes = listing.notes.filter { !$0.archived }
        notebooks = listing.notebooks
        gone = listing.gone
        kept = listing.kept
        error = nil
        if !drawingCache.isEmpty {
            let seqs = Dictionary(listing.notes.map { ($0.id, $0.localSequence) }, uniquingKeysWith: { a, _ in a })
            for (id, entry) in drawingCache where seqs[id] != entry.sequence {
                invalidateDrawingCache(id)
            }
        }
    }

    func invalidateDrawingCache(_ id: String? = nil) {
        if let id {
            drawingCache.removeValue(forKey: id)
            cacheOrder.removeAll { $0 == id }
        } else {
            drawingCache.removeAll()
            cacheOrder.removeAll()
        }
    }

    private func rememberDrawing(id: String, snapshot: NoteSnapshot, drawing: Drawing) {
        guard notes.first(where: { $0.id == id })?.localSequence == snapshot.localSequence else {
            invalidateDrawingCache(id)
            return
        }
        drawingCache[id] = CachedDrawing(sequence: snapshot.localSequence, snapshot: snapshot, drawing: drawing)
        cacheOrder.removeAll { $0 == id }
        cacheOrder.append(id)
        while cacheOrder.count > Self.cacheLimit {
            let evicted = cacheOrder.removeFirst()
            drawingCache.removeValue(forKey: evicted)
        }
    }

    // MARK: Ownership. Core exposes no creating author for a note (empty notes have no strokes),
    // so the Mac keeps its own record of the IDs it created. Not recorded means a phone copy.

    private var appFolder: URL { folder.appendingPathComponent(".mac", isDirectory: true) }
    var ownedFile: URL { appFolder.appendingPathComponent("owned.json") }
    nonisolated private static func loadOwned(_ dir: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("owned.json")),
              let ids = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(ids)
    }
    private func saveOwned() throws {
        try FileManager.default.createDirectory(at: appFolder, withIntermediateDirectories: true)
        try JSONEncoder().encode(owned.sorted()).write(to: ownedFile, options: .atomic)
    }
    /// Link v1: the Mac holds the primary copy of every note, so every live note is writable. `owned` stays as the
    /// record of which notes were created here.
    package func isWritable(_ id: String) -> Bool { liveIds.contains(id) }

    /// App-owned small state (session) lives beside the owned record.
    package func readState(_ name: String) -> Data? { try? Data(contentsOf: appFolder.appendingPathComponent(name)) }
    func writeState(_ name: String, _ data: Data) {
        try? FileManager.default.createDirectory(at: appFolder, withIntermediateDirectories: true)
        try? data.write(to: appFolder.appendingPathComponent(name), options: .atomic)
    }

    // MARK: Note and notebook operations. All reopen nothing: callers reload what they display.

    private func requireLibrary() throws -> SyncrLibrary {
        guard let library else { throw ViewerError.unavailable }
        return library
    }

    @discardableResult package func createNote(title: String = "Untitled", notebook: String?) throws -> String {
        try create(title: Self.clean(title, fallback: "Untitled"), notebook: notebook, kind: .note)
    }

    private func create(title: String, notebook: String?, kind: NoteKind) throws -> String {
        let library = try requireLibrary()
        let id = newId()
        // Record ownership first: a crash between the two leaves a harmless unused ID.
        owned.insert(id)
        do {
            try saveOwned()
            _ = try library.createNote(request: CreateNoteRequest(operationId: newId(), noteId: id,
                firstSheetId: newId(), title: title, notebook: notebook, kind: kind))
        } catch { owned.remove(id); try? saveOwned(); throw error }
        // The note is made either way: one that cannot take the setting answers when asked.
        let mode = AppPreferences.shared.values.newNoteAnswers.mode
        if mode != CompanionStore.words.defaultSettings.mode, let note = try? library.openNote(noteId: id) {
            var settings = CompanionStore.words.defaultSettings
            settings.mode = mode
            try? CompanionStore.saveSettings(settings, note: note)
            try? note.closeNote()
        }
        try refresh()
        onCommit?(id)
        return id
    }

    /// A canvas: one sheet at the origin and no edges, on plain paper.
    @discardableResult package func createCanvas(title: String, notebook: String?) throws -> String {
        try create(title: Self.clean(title, fallback: "Untitled canvas"), notebook: notebook, kind: .canvas)
    }

    /// "Untitled canvas", then "Untitled canvas 2", ...: the first name no live note has.
    package func nextUntitledCanvas() -> String {
        let taken = Set(notes.map { $0.title.lowercased() })
        if !taken.contains("untitled canvas") { return "Untitled canvas" }
        var n = 2
        while taken.contains("untitled canvas \(n)") { n += 1 }
        return "Untitled canvas \(n)"
    }

    private static func clean(_ text: String, fallback: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    /// Metadata command on a note: base and dependency are the note's current metadata head.
    private func submitMetadata(_ id: String, _ body: (Base) -> CommandBody) throws {
        let library = try requireLibrary()
        let resume = pauseLoad(); defer { resume?() }
        let note = try library.openNote(noteId: id)
        defer { try? note.closeNote() }
        let head = try note.snapshot().metadataHead
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [head.operationId], body: body(NotebookController.base(head))))
        try refresh()
        onCommit?(id)
    }

    package func renameNote(id: String, title: String) throws {
        guard isWritable(id) else { throw ViewerError.readOnly }
        let name = Self.clean(title, fallback: "Untitled")
        try submitMetadata(id) { .renameNote(title: name, base: $0) }
    }

    func moveNote(id: String, to notebook: String?) throws {
        guard isWritable(id) else { throw ViewerError.readOnly }
        try submitMetadata(id) { .setNotebook(notebook: notebook, base: $0) }
    }

    /// For good: the file goes here and, at the next connection, from the phone.
    package func deleteNote(id: String) throws {
        let library = try requireLibrary()
        let resume = pauseLoad(); defer { resume?() }
        let gone = try library.deleteNoteForever(noteId: id)
        onDelete?(gone)
        try forget(id)
    }

    /// The phone deleted this note. On the main thread from the worker's last job to the lists, so nothing is typed between
    /// what the caller saved and the judgement.
    func applyPeerDelete(_ delete: GoneNote) throws -> PeerDelete {
        let library = try requireLibrary()
        let resume = pauseLoad(); defer { resume?() }
        let outcome = try library.applyPeerDelete(delete: delete)
        if outcome == .removed { try forget(delete.id) }
        return outcome
    }

    private func forget(_ id: String) throws {
        invalidateDrawingCache(id)
        if owned.remove(id) != nil { try saveOwned() }
        try refresh()
    }

    /// The phone kept notes deleted here: takes back the records of those deletes, so they can be installed again.
    func takeBack(_ ids: [String]) throws -> [String] {
        let library = try requireLibrary()
        let taken = try ids.filter { try library.takeBackNote(noteId: $0) }
        try refresh()
        return taken
    }

    package func dismissKept(id: String) throws {
        try requireLibrary().dismissKept(noteId: id)
        try refresh()
    }

    /// The deletes made here that the phone is to be told of.
    func deletesToSend() throws -> [GoneNote] { try requireLibrary().deletesToSend() }

    func createNotebook(name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ViewerError.badName }
        try requireLibrary().createNotebook(name: name)
        try refresh()
    }

    private func members(of notebook: String) -> [NoteSummary] { notes.filter { $0.notebook == notebook } }

    /// Core rewrites every member note.
    func renameNotebook(_ old: String, to new: String) throws {
        let new = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !new.isEmpty else { throw ViewerError.badName }
        let affected = members(of: old).map(\.id)
        let resume = pauseLoad(); defer { resume?() }
        try requireLibrary().renameNotebook(oldName: old, newName: new)
        try refresh()
        affected.forEach { onCommit?($0) }
    }

    /// Notes move to the Inbox first (core only removes an empty registry entry).
    func deleteNotebook(_ name: String) throws {
        let library = try requireLibrary()
        for note in members(of: name) { try moveNote(id: note.id, to: nil) }
        try library.deleteNotebook(name: name)
        try refresh()
    }

    /// Stop showing the current note.
    package func clearDrawing() { generation += 1; cancelLoad(); drawing = nil; shownSnapshot = nil; shownNote = nil; refusedNote = nil; error = nil; onChange?() }

    func cancelLoad() { loadToken?.cancel(); loadToken = nil; loading = false; reloading = false }

    /// Stops reads of the notes so a command can run alone. The returned call starts again whatever was cut short for the shown note
    /// (a load or a reload), if the note is still there.
    private func pauseLoad() -> (() -> Void)? {
        let id = shownNote, wasLoading = loading, wasReloading = reloading
        cancelLoad(); worker.sync {}
        guard let id, wasLoading || wasReloading else { return nil }
        return { [self] in
            guard shownNote == id, notes.contains(where: { $0.id == id }) else { return }
            if wasLoading { openAsync(id: id) } else { reloadInPlace(id: id) }
        }
    }

    /// The shown note has fixed pages: nothing is drawn and the note view says so. Open, `openAsync` and a reload all end here.
    private func refuse(_ id: String) { refusedNote = id; drawing = nil; shownSnapshot = nil; error = nil; loading = false }

    /// Synchronous path for disposable fixture checks only; the GUI uses openAsync.
    package func open(id: String) throws {
        guard let library else { throw ViewerError.unavailable }
        generation += 1
        cancelLoad(); worker.sync {}
        let note = try library.openNote(noteId: id)
        defer { try? note.closeNote() }
        let snapshot = try note.snapshot()
        shownNote = id
        shownSnapshot = nil
        if snapshot.hasFixedPages { refuse(id); return }
        refusedNote = nil
        let sheets = Dictionary(uniqueKeysWithValues: snapshot.sheets.map { ($0.id, $0) })
        let strokes = try snapshot.strokes.filter { !$0.tombstone }.map { try Self.stroke($0, note: note, sheets: sheets) }
        drawing = Drawing(title: snapshot.title, strokes: strokes,
                          lowestInk: strokes.map { $0.originY + $0.mesh.maxY }.max() ?? 0)
        drawing?.sheetId = snapshot.sheets.first?.id
        drawing?.sketches = Self.sketches(snapshot)
        drawing?.adopt(snapshot)
        drawing?.textBlocks = snapshot.textBlocks
        error = nil
    }

    package func openAsync(id: String) {
        generation += 1
        cancelLoad(); shownNote = id; refusedNote = nil; error = nil
        guard let library else { drawing = nil; shownSnapshot = nil; error = ViewerError.unavailable.localizedDescription; onChange?(); return }
        if let cached = drawingCache[id],
           let currentSeq = notes.first(where: { $0.id == id })?.localSequence,
           cached.sequence == currentSeq {
            cacheOrder.removeAll { $0 == id }
            cacheOrder.append(id)
            cached.drawing.relayout()
            drawing = cached.drawing
            shownSnapshot = cached.snapshot
            loading = false
            onChange?()
            return
        }
        drawing = nil; shownSnapshot = nil
        let token = LoadToken(); loadToken = token; loading = true
        worker.async { [weak self] in
            do {
                if token.cancelled { return }
                let note = try library.openNote(noteId: id)
                defer { try? note.closeNote() }
                let snapshot = try note.snapshot()
                if snapshot.hasFixedPages {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !token.cancelled else { return }
                        self.refuse(id); self.onChange?()
                    }
                    return
                }
                let sheets = Dictionary(uniqueKeysWithValues: snapshot.sheets.map { ($0.id, $0) })
                let sketches = Self.sketches(snapshot)
                DispatchQueue.main.async { [weak self] in
                    guard let self, !token.cancelled else { return }
                    let made = Drawing(title: snapshot.title, strokes: [], lowestInk: 0)
                    made.sheetId = snapshot.sheets.first?.id
                    made.sketches = sketches
                    made.adopt(snapshot)
                    made.textBlocks = snapshot.textBlocks
                    self.drawing = made
                    self.shownSnapshot = snapshot
                    self.onChange?()
                }
                guard let completed = try Self.tessellate(snapshot, of: note, sheets: sheets, token: token, deliver: { batch in
                    DispatchQueue.main.async { [weak self] in self?.append(batch, token: token) }
                }) else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, !token.cancelled else { return }
                    self.append(completed, token: token); self.loading = false
                    if let drawing = self.drawing, self.shownNote == id {
                        self.rememberDrawing(id: id, snapshot: snapshot, drawing: drawing)
                    }
                    self.onChange?()
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async { [weak self] in
                    guard !token.cancelled else { return }
                    self?.error = message; self?.loading = false; self?.onChange?()
                }
            }
        }
        onChange?()
    }

    // MARK: Reload in place

    /// Reads the note again (after a newer copy was installed) on the tessellation queue and swaps the
    /// new drawing in at once, with no empty frame in between; the old drawing stays visible until then.
    /// `swapped` runs on the main thread in the same block as the swap, with the IDs of every stroke the
    /// copy contains, live or deleted, so the caller can drop their previews before the next draw. Nothing happens if the
    /// shown note changed meanwhile. The caller keeps the viewport: this does not touch it.
    package func reloadInPlace(id: String, swapped: @escaping @MainActor (Set<String>) -> Void = { _ in }) {
        guard let library, shownNote == id, refusedNote != id else { return }
        cancelLoad()
        // The drawing about to be replaced may already be cached under the newer sequence number (the edit was published first).
        invalidateDrawingCache(id); reloading = true
        let started = generation
        let token = LoadToken(); loadToken = token
        // A merge of text (or anything but ink) leaves the strokes as they were: their meshes are kept, not rebuilt from samples.
        let kept = Dictionary((drawing?.strokes ?? []).compactMap { s in s.markId.map { ($0, s) } }, uniquingKeysWith: { a, _ in a })
        let keptSketches = drawing?.sketches ?? [:]
        worker.async { [weak self] in
            let built = Result { () -> (strokes: [DrawStroke], sketches: [String: CachedSketch], title: String, sheet: String?, ids: Set<String>, text: [TextBlockView], snapshot: NoteSnapshot) in
                let note = try library.openNote(noteId: id)
                defer { try? note.closeNote() }
                let snapshot = try note.snapshot()
                let sheets = Dictionary(uniqueKeysWithValues: snapshot.sheets.map { ($0.id, $0) })
                // Every stroke the copy knows, deleted ones included: a stroke the phone wrote and then erased
                // before this copy is tombstoned here, and its live preview must go too.
                return (try Self.rebuild(snapshot, of: note, sheets: sheets, keeping: kept, token: token),
                        Self.sketches(snapshot, keeping: keptSketches),
                        snapshot.title, snapshot.sheets.first?.id, Set(snapshot.strokes.map(\.id)), snapshot.textBlocks, snapshot)
            }
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, !token.cancelled, self.generation == started, self.shownNote == id else { return }
                self.reloading = false
                switch built {
                case .success(let b):
                    // A page restored by an undo or a merge makes the note a fixed-pages one again: refused, as on open.
                    if b.snapshot.hasFixedPages { self.generation += 1; self.refuse(id); self.onChange?(); return }
                    let new = Drawing(title: b.title, strokes: b.strokes, lowestInk: b.strokes.map { $0.originY + $0.mesh.maxY }.max() ?? 0)
                    new.sheetId = b.sheet; new.sketches = b.sketches; new.textBlocks = b.text; new.adopt(b.snapshot)
                    self.generation += 1
                    self.drawing = new; self.shownSnapshot = b.snapshot; self.loading = false; self.error = nil
                    self.rememberDrawing(id: id, snapshot: b.snapshot, drawing: new)
                    swapped(b.ids)
                    self.onChange?()
                case .failure(let error):
                    self.error = error.localizedDescription; self.onChange?()
                }
            } }
        }
    }

    // MARK: Notebook text work

    /// All note handles stay serialized with existing loads and ink commits. TextKit never waits here.
    /// A save is queued immediately; note changes queue their load behind it. Failures return to the
    /// retained editor session instead of replacing its buffer with a stale snapshot.
    package func editNote(id: String, work: @escaping @Sendable (Note) throws -> Void,
                  completion: @escaping @MainActor (Result<NoteSnapshot, Error>) -> Void) {
        guard let library, isWritable(id) else { completion(.failure(isWritable(id) ? ViewerError.unavailable : ViewerError.readOnly)); return }
        worker.async {
            let result = Result { () -> NoteSnapshot in
                let note = try library.openNote(noteId: id)
                defer { try? note.closeNote() }
                try work(note)
                return try note.snapshot()
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { if case .success = result { self.invalidateDrawingCache(id); self.onCommit?(id) }; completion(result) } }
        }
    }

    /// The note's background, from the page menu. Stored in the note, so the phone draws it too.
    package func setBackground(id: String, _ pattern: PagePattern, done: @escaping @MainActor (Error?) -> Void) {
        editNote(id: id, work: { note in
            let s = try note.snapshot()
            let body: CommandBody, head: EntityHead
            if let c = s.canvasBackground {
                head = c.head
                body = .setCanvasBackground(pattern: pattern, patternColour: c.patternColour, spacing: c.spacing, paper: c.paper, base: NotebookController.base(head))
            } else if let p = s.pageStyle {
                head = p.head
                body = .setPageStyle(sheetId: nil, template: pattern, paper: p.style?.paper, patternColour: p.style?.patternColour, spacing: p.style?.spacing, base: NotebookController.base(head))
            } else { return }
            _ = try note.submit(command: Command(operationId: newId(), dependencies: [head.operationId], body: body))
        }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let s):
                if self.shownNote == id { self.drawing?.adopt(s) }
                self.publishText(s); done(nil)
            case .failure(let e): done(e)
            }
        }
    }

    /// Reads a note on the worker with `work` (a snapshot and its samples, say), changing nothing. Works on any note, read-only ones too.
    package func readNote<T: Sendable>(id: String, work: @escaping @Sendable (Note) throws -> T, completion: @escaping @MainActor (Result<T, Error>) -> Void) {
        guard let library else { completion(.failure(ViewerError.unavailable)); return }
        worker.async {
            let result = Result { () -> T in
                let note = try library.openNote(noteId: id)
                defer { try? note.closeNote() }
                return try work(note)
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(result) } }
        }
    }

    package func readSnapshot(id: String, completion: @escaping @MainActor (Result<NoteSnapshot, Error>) -> Void) {
        readNote(id: id, work: { try $0.snapshot() }, completion: completion)
    }

    package func publishText(_ snapshot: NoteSnapshot) {
        if shownNote == snapshot.noteId {
            drawing?.textBlocks = snapshot.textBlocks
            drawing?.canvas = CanvasState(snapshot: snapshot)
            drawing?.homes = InkHomes(snapshot)
            shownSnapshot = snapshot
        }
        if let i = notes.firstIndex(where: { $0.id == snapshot.noteId }) { notes[i].localSequence = snapshot.localSequence }
        if shownNote == snapshot.noteId, let drawing, !loading, !reloading {
            rememberDrawing(id: snapshot.noteId, snapshot: snapshot, drawing: drawing)
        } else {
            invalidateDrawingCache(snapshot.noteId)
        }
        onChange?()
    }

    package func drainNotebookWork(_ done: @escaping @MainActor () -> Void) {
        worker.async { DispatchQueue.main.async { MainActor.assumeIsolated { done() } } }
    }

    // MARK: Live ink commit

    /// Writes a reassembled live stroke into a writable note on the tessellation queue (serial with
    /// loads and metadata edits, so the note is never opened twice). `completion` runs on the main thread.
    /// It fails only when nothing was written: the note is then unchanged, and a retry is judged afresh.
    /// Once the stroke is stored the result is a success, whatever happens to its mesh: durable and ready to draw
    /// are separate (`LiveWrite`), so a stroke the note holds is never reported as failed.
    /// Asked at the lift of whoever measures the page: the work that gives the stroke its home. It runs on the writing thread
    /// after the stroke is stored and answered, so the pen never waits for it.
    var inkHome: ((StrokeCommit) -> (@Sendable (SyncrLibrary, DrawStroke) -> Void)?)?
    /// A home was saved after its stroke.
    func homed(_ note: String) { invalidateDrawingCache(note); onCommit?(note) }

    package func appendLiveStroke(_ commit: StrokeCommit, completion: @escaping @MainActor (Result<LiveWrite, Error>) -> Void) {
        guard let library, isWritable(commit.noteId) else {
            completion(.failure(library == nil ? ViewerError.unavailable : ViewerError.readOnly)); return
        }
        let prepare = prepareStroke, home = inkHome?(commit)
        worker.async {
            let result = Result { try Self.write(commit, library: library, prepare: prepare) }
            DispatchQueue.main.async { MainActor.assumeIsolated { if case .success(.saved) = result { self.invalidateDrawingCache(commit.noteId); self.onCommit?(commit.noteId); self.onStroke?(commit) }; completion(result) } }
            if case .success(.saved(let made?, _)) = result { home?(library, made) }
        }
    }

    nonisolated private static func write(_ commit: StrokeCommit, library: SyncrLibrary, prepare: PrepareStroke) throws -> LiveWrite {
        let note = try library.openNote(noteId: commit.noteId)
        defer { try? note.closeNote() }
        // Not a snapshot, which lifts every stroke across the binding.
        let stored = try note.strokeTarget(markId: commit.strokeId)
        // The same stroke ID again (the phone sends a stroke again when a drop cost it the confirmation, even across a Mac restart):
        // it is in the note once, or it was deleted there on purpose and stays deleted.
        if stored.known { return .alreadyInNote }
        let channels = try decodeSamples(blob: commit.samples)
        // The page's corner is the origin: the ink lands on the sheet it was sent to, as it is.
        guard let sheet = stored.sheets.first(where: { $0.id == commit.sheetId }) else { throw ViewerError.unknownSheet }
        let operation = newId()
        _ = try note.submit(command: Command(operationId: operation, dependencies: [sheet.creationOperationId],
            body: .marks(mutations: [.addStroke(markId: commit.strokeId, sheetId: sheet.id, samples: commit.samples, brush: commit.brush)])))
        // From here the stroke is in the note. Making its mesh can still fail; that is reported beside the stroke, never instead of it.
        do {
            var made = try prepare(note, commit, sheet, channels)
            made.head = operation   // what the stroke was stored at, so a reload keeps this mesh while nothing has edited the stroke
            return .saved(made, renderError: nil)
        } catch { return .saved(nil, renderError: error.localizedDescription) }
    }

    /// Adds a freshly written stroke to the shown note (main thread, same block as removing its preview).
    func insert(_ stroke: DrawStroke) {
        guard let drawing else { return }
        drawing.add([stroke])
        onChange?()
    }

    package enum Install: Equatable {
        /// The note is not on screen (or is still opening): opening it reads the stroke from the file, after this write.
        case notShown
        /// The shown drawing already holds it.
        case present
        case inserted
        /// The note holds it, the drawing does not and there is no mesh to add: read the note again.
        case needsReload
    }

    /// Puts a stroke the note now holds into the shown drawing, unless it is already there (main thread, in the block that removes its preview).
    /// `written` is `generation` when the write was queued. If it has not moved no reload has run since and the stroke is added as it always was.
    /// If it has, a reload that was queued before the write may have read the note without the stroke, so the drawing is asked instead.
    package func install(noteId: String, markId: String, _ stroke: DrawStroke?, writtenAt written: Int) -> Install {
        guard shownNote == noteId, drawing != nil else { return .notShown }
        if generation == written, let stroke { insert(stroke); return .inserted }
        if loading { return .notShown }
        if drawing?.strokes.contains(where: { $0.markId == markId }) == true { return .present }
        if let stroke { insert(stroke); return .inserted }
        return .needsReload
    }

    private func append(_ strokes: [DrawStroke], token: LoadToken) {
        guard !token.cancelled, let drawing else { return }
        drawing.add(strokes)
        onChange?()
    }
}

package enum ViewerError: Error, LocalizedError {
    case unavailable, unknownSheet, invalidSource, notNewer, unmanagedDestination, readOnly, badName, macNote
    package var errorDescription: String? {
        switch self {
        case .unavailable: "The library folder cannot be reached. Check it is still there, or choose it again in Settings."
        case .unknownSheet: "That page is no longer in the note. Open the note again."
        case .invalidSource: "This is not a Syncr note or canvas. Choose a .snote or .scanvas file."
        case .notNewer: "This Mac already has this note, as new or newer. Nothing changed."
        case .unmanagedDestination: "Another file is in the way in the library folder. Move it, then try again."
        case .readOnly: "This note is no longer in the library. Open another one."
        case .badName: "A name cannot be empty. Type one."
        case .macNote: "This note was made on this Mac, so it was not replaced."
        }
    }
}
