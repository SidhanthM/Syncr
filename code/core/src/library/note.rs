//! An open note: the single serialized writer for one note file, plus its in-memory
//! projection and change-event ring.
use super::{Note, SyncrLibrary, lock, path_input, try_lock};
use crate::{
    error::{closed, collision, dependency, internal, invalid, limit, missing, storage},
    fault, files,
    model::canonical,
    model::reducer::{MarkEffect, State},
    model::validation,
    store, *,
};
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use std::{
    collections::{HashMap, VecDeque},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU8, Ordering},
    },
};

const NOTE_OPEN: u8 = 0;
const NOTE_CLOSING: u8 = 1;
const NOTE_CLOSED: u8 = 2;

/// Restores `status` to `NOTE_OPEN` if `close_note` errors or unwinds, and marks `NOTE_CLOSED`
/// only after the SQLite connection has closed. Declared after the runtime guard so it drops
/// while the runtime mutex is still held.
struct CloseGuard<'a> {
    status: &'a AtomicU8,
    closed: bool,
}

impl Drop for CloseGuard<'_> {
    fn drop(&mut self) {
        self.status.store(
            if self.closed { NOTE_CLOSED } else { NOTE_OPEN },
            Ordering::Release,
        );
    }
}

/// Change events kept per open handle; an older cursor gets `ResyncRequired`.
const EVENT_RING: usize = 256;
/// The projection is stored with every `SAVE_EVERY`th commit, or the first commit `SAVE_AFTER` after
/// the last store, and whenever the note is exported. A close stores it when it is due by those two rules
/// or when the payloads logged after it are heavy (`Runtime::projection_due`), and an open stores nothing:
/// a note closed after a few light commits is left up to `SAVE_EVERY - 1` commits behind its log, and
/// `store::load` catches up from the log (remaining-v1 L.3). Rewriting the whole projection with every
/// typed commit cost ~19 MiB/s of writes on a 2,000-stroke note, and with every close of a note the Mac
/// saves one stroke at a time, the same.
const SAVE_EVERY: u64 = 64;
const SAVE_AFTER: std::time::Duration = std::time::Duration::from_secs(10);
/// Heavy, for a close: the payloads logged after the stored projection come to at least an eighth of the
/// projection's size and at least `HEAVY_TAIL_FLOOR`. Every reader of the file parses those payloads to catch
/// up: a typed insertion's text is in its payload, and so are a pen stroke's samples, a few hundred KB of JSON,
/// in a payload an earlier core wrote (a note left behind by such strokes made each library scan parse
/// megabytes, fix-close). Past this a store costs less than the reads it saves; below it a reader's catch-up
/// costs at most an eighth more than parsing the projection, or under a millisecond.
const HEAVY_TAIL_SHARE: u64 = 8;
const HEAVY_TAIL_FLOOR: u64 = 64 * 1024;
/// Largest page `changes_since` returns.
const MAX_EVENT_PAGE: u32 = 256;

pub(super) struct Runtime {
    /// `None` once closed; every call then returns `Closed`.
    pub(super) db: Option<Connection>,
    pub(super) state: State,
    /// Event stream of this handle. A reopen starts a new stream, so cursors from an
    /// earlier handle (or persisted receipts) force a resync.
    stream: StreamId,
    sequence: u64,
    events: VecDeque<ChangeEvent>,
    /// Cached `sync_digest`; cleared on every commit.
    pub(super) digest: Option<SyncDigest>,
    /// Sample bounds per stroke `[min_x, min_y, max_x, max_y]` (samples never change), read
    /// lazily for the auto-height page's content bottom.
    ink_bounds: HashMap<MarkId, [f32; 4]>,
    /// Whether this handle has committed a text effect: the table for them is then there.
    has_text_effects: bool,
    /// The local sequence of the projection last stored in the file, and when it was stored.
    saved: u64,
    saved_at: std::time::Instant,
    /// Size of that projection, and the payload bytes of the operations logged after it.
    stored_bytes: u64,
    tail_bytes: u64,
}

