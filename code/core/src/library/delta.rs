//! Incremental sync: a per-author version vector of a note's log, a delta file holding only the operations a peer
//! lacks, and merging one. A delta is an optimisation over a whole-note copy; the caller always
//! compares operation-set digests afterwards and falls back to a copy when they differ.
//!
//! File layout (all integers big-endian): `SYDL1\n`, note ID (length-prefixed), the sender's
//! operation count per author (u32 pairs, so the receiver can tell whether it ended up with
//! at least as many operations from each author), operation count (u32), then per operation: ID, author, canonical bytes, payload JSON (each length-prefixed),
//! extras count (u32) and per extra a kind byte (0 samples, 1 image), key and bytes.
#![deny(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    clippy::cast_possible_wrap
)]
use super::sync::{Extra, LogRow, apply_row, fill_bytes, log_rows, read_note, table_fetch};
use super::{Note, SyncrLibrary, lock};
use crate::{
    error::{invalid, io, limit, storage},
    files,
    model::reducer::MarkEffect,
    serialised_u32, store, *,
};
use rusqlite::Connection;
use std::{
    collections::{HashMap, HashSet},
    fs::File,
    io::Read,
    path::Path,
};

const MAGIC: &[u8] = b"SYDL1\n";
/// A delta bigger than this is refused on read (the wire limit for a file is far lower).
const MAX_DELTA_BYTES: u64 = 64 * 1024 * 1024;
/// Authors a peer may list; more and the answer is a copy.
const MAX_HEADS: usize = 64;
/// Prefix of a delta being written, beside its destination.
const TEMP_PREFIX: &str = ".syncr-delta-";

const TOO_LARGE: &str = "Delta is too large";

fn put(out: &mut Vec<u8>, bytes: &[u8]) -> CoreResult<()> {
    out.extend_from_slice(&serialised_u32(bytes.len(), TOO_LARGE)?.to_be_bytes());
    out.extend_from_slice(bytes);
    Ok(())
}

struct Reader<'a>(&'a [u8]);
impl<'a> Reader<'a> {
    fn u32(&mut self) -> CoreResult<u32> {
        let (head, rest) = self
            .0
            .split_first_chunk::<4>()
            .ok_or_else(|| invalid("Delta is truncated"))?;
        self.0 = rest;
        Ok(u32::from_be_bytes(*head))
    }
    fn byte(&mut self) -> CoreResult<u8> {
        let (b, rest) = self
            .0
            .split_first()
            .ok_or_else(|| invalid("Delta is truncated"))?;
        self.0 = rest;
        Ok(*b)
    }
    fn bytes(&mut self) -> CoreResult<&'a [u8]> {
        let n = self.u32()? as usize;
        if n > self.0.len() {
            return Err(invalid("Delta is truncated"));
        }
        let (head, rest) = self.0.split_at(n);
        self.0 = rest;
        Ok(head)
    }
    fn text(&mut self) -> CoreResult<String> {
        String::from_utf8(self.bytes()?.to_vec()).map_err(|_| invalid("Delta has invalid text"))
    }
}

/// Per author, the newest operation ID a log holds. Operation IDs are ULIDs and an author
/// creates them in time order, so this is a compact version vector: a peer that sends it
/// says "I have what each of these authors made up to here".
fn heads_of(db: &Connection) -> CoreResult<Vec<AuthorHead>> {
    let mut statement = db
        .prepare("SELECT author_id, MAX(id) FROM operations GROUP BY author_id ORDER BY author_id")
        .map_err(storage)?;
    statement
        .query_map([], |r| {
            Ok(AuthorHead {
                author_id: r.get(0)?,
                newest_id: r.get(1)?,
            })
        })
        .map_err(storage)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage)
}

/// What a delete of this log tells another device it covers: per author, the newest operation and how many there are. The
/// count is what finds an operation older than the newest that the deleting side never had.
pub(super) fn gone_heads(db: &Connection) -> CoreResult<Vec<GoneHead>> {
    let mut statement = db
        .prepare("SELECT author_id, MAX(id), COUNT(*) FROM operations GROUP BY author_id ORDER BY author_id")
        .map_err(storage)?;
    statement
        .query_map([], |r| {
            Ok(GoneHead {
                author_id: r.get(0)?,
                newest_id: r.get(1)?,
                count: r.get(2)?,
            })
        })
        .map_err(storage)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage)
}

pub(super) fn heads(note: &Note) -> CoreResult<Vec<AuthorHead>> {
    let r = lock(&note.runtime)?;
    heads_of(r.db()?)
}

pub(super) fn note_heads(library: &SyncrLibrary, note_id: NoteId) -> CoreResult<Vec<AuthorHead>> {
    read_note(library, note_id, heads, heads_of)
}

