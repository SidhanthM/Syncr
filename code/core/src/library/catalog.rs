//! Discovering, creating and opening published notes. A scan looks at every published note file and
//! opens the ones that may have changed since it last read them; the files are the only evidence. The
//! SQLite `notes` table it refreshes is a cache that is never read.
use super::{Note, SyncrLibrary, lock, try_lock};
use crate::{
    error::{collision, id_collision, internal, io, missing, storage},
    files,
    model::canonical,
    model::reducer,
    model::validation,
    store, *,
};
use rusqlite::{Connection, params};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    fs::Metadata,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    sync::{Arc, Weak},
    time::{Duration, SystemTime},
};

/// Prefix of a note being created. Publication renames it away, so a file still carrying
/// it after a crash was never reported as saved and is removed on the next open.
pub(super) const CREATE_TEMP_PREFIX: &str = ".syncr-create-";

/// How long ago a file must have been written, and changed, for what was read of it to be kept. A file system stamps
/// both by a clock that steps (up to 10 ms on Android's kernels), so a second write in the same step can leave the whole
/// stamp as it was. A file this much older cannot be written again without its change time moving.
pub(super) const SETTLED: Duration = Duration::from_millis(100);

#[cfg(test)]
thread_local! {
    /// How many note files the scans of this thread have opened.
    pub(super) static OPENED: std::cell::Cell<u32> = const { std::cell::Cell::new(0) };
}

/// One published note file as discovered by a scan.
#[derive(Clone)]
pub(super) struct Published {
    pub(super) path: PathBuf,
    pub(super) note: NoteSummary,
    creation: OperationId,
}

impl Published {
    fn new(path: PathBuf, db: &Connection, state: &reducer::State) -> CoreResult<Self> {
        let (created_at_ms, modified_at_ms) = store::times(db, state)?;
        Ok(Published {
            path,
            note: NoteSummary {
                id: state.note_id.clone(),
                title: state.title.clone(),
                local_sequence: state.sequence,
                notebook: state.notebook.clone(),
                created_at_ms,
                modified_at_ms,
                archived: state.archived,
                kind: state.kind,
            },
            creation: state.creation.clone(),
        })
    }
}

/// What tells that a file is the one read before: a write moves its times (or size), and a replacement is another inode.
/// The modification time can be put back (`cp -p`, `touch -r`); the change time cannot.
#[derive(Clone, Copy, PartialEq, Eq)]
struct Stamp {
    inode: u64,
    bytes: u64,
    modified: (i64, i64),
    changed: (i64, i64),
}

impl Stamp {
    fn of(file: &Metadata) -> Self {
        Stamp {
            inode: file.ino(),
            bytes: file.len(),
            modified: (file.mtime(), file.mtime_nsec()),
            changed: (file.ctime(), file.ctime_nsec()),
        }
    }
}

fn settled(file: &Metadata) -> bool {
    let changed = u64::try_from(file.ctime()).ok().and_then(|seconds| {
        let nanos = u32::try_from(file.ctime_nsec()).ok()?;
        SystemTime::UNIX_EPOCH.checked_add(Duration::new(seconds, nanos))
    });
    [file.modified().ok(), changed].into_iter().all(|at| {
        at.and_then(|at| SystemTime::now().duration_since(at).ok())
            .is_some_and(|age| age >= SETTLED)
    })
}

/// Whether the file at `path` may not hold all its note's data by itself: a hot rollback journal, or a WAL with
/// frames in it, among the root's `entries`. An empty WAL holds nothing; reading a note read-only leaves one.
fn journal_pending(path: &Path, entries: &HashSet<PathBuf>) -> bool {
    let wal = files::sidecar(path, "-wal");
    entries.contains(&files::sidecar(path, "-journal"))
        || (entries.contains(&wal) && !std::fs::metadata(wal).is_ok_and(|m| m.len() == 0))
}

/// A note's file as a scan read it whole: where, its projection caught up, and how far the stored one was behind.
type Loaded = (PathBuf, reducer::State, store::Lag);

pub(super) struct Catalog {
    pub(super) db: Connection,
    /// Handles given out by `open_note`, so a second open shares the live writer, each with the inode of the file
    /// it opened.
    notes: BTreeMap<NoteId, (Weak<Note>, u64)>,
    /// What was last read of each closed file, kept while its stamp stays and nothing is pending beside it.
    read: HashMap<PathBuf, (Stamp, Published)>,
    /// The rows last written to the `notes` table.
    indexed: Vec<(NoteId, String, u64, PathBuf)>,
}

