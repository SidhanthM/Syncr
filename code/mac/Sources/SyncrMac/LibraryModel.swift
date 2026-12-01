import Foundation
import SyncrCore
import Darwin

/// Which mesh a `DrawStroke` holds. It is made with the mesh and copied with the stroke, so two strokes share one only when they hold the
/// very same mesh: the renderer keeps a mesh's GPU buffers by it, from one drawing to the next.
package final class MeshIdentity: Sendable {}

package struct DrawStroke: Sendable {
    package let mesh: StrokeMesh
    package let meshIdentity = MeshIdentity()
    package let originX: Float
    package let originY: Float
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

    package init(mesh: StrokeMesh, originX: Float, originY: Float, colour: InkColour, highlighter: Bool, custom: Oklch? = nil, markId: String? = nil,
                 head: String? = nil, sheetId: String = "", samples: InkSamples? = nil, transform: Affine = InkAffine.identity, brush: Brush? = nil) {
        self.mesh = mesh; self.originX = originX; self.originY = originY; self.colour = colour; self.highlighter = highlighter
        self.custom = custom; self.markId = markId; self.head = head; self.sheetId = sheetId
        self.samples = samples; self.transform = transform; self.brush = brush
    }
}

/// What the note view shows differently from what is stored, while an edit is in flight: strokes hidden (erased, or deleted and not yet
/// reloaded) and strokes drawn through a canvas-space transform (a move, scale or turn being dragged or just committed). A reload replaces
/// the whole `Drawing`, and this with it. `revision` rises on every change so the renderer's dry cache knows.
package struct InkOverlay: Equatable {
    package var hidden: Set<String> = []
    package var moving: Set<String> = []
    package var affine: Affine = InkAffine.identity
    var revision = 0
    package var isEmpty: Bool { hidden.isEmpty && moving.isEmpty }
}

/// Mutated only on the main thread; stable ID allows progressive GPU uploads.
package final class Drawing {
    let id = UUID()
    package let title: String
    package var strokes: [DrawStroke]
    package var lowestInk: Float
    /// The sheet live ink lands on (the first sheet), once known.
    package var sheetId: String?
    /// Where the paper is; `.legacy` (which draws no paper) until the snapshot says otherwise.
    package private(set) var geometry = NoteGeometry.legacy
    private var pages: [PageView] = []
    private var kind = NoteKind.note
    /// A Canvas's saved views and waypoints, from the snapshot; nil for a Note.
    package var canvas: CanvasState?
    /// Takes the pages of a snapshot, laid out in `view`.
    func adopt(_ snapshot: NoteSnapshot, view: NoteGeometry.View) {
        pages = snapshot.pages; kind = snapshot.kind
        canvas = CanvasState(snapshot: snapshot)
        relayout(view)
    }
    func relayout(_ view: NoteGeometry.View) {
        var next = NoteGeometry(kind: kind, pages: pages, view: view)
        // The old page is as tall as its content really is, which only the editor knows.
        if let h = legacyHeight, next.hasLegacyPage { next.setLegacyHeight(h) }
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
    package private(set) var overlay = InkOverlay()
    package func setOverlay(_ change: (inout InkOverlay) -> Void) {
        var next = overlay
        change(&next)
        guard next != overlay else { return }
        next.revision = overlay.revision + 1
        overlay = next
    }
    package init(title: String, strokes: [DrawStroke], lowestInk: Float) {
        self.title = title; self.strokes = strokes; self.lowestInk = lowestInk
    }
}

private final class LoadToken: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
}

/// What storing a live stroke came to. `saved`: the note holds it now; the mesh is nil, with the reason, when it could not be made.
/// `alreadyInNote`: an earlier write stored it (or it was deleted there on purpose); this one changed nothing.
package enum LiveWrite {
    case saved(DrawStroke?, renderError: String?)
    case alreadyInNote
}