impl Runtime {
    pub(super) fn db(&self) -> CoreResult<&Connection> {
        self.db.as_ref().ok_or_else(closed)
    }
    /// Stores the projection when the file's is behind it (close, export). Commits never wait for this.
    pub(super) fn store_projection(&mut self) -> CoreResult<()> {
        if self.saved == self.state.sequence {
            return Ok(());
        }
        let bytes = store::save(self.db()?, &self.state)?;
        self.stored(self.state.sequence, bytes);
        Ok(())
    }
    fn stored(&mut self, sequence: u64, bytes: u64) {
        self.saved = sequence;
        self.saved_at = std::time::Instant::now();
        self.stored_bytes = bytes;
        self.tail_bytes = 0;
    }
    /// For a close: the stored projection is `SAVE_EVERY` commits behind, or has been since `SAVE_AFTER`, or
    /// the payloads after it are heavy (`HEAVY_TAIL_SHARE`): time to store it.
    fn projection_due(&self) -> bool {
        self.state.sequence.saturating_sub(self.saved) >= SAVE_EVERY
            || self.saved_at.elapsed() >= SAVE_AFTER
            || self.tail_bytes >= (self.stored_bytes / HEAVY_TAIL_SHARE).max(HEAVY_TAIL_FLOOR)
    }
    pub(super) fn cursor(&self) -> EventCursor {
        EventCursor {
            stream_id: self.stream.clone(),
            sequence: self.sequence,
        }
    }
}

/// A command changes the live state only after its transaction commits, and an unwinding
/// panic rolls the transaction back, so the file is always whole. The memory copy can differ
/// only if the panic fell between the commit and the assignment, so it is read back from the
/// file. The event ring and the digest cache are dropped: a new stream makes every
/// outstanding cursor ask for a resync, which is the contract for a changed stream.
impl super::Recover for Runtime {
    fn recover(&mut self) {
        if let Some(db) = &self.db
            && let Ok(mut state) = store::load(db)
        {
            state.text_effects.clear();
            self.state = state;
        }
        // Whatever the file's projection is, the next commit stores this one.
        self.saved = 0;
        self.digest = None;
        self.events.clear();
        self.sequence = 0;
        self.stream = new_id().into();
    }
}

impl Note {
    pub(super) fn new(
        library: Arc<SyncrLibrary>,
        path: PathBuf,
        db: Connection,
        state: State,
        lag: store::Lag,
    ) -> Arc<Self> {
        let state_sequence = state.sequence;
        Arc::new(Note {
            library,
            path,
            status: AtomicU8::new(NOTE_OPEN),
            runtime: Mutex::new(Runtime {
                db: Some(db),
                state,
                stream: new_id().into(),
                sequence: 0,
                events: VecDeque::new(),
                digest: None,
                ink_bounds: HashMap::new(),
                has_text_effects: false,
                // The sequence of the projection in the file: `state` is that projection caught up by `lag` operations.
                saved: state_sequence.saturating_sub(lag.operations),
                saved_at: std::time::Instant::now(),
                stored_bytes: lag.projection_bytes,
                tail_bytes: lag.payload_bytes,
            }),
        })
    }
    pub(super) fn is_open(&self) -> CoreResult<bool> {
        match self.status.load(Ordering::Acquire) {
            NOTE_CLOSED => Ok(false),
            NOTE_OPEN => match try_lock(&self.runtime)? {
                Some(r) => Ok(r.db.is_some()),
                // Busy writer while not closing: the handle is live; do not wait behind a commit
                // while holding the catalog lock.
                None => Ok(true),
            },
            // Mid-close: wait on the runtime lock so a caller neither gets a closing handle nor
            // opens a second writer while the WAL is still folding.
            _ => Ok(lock(&self.runtime)?.db.is_some()),
        }
    }
}