/// A catalog transaction rolls back when its panic unwinds, the handle map only caches weak references that
/// `open_handle` re-checks, and a kept reading or index row is set only once it is whole, so nothing needs repair.
impl super::Recover for Catalog {}

impl Catalog {
    pub(super) fn new(db: Connection) -> Self {
        Catalog {
            db,
            notes: BTreeMap::new(),
            read: HashMap::new(),
            indexed: Vec::new(),
        }
    }

    /// The open handle for `note_id`, if one is live. A closed or released handle is not.
    pub(super) fn open_handle(&self, note_id: &NoteId) -> CoreResult<Option<Arc<Note>>> {
        let Some(note) = self.notes.get(note_id).and_then(|(n, _)| n.upgrade()) else {
            return Ok(None);
        };
        Ok(note.is_open()?.then_some(note))
    }

    /// The live handles by the file each writes, with that file's inode.
    fn live_files(&self) -> HashMap<PathBuf, (Arc<Note>, u64)> {
        self.notes
            .values()
            .filter_map(|(note, inode)| note.upgrade().map(|n| (n.path.clone(), (n, *inode))))
            .collect()
    }

    /// Rewrites the `notes` table when it would change.
    fn refresh_index(&mut self, notes: &[Published]) -> CoreResult<()> {
        let rows: Vec<_> = notes
            .iter()
            .map(|Published { path, note, .. }| {
                (
                    note.id.clone(),
                    note.title.clone(),
                    note.local_sequence,
                    path.clone(),
                )
            })
            .collect();
        if rows == self.indexed {
            return Ok(());
        }
        let tx = self.db.transaction().map_err(storage)?;
        tx.execute("DELETE FROM notes", []).map_err(storage)?;
        for (id, title, sequence, path) in &rows {
            tx.execute(
                "INSERT INTO notes VALUES (?1,?2,?3,?4)",
                params![
                    id,
                    title,
                    sequence.to_be_bytes().as_slice(),
                    path.to_string_lossy()
                ],
            )
            .map_err(storage)?;
        }
        tx.commit().map_err(storage)?;
        self.indexed = rows;
        Ok(())
    }
}

/// What a note's open handle can tell a scan without making it wait.
enum Live {
    Reading(Published),
    /// Its writer holds it, through a commit and its fsync, say. The file answers, with what is committed so far.
    Busy,
    Closed,
}

fn live_reading(note: &Note, path: &Path) -> CoreResult<Live> {
    let Some(runtime) = try_lock(&note.runtime)? else {
        return Ok(Live::Busy);
    };
    Ok(match &runtime.db {
        Some(db) => Live::Reading(Published::new(path.into(), db, &runtime.state)?),
        None => Live::Closed,
    })
}

impl SyncrLibrary {
    /// The one place a document's path is decided. An existing file is found by id under
    /// any of the three extensions (the legacy one first) and returned as it is; a document
    /// that does not exist yet gets its kind's extension.
    pub(super) fn note_path(&self, note_id: &NoteId, kind: NoteKind) -> PathBuf {
        [files::EXT_LEGACY, files::EXT_NOTE, files::EXT_CANVAS]
            .into_iter()
            .map(|e| self.root.join(format!("{note_id}.{e}")))
            .find(|p| p.is_file())
            .unwrap_or_else(|| {
                self.root
                    .join(format!("{note_id}.{}", files::extension_for(kind)))
            })
    }

    /// Lists every published note: regular `*.syncr`, `*.snote` and `*.scanvas` files
    /// directly in the root, under any name (exports included). Two files with one note ID
    /// and the same extension are an `IdCollision`, never a silent pick. One ID under two
    /// extensions uses the file ranked first by [files::rank] (legacy, note, canvas), leaves
    /// the other untouched and logs it.
    ///
    /// A note open in this process is answered by its live handle, or by its file while the handle
    /// is busy: a scan never waits for a note's writer. A closed file is opened only when it may
    /// differ from what was last read of it: its size, inode, modification time or change time
    /// moved, it was written too recently to tell ([SETTLED]), or a journal is pending beside it.
    pub(super) fn scan(&self, catalog: &mut Catalog) -> CoreResult<Vec<Published>> {
        self.scan_keeping(catalog, None, &mut None)
    }

