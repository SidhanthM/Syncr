//! The old bin and the records of deletes. Earlier builds moved a deleted note to
//! `<root>/.trash/<NOTE_ID>.<deleted_at_ms>.<ext>`; `gone.rs` empties that once, and a file that
//! could not be removed stays and still counts as deleted.
//!
//! Removing a file for good and records the note and creation IDs in `library.sqlite3`'s
//! `purged` table, so a stale creation retry gets `IdCollision` instead of recreating it.
use super::{
    SyncrLibrary,
    catalog::{Catalog, creation_retry},
    delta, lock,
};
use crate::{
    error::{collision, internal, io, storage},
    fault::crash_point,
    files,
    model::reducer::State,
    model::validation,
    store, *,
};
use rusqlite::{Connection, params};
use std::path::{Path, PathBuf};

const TRASH_DIR: &str = ".trash";

/// One file in the old bin, or on its way out of the library (`gone.rs`), described by its name alone.
pub(super) struct Trashed {
    pub(super) path: PathBuf,
    pub(super) note_id: NoteId,
    deleted_at_ms: i64,
}

impl Trashed {
    /// Parses `<NOTE_ID>.<deleted_at_ms>.<ext>` (any document extension); any other entry is ignored.
    pub(super) fn from_path(path: PathBuf) -> Option<Self> {
        if !files::is_document(&path) || !path.is_file() {
            return None;
        }
        let (note_id, ms) = path.file_stem()?.to_str()?.split_once('.')?;
        validation::id(note_id).ok()?;
        let deleted_at_ms = ms.parse().ok()?;
        Some(Trashed {
            note_id: note_id.into(),
            deleted_at_ms,
            path,
        })
    }

    /// Reads the file read-only, then removes the empty sidecars that a read-only WAL open
    /// leaves, so `.trash/` holds only the deleted files themselves.
    fn read<T>(&self, read: impl FnOnce(&Connection, State) -> CoreResult<T>) -> CoreResult<T> {
        let result = store::open(&self.path, false).and_then(|db| {
            let state = store::load(&db)?;
            read(&db, state)
        });
        files::remove_idle_sidecars(&self.path);
        result
    }
}

impl Catalog {
    /// `heads`: what the deleted copy held. Without them the delete never travels to another device.
    pub(super) fn record_purge(
        &self,
        note_id: &NoteId,
        creation: Option<OperationId>,
        heads: Option<String>,
    ) -> CoreResult<()> {
        self.db
            .execute(
                "INSERT OR REPLACE INTO purged(note_id,creation_operation_id,purged_at_ms,heads) VALUES (?1,?2,?3,?4)",
                params![note_id, creation, store::now_ms(), heads],
            )
            .map_err(storage)?;
        Ok(())
    }
    pub(super) fn is_purged(&self, note_id: &NoteId) -> CoreResult<bool> {
        self.db
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM purged WHERE note_id=?1)",
                [note_id],
                |r| r.get(0),
            )
            .map_err(storage)
    }
    fn purged(&self) -> CoreResult<Vec<NoteId>> {
        let mut statement = self
            .db
            .prepare("SELECT note_id FROM purged")
            .map_err(storage)?;
        statement
            .query_map([], |r| r.get(0))
            .map_err(storage)?
            .collect::<Result<_, _>>()
            .map_err(storage)
    }

    /// Whether a purged note still reserves this note ID or creation operation ID.
    pub(super) fn purge_reserves(
        &self,
        note_id: &NoteId,
        operation_id: &OperationId,
    ) -> CoreResult<bool> {
        self.db
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM purged WHERE note_id=?1 OR creation_operation_id=?2)",
                params![note_id, operation_id],
                |r| r.get(0),
            )
            .map_err(storage)
    }
}

impl SyncrLibrary {
    fn trash_dir(&self) -> PathBuf {
        self.root.join(TRASH_DIR)
    }

    /// The old bin's entries, from file names only (no note is opened), newest first.
    pub(super) fn scan_trash(&self) -> CoreResult<Vec<Trashed>> {
        Self::scan_dir(&self.trash_dir())
    }

    /// The documents of `dir` named as deleted ones are, newest first; none when there is no such folder.
    pub(super) fn scan_dir(dir: &Path) -> CoreResult<Vec<Trashed>> {
        let entries = match std::fs::read_dir(dir) {
            Ok(entries) => entries,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(vec![]),
            Err(e) => return Err(io(e)),
        };
        let mut result = Vec::new();
        for entry in entries {
            if let Some(trashed) = Trashed::from_path(entry.map_err(io)?.path()) {
                result.push(trashed);
            }
        }
        result.sort_by(|a, b| {
            b.deleted_at_ms
                .cmp(&a.deleted_at_ms)
                .then_with(|| a.note_id.cmp(&b.note_id))
                .then_with(|| a.path.cmp(&b.path))
        });
        Ok(result)
    }