/// Writes everything a command commits, inside its transaction: projection, samples, mark
/// effects and the immutable log entry.
// One transaction's worth of inputs, each from a different source; bundling them in a struct would only rename the arguments.
#[allow(clippy::too_many_arguments)]
fn write_commit(
    tx: &Transaction,
    candidate: &State,
    command: &Command,
    canonical: &[u8],
    receipt: &Receipt,
    mark_effects: &[MarkEffect],
    author: &AuthorId,
    save_projection: bool,
    has_text_effects: bool,
) -> CoreResult<(u64, Option<u64>)> {
    if !candidate.text_effects.is_empty() {
        // Not a marker: a note raised past v4 by something else may have no text yet, so no version says it is there.
        if !has_text_effects {
            tx.execute_batch("CREATE TABLE IF NOT EXISTS text_effects(operation_id TEXT PRIMARY KEY, effects TEXT NOT NULL);")
                .map_err(storage)?;
        }
        tx.execute(
            "INSERT INTO text_effects VALUES (?1,?2)",
            params![command.operation_id, store::json(&candidate.text_effects)?],
        )
        .map_err(storage)?;
        store::raise_version(tx, store::TEXT_NOTE_VERSION, "")?;
    }
    if matches!(
        command.body,
        CommandBody::CompanionMarks { .. } | CommandBody::SetCompanionSettings { .. }
    ) {
        store::raise_version(tx, store::COMPANION_NOTE_VERSION, store::MARKER_COMPANION)?;
        if let CommandBody::CompanionMarks { mutations } = &command.body
            && mutations
                .iter()
                .any(|m| matches!(m.body, CompanionBody::Picture { .. }))
        {
            store::raise_version(tx, store::PICTURE_NOTE_VERSION, store::MARKER_PICTURE)?;
        }
    }
    if let CommandBody::ImageMarks { mutations } = &command.body {
        store::raise_version(tx, store::IMAGE_NOTE_VERSION, store::MARKERS_IMAGE)?;
        for mutation in mutations {
            if let ImageMutation::Add {
                image_id, bytes, ..
            } = mutation
            {
                tx.execute(
                    "INSERT INTO images VALUES (?1,?2)",
                    params![image_id, bytes],
                )
                .map_err(storage)?;
            }
        }
    }
    // The chain below v8 is marker-checked, so a lower note gets every marker at once.
    if let CommandBody::Marks { mutations } = &command.body
        && mutations.iter().any(|m| match m {
            MarkMutation::AddStroke { brush, .. } | MarkMutation::RestyleStroke { brush, .. } => {
                brush.is_extended()
            }
            _ => false,
        })
    {
        store::raise_version(tx, store::BRUSH_NOTE_VERSION, store::MARKERS_V8)?;
    }
    if uses_pages(&command.body) {
        store::raise_version(tx, store::PAGES_NOTE_VERSION, store::MARKERS_V9)?;
    }
    let stored = if save_projection {
        Some(store::save(tx, candidate)?)
    } else {
        None
    };
    if !mark_effects.is_empty() {
        tx.execute(
            "INSERT INTO mark_effects VALUES (?1,?2)",
            params![command.operation_id, store::json(&mark_effects)?],
        )
        .map_err(storage)?;
    }
    if let CommandBody::Marks { mutations } = &command.body {
        for mutation in mutations {
            if let MarkMutation::AddStroke {
                mark_id, samples, ..
            } = mutation
            {
                tx.execute(
                    "INSERT INTO samples VALUES (?1,?2)",
                    params![mark_id, samples],
                )
                .map_err(storage)?;
            }
        }
    }
    let payload = store::record(
        tx,
        candidate,
        author,
        canonical,
        command,
        receipt,
        store::now_ms(),
    )?;
    Ok((payload, stored))
}

/// Whether a command needs a v9 note: a page mutation, a page style, a canvas background or
/// waypoints.
fn uses_pages(body: &CommandBody) -> bool {
    match body {
        CommandBody::Marks { mutations } => mutations.iter().any(|m| {
            matches!(
                m,
                MarkMutation::AddPage { .. }
                    | MarkMutation::ResizePage { .. }
                    | MarkMutation::MovePage { .. }
                    | MarkMutation::DeletePage { .. }
                    | MarkMutation::RestorePage { .. }
            )
        }),
        CommandBody::SetPageStyle { .. }
        | CommandBody::SetCanvasBackground { .. }
        | CommandBody::SetWaypoints { .. } => true,
        _ => false,
    }
}

impl Runtime {
    /// The snapshot for `author`.
    pub(super) fn snapshot_for(&mut self, author: &AuthorId) -> CoreResult<NoteSnapshot> {
        let cursor = self.cursor();
        let bottom = self.content_bottom()?;
        Ok(self.state.snapshot(author, cursor, bottom))
    }
    /// The auto-height page's content bottom (K4), from stroke sample bounds read once per stroke and kept; 0 for a note
    /// with no such page.
    fn content_bottom(&mut self) -> CoreResult<f32> {
        let Runtime {
            db,
            state,
            ink_bounds,
            ..
        } = self;
        let db = db.as_ref().ok_or_else(closed)?;
        Ok(if state.has_auto_page() {
            state.content_bottom(&mut |id| {
                if let Some(b) = ink_bounds.get(id) {
                    return Some(*b);
                }
                let bytes: Vec<u8> = db
                    .query_row("SELECT bytes FROM samples WHERE mark_id=?1", [id], |r| {
                        r.get(0)
                    })
                    .optional()
                    .ok()
                    .flatten()?;
                let c = decode_samples(bytes).ok()?;
                let fold =
                    |v: &[f32], f: fn(f32, f32) -> f32, init: f32| v.iter().copied().fold(init, f);
                let b = [
                    fold(&c.x, f32::min, f32::INFINITY),
                    fold(&c.y, f32::min, f32::INFINITY),
                    fold(&c.x, f32::max, f32::NEG_INFINITY),
                    fold(&c.y, f32::max, f32::NEG_INFINITY),
                ];
                ink_bounds.insert(id.clone(), b);
                Some(b)
            })
        } else {
            0.0
        })
    }
}

