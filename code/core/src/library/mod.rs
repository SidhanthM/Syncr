//! The library: a root directory of published `<NOTE_ID>.snote` and `.scanvas` files plus
//! `library.sqlite3` (installation author, notebook registry, records of what was deleted for good).
//! Every library operation holds the catalog mutex, so library calls are serialized; each
//! open note serializes its own writes.
//!
//! This module is the exported API. Its methods delegate to the submodule named after the
//! area they belong to. Every UniFFI export stays here because UniFFI emits metadata in
//! symbol order per codegen unit (one per module), so moving an export into a submodule
//! reorders the generated bindings.
mod catalog;
#[cfg(test)]
mod catalog_tests;
mod delta;
#[cfg(test)]
pub(crate) mod failure_tests;
mod gone;
#[cfg(test)]
mod gone_tests;
mod note;
mod notebooks;
#[cfg(test)]
mod stroke_target_tests;
pub(crate) mod sync;
#[cfg(test)]
mod sync_tests;
#[cfg(test)]
pub(crate) mod tests;
mod trash;

use crate::{
    error::{invalid, io, locked, storage, unsupported},
    files,
    model::validation,
    store, *,
};
use catalog::Catalog;
use fs2::FileExt;
use rusqlite::{Connection, OptionalExtension};
use std::{
    fs::{File, OpenOptions},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard, PoisonError, TryLockError, atomic::AtomicU8},
};

/// v1: installation (and a `notes` cache no longer made or written). v2: `notebooks` registry (names only; note
/// metadata stays authoritative for membership). v3: `purged` record of permanently
/// deleted note/creation IDs so a stale creation retry cannot recreate them. `notebook_glyphs` (a notebook's chosen glyph, this
/// device only) was added without a bump: it only adds a table, so an older build ignores it. v4: the old bin has been emptied,
/// and `purged` has the `heads` a delete travels with (`kept` is the notes a delete gave back).
const LIBRARY_VERSION: u32 = 4;
/// Every version only adds tables and one column, so this script and the check after it migrate any older library.
const LIBRARY_SCHEMA: &str = "
    CREATE TABLE IF NOT EXISTS installation(key TEXT PRIMARY KEY, value TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS notebooks(name TEXT PRIMARY KEY);
    CREATE TABLE IF NOT EXISTS notebook_glyphs(name TEXT PRIMARY KEY, glyph TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS purged(note_id TEXT PRIMARY KEY, creation_operation_id TEXT, purged_at_ms INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS kept(note_id TEXT PRIMARY KEY);";
const LIBRARY_DB: &str = "library.sqlite3";
const WRITER_LOCK: &str = ".syncr-writer.lock";

#[derive(uniffi::Object)]
pub struct SyncrLibrary {
    author: AuthorId,
    root: PathBuf,
    catalog: Mutex<Catalog>,
    // Held for the library's lifetime; open notes keep the library, and so the lock, alive.
    _lock: File,
}

impl Drop for SyncrLibrary {
    fn drop(&mut self) {
        // Release the flock on the open file description explicitly before closing the FD: on Unix,
        // a concurrent child process between fork() and exec() briefly inherits a duplicate FD and
        // would keep an implicit close-on-drop flock alive until exec closes it.
        let _ = self._lock.unlock();
    }
}

#[derive(uniffi::Object)]
pub struct Note {
    library: Arc<SyncrLibrary>,
    path: PathBuf,
    status: AtomicU8,
    runtime: Mutex<note::Runtime>,
}

/// State behind a mutex that a panic may have left half-updated. `recover` runs on the guard of
/// a poisoned mutex, before anyone else sees it, and puts the state back to what is durable.
trait Recover {
    fn recover(&mut self) {}
}

/// Locks `value`. A mutex is poisoned when a thread panicked while holding it. The panic itself
/// is already reported to its caller; refusing every later call would turn one failed
/// operation into a dead library, with no way back short of restarting the process. So the
/// state is made consistent again (`Recover`), the poison is cleared and the call proceeds.
/// Callers never see `Internal` from this function.
fn lock<T: Recover>(value: &Mutex<T>) -> CoreResult<MutexGuard<'_, T>> {
    Ok(match value.lock() {
        Ok(guard) => guard,
        Err(poisoned) => recovered(value, poisoned),
    })
}

/// [lock] without waiting: None while another thread holds `value`.
fn try_lock<T: Recover>(value: &Mutex<T>) -> CoreResult<Option<MutexGuard<'_, T>>> {
    Ok(match value.try_lock() {
        Ok(guard) => Some(guard),
        Err(TryLockError::Poisoned(poisoned)) => Some(recovered(value, poisoned)),
        Err(TryLockError::WouldBlock) => None,
    })
}

fn recovered<'a, T: Recover>(
    value: &'a Mutex<T>,
    poisoned: PoisonError<MutexGuard<'a, T>>,
) -> MutexGuard<'a, T> {
    let mut guard = poisoned.into_inner();
    guard.recover();
    value.clear_poison();
    guard
}

