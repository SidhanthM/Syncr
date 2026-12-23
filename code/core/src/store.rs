//! The per-note SQLite file: schema, version check, the immutable operation log and the
//! projection. No receipt is returned before its transaction commits.
use crate::{
    error::{internal, invalid, locked, missing, storage, storage_io, unsupported},
    fault::crash_point,
    files,
    model::reducer::State,
    model::text::{MissedEdit, TextEffect},
    model::validation,
    *,
};
use rusqlite::{Connection, OpenFlags, OptionalExtension, params};
use serde::{Serialize, de::DeserializeOwned};
use std::{path::Path, sync::OnceLock, time::Duration};

/// `SYNC` in ASCII, stored as the SQLite application ID of every note.
const APPLICATION_ID: u32 = 0x53594e43;
/// The one note schema. A file of any other version is refused before anything is written
/// ([check_version]); nothing is upgraded.
pub(crate) const NOTE_VERSION: u32 = 10;
/// Copies of notes taken just before a rebase, inside the library root:
/// `<root>/.backups/<NOTE_ID>.rebase.<unix ms>.<ext>`.
pub(crate) const BACKUP_DIR: &str = ".backups";
pub(crate) const BACKUP_TEMP_PREFIX: &str = ".syncr-backup-";
/// Copies of one note from before its sync conflicts were settled start with this; its time and extension follow.
pub(crate) fn rebase_backup(note_id: &NoteId) -> String {
    format!("{note_id}.rebase.")
}
/// How many of them are kept.
pub(crate) const REBASE_BACKUPS: usize = 3;

const NOTE_SCHEMA: &str = "
    CREATE TABLE document(singleton INTEGER PRIMARY KEY CHECK(singleton=1), state TEXT NOT NULL);
    CREATE TABLE operations(id TEXT PRIMARY KEY, local_sequence BLOB NOT NULL UNIQUE, note_id TEXT NOT NULL, author_id TEXT NOT NULL, payload_version INTEGER NOT NULL, canonical BLOB NOT NULL, payload TEXT NOT NULL, receipt TEXT NOT NULL, committed_at_ms INTEGER NOT NULL);
    CREATE TABLE samples(mark_id TEXT PRIMARY KEY, bytes BLOB NOT NULL);
    CREATE TABLE mark_effects(operation_id TEXT PRIMARY KEY, effects TEXT NOT NULL);
    CREATE TABLE text_effects(operation_id TEXT PRIMARY KEY, effects TEXT NOT NULL);
    CREATE TABLE images(image_id TEXT PRIMARY KEY, bytes BLOB NOT NULL);";

/// Everything a file holds, as SQLite records it: (type, name, table, SQL).
type Schema = Vec<(String, String, String, Option<String>)>;

fn schema(db: &Connection) -> CoreResult<Schema> {
    let mut statement = db
        .prepare("SELECT type, name, tbl_name, sql FROM sqlite_schema ORDER BY type, name")
        .map_err(storage)?;
    statement
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
        .map_err(storage)?
        .collect::<Result<_, _>>()
        .map_err(storage)
}
/// What [NOTE_SCHEMA] makes, built once: the comparison runs at every open and library scan.
fn note_schema() -> CoreResult<&'static Schema> {
    static EXPECTED: OnceLock<Schema> = OnceLock::new();
    if let Some(expected) = EXPECTED.get() {
        return Ok(expected);
    }
    let db = Connection::open_in_memory().map_err(storage)?;
    db.execute_batch(NOTE_SCHEMA).map_err(storage)?;
    let expected = schema(&db)?;
    Ok(EXPECTED.get_or_init(|| expected))
}