pub(super) fn snapshot(note: &Note) -> CoreResult<NoteSnapshot> {
    let mut r = lock(&note.runtime)?;
    r.db()?;
    r.snapshot_for(&note.library.author)
}

/// The notebook and the metadata head, without a snapshot.
pub(super) fn metadata(note: &Note) -> CoreResult<(Option<String>, OperationId)> {
    let r = lock(&note.runtime)?;
    r.db()?;
    Ok((
        r.state.notebook.clone(),
        r.state.metadata_head.operation_id.clone(),
    ))
}

pub(super) fn plan_add_page(
    note: &Note,
    slot: PageSlot,
    size: Option<PageDims>,
    operation_id: OperationId,
    sheet_id: SheetId,
) -> CoreResult<AddPagePlan> {
    let r = lock(&note.runtime)?;
    r.db()?;
    crate::pages::plan::plan_add_page(&r.state, slot, size, operation_id, sheet_id)
}

pub(super) fn plan_rotate_pages(
    note: &Note,
    sheet_ids: Vec<SheetId>,
    quarters: i32,
    operation_id: OperationId,
) -> CoreResult<Vec<Command>> {
    let mut r = lock(&note.runtime)?;
    r.db()?;
    let mut pages = r.state.page_views(0.0);
    // The old auto-height page's height comes from its content, which is read only when that page is turned.
    if pages
        .iter()
        .any(|p| p.auto_height && sheet_ids.contains(&p.sheet_id))
    {
        let bottom = r.content_bottom()?;
        pages = r.state.page_views(bottom);
    }
    crate::pages::plan::plan_rotate_pages(&r.state, &pages, sheet_ids, quarters, operation_id)
}

pub(super) fn stroke_target(
    note: &Note,
    mark_id: MarkId,
    with_pages: bool,
) -> CoreResult<StrokeTarget> {
    let mut r = lock(&note.runtime)?;
    r.db()?;
    let kind = r.state.kind;
    if r.state.strokes.iter().any(|s| s.id == mark_id) {
        return Ok(StrokeTarget {
            known: true,
            sheets: Vec::new(),
            kind,
            pages: Vec::new(),
        });
    }
    let pages = if with_pages {
        let bottom = r.content_bottom()?;
        r.state.page_views(bottom)
    } else {
        Vec::new()
    };
    Ok(StrokeTarget {
        known: false,
        sheets: r.state.sheet_views(),
        kind,
        pages,
    })
}

pub(super) fn get_samples(note: &Note, mark_id: MarkId) -> CoreResult<Vec<u8>> {
    let r = lock(&note.runtime)?;
    let db = r.db()?;
    validation::id(mark_id.as_str())?;
    db.query_row(
        "SELECT bytes FROM samples WHERE mark_id=?1",
        [mark_id],
        |r| r.get(0),
    )
    .optional()
    .map_err(storage)?
    .ok_or_else(missing)
}

pub(super) fn get_image_bytes(note: &Note, image_id: MarkId) -> CoreResult<Vec<u8>> {
    let r = lock(&note.runtime)?;
    let db = r.db()?;
    validation::id(image_id.as_str())?;
    if !r.state.images.iter().any(|v| v.id == image_id) {
        return Err(missing());
    }
    db.query_row(
        "SELECT bytes FROM images WHERE image_id=?1",
        [image_id],
        |r| r.get(0),
    )
    .optional()
    .map_err(storage)?
    .ok_or_else(missing)
}