/// Rejects paths the core cannot use directly, such as Android SAF `content:` URIs.
fn path_input(path: &str, diagnostic: &str) -> CoreResult<()> {
    if path.is_empty() || path.starts_with("content:") {
        return Err(invalid(diagnostic));
    }
    Ok(())
}

#[uniffi::export]
pub fn open_library(root_path: String) -> CoreResult<Arc<SyncrLibrary>> {
    path_input(
        &root_path,
        "Library root must be an app-owned filesystem path",
    )?;
    let root = Path::new(&root_path);
    std::fs::create_dir_all(root).map_err(io)?;
    crate::panic_log::install(root);
    let writer = acquire_writer_lock(root)?;
    let (db, author, version) = open_catalog(root)?;
    remove_unpublished_temporaries(root)?;
    let library = Arc::new(SyncrLibrary {
        author,
        root: root.into(),
        catalog: Mutex::new(Catalog::new(db)),
        _lock: writer,
    });
    library.scan(&mut *lock(&library.catalog)?)?;
    if version < LIBRARY_VERSION && gone::empty_bin(&library)? {
        lock(&library.catalog)?
            .db
            .pragma_update(None, "user_version", LIBRARY_VERSION)
            .map_err(storage)?;
    }
    gone::finish_deletes(&library)?;
    Ok(library)
}

/// One writer per library root, across processes. Advisory: it protects cooperating core
/// instances, not against other apps.
fn acquire_writer_lock(root: &Path) -> CoreResult<File> {
    let writer = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(root.join(WRITER_LOCK))
        .map_err(io)?;
    writer.try_lock_exclusive().map_err(|error| {
        if error.kind() == std::io::ErrorKind::WouldBlock {
            locked("Library is already open by a writer")
        } else {
            io(error)
        }
    })?;
    Ok(writer)
}

/// Opens `library.sqlite3`, creating or migrating it, and returns it with the persistent
/// installation author ID and the version it was at. A newer schema is refused before anything is written.
fn open_catalog(root: &Path) -> CoreResult<(Connection, AuthorId, u32)> {
    let mut db = Connection::open(root.join(LIBRARY_DB)).map_err(storage)?;
    let version: u32 = db
        .pragma_query_value(None, "user_version", |r| r.get(0))
        .map_err(storage)?;
    if version > LIBRARY_VERSION {
        return Err(unsupported("Unsupported library schema version"));
    }
    store::configure(&db)?;
    let tx = db.transaction().map_err(storage)?;
    tx.execute_batch(LIBRARY_SCHEMA).map_err(storage)?;
    let has_heads: bool = tx
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('purged') WHERE name='heads')",
            [],
            |r| r.get(0),
        )
        .map_err(storage)?;
    if !has_heads {
        tx.execute_batch("ALTER TABLE purged ADD COLUMN heads TEXT")
            .map_err(storage)?;
    }
    let author = tx
        .query_row(
            "SELECT value FROM installation WHERE key='author_id'",
            [],
            |r| r.get::<_, AuthorId>(0),
        )
        .optional()
        .map_err(storage)?
        .unwrap_or_else(|| new_id().into());
    validation::id(author.as_str())?;
    tx.execute(
        "INSERT OR IGNORE INTO installation VALUES ('author_id',?1)",
        [&author],
    )
    .map_err(storage)?;
    // v4 is written only once the old bin is empty (`open_library`).
    tx.pragma_update(None, "user_version", version.max(LIBRARY_VERSION - 1))
        .map_err(storage)?;
    tx.commit().map_err(storage)?;
    Ok((db, author, version))
}

/// Removes temporaries left by a crash: unpublished note creations, rebase staging files and
/// unfinished backup copies. None was ever reported as saved. Only our reserved prefixes are touched.
fn remove_unpublished_temporaries(root: &Path) -> CoreResult<()> {
    files::remove_prefixed(root, catalog::CREATE_TEMP_PREFIX)?;
    files::remove_prefixed(root, sync::REBASE_PREFIX)?;
    files::sync(root)?;
    let backups = root.join(store::BACKUP_DIR);
    if backups.is_dir() {
        files::remove_prefixed(&backups, store::BACKUP_TEMP_PREFIX)?;
    }
    Ok(())
}

