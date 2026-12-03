import Foundation
import SyncrCore
import Darwin

// Standalone documents in and out. Originals are never opened by core: a copy is staged in a hidden folder, validated there and
// published by one atomic rename, with the copy it replaces kept for recovery and put back if the library cannot be read afterwards.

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
}