/// What the companion may submit: its own items, undo and redo, marking pictures seen, and inserting the embed line
/// of a drawing that exists. The drawing is looked up under the lock the commit then keeps.
pub(super) fn submit_agent(note: &Note, command: Command) -> CoreResult<Receipt> {
    let drawing = match &command.body {
        CommandBody::ImageMarks { mutations }
            if mutations
                .iter()
                .all(|m| matches!(m, ImageMutation::MarkSeen { .. })) =>
        {
            None
        }
        CommandBody::CompanionMarks { .. }
        | CommandBody::Undo { .. }
        | CommandBody::Redo { .. } => None,
        CommandBody::Marks { mutations } if mutations.len() == 1 => {
            let MarkMutation::SpliceText {
                delete: 0, insert, ..
            } = &mutations[0]
            else {
                return Err(invalid("Agent cannot edit user text"));
            };
            let id = insert
                .strip_prefix("\n![[syncr-drawing:")
                .and_then(|s| s.strip_suffix("]]\n"))
                .ok_or_else(|| invalid("Agent can insert only a drawing embed"))?;
            validation::id(id)?;
            Some(MarkId::from(id))
        }
        _ => return Err(invalid("Agent cannot edit user text or settings")),
    };
    let mut r = lock(&note.runtime)?;
    r.db()?;
    if let Some(drawing) = drawing
        && !r.state.companion_items.iter().any(|v| {
            v.id == drawing
                && !v.tombstone
                && matches!(
                    v.body,
                    CompanionBody::Drawing { .. } | CompanionBody::Picture { .. }
                )
        })
    {
        return Err(invalid("Drawing embed must reference a drawing"));
    }
    submit_locked(note, &mut r, command, &note.agent_author_id(), true)
}

pub(super) fn submit(note: &Note, command: Command) -> CoreResult<Receipt> {
    submit_checked(note, command, &note.library.author, true)
}
/// `enforce_author_policy` is false only for operations merged from another copy of the
/// note: they already passed admission where they were made.
pub(super) fn submit_checked(
    note: &Note,
    command: Command,
    author: &AuthorId,
    enforce_author_policy: bool,
) -> CoreResult<Receipt> {
    let mut r = lock(&note.runtime)?;
    submit_locked(note, &mut r, command, author, enforce_author_policy)
}
fn submit_locked(
    note: &Note,
    r: &mut Runtime,
    mut command: Command,
    author: &AuthorId,
    enforce_author_policy: bool,
) -> CoreResult<Receipt> {
    let db = r.db()?;
    validation::id(command.operation_id.as_str())?;
    command.dependencies.sort();
    command.dependencies.dedup();
    validation::id(author.as_str())?;
    if enforce_author_policy
        && let CommandBody::ImageMarks { mutations } = &command.body
        && mutations
            .iter()
            .any(|m| matches!(m, ImageMutation::MarkSeen { .. }))
        && *author != note.agent_author_id()
    {
        return Err(invalid("Only the companion author may mark an image seen"));
    }
    let canonical = canonical::seal(&canonical::command(&command, &r.state.note_id, author)?);
    // Idempotency comes before admission, so a committed command still retries as a
    // duplicate after the rules tighten (e.g. pre-canvas AddSheet).
    if let Some((stored, mut receipt)) = store::lookup(db, &command.operation_id)? {
        if !canonical::same(&stored, &canonical) {
            return Err(collision());
        }
        receipt.duplicate = true;
        return Ok(receipt);
    }
    validation::command(&command)?;
    for dep in &command.dependencies {
        if store::lookup(db, dep)?.is_none() {
            return Err(dependency());
        }
    }
    // Apply to a copy; it replaces the live state only after the transaction commits.
    let mut candidate = r.state.clone();
    let kind = candidate.apply(&command, author)?;
    candidate.sequence = candidate
        .sequence
        .checked_add(1)
        .ok_or_else(|| limit("Local sequence exhausted"))?;
    let event_sequence = r.sequence.checked_add(1).ok_or_else(internal)?;
    let receipt = Receipt {
        operation_id: command.operation_id.clone(),
        local_sequence: candidate.sequence,
        cursor: EventCursor {
            stream_id: r.stream.clone(),
            sequence: event_sequence,
        },
        duplicate: false,
    };
    let mark_effects = candidate.mark_effects_since(&r.state);
    let save_projection = candidate.sequence - r.saved.min(candidate.sequence) >= SAVE_EVERY
        || r.saved_at.elapsed() >= SAVE_AFTER;
    let has_text_effects = r.has_text_effects;
    let tx =
        r.db.as_mut()
            .ok_or_else(closed)?
            .transaction()
            .map_err(storage)?;
    let (payload, stored) = write_commit(
        &tx,
        &candidate,
        &command,
        &canonical,
        &receipt,
        &mark_effects,
        author,
        save_projection,
        has_text_effects,
    )?;
    fault::crash_point("command_before_commit");
    tx.commit().map_err(storage)?;
    fault::crash_point("command_after_commit");
    match stored {
        Some(bytes) => r.stored(candidate.sequence, bytes),
        None => r.tail_bytes += payload,
    }
    r.has_text_effects |= !candidate.text_effects.is_empty();
    candidate.text_effects.clear();
    r.digest = None;
    r.state = candidate;
    r.sequence = event_sequence;
    r.events.push_back(ChangeEvent {
        cursor: receipt.cursor.clone(),
        operation_id: command.operation_id,
        kind,
    });
    if r.events.len() > EVENT_RING {
        r.events.pop_front();
    }
    Ok(receipt)
}