#[uniffi::export]
impl SyncrLibrary {
    pub fn author_id(&self) -> AuthorId {
        self.author.clone()
    }
    /// Starts an editing session: undo and redo no longer offer what was done before it, in any note opened from now on. The record of it
    /// stays, so the note and its sync are as before. The apps call this once, straight after opening their library.
    pub fn begin_session(&self) -> CoreResult<()> {
        lock(&self.catalog)?.begin_session();
        Ok(())
    }
    pub fn list_notes(&self) -> CoreResult<Vec<NoteSummary>> {
        catalog::list_notes(self)
    }
    pub fn create_note(&self, request: CreateNoteRequest) -> CoreResult<Receipt> {
        catalog::create_note(self, request)
    }
    pub fn open_note(self: &Arc<Self>, note_id: NoteId) -> CoreResult<Arc<Note>> {
        catalog::open_note(self, note_id)
    }
    /// Committed for notes in the library AND left in the old bin (the creation happened and
    /// its record still exists; lookup never restores the note). NotRecorded once purged.
    pub fn lookup_creation(&self, operation_id: OperationId) -> CoreResult<OperationLookup> {
        catalog::lookup_creation(self, operation_id)
    }
    /// Every note deleted here, file still waiting or gone: what sync must neither ask for nor bring back.
    pub fn gone_notes(&self) -> CoreResult<Vec<NoteId>> {
        trash::gone_notes(self)
    }
    /// Deletes a closed note for good, and returns what the other device is to be told. Finished at the next start if the
    /// process dies part way. `NoteLocked` while a live handle has it open. Idempotent.
    pub fn delete_note_forever(&self, note_id: NoteId) -> CoreResult<GoneNote> {
        gone::delete_note_forever(self, note_id)
    }
    /// Every delete the other device is to be told of, on each connection. Deletes made before there was one call for the whole
    /// of it (the old bin included) are never among them.
    pub fn deletes_to_send(&self) -> CoreResult<Vec<GoneNote>> {
        gone::deletes_to_send(self)
    }
    /// Applies the other device's delete: removes the note unless this copy has writing the delete does not cover.
    pub fn apply_peer_delete(&self, delete: GoneNote) -> CoreResult<PeerDelete> {
        gone::apply_peer_delete(self, delete)
    }
    /// The other device kept a note deleted here: takes the record of the delete back, so the whole note can be installed.
    /// False, changing nothing, when this library has no delete of its own to take back.
    pub fn take_back_note(&self, note_id: NoteId) -> CoreResult<bool> {
        gone::take_back_note(self, note_id)
    }
    /// Notes that are back because the other device had newer writing, for the line that says so.
    pub fn kept_notes(&self) -> CoreResult<Vec<NoteId>> {
        gone::kept_notes(self)
    }
    /// The line has been seen.
    pub fn dismiss_kept(&self, note_id: NoteId) -> CoreResult<()> {
        gone::dismiss_kept(self, note_id)
    }
    /// Registered names plus every name used by a note, sorted case-insensitively.
    pub fn list_notebooks(&self) -> CoreResult<Vec<NotebookSummary>> {
        notebooks::list_notebooks(self)
    }
    /// Registers an (empty) notebook. Idempotent when it already exists.
    pub fn create_notebook(&self, name: String) -> CoreResult<()> {
        notebooks::create_notebook(self, name)
    }
    /// Chooses the glyph a notebook wears on this device, one of `NOTEBOOK_GLYPHS`; `InvalidInput` for any other name.
    pub fn set_notebook_glyph(&self, name: String, glyph: String) -> CoreResult<()> {
        notebooks::set_notebook_glyph(self, name, glyph)
    }
    /// Removes only the registry entry. Notes must be moved out first.
    pub fn delete_notebook(&self, name: String) -> CoreResult<()> {
        notebooks::delete_notebook(self, name)
    }
    /// Renames the registry entry, then submits one SetNotebook per member note,
    /// each a separate durable operation with a fresh ID through that note's
    /// serialized writer. Not atomic across notes: on error, retrying the same call
    /// moves the remainder (moved notes no longer match `old_name`). Renaming onto an
    /// existing name merges the two notebooks. A note nobody else holds open is closed
    /// again.
    pub fn rename_notebook(self: &Arc<Self>, old_name: String, new_name: String) -> CoreResult<()> {
        notebooks::rename_notebook(self, old_name, new_name)
    }
    /// Places a validated copy of a note this library does not have, never overwriting.
    /// `IdCollision` when the note is published, left in the old bin or deleted;
    /// `UnsupportedVersion` for a copy of another note schema version.
    pub fn install_copy(&self, copy_path: String) -> CoreResult<NoteSummary> {
        sync::install_copy(self, copy_path)
    }
    /// Phone side of a conflict: rebuilds the closed note as the copy plus this file's own
    /// operations that still apply, after a backup. `rejected` holds the local operations
    /// that were dropped. `NoteLocked` while a handle is open.
    pub fn rebase_onto_copy(
        self: &Arc<Self>,
        note_id: NoteId,
        copy_path: String,
    ) -> CoreResult<MergeReport> {
        sync::rebase_onto_copy(self, note_id, copy_path)
    }
    /// `Note::sync_digest` for a note that may be closed (read-only when closed).
    pub fn note_sync_digest(&self, note_id: NoteId) -> CoreResult<SyncDigest> {
        sync::note_sync_digest(self, note_id)
    }
    /// `Note::sync_heads` for a note that may be closed (read-only when closed).
    pub fn note_sync_heads(&self, note_id: NoteId) -> CoreResult<Vec<AuthorHead>> {
        delta::note_heads(self, note_id)
    }
    /// Where a peer that takes no copies, and holds the operations up to `heads`, still shows each stroke changed since (Bluetooth only). For a
    /// note that may be closed.
    pub fn note_stroke_places(
        &self,
        note_id: NoteId,
        heads: Vec<AuthorHead>,
    ) -> CoreResult<Vec<StrokePlace>> {
        delta::note_stroke_places(self, note_id, &heads)
    }
}