    /// [Self::scan], which also hands over in `loaded` the projection of `wanted`'s file if the scan read it.
    fn scan_keeping(
        &self,
        catalog: &mut Catalog,
        wanted: Option<&NoteId>,
        loaded: &mut Option<Loaded>,
    ) -> CoreResult<Vec<Published>> {
        let entries = std::fs::read_dir(&self.root)
            .map_err(io)?
            .map(|e| e.map(|e| e.path()).map_err(io))
            .collect::<CoreResult<HashSet<_>>>()?;
        catalog.read.retain(|path, _| entries.contains(path));
        let live = catalog.live_files();
        let mut paths: Vec<_> = entries.iter().filter(|p| files::is_document(p)).collect();
        paths.sort();
        let mut notes: Vec<Published> = Vec::new();
        let mut seen = HashMap::new();
        for path in paths {
            let Some(file) = std::fs::metadata(path).ok().filter(Metadata::is_file) else {
                continue;
            };
            let handle = match live.get(path) {
                Some((note, inode)) if *inode == file.ino() => live_reading(note, path)?,
                _ => Live::Closed,
            };
            let published = match handle {
                Live::Reading(published) => published,
                from_file @ (Live::Busy | Live::Closed) => {
                    let stamp = Stamp::of(&file);
                    let pending = journal_pending(path, &entries);
                    // A writer is at work on a busy note's file: what is read of it holds for this scan only.
                    let busy = matches!(from_file, Live::Busy);
                    if busy {
                        catalog.read.remove(path);
                    }
                    match catalog.read.get(path) {
                        Some((at, kept)) if *at == stamp && !pending => kept.clone(),
                        _ => {
                            // The stamp and age are from before the read, so a write during it shows next time.
                            let keep = !busy && !pending && settled(&file);
                            catalog.read.remove(path);
                            #[cfg(test)]
                            OPENED.set(OPENED.get() + 1);
                            let db = store::open(path, false)?;
                            let (state, lag) = store::load_counting(&db)?;
                            let published = Published::new(path.clone(), &db, &state)?;
                            if keep {
                                catalog
                                    .read
                                    .insert(path.clone(), (stamp, published.clone()));
                            }
                            if wanted == Some(&state.note_id) {
                                // Of two files for one ID, the first-ranked is read first or last; keep that one.
                                let ranked = loaded.as_ref().is_none_or(|(held, ..)| {
                                    files::rank(files::extension_of(path))
                                        < files::rank(files::extension_of(held))
                                });
                                if ranked {
                                    *loaded = Some((path.clone(), state, lag));
                                }
                            }
                            published
                        }
                    }
                }
            };
            match seen.get(&published.note.id) {
                None => {
                    seen.insert(published.note.id.clone(), notes.len());
                    notes.push(published);
                }
                Some(&at) => {
                    let old = files::extension_of(&notes[at].path);
                    let new = files::extension_of(&published.path);
                    if old == new {
                        return Err(collision());
                    }
                    eprintln!(
                        "syncr: note {} exists as {} and {}; using the first-ranked file",
                        published.note.id,
                        notes[at].path.display(),
                        published.path.display()
                    );
                    if files::rank(new) < files::rank(old) {
                        notes[at] = published;
                    }
                }
            }
        }
        // A failed cache refresh must not hide published notes or turn a durable save into
        // an error; every lookup reads note metadata, not the cache.
        let _ = catalog.refresh_index(&notes);
        Ok(notes)
    }

    pub(super) fn find_published(
        &self,
        catalog: &mut Catalog,
        note_id: &NoteId,
    ) -> CoreResult<Option<Published>> {
        Ok(self
            .scan(catalog)?
            .into_iter()
            .find(|p| p.note.id == *note_id))
    }

    /// A creation retry of a published note, or `IdCollision` if its note ID is taken.
    fn published_creation_retry(
        &self,
        catalog: &mut Catalog,
        request: &CreateNoteRequest,
    ) -> CoreResult<Option<Receipt>> {
        for published in self.scan(catalog)? {
            if published.creation == request.operation_id {
                let db = store::open(&published.path, false)?;
                let stored = store::lookup(&db, &request.operation_id)?;
                return creation_retry(stored, request, &self.author).map(Some);
            }
            if published.note.id == request.note_id {
                return Err(collision());
            }
        }
        Ok(None)
    }
}

/// The original receipt for a creation retry, marked duplicate, or `IdCollision` when the
/// stored creation differs.
pub(super) fn creation_retry(
    stored: Option<(Vec<u8>, Receipt)>,
    request: &CreateNoteRequest,
    author: &AuthorId,
) -> CoreResult<Receipt> {
    let (canonical, mut receipt) = stored.ok_or_else(internal)?;
    if !canonical::creation_matches(&canonical, request, author)? {
        return Err(collision());
    }
    receipt.duplicate = true;
    Ok(receipt)
}