fn author_counts(db: &Connection) -> CoreResult<Vec<(AuthorId, u32)>> {
    let mut statement = db
        .prepare("SELECT author_id, COUNT(*) FROM operations GROUP BY author_id ORDER BY author_id")
        .map_err(storage)?;
    statement
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .map_err(storage)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(storage)
}

/// Whether an operation may be unknown to a peer whose newest operation from the author is
/// `newest`. Operations made in the same millisecond may sort either way, so those are sent
/// (the peer skips one it has); the peer's own newest is not.
fn is_newer(id: &OperationId, newest: &OperationId) -> bool {
    let time = |s: &OperationId| s.as_str().get(..10).map(str::to_owned);
    id > newest || (id != newest && time(id) == time(newest))
}

/// Picks, in log order, the operations a peer with `heads` may not have. Whoever has an author's newest operation has what this log holds
/// before it. What comes after it may still have an older ID, made ahead of its use or by a clock since set back, so its place counts as well.
fn unknown_to(heads: &[AuthorHead]) -> impl FnMut(&OperationId, &AuthorId) -> bool {
    let known: HashMap<&AuthorId, &OperationId> =
        heads.iter().map(|h| (&h.author_id, &h.newest_id)).collect();
    let mut past: HashSet<AuthorId> = HashSet::new();
    move |id, author| {
        let Some(newest) = known.get(author) else {
            return true;
        };
        let newer = past.contains(author) || is_newer(id, newest);
        if id == *newest {
            past.insert(author.clone());
        }
        newer
    }
}

/// Where a peer that has the operations up to `heads` still shows each stroke changed since: as it was before the first change the peer lacks
/// or, when that change made it, as it was made (the peer may be who drew it).
pub(super) fn note_stroke_places(
    library: &SyncrLibrary,
    note_id: NoteId,
    heads: &[AuthorHead],
) -> CoreResult<Vec<StrokePlace>> {
    let read = |db: &Connection| {
        let mut statement = db
            .prepare("SELECT o.id, o.author_id, m.effects FROM operations o LEFT JOIN mark_effects m ON m.operation_id=o.id ORDER BY o.local_sequence")
            .map_err(storage)?;
        let mut rows = statement.query([]).map_err(storage)?;
        let mut unknown = unknown_to(heads);
        let mut seen = HashSet::new();
        let mut places = vec![];
        while let Some(row) = rows.next().map_err(storage)? {
            if !unknown(&row.get(0).map_err(storage)?, &row.get(1).map_err(storage)?) {
                continue;
            }
            let Some(effects) = row.get::<_, Option<String>>(2).map_err(storage)? else {
                continue;
            };
            for effect in store::parse::<Vec<MarkEffect>>(&effects)? {
                if seen.insert(effect.mark_id.clone()) {
                    places.push(StrokePlace {
                        mark_id: effect.mark_id,
                        transform: effect.before.unwrap_or(effect.after).transform,
                    });
                }
            }
        }
        Ok(places)
    };
    read_note(
        library,
        note_id,
        |note| read(lock(&note.runtime)?.db()?),
        read,
    )
}

pub(super) fn export_delta(
    note: &Note,
    heads: Vec<AuthorHead>,
    destination_path: String,
) -> CoreResult<DeltaReceipt> {
    super::path_input(
        &destination_path,
        "Delta must be an app-owned filesystem path",
    )?;
    let file_len = std::fs::metadata(&note.path).map(|m| m.len()).unwrap_or(0);
    let (out, count, sequence) = {
        let r = lock(&note.runtime)?;
        let db = r.db()?;
        let sequence = r.state.sequence;
        // Nothing is known of the peer: a copy is the right answer.
        if heads.is_empty() || heads.len() > MAX_HEADS {
            return Ok(DeltaReceipt::unanchored(sequence));
        }
        let mut unknown = unknown_to(&heads);
        let mut rows = log_rows(db)?;
        rows.retain(|row| unknown(&row.id, &row.author));
        // Left-out bytes ride along, read from the same database.
        let mut out = Vec::new();
        out.extend_from_slice(MAGIC);
        put(&mut out, r.state.note_id.as_str().as_bytes())?;
        let counts = author_counts(db)?;
        out.extend_from_slice(&serialised_u32(counts.len(), TOO_LARGE)?.to_be_bytes());
        for (author, count) in &counts {
            put(&mut out, author.as_str().as_bytes())?;
            out.extend_from_slice(&count.to_be_bytes());
        }
        let row_count = serialised_u32(rows.len(), TOO_LARGE)?;
        out.extend_from_slice(&row_count.to_be_bytes());
        let mut fetch = table_fetch(db);
        for row in &rows {
            put(&mut out, row.id.as_str().as_bytes())?;
            put(&mut out, row.author.as_str().as_bytes())?;
            put(&mut out, &row.canonical)?;
            put(&mut out, row.payload.as_bytes())?;
            let mut extras: Vec<(u8, String, Vec<u8>)> = vec![];
            if let Ok(mut command) = store::parse::<Command>(&row.payload) {
                let mut record = |kind: Extra, key: &MarkId| {
                    let bytes = fetch(kind, key)?;
                    if let Some(b) = &bytes {
                        extras.push((kind as u8, key.as_str().to_string(), b.clone()));
                    }
                    Ok(bytes)
                };
                fill_bytes(&mut command, &mut record)?;
            }
            out.extend_from_slice(&serialised_u32(extras.len(), TOO_LARGE)?.to_be_bytes());
            for (kind, key, bytes) in extras {
                out.push(kind);
                put(&mut out, key.as_bytes())?;
                put(&mut out, &bytes)?;
            }
        }
        (out, row_count, sequence)
    };
    // Not worth it: a copy of the note would be no bigger.
    if file_len > 0 && out.len() as u64 >= file_len {
        return Ok(DeltaReceipt::unanchored(sequence));
    }
    // Whole or absent, as an export: written beside, then published without overwriting.
    let destination = Path::new(&destination_path);
    let temp = files::temporary(files::parent(destination), TEMP_PREFIX)?;
    let published = std::fs::write(&temp, &out)
        .map_err(io)
        .and_then(|()| files::publish(&temp, destination));
    files::discard_temporary(&temp);
    published?;
    Ok(DeltaReceipt {
        anchored: true,
        operations: count,
        bytes: out.len() as u64,
        exported_local_sequence: sequence,
    })
}