#[uniffi::export]
impl Note {
    pub fn snapshot(&self) -> CoreResult<NoteSnapshot> {
        note::snapshot(self)
    }
    pub fn get_samples(&self, mark_id: MarkId) -> CoreResult<Vec<u8>> {
        note::get_samples(self, mark_id)
    }
    /// What saving one stroke needs to know about the note, without the whole snapshot: whether `mark_id` is a stroke of it
    /// already (a deleted one too), and its kind and sheets. A stroke already in the note comes with no sheets.
    pub fn stroke_target(&self, mark_id: MarkId) -> CoreResult<StrokeTarget> {
        note::stroke_target(self, mark_id)
    }
    /// Original immutable PNG/JPEG container, also available for tombstoned marks.
    pub fn get_image_bytes(&self, image_id: MarkId) -> CoreResult<Vec<u8>> {
        note::get_image_bytes(self, image_id)
    }
    pub fn submit(&self, command: Command) -> CoreResult<Receipt> {
        note::submit(self, command)
    }
    pub fn lookup_operation(&self, operation_id: OperationId) -> CoreResult<OperationLookup> {
        note::lookup_operation(self, operation_id)
    }
    pub fn changes_since(&self, cursor: EventCursor, limit: u32) -> CoreResult<ChangePage> {
        note::changes_since(self, cursor, limit)
    }
    pub fn export_copy(&self, destination_path: String) -> CoreResult<ExportReceipt> {
        note::export_copy(self, destination_path)
    }
    /// Operation count and SHA-256 over the sorted operation IDs; cached until the next commit.
    pub fn sync_digest(&self) -> CoreResult<SyncDigest> {
        sync::digest(self)
    }
    /// Appends every operation of `copy_path` this note lacks, under its stored author.
    /// Rejected operations are reported, not applied.
    pub fn merge_copy(&self, copy_path: String) -> CoreResult<MergeReport> {
        sync::merge_copy(self, copy_path)
    }
    /// The newest operation ID per author: what a peer sends to ask for a delta.
    pub fn sync_heads(&self) -> CoreResult<Vec<AuthorHead>> {
        delta::heads(self)
    }
    /// Writes to `destination_path` the operations whose author made something newer than
    /// (or the same millisecond as) that author's entry in `heads`, and every operation of an
    /// author not listed. `anchored` is false, and nothing is written, when `heads` is empty
    /// or the delta would not be smaller than the note: send a copy instead.
    pub fn export_delta(
        &self,
        heads: Vec<AuthorHead>,
        destination_path: String,
    ) -> CoreResult<DeltaReceipt> {
        delta::export_delta(self, heads, destination_path)
    }
    /// Merges a delta file like `merge_copy` merges a copy. Rejected operations are reported.
    /// `complete` is false when the note still holds fewer operations from some author than
    /// the sender does (the delta skipped something): ask for a whole copy then.
    pub fn merge_delta(&self, delta_path: String) -> CoreResult<DeltaMerge> {
        delta::merge_delta(self, delta_path)
    }
    pub fn close_note(&self) -> CoreResult<()> {
        note::close_note(self)
    }
    /// Stable companion undo owner, distinct from this installation's user author.
    pub fn agent_author_id(&self) -> AuthorId {
        let id: ulid::Ulid = self
            .library
            .author
            .as_str()
            .parse()
            .expect("validated installation author");
        AuthorId::from(ulid::Ulid::from(u128::from(id) ^ 1).to_string())
    }
    pub fn agent_snapshot(&self) -> CoreResult<NoteSnapshot> {
        let mut r = lock(&self.runtime)?;
        r.db()?;
        r.snapshot_for(&self.agent_author_id())
    }
    /// The companion's own writes. It never writes the user's text.
    pub fn submit_agent(&self, command: Command) -> CoreResult<Receipt> {
        note::submit_agent(self, command)
    }
}