/// Wall-clock Unix milliseconds. Display only, never identity.
pub(crate) fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}
pub(crate) fn json<T: Serialize>(value: &T) -> CoreResult<String> {
    serde_json::to_string(value).map_err(|_| internal())
}
pub(crate) fn parse<T: DeserializeOwned>(value: &str) -> CoreResult<T> {
    serde_json::from_str(value).map_err(|_| internal())
}
fn user_version(db: &Connection) -> CoreResult<u32> {
    db.pragma_query_value(None, "user_version", |r| r.get(0))
        .map_err(storage)
}
/// WAL with FULL sync: every committed transaction survives power loss.
pub(crate) fn configure(db: &Connection) -> CoreResult<()> {
    db.pragma_update(None, "journal_mode", "WAL")
        .map_err(storage)?;
    db.pragma_update(None, "synchronous", "FULL")
        .map_err(storage)?;
    Ok(())
}
/// Opens a published note, checking its version before anything is written.
pub(crate) fn open(path: &Path, writable: bool) -> CoreResult<Connection> {
    if !path.is_file() {
        return Err(missing());
    }
    let flags = if writable {
        OpenFlags::SQLITE_OPEN_READ_WRITE
    } else {
        OpenFlags::SQLITE_OPEN_READ_ONLY
    };
    let db = Connection::open_with_flags(path, flags).map_err(storage)?;
    check_version(&db)?;
    if writable {
        configure(&db)?;
    }
    Ok(db)
}
/// Refuses a file that is not a note of [NOTE_VERSION], or that holds anything a note does not: a trigger of the file's
/// own would run inside the next edit. Reads only.
pub(crate) fn check_version(db: &Connection) -> CoreResult<()> {
    let version = user_version(db)?;
    if version > NOTE_VERSION {
        return Err(unsupported("Unsupported note schema version"));
    }
    let app: u32 = db
        .pragma_query_value(None, "application_id", |r| r.get(0))
        .map_err(storage)?;
    if version == 0 || app != APPLICATION_ID {
        return Err(invalid("Not a supported Syncr note"));
    }
    if version < NOTE_VERSION {
        return Err(unsupported(
            "Note was written by an older Syncr and cannot be read",
        ));
    }
    if schema(db)? != *note_schema()? {
        return Err(invalid("Not a supported Syncr note"));
    }
    Ok(())
}
/// Rebuilds a note's projection from its immutable log alone, from empty, the way any
/// other replica would.
#[cfg(test)]
pub(crate) fn replay(db: &Connection) -> CoreResult<State> {
    let mut statement = db
        .prepare("SELECT author_id, payload FROM operations ORDER BY local_sequence")
        .map_err(storage)?;
    let rows = statement
        .query_map([], |r| {
            Ok((r.get::<_, AuthorId>(0)?, r.get::<_, String>(1)?))
        })
        .map_err(storage)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage)?;
    let mut state = created(db)?;
    for (author, payload) in &rows[1..] {
        let command = parse::<Command>(payload)?;
        state.text_missed = missed_text(db, &state, &command)?;
        state.apply_logged(&command, author)?;
        state.sequence += 1;
    }
    Ok(state)
}
/// How each text that `command` anchors something to changed after the operation the anchor was made on, when it did: read from the log's
/// own record of every text edit, undo and redo included, in order. The reducer moves the anchor with it. A text whose edit the command does not
/// name is left out, and the reducer refuses the anchor as it always has.
pub(crate) fn missed_text(
    db: &Connection,
    state: &State,
    command: &Command,
) -> CoreResult<Vec<(MarkId, Vec<MissedEdit>)>> {
    let mut missed = vec![];
    for block in state.outdated_anchors(command) {
        let mut statement = db
            .prepare(
                "SELECT t.operation_id, t.effects, o.payload FROM text_effects t JOIN operations o ON o.id=t.operation_id WHERE o.local_sequence<=?1 ORDER BY o.local_sequence DESC",
            )
            .map_err(storage)?;
        let mut rows = statement
            .query([state.sequence.to_be_bytes().as_slice()])
            .map_err(storage)?;
        let mut edits = vec![];
        while let Some(row) = rows.next().map_err(storage)? {
            let effects: Vec<TextEffect> = parse(&row.get::<_, String>(1).map_err(storage)?)?;
            let Some(change) = effects.into_iter().find_map(|e| e.on(block)) else {
                continue;
            };
            let operation = row.get(0).map_err(storage)?;
            if command.dependencies.contains(&operation) {
                edits.reverse();
                missed.push((block.clone(), edits));
                break;
            }
            let body = parse::<Command>(&row.get::<_, String>(2).map_err(storage)?)?.body;
            let undid = match body {
                CommandBody::Undo {
                    target_operation_id,
                } => Some(target_operation_id),
                _ => None,
            };
            edits.push(MissedEdit {
                operation,
                undid,
                change,
            });
        }
    }
    Ok(missed)
}
/// Display-only (created, modified) wall-clock times. Never identity.
pub(crate) fn times(db: &Connection, state: &State) -> CoreResult<(i64, i64)> {
    let created: i64 = db
        .query_row(
            "SELECT committed_at_ms FROM operations WHERE id=?1",
            [&state.creation],
            |r| r.get(0),
        )
        .map_err(storage)?;
    let modified: i64 = db
        .query_row(
            "SELECT committed_at_ms FROM operations ORDER BY local_sequence DESC LIMIT 1",
            [],
            |r| r.get(0),
        )
        .map_err(storage)?;
    Ok((created, modified.max(created)))
}
/// The note's projection: the stored one, caught up with every operation committed after it was
/// written. A writer stores the projection only when it is due (see `note::SAVE_EVERY`), and a close
/// leaves it behind by fewer commits than that: the log is the record, and this is how a reader, or a
/// writer reopening after a close or a kill, sees all of it.
pub(crate) fn load(db: &Connection) -> CoreResult<State> {
    Ok(load_behind(db)?.0)
}
/// The caught-up projection, and whether the stored one was behind the log.
pub(crate) fn load_behind(db: &Connection) -> CoreResult<(State, bool)> {
    let (state, lag) = load_counting(db)?;
    Ok((state, lag.operations > 0))
}
/// How far a stored projection is behind its log, and what that costs a reader.
#[derive(Clone, Copy, Default)]
pub(crate) struct Lag {
    /// Operations logged after the stored projection.
    pub(crate) operations: u64,
    /// Bytes of their logged payloads: what every reader parses to catch up.
    pub(crate) payload_bytes: u64,
    /// Bytes of the stored projection.
    pub(crate) projection_bytes: u64,
}
/// The note as its first operation made it: what the rest of the log is applied to.
fn created(db: &Connection) -> CoreResult<State> {
    let payload: String = db
        .query_row(
            "SELECT payload FROM operations ORDER BY local_sequence LIMIT 1",
            [],
            |r| r.get(0),
        )
        .map_err(storage)?;
    Ok(State::new(&parse::<CreateNoteRequest>(&payload)?))
}
/// The caught-up projection, and how far the stored one was behind the log.
pub(crate) fn load_counting(db: &Connection) -> CoreResult<(State, Lag)> {
    let value: String = db
        .query_row("SELECT state FROM document WHERE singleton=1", [], |r| {
            r.get(0)
        })
        .map_err(storage)?;
    // The stored projection is only a cache of the log: one in a shape this build does not read is made again from the log.
    let mut state: State = parse(&value).or_else(|_| created(db))?;
    validation::id(state.note_id.as_str())?;
    state.part_unknown_steps();
    let (operations, payload_bytes) = catch_up(db, &mut state)?;
    Ok((
        state,
        Lag {
            operations,
            payload_bytes,
            projection_bytes: value.len() as u64,
        },
    ))
}
/// Applies, in commit order, the logged operations newer than `state` (the local sequence is
/// stored big-endian, so blob order is commit order), exactly as `replay` does from empty.
/// Returns how many there were and the bytes of their payloads.
fn catch_up(db: &Connection, state: &mut State) -> CoreResult<(u64, u64)> {
    let mut statement = db
        .prepare("SELECT author_id, payload FROM operations WHERE local_sequence > ?1 ORDER BY local_sequence")
        .map_err(storage)?;
    let rows = statement
        .query_map([state.sequence.to_be_bytes().as_slice()], |r| {
            Ok((r.get::<_, AuthorId>(0)?, r.get::<_, String>(1)?))
        })
        .map_err(storage)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage)?;
    let mut bytes = 0u64;
    for (author, payload) in &rows {
        let command = parse::<Command>(payload)?;
        state.text_missed = missed_text(db, state, &command)?;
        state.apply_logged(&command, author)?;
        state.sequence = state.sequence.checked_add(1).ok_or_else(internal)?;
        bytes += payload.len() as u64;
    }
    state.text_effects.clear();
    state.text_missed.clear();
    Ok((rows.len() as u64, bytes))
}
/// Stores the projection; returns its size in bytes.
pub(crate) fn save(db: &Connection, state: &State) -> CoreResult<u64> {
    let value = json(state)?;
    db.execute("UPDATE document SET state=?1 WHERE singleton=1", [&value])
        .map_err(storage)?;
    Ok(value.len() as u64)
}
/// The stored canonical bytes and original receipt of a committed operation.
pub(crate) fn lookup(db: &Connection, id: &OperationId) -> CoreResult<Option<(Vec<u8>, Receipt)>> {
    let row: Option<(Vec<u8>, String)> = db
        .query_row(
            "SELECT canonical, receipt FROM operations WHERE id=?1",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(storage)?;
    row.map(|(canonical, receipt)| Ok((canonical, parse(&receipt)?)))
        .transpose()
}
/// Appends one immutable log entry. The local sequence is stored big-endian so BLOB order
/// is numeric order.
pub(crate) fn record<T: Serialize>(
    db: &Connection,
    state: &State,
    author: &AuthorId,
    canonical: &[u8],
    payload: &T,
    receipt: &Receipt,
    committed_at_ms: i64,
) -> CoreResult<u64> {
    let payload = json(payload)?;
    db.execute(
        "INSERT INTO operations(id, local_sequence, note_id, author_id, payload_version, canonical, payload, receipt, committed_at_ms) VALUES (?1,?2,?3,?4,1,?5,?6,?7,?8)",
        params![
            receipt.operation_id,
            state.sequence.to_be_bytes().as_slice(),
            state.note_id,
            author,
            canonical,
            payload,
            json(receipt)?,
            committed_at_ms
        ],
    )
    .map_err(storage)?;
    Ok(payload.len() as u64)
}
/// Writes a new note into the empty file at `path` and fsyncs it, ready for publication.
pub(crate) fn initialize(
    path: &Path,
    request: &CreateNoteRequest,
    author: &AuthorId,
    canonical: &[u8],
    receipt: &Receipt,
) -> CoreResult<()> {
    let mut db = Connection::open(path).map_err(storage)?;
    // A standalone committed database is published, never a live WAL file alone.
    db.pragma_update(None, "journal_mode", "DELETE")
        .map_err(storage)?;
    db.pragma_update(None, "synchronous", "FULL")
        .map_err(storage)?;
    let tx = db.transaction().map_err(storage)?;
    tx.execute_batch(NOTE_SCHEMA).map_err(storage)?;
    let state = State::new(request);
    tx.execute("INSERT INTO document VALUES (1,?1)", [json(&state)?])
        .map_err(storage)?;
    record(&tx, &state, author, canonical, request, receipt, now_ms())?;
    tx.pragma_update(None, "application_id", APPLICATION_ID)
        .map_err(storage)?;
    tx.pragma_update(None, "user_version", NOTE_VERSION)
        .map_err(storage)?;
    crash_point("create_before_commit");
    tx.commit().map_err(storage)?;
    crash_point("create_after_commit");
    db.close().map_err(|(_, e)| storage(e))?;
    files::sync(path)
}
/// Folds the WAL into the main file. `NoteLocked` while a reader pins the WAL.
pub(crate) fn checkpoint(db: &Connection) -> CoreResult<()> {
    let (busy, _, _): (u32, u32, u32) = db
        .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })
        .map_err(storage)?;
    if busy != 0 {
        return Err(locked("Note checkpoint is busy"));
    }
    Ok(())
}
/// Folds any WAL or hot rollback journal into the main file and closes it, so the main file
/// alone holds every committed transaction before it is moved. Refuses rather than move a
/// file whose journal could not be folded.
pub(crate) fn fold_journal(path: &Path) -> CoreResult<()> {
    let pending = || {
        files::sidecar(path, "-journal").exists()
            || std::fs::metadata(files::sidecar(path, "-wal")).is_ok_and(|m| m.len() > 0)
    };
    if pending() {
        let db = open(path, true)?;
        checkpoint(&db)?;
        db.close().map_err(|(_, e)| storage(e))?;
    }
    if pending() {
        return Err(storage_io(
            "Note journal could not be folded before moving",
            true,
        ));
    }
    Ok(())
}
/// Publishes a verified standalone copy of `source` at `destination`, never overwriting.
/// The copy is staged in `staging_dir` (which must be on the destination's filesystem) and
/// the staging file is always removed.
pub(crate) fn export(
    source: &Connection,
    staging_dir: &Path,
    temp_prefix: &str,
    destination: &Path,
) -> CoreResult<()> {
    let temp = files::temporary(staging_dir, temp_prefix)?;
    let result = backup(source, &temp).and_then(|_| files::publish(&temp, destination));
    files::discard_temporary(&temp);
    result
}
/// Copies `source` into `destination` with SQLite's online backup, verifies the copy and
/// leaves it as a closed, fsynced DELETE-journal database. Returns the copy's note, as loading it to verify it read it.
pub(crate) fn backup(source: &Connection, destination: &Path) -> CoreResult<State> {
    let mut output = Connection::open(destination).map_err(storage)?;
    rusqlite::backup::Backup::new(source, &mut output)
        .map_err(storage)?
        .run_to_completion(128, Duration::ZERO, None)
        .map_err(storage)?;
    check_version(&output)?;
    let state = load(&output)?;
    let integrity: String = output
        .query_row("PRAGMA integrity_check", [], |r| r.get(0))
        .map_err(storage)?;
    if integrity != "ok" {
        return Err(internal());
    }
    // The copy may inherit WAL mode; a standalone file must not depend on a sidecar.
    output
        .pragma_update(None, "journal_mode", "DELETE")
        .map_err(storage)?;
    output.close().map_err(|(_, e)| storage(e))?;
    files::sync(destination)?;
    Ok(state)
}
