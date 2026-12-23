import CryptoKit
import Foundation
import SyncrCore

// Two-way sync on the Mac. The Mac library is the primary copy: a phone copy of a note the
// Mac already has is merged into it by operations, never replaced, and an operation the reducer rejects is saved under
// `<library>/.mac/sync-conflicts/<note>/<operation>.json`. Every note handle opened here is opened, used and closed on
// the model's serial `worker` queue, like every other note edit, so a merge never races an ink commit.

/// What a merge or an install left behind, for the `have` reply and the log.
package struct SyncResult: Sendable, Equatable {
    var installed: Bool
    package var applied: Int
    var duplicates: Int
    package var rejected: Int
    var seq: UInt64
    package var digest: String
    var ops: UInt64
    /// A delta that left the note holding fewer operations from some author than the phone has: ask for the whole note.
    package var short: Bool = false
}

/// A copy of a note staged for sending to the phone.
package struct SyncExport: Sendable {
    package var file: URL
    package var size: UInt64
    var sha256: String
    var seq: UInt64
    package var digest: String
    /// `file` holds only operations (a delta), not a whole note.
    package var delta: Bool = false
    /// The newest operation per author the Mac held when it exported.
    var heads: [String: String] = [:]
}

enum SyncError: Error, LocalizedError {
    case deletedNote, unavailable
    var errorDescription: String? {
        switch self {
        case .deletedNote: "This note was deleted. Restore it first."
        case .unavailable: "The library folder cannot be reached. Check it is still there."
        }
    }
}

extension LibraryModel {
    var conflictsFolder: URL { folder.appendingPathComponent(".mac/sync-conflicts", isDirectory: true) }
    var outgoingFolder: URL { folder.appendingPathComponent(".outgoing-link", isDirectory: true) }

    /// Files under `.mac/sync-conflicts`, newest layout `<note>/<operation>.json`.
    func conflictFiles() -> [URL] {
        let fm = FileManager.default
        guard let notes = try? fm.contentsOfDirectory(at: conflictsFolder, includingPropertiesForKeys: nil) else { return [] }
        return notes.flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
            .filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
    }

    // MARK: Passes over many notes
    //
    // They run on the worker in jobs of a few milliseconds, each queued from the main thread: what the main thread drains the
    // worker for waits behind one job, never a pass over the library, and then has the notes to itself. Passes run one at a time
    // in the order asked, so their answers do too.

    private func inTurn(_ pass: @escaping @MainActor () async -> Void) {
        let before = lastPass
        lastPass = Task { await before?.value; await pass() }
    }

    /// One worker job; nil without a library.
    private func onWorker<T: Sendable>(_ work: @escaping @Sendable (SyncrLibrary) -> T) async -> T? {
        await withCheckedContinuation { (done: CheckedContinuation<T?, Never>) in
            guard let library else { done.resume(returning: nil); return }
            worker.async { done.resume(returning: work(library)) }
        }
    }

    /// `read` of each item, those answering nil left out. A change of library folder ends it with what it has.
    private func readEach<Item: Sendable, T: Sendable>(_ items: [Item], _ read: @escaping @Sendable (SyncrLibrary, Item) -> T?) async -> [T] {
        let asked = folder
        var found: [T] = [], start = 0
        while start < items.count, folder == asked {
            let from = start
            let job = await onWorker { library -> ([T], Int) in
                var made: [T] = [], next = from
                let until = DispatchTime.now() + .milliseconds(8)
                repeat { if let value = read(library, items[next]) { made.append(value) }; next += 1 } while next < items.count && DispatchTime.now() < until
                return (made, next)
            }
            guard let job else { break }
            found += job.0; start = job.1
        }
        return found
    }

    /// Operation-set digests of the given notes, read on the worker queue (closed notes are read-only).
    func syncDigests(_ ids: [String], completion: @escaping @MainActor ([String: SyncDigest]) -> Void) {
        inTurn { [self] in
            let found = await readEach(ids) { library, id -> (String, SyncDigest)? in (try? library.noteSyncDigest(noteId: id)).map { (id, $0) } }
            completion(Dictionary(found, uniquingKeysWith: { _, later in later }))
        }
    }