    /// Whether the note is deleted, its file still waiting to go or gone (sync never brings it back).
    pub(super) fn is_deleted_or_purged(
        &self,
        catalog: &Catalog,
        note_id: &NoteId,
    ) -> CoreResult<bool> {
        Ok(!self.trashed(note_id)?.is_empty()
            || catalog.is_purged(note_id)?
            || self.deleting()?.iter().any(|t| t.note_id == *note_id))
    }

    fn trashed(&self, note_id: &NoteId) -> CoreResult<Vec<Trashed>> {
        let mut entries = self.scan_trash()?;
        entries.retain(|t| t.note_id == *note_id);
        Ok(entries)
    }

    /// Permanently removes one deleted file. The delete is recorded first, so a crash leaves at worst a recorded one whose
    /// file is still there (removing it again finishes it). `travel`: record what the copy held, for the other device.
    pub(super) fn remove_deleted(
        &self,
        catalog: &Catalog,
        entry: &Trashed,
        travel: bool,
    ) -> CoreResult<()> {
        let read = entry.read(|db, state| {
            let heads = travel.then(|| delta::gone_heads(db)).transpose()?;
            Ok((state.creation, heads))
        });
        let (creation, heads) = match read {
            // A note of another schema version is never removed.
            Err(e @ CoreError::UnsupportedVersion { .. }) => return Err(e),
            // Any other unreadable file is still removable; it just records no creation ID and no heads.
            Err(_) => (None, None),
            Ok((creation, heads)) => (Some(creation), heads),
        };
        let heads = heads.map(|h| store::json(&h)).transpose()?;
        catalog.record_purge(&entry.note_id, creation, heads)?;
        crash_point("gone_after_record");
        // Whole copies of it, kept from before a sync conflict was settled.
        let backups = self.root.join(store::BACKUP_DIR);
        if backups.is_dir() {
            files::remove_prefixed(&backups, &store::rebase_backup(&entry.note_id))?;
        }
        crash_point("gone_after_backups");
        files::remove_with_sidecars(&entry.path)?;
        files::sync(files::parent(&entry.path))
    }

    /// A creation retry of a deleted note, or `IdCollision` if its note ID is taken. An
    /// unreadable deleted file can't be matched by creation ID, but its file-name ID still
    /// blocks reuse; it never blocks unrelated creations.
    pub(super) fn trashed_creation_retry(
        &self,
        request: &CreateNoteRequest,
    ) -> CoreResult<Option<Receipt>> {
        for entry in self.scan_trash()? {
            let read = entry.read(|db, state| Ok((store::lookup(db, &state.creation)?, state)));
            let Ok((stored, state)) = read else {
                if entry.note_id == request.note_id {
                    return Err(collision());
                }
                continue;
            };
            if state.creation == request.operation_id {
                return creation_retry(stored, request, &self.author).map(Some);
            }
            if state.note_id == request.note_id || entry.note_id == request.note_id {
                return Err(collision());
            }
        }
        Ok(None)
    }

    /// The original receipt of a deleted note's creation. Unreadable files are skipped.
    pub(super) fn trashed_creation_receipt(
        &self,
        operation_id: &OperationId,
    ) -> CoreResult<Option<Receipt>> {
        for entry in self.scan_trash()? {
            let found = entry.read(|db, state| {
                if state.creation != *operation_id {
                    return Ok(None);
                }
                Ok(Some(
                    store::lookup(db, operation_id)?.ok_or_else(internal)?.1,
                ))
            });
            if let Ok(Some(receipt)) = found {
                return Ok(Some(receipt));
            }
        }
        Ok(None)
    }
}

/// Every note this library has deleted, whether a file of it is still waiting to go or not. A file of a note that is
/// also in the library is no delete of it.
pub(super) fn gone_notes(library: &SyncrLibrary) -> CoreResult<Vec<NoteId>> {
    let catalog = lock(&library.catalog)?;
    let mut gone = catalog.purged()?;
    gone.extend(
        library
            .scan_trash()?
            .into_iter()
            .chain(library.deleting()?)
            .map(|t| t.note_id)
            .filter(|id| !library.note_path(id, NoteKind::Note).is_file()),
    );
    gone.sort();
    gone.dedup();
    Ok(gone)
}
