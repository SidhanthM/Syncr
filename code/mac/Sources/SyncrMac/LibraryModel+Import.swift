import Foundation
import SyncrCore
import Darwin

// These functions move standalone documents in and out, and the core never opens the originals.

extension LibraryModel {
    /// A standalone copy of any document in the library (the phone's included) at `destination`, by the core's own export.
    /// Opens a handle on the worker and closes it again; the library and the note are not changed.
    package func exportCopy(id: String, to destination: URL, completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        readNote(id: id, work: { _ = try $0.exportCopy(destinationPath: destination.path) }, completion: completion)
    }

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

    /// The heavy part of an import (copy, open in an isolated library, decode every stroke). Touches no model state, so any
    /// thread is fine, and never opens the user's library.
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
            let file = staging.appendingPathComponent("note.snote") // the library scan finds it; the kind inside decides its final name
            try fm.copyItem(at: source, to: file)
            return PreparedImport(staging: staging, file: file, summary: try validate(file))
        } catch { try? fm.removeItem(at: staging); throw error }
    }

    /// Main thread: a note made here and since gone is not taken back from a copy.
    private func admit(_ prepared: PreparedImport) throws {
        guard library != nil else { throw ViewerError.unavailable }
        if owned.contains(prepared.summary.id) { throw ViewerError.macNote }
    }

    /// Publishes a note the library does not hold by one atomic rename. Every note handle must be closed first (the caller has
    /// drained the worker queue).
    nonisolated private static func publish(_ prepared: PreparedImport, in folder: URL) throws {
        let fm = FileManager.default
        let incoming = prepared.summary
        // A new document is named by its kind.
        let destination = DocumentFiles.file(id: incoming.id, kind: incoming.kind, in: folder)
        // A file the library does not list (one it refuses to read, say) is never overwritten merely because its name matches.
        if fm.fileExists(atPath: destination.path) { throw ViewerError.unmanagedDestination }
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
        guard Darwin.rename(prepared.file.path, destination.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    /// Main thread, after `publish`: reads the library again; if that fails the new file is taken out.
    private func finishImport(_ summary: NoteSummary) throws {
        do { try refresh() } catch {
            try? FileManager.default.removeItem(at: DocumentFiles.file(id: summary.id, kind: summary.kind, in: folder))
            try? refresh()
            throw error
        }
    }

    /// Main thread: takes a validated copy into the library.
    private func take(_ prepared: PreparedImport) throws -> NoteSummary {
        // A copy of a note the Mac already holds is merged into it by operations, never put over it.
        if liveIds.contains(prepared.summary.id) {
            try mergeSynchronously(copy: prepared.file, noteId: prepared.summary.id)
            return notes.first { $0.id == prepared.summary.id } ?? prepared.summary
        }
        try admit(prepared)
        // Stop reads and close all handles before the file appears.
        let resume = pauseLoad(); defer { resume?() }
        try Self.publish(prepared, in: folder)
        try finishImport(prepared.summary)
        return prepared.summary
    }

    @discardableResult package func importCopy(from source: URL) throws -> NoteSummary {
        guard library != nil else { throw ViewerError.unavailable }
        let prepared = try Self.prepareImport(from: source, in: folder)
        defer { try? FileManager.default.removeItem(at: prepared.staging) }
        return try take(prepared)
    }

    /// As above, with the heavy part off the main thread. Calls answer in the order they were made.
    func importCopy(from source: URL, done: @escaping @MainActor (Result<NoteSummary, Error>) -> Void) {
        guard library != nil else { done(.failure(ViewerError.unavailable)); return }
        let folder = folder
        importQueue.async {
            let prepared = Result { try Self.prepareImport(from: source, in: folder) }
            DispatchQueue.main.async { MainActor.assumeIsolated {
                defer { if let staging = try? prepared.get().staging { try? FileManager.default.removeItem(at: staging) } }
                done(Result {
                    let prepared = try prepared.get()
                    // The library folder was changed meanwhile: nothing is put into either.
                    guard self.folder == folder else { throw ViewerError.unavailable }
                    return try self.take(prepared)
                })
            } }
        }
    }
}