struct DeltaRow {
    row: LogRow,
    extras: HashMap<(u8, String), Vec<u8>>,
}

type ParsedDelta = (NoteId, Vec<(AuthorId, u32)>, Vec<DeltaRow>);

fn parse(bytes: &[u8]) -> CoreResult<ParsedDelta> {
    let Some(rest) = bytes.strip_prefix(MAGIC) else {
        return Err(invalid("Not a delta"));
    };
    let mut r = Reader(rest);
    let note_id = NoteId::from(r.text()?);
    let mut counts = Vec::new();
    for _ in 0..r.u32()? {
        let author = AuthorId::from(r.text()?);
        counts.push((author, r.u32()?));
    }
    let count = r.u32()?;
    let mut rows = Vec::new();
    for _ in 0..count {
        let id = OperationId::from(r.text()?);
        let author = AuthorId::from(r.text()?);
        let canonical = r.bytes()?.to_vec();
        let payload = r.text()?;
        let mut extras = HashMap::new();
        for _ in 0..r.u32()? {
            let kind = r.byte()?;
            let key = r.text()?;
            extras.insert((kind, key), r.bytes()?.to_vec());
        }
        rows.push(DeltaRow {
            row: LogRow {
                id,
                author,
                canonical,
                payload,
            },
            extras,
        });
    }
    // Every count and length is read from what is left, so a wrong one has failed above; nothing may follow.
    if !r.0.is_empty() {
        return Err(invalid("Delta has trailing bytes"));
    }
    Ok((note_id, counts, rows))
}

pub(super) fn merge_delta(note: &Note, delta_path: String) -> CoreResult<DeltaMerge> {
    super::path_input(&delta_path, "Delta must be an app-owned filesystem path")?;
    let path = Path::new(&delta_path);
    // Bounded by the read itself, whatever the file's size is said to be.
    let mut bytes = Vec::new();
    File::open(path)
        .map_err(io)?
        .take(MAX_DELTA_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(io)?;
    if bytes.len() as u64 > MAX_DELTA_BYTES {
        return Err(limit(TOO_LARGE));
    }
    let (delta_note, counts, rows) = parse(&bytes)?;
    let (note_id, creation) = {
        let r = lock(&note.runtime)?;
        r.db()?;
        (r.state.note_id.clone(), r.state.creation.clone())
    };
    if delta_note != note_id {
        return Err(invalid("Delta is for a different note"));
    }
    let mut report = MergeReport::default();
    for DeltaRow { row, extras } in rows {
        if row.id == creation {
            continue;
        }
        let mut fetch = |kind: Extra, key: &MarkId| {
            Ok(extras.get(&(kind as u8, key.as_str().to_string())).cloned())
        };
        apply_row(note, &note_id, &row, &mut fetch, &mut report)?;
    }
    // Complete when this log now holds at least as many operations from each author as the sender's.
    let complete = {
        let r = lock(&note.runtime)?;
        let mine: HashMap<AuthorId, u32> = author_counts(r.db()?)?.into_iter().collect();
        counts
            .iter()
            .all(|(author, count)| mine.get(author).copied().unwrap_or(0) >= *count)
    };
    Ok(DeltaMerge { report, complete })
}