    /// The newest operation ID per author the Mac holds for a note, read on the worker queue. Empty when it has none.
    package func syncHeads(_ id: String, completion: @escaping @MainActor ([String: String]) -> Void) {
        guard let library else { completion([:]); return }
        worker.async {
            let heads = (try? library.noteSyncHeads(noteId: id)) ?? []
            let map = Dictionary(heads.map { ($0.authorId, $0.newestId) }, uniquingKeysWith: { max($0, $1) })
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(map) } }
        }
    }

    /// Where a phone that holds the note's operations up to `heads` still shows the strokes changed since, read on the worker queue.
    func strokePlaces(_ id: String, since heads: [String: String], completion: @escaping @MainActor ([StrokePlace]) -> Void) {
        guard let library else { return }
        worker.async {
            guard let places = try? library.noteStrokePlaces(noteId: id, heads: heads.map { AuthorHead(authorId: $0.key, newestId: $0.value) }) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(places) } }
        }
    }

    /// Every live note (archived included) as the Mac announces it to a phone.
    func syncAnnouncements(only: Set<String>? = nil, completion: @escaping @MainActor ([NoteAnnounce]) -> Void) {
        inTurn { [self] in
            let wanted = await onWorker { library -> [NoteSummary] in
                ((try? library.listNotes()) ?? []).filter { only?.contains($0.id) != false }
            } ?? []
            let out = await readEach(wanted) { library, n -> NoteAnnounce? in
                guard let d = try? library.noteSyncDigest(noteId: n.id) else { return nil }
                return NoteAnnounce(id: n.id, seq: Int64(clamping: n.localSequence), title: String(n.title.prefix(100)), digest: d.digest, ops: Int64(clamping: d.operationCount))
            }
            completion(out)
        }
    }

    /// A verified phone copy is staged at `file`: install it when the Mac lacks the note, otherwise merge its operations
    /// into the Mac's. `completion` runs on the main thread after the library was read again.
    func syncIncoming(file: URL, noteId: String, phone: String, completion: @escaping @MainActor (Result<SyncResult, Error>) -> Void) {
        guard let library else { completion(.failure(SyncError.unavailable)); return }
        if gone.contains(noteId) { completion(.failure(SyncError.deletedNote)); return }
        let finish = syncFinish(library, noteId: noteId, completion: completion)
        if liveIds.contains(noteId) {
            let conflicts = conflictsFolder
            worker.async {
                let result = Result { () -> SyncResult in
                    let note = try library.openNote(noteId: noteId)
                    defer { try? note.closeNote() }
                    return try Self.merged(try note.mergeCopy(copyPath: file.path), in: note, noteId: noteId, phone: phone, conflicts: conflicts)
                }
                finish(result)
            }
        } else {
            importQueue.async {
                let result = Result { () -> SyncResult in
                    let summary = try library.installCopy(copyPath: file.path)
                    let d = try library.noteSyncDigest(noteId: summary.id)
                    return SyncResult(installed: true, applied: 0, duplicates: 0, rejected: 0, seq: summary.localSequence, digest: d.digest, ops: d.operationCount)
                }
                finish(result)
            }
        }
    }

    /// A verified delta from the phone is staged at `file`: merge it into the note. The note must exist and be live; a delta
    /// never installs. `short` in the result means ask the phone for the whole note.
    package func syncIncomingDelta(file: URL, noteId: String, phone: String, completion: @escaping @MainActor (Result<SyncResult, Error>) -> Void) {
        guard let library else { completion(.failure(SyncError.unavailable)); return }
        if gone.contains(noteId) { completion(.failure(SyncError.deletedNote)); return }
        guard liveIds.contains(noteId) else { completion(.failure(SyncError.unavailable)); return }
        let conflicts = conflictsFolder
        let finish = syncFinish(library, noteId: noteId, completion: completion)
        worker.async {
            let result = Result { () -> SyncResult in
                let note = try library.openNote(noteId: noteId)
                defer { try? note.closeNote() }
                let delta = try note.mergeDelta(deltaPath: file.path)
                var merged = try Self.merged(delta.report, in: note, noteId: noteId, phone: phone, conflicts: conflicts)
                merged.short = !delta.complete
                return merged
            }
            finish(result)
        }
    }

    /// What ends a sync merge, to be called on the queue that ran it: the lists are read there, never on the main thread (a typed
    /// delta arrives several times a second), and the main thread then adopts them, tells the listener if anything came in, and answers.
    private func syncFinish(_ library: SyncrLibrary, noteId: String,
                            completion: @escaping @MainActor (Result<SyncResult, Error>) -> Void) -> @Sendable (Result<SyncResult, Error>) -> Void {
        { [weak self] result in
            let listing = (try? result.get()).flatMap { _ in try? Self.listing(library) }
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self else { return }
                if case .success(let r) = result {
                    if let listing { self.adopt(listing) }
                    if r.installed || r.applied > 0 { self.invalidateDrawingCache(noteId) }
                }
                completion(result)
            } }
        }
    }

    /// After a merge into the open `note`: saves what was rejected and reads what the note now holds.
    nonisolated private static func merged(_ report: MergeReport, in note: Note, noteId: String, phone: String, conflicts: URL) throws -> SyncResult {
        saveConflicts(report.rejected, noteId: noteId, phone: phone, into: conflicts)
        let d = try note.syncDigest()
        return SyncResult(installed: false, applied: Int(report.applied), duplicates: Int(report.duplicates), rejected: report.rejected.count,
                          seq: try note.snapshot().localSequence, digest: d.digest, ops: d.operationCount)
    }

    /// Merges a copy into a note the Mac has, synchronously (menu import). Returns the report.
    @discardableResult func mergeSynchronously(copy: URL, noteId: String) throws -> SyncResult {
        let library = try requireLibraryForSync()
        cancelLoad(); worker.sync {}
        let note = try library.openNote(noteId: noteId)
        defer { try? note.closeNote() }
        let result = try Self.merged(try note.mergeCopy(copyPath: copy.path), in: note, noteId: noteId, phone: "import", conflicts: conflictsFolder)
        try refresh()
        if result.applied > 0 { invalidateDrawingCache(noteId); onCommit?(noteId) }
        return result
    }

    private func requireLibraryForSync() throws -> SyncrLibrary {
        guard let library else { throw SyncError.unavailable }
        return library
    }

    /// Saves each rejected operation whole (author, payload JSON, canonical bytes as hex, reason).
    nonisolated static func saveConflicts(_ rejected: [RejectedOperation], noteId: String, phone: String, into root: URL) {
        guard !rejected.isEmpty else { return }
        let dir = root.appendingPathComponent(noteId, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for r in rejected where LinkIds.valid(r.operationId) {
            let object: [String: Any] = [
                "note_id": noteId, "operation_id": r.operationId, "author_id": r.authorId, "reason": r.reason,
                "payload_json": r.payloadJson, "canonical_hex": r.canonicalHex, "from": phone,
                "saved_at_ms": Int64(Date().timeIntervalSince1970 * 1000),
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { continue }
            try? data.write(to: dir.appendingPathComponent("\(r.operationId).json"), options: .atomic)
        }
    }

    /// A staged copy of a note for the phone: exported on the worker queue, hashed on the import queue.
    /// With `base` (the newest operation the phone holds per author) only the operations newer than it are exported, when the
    /// core finds that smaller than the note; otherwise, and without `base`, the whole note.
    package func syncExport(noteId: String, base: [String: String]? = nil, completion: @escaping @MainActor (Result<SyncExport, Error>) -> Void) {
        guard let library else { completion(.failure(SyncError.unavailable)); return }
        let outgoing = outgoingFolder
        worker.async { [importQueue] in
            let exported = Result { () -> (URL, UInt64, SyncDigest, Bool, [String: String]) in
                try FileManager.default.createDirectory(at: outgoing, withIntermediateDirectories: true)
                let file = outgoing.appendingPathComponent("\(noteId)-\(UUID().uuidString).syncr")
                let note = try library.openNote(noteId: noteId)
                defer { try? note.closeNote() }
                if let base, !base.isEmpty {
                    let heads = base.map { AuthorHead(authorId: $0.key, newestId: $0.value) }
                    if let receipt = try? note.exportDelta(heads: heads, destinationPath: file.path), receipt.anchored {
                        return (file, receipt.exportedLocalSequence, try note.syncDigest(), true, Self.headsMap(try note.syncHeads()))
                    }
                    try? FileManager.default.removeItem(at: file)
                }
                let receipt = try note.exportCopy(destinationPath: file.path)
                return (file, receipt.exportedLocalSequence, try note.syncDigest(), false, Self.headsMap(try note.syncHeads()))
            }
            importQueue.async {
                let result = Result { () -> SyncExport in
                    let (file, seq, digest, delta, heads) = try exported.get()
                    do {
                        let (size, sha) = try Self.hashFile(file)
                        return SyncExport(file: file, size: size, sha256: sha, seq: seq, digest: digest.digest, delta: delta, heads: heads)
                    } catch { try? FileManager.default.removeItem(at: file); throw error }
                }
                DispatchQueue.main.async { MainActor.assumeIsolated { completion(result) } }
            }
        }
    }

    nonisolated static func headsMap(_ heads: [AuthorHead]) -> [String: String] {
        Dictionary(heads.map { ($0.authorId, $0.newestId) }, uniquingKeysWith: { max($0, $1) })
    }

    nonisolated static func hashFile(_ url: URL) throws -> (UInt64, String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var size: UInt64 = 0
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
            hasher.update(data: data); size += UInt64(data.count)
        }
        return (size, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }
}