pub(super) fn list_notes(library: &SyncrLibrary) -> CoreResult<Vec<NoteSummary>> {
    let mut result: Vec<_> = library
        .scan(&mut *lock(&library.catalog)?)?
        .into_iter()
        .map(|p| p.note)
        .collect();
    result.sort_by(|a, b| a.id.cmp(&b.id));
    Ok(result)
}

pub(super) fn create_note(
    library: &SyncrLibrary,
    request: CreateNoteRequest,
) -> CoreResult<Receipt> {
    validation::id(request.operation_id.as_str())?;
    validation::id(request.note_id.as_str())?;
    validation::id(request.first_sheet_id.as_str())?;
    if let Some(name) = &request.notebook {
        validation::notebook_name(name)?;
    }
    let canonical = canonical::creation(&request, &library.author)?;
    let mut catalog = lock(&library.catalog)?;
    if let Some(receipt) = library.published_creation_retry(&mut catalog, &request)? {
        return Ok(receipt);
    }
    // A deleted note's creation still happened: a retry reports it and the note stays in
    // Recently deleted rather than being resurrected.
    if let Some(receipt) = library.trashed_creation_retry(&request)? {
        return Ok(receipt);
    }
    if catalog.purge_reserves(&request.note_id, &request.operation_id)? {
        return Err(id_collision(
            "This ID belongs to a permanently deleted note",
        ));
    }
    let receipt = Receipt {
        operation_id: request.operation_id.clone(),
        local_sequence: 1,
        cursor: EventCursor {
            stream_id: new_id().into(),
            sequence: 1,
        },
        duplicate: false,
    };
    // Build the note under a temporary name, then publish it with one no-overwrite rename,
    // so a crash never leaves a half-written note under its real name.
    let temp = files::temporary(&library.root, CREATE_TEMP_PREFIX)?;
    let published = store::initialize(&temp, &request, &library.author, &canonical, &receipt)
        .and_then(|()| files::publish(&temp, &library.note_path(&request.note_id, request.kind)));
    files::discard_temporary(&temp);
    published.map(|()| receipt)
}

pub(super) fn open_note(library: &Arc<SyncrLibrary>, note_id: NoteId) -> CoreResult<Arc<Note>> {
    validation::id(note_id.as_str())?;
    let mut catalog = lock(&library.catalog)?;
    if let Some(note) = catalog.open_handle(&note_id)? {
        return Ok(note);
    }
    let mut loaded = None;
    let path = library
        .scan_keeping(&mut catalog, Some(&note_id), &mut loaded)?
        .into_iter()
        .find(|p| p.note.id == note_id)
        .ok_or_else(missing)?
        .path;
    // The file has a writer from here on: it is read afresh once the handle has gone.
    catalog.read.remove(&path);
    let db = store::open(&path, true)?;
    let inode = std::fs::metadata(&path).map_err(io)?.ino();
    // A note written before the canvas amendment becomes a canvas here, after a backup
    // copy; failure leaves it unchanged and unopened.
    let upgraded = store::upgrade(&db, &library.root.join(store::BACKUP_DIR))?.is_some();
    // A projection behind the log (a close that was not due, or a kill between stores) is caught up in memory. Opening stores nothing:
    // it is stored when it is due, as after any commit. What the scan has just read is not parsed again.
    let (state, lag) = match loaded {
        Some((at, state, lag)) if at == path && !upgraded => (state, lag),
        _ => store::load_counting(&db)?,
    };
    let note = Note::new(library.clone(), path, db, state, lag);
    catalog
        .notes
        .insert(note_id, (Arc::downgrade(&note), inode));
    Ok(note)
}

pub(super) fn lookup_creation(
    library: &SyncrLibrary,
    operation_id: OperationId,
) -> CoreResult<OperationLookup> {
    validation::id(operation_id.as_str())?;
    let mut catalog = lock(&library.catalog)?;
    for Published { path, creation, .. } in library.scan(&mut catalog)? {
        if creation == operation_id {
            let db = store::open(&path, false)?;
            let (_, receipt) = store::lookup(&db, &operation_id)?.ok_or_else(internal)?;
            return Ok(OperationLookup::Committed { receipt });
        }
    }
    Ok(match library.trashed_creation_receipt(&operation_id)? {
        Some(receipt) => OperationLookup::Committed { receipt },
        None => OperationLookup::NotRecorded,
    })
}