pub(super) fn lookup_operation(
    note: &Note,
    operation_id: OperationId,
) -> CoreResult<OperationLookup> {
    let r = lock(&note.runtime)?;
    let db = r.db()?;
    validation::id(operation_id.as_str())?;
    Ok(match store::lookup(db, &operation_id)? {
        Some((_, receipt)) => OperationLookup::Committed { receipt },
        None => OperationLookup::NotRecorded,
    })
}

pub(super) fn changes_since(
    note: &Note,
    cursor: EventCursor,
    limit: u32,
) -> CoreResult<ChangePage> {
    let r = lock(&note.runtime)?;
    r.db()?;
    validation::id(cursor.stream_id.as_str())?;
    if !(1..=MAX_EVENT_PAGE).contains(&limit) {
        return Err(invalid("Event page limit must be in [1,256]"));
    }
    // The oldest cursor the ring can still continue from.
    let oldest = r
        .events
        .front()
        .map(|e| e.cursor.sequence - 1)
        .unwrap_or(r.sequence);
    if cursor.stream_id != r.stream || cursor.sequence > r.sequence || cursor.sequence < oldest {
        return Ok(ChangePage::ResyncRequired);
    }
    let items: Vec<_> = r
        .events
        .iter()
        .filter(|e| e.cursor.sequence > cursor.sequence)
        .take(limit as usize)
        .cloned()
        .collect();
    let next_cursor = items.last().map(|e| e.cursor.clone()).unwrap_or(cursor);
    let has_more = next_cursor.sequence < r.sequence;
    Ok(ChangePage::Events {
        items,
        next_cursor,
        has_more,
    })
}

pub(super) fn export_copy(note: &Note, destination_path: String) -> CoreResult<ExportReceipt> {
    let mut r = lock(&note.runtime)?;
    // A copy goes to other devices and other app versions: its projection is current.
    r.store_projection()?;
    let db = r.db()?;
    path_input(
        &destination_path,
        "Export destination must be an app-owned filesystem path",
    )?;
    let destination = Path::new(&destination_path);
    if destination.exists() {
        return Err(collision());
    }
    store::export(
        db,
        files::parent(destination),
        ".syncr-export-",
        destination,
    )?;
    Ok(ExportReceipt {
        note_id: r.state.note_id.clone(),
        exported_local_sequence: r.state.sequence,
    })
}

pub(super) fn close_note(note: &Note) -> CoreResult<()> {
    let mut r = lock(&note.runtime)?;
    if r.db.is_none() {
        note.status.store(NOTE_CLOSED, Ordering::Release);
        return Ok(());
    }
    note.status.store(NOTE_CLOSING, Ordering::Release);
    let mut guard = CloseGuard {
        status: &note.status,
        closed: false,
    };
    // The file keeps the log whole whatever happens here, and every reader catches up from it, so a close stores the projection
    // only when it is due, by count, time or the weight of what a reader would replay (exports store it always: copies leave the library).
    if r.projection_due() {
        r.store_projection()?;
    }
    let db = r.db.as_ref().ok_or_else(closed)?;
    // Fold the WAL first: a failed checkpoint leaves the handle open and usable.
    store::checkpoint(db)?;
    files::sync(note.path.parent().ok_or_else(internal)?)?;
    let db = r.db.take().ok_or_else(closed)?;
    if let Err((db, error)) = db.close() {
        r.db = Some(db);
        return Err(storage(error));
    }
    guard.closed = true;
    Ok(())
}