package typealias PrepareStroke = @Sendable (Note, StrokeCommit, SheetView, SampleChannels) throws -> DrawStroke

/// UI-owned model. Tessellation is serial background work; callbacks are main-thread only.
/// Originals are never opened by core: copy, validate/migrate in staging, then publish.
@MainActor package final class LibraryModel {
    package var notebookIndex = NotebookIndex()
    package private(set) var notes: [NoteSummary] = []
    private(set) var notebooks: [NotebookSummary] = []
    package private(set) var deleted: [DeletedNoteSummary] = []
    /// IDs of notes created on this Mac. An imported copy of one the library no longer holds is refused (`admit`).
    package private(set) var owned: Set<String> = []
    /// Every live note, archived ones included (`notes` leaves archived ones out). Sync and writability use this.
    private(set) var liveIds: Set<String> = []
    /// A note was committed on this Mac (typing, ink, companion, pad, rename, merge). Main thread.
    var onCommit: ((String) -> Void)?
    /// Operations from the phone were merged into this note (the phone already holds them, so nothing is announced back).
    var onPeerMerge: ((String) -> Void)?
    package private(set) var drawing: Drawing?
    /// The snapshot `openAsync` or `reloadInPlace` just loaded for `shownNote`, so observers do not reopen the same file.
    package private(set) var shownSnapshot: NoteSnapshot?
    package private(set) var loading = false
    /// Bumped whenever the shown note is (re)opened or cleared; a live commit written under an older
    /// generation is already part of whatever reload followed it.
    package private(set) var generation = 0
    /// The note `drawing` belongs to (set as soon as it is opened, before its strokes arrive).
    package private(set) var shownNote: String?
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
        owned = Self.loadOwned(appFolder)
        try refresh()
        // Pre-R7 viewers used a child silo. Copy its notes into this library, never
        // move/delete originals. Identical/newer local copies simply remain in place.
        let legacy = folder.appendingPathComponent("Imported Copies")
        if fm.fileExists(atPath: legacy.path) {
            for source in try fm.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil)
                where DocumentFiles.isDocument(source) {
                do { _ = try importCopy(from: source) }
                catch ViewerError.notNewer { continue }
            }
        }
    }

    package func refresh() throws {
        guard let library else { adopt(Listing(notes: [], notebooks: [], deleted: [])); return }
        adopt(try Self.listing(library))
    }

    /// The library's lists. Reading them opens every note file: hundreds of milliseconds on a large library, so sync reads
    /// them on the worker and hands them to `adopt` (remaining-v1 L.5: an incoming merge must not stall the main thread).
    struct Listing: Sendable { var notes: [NoteSummary]; var notebooks: [NotebookSummary]; var deleted: [DeletedNoteSummary] }
    nonisolated static func listing(_ library: SyncrLibrary) throws -> Listing {
        Listing(notes: try library.listNotes(), notebooks: try library.listNotebooks(), deleted: try library.listDeletedNotes())
    }
    func adopt(_ listing: Listing) {
        liveIds = Set(listing.notes.map(\.id))
        notes = listing.notes.filter { !$0.archived }
        notebooks = listing.notebooks
        deleted = listing.deleted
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
        try refresh()
        onCommit?(id)
        return id
    }

    /// A Note of one page of the chosen size, ruled as chosen. The note is made like any other, then its first page is
    /// resized and the note's page style set; both queue behind each other on the worker, so opening it afterwards sees them.
    @discardableResult func createPagedNote(_ options: NewNoteOptions, notebook: String?) throws -> String {
        guard let extent = options.extent else { throw ViewerError.badName }
        let id = try createNote(title: options.title, notebook: notebook)
        saveNewNoteOptions(options)
        editNote(id: id, work: { note in
            guard let first = try note.snapshot().pages.first(where: { !$0.tombstone }) else { throw ViewerError.unknownSheet }
            try PageActions.resize(note, sheet: first.sheetId, width: extent.width, height: extent.height)
            try PageActions.setStyle(note, template: options.pattern, paper: options.paperColour,
                                     patternColour: options.pattern == .none ? nil : options.ruleColour, spacing: nil)
        }, completion: { [weak self] result in
            switch result {
            case .success(let snapshot): self?.publishPages(snapshot)
            case .failure(let error): self?.error = error.localizedDescription; self?.onChange?()
            }
        })
        return id
    }
    func newNoteOptions() -> NewNoteOptions {
        readState("newnote.json").flatMap { try? JSONDecoder().decode(NewNoteOptions.self, from: $0) } ?? NewNoteOptions()
    }
    private func saveNewNoteOptions(_ options: NewNoteOptions) {
        var remembered = options; remembered.title = "Untitled"
        if let data = try? JSONEncoder().encode(remembered) { writeState("newnote.json", data) }
    }

    /// Runs a page command on a note; the shown note then takes the new pages (and, for commands that change ink, reloads).
    func editPages(id: String, reloadInk: Bool = false, work: @escaping @Sendable (Note) throws -> Void,
                   completion: @escaping @MainActor (Result<Void, Error>) -> Void = { _ in }) {
        editNote(id: id, work: work, completion: { [weak self] result in
            switch result {
            case .success(let snapshot):
                self?.publishPages(snapshot)
                if reloadInk { self?.reloadInPlace(id: id) }
                completion(.success(()))
            case .failure(let error): completion(.failure(error))
            }
        })
    }

    func publishPages(_ snapshot: NoteSnapshot) {
        publishText(snapshot)
        if shownNote == snapshot.noteId { drawing?.adopt(snapshot, view: pageView(for: snapshot.noteId)); onChange?() }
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
        cancelLoad(); worker.sync {}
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

    /// Imported copies may be deleted from this Mac; the phone's original is not touched.
    package func deleteNote(id: String) throws {
        let library = try requireLibrary()
        cancelLoad(); worker.sync {}
        try library.deleteNote(noteId: id)
        try refresh()
    }

    func restoreNote(id: String) throws {
        try requireLibrary().restoreNote(noteId: id)
        try refresh()
        onCommit?(id)
    }

    func purgeNote(id: String) throws {
        try requireLibrary().purgeNote(noteId: id)
        if owned.remove(id) != nil { try saveOwned() }
        try refresh()
    }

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
        cancelLoad(); worker.sync {}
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

    /// Stop showing the current note (last tab closed).
    package func clearDrawing() { generation += 1; cancelLoad(); drawing = nil; shownSnapshot = nil; shownNote = nil; error = nil; onChange?() }

    /// Validate a standalone export in an isolated library. Handles/SQLite WAL are closed
    /// before publication; unsupported/invalid input never replaces a visible note.
    nonisolated private static func validate(_ file: URL) throws -> NoteSummary {
        let staging = try openLibrary(rootPath: file.deletingLastPathComponent().path)
        let summaries = try staging.listNotes()
        guard summaries.count == 1, let summary = summaries.first else { throw ViewerError.invalidSource }
        let note = try staging.openNote(noteId: summary.id)
        do {
            let snapshot = try note.snapshot()
            for mark in snapshot.strokes { _ = try decodeSamples(blob: note.getSamples(markId: mark.id)) }
            try note.closeNote()
        } catch { try? note.closeNote(); throw error }
        return summary
    }

    /// A copy staged in its own hidden folder and validated there. Touches nothing visible.
    struct PreparedImport: Sendable {
        let staging: URL
        let file: URL
        let summary: NoteSummary
    }

    /// The heavy part of an import (copy, open in an isolated library, decode every stroke). Touches no
    /// model state, so it can run on any thread, and it never opens the library the user is looking at.
    nonisolated private static func prepareImport(from source: URL, in folder: URL) throws -> PreparedImport {
        let fm = FileManager.default
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              DocumentFiles.isDocument(source) else { throw ViewerError.invalidSource }
        for suffix in ["-wal", "-journal"] {
            let sidecar = URL(fileURLWithPath: source.path + suffix)
            if fm.fileExists(atPath: sidecar.path), (try sidecar.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 {
                throw ViewerError.invalidSource // an active SQLite main file alone is not an export
            }
        }
        let staging = folder.appendingPathComponent(".incoming-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            let file = staging.appendingPathComponent("note.syncr")
            try fm.copyItem(at: source, to: file)
            return PreparedImport(staging: staging, file: file, summary: try validate(file))
        } catch { try? fm.removeItem(at: staging); throw error }
    }

    /// Main thread: may this copy replace what the library holds? Returns the held note it would replace.
    private func admit(_ prepared: PreparedImport) throws -> NoteSummary? {
        guard let library else { throw ViewerError.unavailable }
        if owned.contains(prepared.summary.id) { throw ViewerError.macNote }
        let existing = try library.listNotes().first { $0.id == prepared.summary.id }
        if let existing, prepared.summary.localSequence <= existing.localSequence { throw ViewerError.notNewer }
        return existing
    }

    /// The file operations of an import: backups, then one atomic rename. Every note handle must be closed
    /// first (the caller has drained the worker queue). Returns the previous copy's backup.
    nonisolated private static func publish(_ prepared: PreparedImport, in folder: URL, replacing existing: NoteSummary?) throws -> URL? {
        let fm = FileManager.default
        let incoming = prepared.summary
        // A held document keeps the file it is in, whatever its extension; a new one is named by its kind.
        let destination = DocumentFiles.file(id: incoming.id, kind: incoming.kind, in: folder)
        if existing != nil && !fm.fileExists(atPath: destination.path) {
            // Never overwrite an unmanaged filename merely because its internal ID matches.
            throw ViewerError.unmanagedDestination
        }
        // Preserve migration backups *before* publishing, so a backup-copy failure
        // cannot report failure after replacing the visible note.
        let upgrades = prepared.staging.appendingPathComponent(".backups")
        if fm.fileExists(atPath: upgrades.path) {
            let keep = folder.appendingPathComponent(".backups", isDirectory: true)
            try fm.createDirectory(at: keep, withIntermediateDirectories: true)
            for item in try fm.contentsOfDirectory(at: upgrades, includingPropertiesForKeys: nil) {
                try fm.copyItem(at: item, to: keep.appendingPathComponent("\(UUID().uuidString)-\(item.lastPathComponent)"))
            }
        }
        // Every note handle is closed. A nonempty destination WAL means this is not
        // standalone and must not be replaced; never discard journalled source data.
        let wal = URL(fileURLWithPath: destination.path + "-wal")
        if fm.fileExists(atPath: wal.path), (try wal.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 {
            throw ViewerError.unmanagedDestination
        }
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: destination.path + suffix)
            if fm.fileExists(atPath: sidecar.path) { try fm.removeItem(at: sidecar) }
        }
        var backup: URL?
        if let existing {
            let archive = folder.appendingPathComponent(".replaced", isDirectory: true)
            try fm.createDirectory(at: archive, withIntermediateDirectories: true)
            backup = archive.appendingPathComponent("\(incoming.id).\(existing.localSequence).\(UUID().uuidString).\(destination.pathExtension)")
            try fm.copyItem(at: destination, to: backup!)
        }
        // rename(2) on the same filesystem atomically replaces an existing pathname.
        // Keep the previous standalone note under .replaced for explicit recovery.
        guard Darwin.rename(prepared.file.path, destination.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return backup
    }

    /// Main thread, after `publish`: reads the library again; if that fails the previous copy is put back.
    private func finishImport(_ summary: NoteSummary, backup: URL?) throws {
        do { try refresh() } catch {
            let destination = DocumentFiles.file(id: summary.id, kind: summary.kind, in: folder)
            if let backup { _ = Darwin.rename(backup.path, destination.path) }
            else { try? FileManager.default.removeItem(at: destination) }
            try? refresh()
            throw error
        }
    }

    @discardableResult package func importCopy(from source: URL) throws -> NoteSummary {
        guard library != nil else { throw ViewerError.unavailable }
        let prepared = try Self.prepareImport(from: source, in: folder)
        defer { try? FileManager.default.removeItem(at: prepared.staging) }
        // A copy of a note the Mac already holds is merged into it by operations, never put over it.
        if liveIds.contains(prepared.summary.id) {
            try mergeSynchronously(copy: prepared.file, noteId: prepared.summary.id)
            return notes.first { $0.id == prepared.summary.id } ?? prepared.summary
        }
        let existing = try admit(prepared)
        // Stop reads of the destination and close all handles before replacing its inode.
        cancelLoad(); worker.sync {}
        let backup = try Self.publish(prepared, in: folder, replacing: existing)
        try finishImport(prepared.summary, backup: backup)
        return prepared.summary
    }

    func cancelLoad() { loadToken?.cancel(); loadToken = nil; loading = false }

    nonisolated private static func stroke(_ mark: StrokeView, note: Note, sheets: [String: SheetView]) throws -> DrawStroke {
        guard let sheet = sheets[mark.sheetId] else { throw ViewerError.invalidSource }
        let blob = try note.getSamples(markId: mark.id)
        let mesh = try tessellateStroke(samples: blob, style: defaultStrokeStyle(brush: mark.brush), transform: mark.transform)
        guard mesh.rendererVersion == meshRendererVersion() else { throw ViewerError.invalidSource }
        return DrawStroke(mesh: mesh, originX: sheet.originX, originY: sheet.originY,
                          colour: mark.brush.colour, highlighter: mesh.discardSelfOverlap, custom: mark.brush.customInk,
                          markId: mark.id, head: mark.head.operationId, sheetId: mark.sheetId,
                          samples: (try? decodeSamples(blob: blob)).map(InkSamples.init), transform: mark.transform, brush: mark.brush)
    }

    /// Synchronous path for disposable fixture checks only; the GUI uses openAsync.
    package func open(id: String) throws {
        guard let library else { throw ViewerError.unavailable }
        generation += 1
        cancelLoad(); worker.sync {}
        let note = try library.openNote(noteId: id)
        defer { try? note.closeNote() }
        let snapshot = try note.snapshot()
        let sheets = Dictionary(uniqueKeysWithValues: snapshot.sheets.map { ($0.id, $0) })
        let strokes = try snapshot.strokes.filter { !$0.tombstone }.map { try Self.stroke($0, note: note, sheets: sheets) }
        shownNote = id
        shownSnapshot = nil
        drawing = Drawing(title: snapshot.title, strokes: strokes,
                          lowestInk: strokes.map { $0.originY + $0.mesh.maxY }.max() ?? 0)
        drawing?.sheetId = snapshot.sheets.first?.id
        drawing?.adopt(snapshot, view: pageView(for: id))
        drawing?.textBlocks = snapshot.textBlocks
        error = nil
    }

    package func openAsync(id: String) {
        generation += 1
        cancelLoad(); shownNote = id; error = nil
        guard let library else { drawing = nil; shownSnapshot = nil; error = ViewerError.unavailable.localizedDescription; onChange?(); return }
        if let cached = drawingCache[id],
           let currentSeq = notes.first(where: { $0.id == id })?.localSequence,
           cached.sequence == currentSeq {
            cacheOrder.removeAll { $0 == id }
            cacheOrder.append(id)
            cached.drawing.relayout(pageView(for: id))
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
                let sheets = Dictionary(uniqueKeysWithValues: snapshot.sheets.map { ($0.id, $0) })
                DispatchQueue.main.async { [weak self] in
                    guard let self, !token.cancelled else { return }
                    let made = Drawing(title: snapshot.title, strokes: [], lowestInk: 0)
                    made.sheetId = snapshot.sheets.first?.id
                    made.adopt(snapshot, view: self.pageView(for: id))
                    made.textBlocks = snapshot.textBlocks
                    self.drawing = made
                    self.shownSnapshot = snapshot
                    self.onChange?()
                }
                var batch: [DrawStroke] = []
                var lastDelivery = Date()
                for mark in snapshot.strokes where !mark.tombstone {
                    if token.cancelled { return }
                    batch.append(try Self.stroke(mark, note: note, sheets: sheets))
                    if batch.count >= 32 || Date().timeIntervalSince(lastDelivery) >= 0.025 {
                        let completed = batch; batch = []; lastDelivery = Date()
                        DispatchQueue.main.async { [weak self] in self?.append(completed, token: token) }
                    }
                }
                let completed = batch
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

    // MARK: Page view (single, double or cover; scroll or flip), per note and per device, never in the note

    private var pageViews: [String: NoteGeometry.View]?
    package func pageView(for id: String) -> NoteGeometry.View {
        if pageViews == nil {
            let raw = readState("pageview.json").flatMap { try? JSONDecoder().decode([String: [String]].self, from: $0) } ?? [:]
            pageViews = raw.compactMapValues { v in
                guard let mode = v.first.flatMap(NoteGeometry.LayoutMode.init(rawValue:)) else { return nil }
                return NoteGeometry.View(mode: mode, flip: v.dropFirst().first == "flip")
            }
        }
        return pageViews?[id] ?? NoteGeometry.View()
    }
    func setPageView(_ view: NoteGeometry.View, for id: String) {
        _ = pageView(for: id)
        pageViews?[id] = view
        let raw = (pageViews ?? [:]).mapValues { [$0.mode.rawValue, $0.flip ? "flip" : "scroll"] }
        if let data = try? JSONEncoder().encode(raw) { writeState("pageview.json", data) }
        if shownNote == id { drawing?.relayout(view); onChange?() }
    }

    // MARK: Reload in place

    /// Reads the note again (after a newer copy was installed) on the tessellation queue and swaps the
    /// new drawing in at once, with no empty frame in between; the old drawing stays visible until then.
    /// `swapped` runs on the main thread in the same block as the swap, with the IDs of every stroke the
    /// copy contains, live or deleted, so the caller can drop their previews before the next draw. Nothing happens if the
    /// shown note changed meanwhile. The caller keeps the viewport: this does not touch it.
    package func reloadInPlace(id: String, swapped: @escaping @MainActor (Set<String>) -> Void = { _ in }) {
        guard let library, shownNote == id else { return }
        cancelLoad()
        let started = generation
        let token = LoadToken(); loadToken = token
        // A merge of text (or anything but ink) leaves the strokes as they were: their meshes are kept, not rebuilt from samples.
        let kept = Dictionary((drawing?.strokes ?? []).compactMap { s in s.markId.map { ($0, s) } }, uniquingKeysWith: { a, _ in a })
        worker.async { [weak self] in
            let built = Result { () -> (strokes: [DrawStroke], title: String, sheet: String?, ids: Set<String>, text: [TextBlockView], snapshot: NoteSnapshot) in
                let note = try library.openNote(noteId: id)
                defer { try? note.closeNote() }
                let snapshot = try note.snapshot()
                let sheets = Dictionary(uniqueKeysWithValues: snapshot.sheets.map { ($0.id, $0) })
                let marks = snapshot.strokes.filter { !$0.tombstone }
                // Every stroke the copy knows, deleted ones included: a stroke the phone wrote and then erased
                // before this copy is tombstoned here, and its live preview must go too.
                return (try marks.map { mark in
                    if let old = kept[mark.id], old.head == mark.head.operationId { return old }
                    return try Self.stroke(mark, note: note, sheets: sheets)
                }, snapshot.title,
                        snapshot.sheets.first?.id, Set(snapshot.strokes.map(\.id)), snapshot.textBlocks, snapshot)
            }
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, !token.cancelled, self.generation == started, self.shownNote == id else { return }
                switch built {
                case .success(let b):
                    let new = Drawing(title: b.title, strokes: b.strokes, lowestInk: b.strokes.map { $0.originY + $0.mesh.maxY }.max() ?? 0)
                    new.sheetId = b.sheet; new.textBlocks = b.text; new.adopt(b.snapshot, view: self.pageView(for: id))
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

    /// A standalone copy of any document in the library (the phone's included) at `destination`, by the core's own export.
    /// Opens a handle on the worker and closes it again; the library and the note are not changed.
    package func exportCopy(id: String, to destination: URL, completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        readNote(id: id, work: { _ = try $0.exportCopy(destinationPath: destination.path) }, completion: completion)
    }

    /// All note handles stay serialized with existing loads and ink commits. TextKit never waits here.
    /// A save is queued immediately; tab changes queue their load behind it. Failures return to the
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

    func publishText(_ snapshot: NoteSnapshot) {
        if shownNote == snapshot.noteId {
            drawing?.textBlocks = snapshot.textBlocks
            drawing?.canvas = CanvasState(snapshot: snapshot)
            shownSnapshot = snapshot
        }
        if let i = notes.firstIndex(where: { $0.id == snapshot.noteId }) { notes[i].localSequence = snapshot.localSequence }
        if shownNote == snapshot.noteId, let drawing, !loading {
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
    package func appendLiveStroke(_ commit: StrokeCommit, view: Viewport, completion: @escaping @MainActor (Result<LiveWrite, Error>) -> Void) {
        guard let library, isWritable(commit.noteId) else {
            completion(.failure(library == nil ? ViewerError.unavailable : ViewerError.readOnly)); return
        }
        // The page the pen came down on is read now, from the layout on screen. A note that is not shown gets the layout opening it would
        // give (its stored pages in its saved page view), built from the stored note when it is written.
        let geometry = shownNote == commit.noteId ? drawing?.geometry : nil
        let pages = pageView(for: commit.noteId)
        let prepare = prepareStroke
        worker.async {
            let result = Result { try Self.write(commit, view: view, library: library, geometry: geometry, pageView: pages, prepare: prepare) }
            DispatchQueue.main.async { MainActor.assumeIsolated { if case .success(.saved) = result { self.invalidateDrawingCache(commit.noteId); self.onCommit?(commit.noteId) }; completion(result) } }
        }
    }

    nonisolated private static func write(_ commit: StrokeCommit, view: Viewport, library: SyncrLibrary, geometry shown: NoteGeometry?, pageView: NoteGeometry.View,
                                          prepare: PrepareStroke) throws -> LiveWrite {
        let note = try library.openNote(noteId: commit.noteId)
        defer { try? note.closeNote() }
        // Not a snapshot, which lifts every stroke across the binding. The pages come only for a note with no layout on screen.
        let stored = try note.strokeTarget(markId: commit.strokeId, withPages: shown == nil)
        // The same stroke ID again (the phone sends a stroke again when a drop cost it the confirmation, even across a Mac restart):
        // it is in the note once, or it was deleted there on purpose and stays deleted.
        if stored.known { return .alreadyInNote }
        // Stored samples are local to the sheet: canvas coordinates minus its origin.
        var channels = try decodeSamples(blob: commit.samples)
        var canvas = channels
        for i in 0..<channels.x.count where commit.space == .viewRelative {
            (canvas.x[i], canvas.y[i]) = view.canvasPoint(channels.x[i], channels.y[i])
        }
        // With pages the ink belongs to the page under the pen's first point (the nearest one when it came down off the paper),
        // and its samples are relative to that page's corner. The old page and a note without pages: the sheet it was sent to.
        var place = CGPoint.zero
        var target = commit.sheetId
        let geometry = shown ?? NoteGeometry(kind: stored.kind, pages: stored.pages, view: pageView)
        if geometry.drawsPaper, !geometry.hasLegacyPage || geometry.pages.count > 1, let first = canvas.x.first, let y = canvas.y.first,
           let page = geometry.page(at: CGPoint(x: CGFloat(first), y: CGFloat(y))), stored.sheets.contains(where: { $0.id == page.sheetId }) {
            target = page.sheetId; place = page.rect.origin
        }
        guard let sheet = stored.sheets.first(where: { $0.id == target }) else { throw ViewerError.unknownSheet }
        for i in 0..<channels.x.count {
            channels.x[i] = canvas.x[i] - sheet.originX - Float(place.x); channels.y[i] = canvas.y[i] - sheet.originY - Float(place.y)
        }
        let blob = commit.space == .canvas && sheet.originX == 0 && sheet.originY == 0 && place == .zero
            ? commit.samples : try encodeSamples(channels: channels)
        let operation = newId()
        _ = try note.submit(command: Command(operationId: operation, dependencies: [sheet.creationOperationId],
            body: .marks(mutations: [.addStroke(markId: commit.strokeId, sheetId: sheet.id, samples: blob, brush: commit.brush)])))
        // From here the stroke is in the note. Making its mesh can still fail; that is reported beside the stroke, never instead of it.
        do {
            var made = try prepare(note, commit, sheet, channels)
            made.head = operation   // what the stroke was stored at, so a reload keeps this mesh while nothing has edited the stroke
            return .saved(made, renderError: nil)
        } catch { return .saved(nil, renderError: error.localizedDescription) }
    }

    /// What a live stroke is made into once it is stored: read back and tessellated exactly as a reopen would.
    nonisolated static func readBackStroke(_ note: Note, _ commit: StrokeCommit, _ sheet: SheetView, _ channels: SampleChannels) throws -> DrawStroke {
        let mesh = try tessellateStroke(samples: note.getSamples(markId: commit.strokeId),
            style: defaultStrokeStyle(brush: commit.brush), transform: Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
        guard mesh.rendererVersion == meshRendererVersion() else { throw ViewerError.invalidSource }
        return DrawStroke(mesh: mesh, originX: sheet.originX, originY: sheet.originY,
                          colour: commit.brush.colour, highlighter: mesh.discardSelfOverlap, custom: commit.brush.customInk,
                          markId: commit.strokeId, sheetId: sheet.id, samples: InkSamples(channels), brush: commit.brush)
    }

    /// Adds a freshly written stroke to the shown note (main thread, same block as removing its preview).
    func insert(_ stroke: DrawStroke) {
        guard let drawing else { return }
        drawing.strokes.append(stroke)
        drawing.lowestInk = max(drawing.lowestInk, stroke.originY + stroke.mesh.maxY)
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
        drawing.strokes.append(contentsOf: strokes)
        drawing.lowestInk = max(drawing.lowestInk, strokes.map { $0.originY + $0.mesh.maxY }.max() ?? 0)
        onChange?()
    }
}

package enum ViewerError: Error, LocalizedError {
    case unavailable, unknownSheet, invalidSource, notNewer, unmanagedDestination, readOnly, badName, macNote
    package var errorDescription: String? {
        switch self {
        case .unavailable: "Library is unavailable"
        case .unknownSheet: "The note has no such sheet"
        case .invalidSource: "Not a readable standalone Syncr note export"
        case .notNewer: "This note is older than or identical to the Mac's read-only copy"
        case .unmanagedDestination: "Existing note has an unmanaged filename; refusing replacement"
        case .readOnly: "This note is not in the library"
        case .badName: "Name cannot be empty"
        case .macNote: "A note with this ID was created on this Mac; refusing to replace it with a copy"
        }
    }
}
