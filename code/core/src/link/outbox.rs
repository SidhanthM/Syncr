//! The phone's stroke outbox: owns a finished pad stroke from pen-up until the Mac's verdict (deepen-link S.1).
//!
//! `keep` is memory only and O(1), so the link thread may call it. `persist` writes the files and is called off the link
//! thread; the disk work happens outside the state lock. One file per stroke in `<dir>/<stroke id>.stroke`, written to a
//! temporary name, synced, renamed, and the folder synced. File layout (little-endian): version u8 (1), then a body, then the
//! CRC-32 of version and body. Body: sequence u64, note id [16], sheet id [16], stroke id [16], brush (`ink/brush.rs`), space u8,
//! rev u64, placement flag u8 (0 or 1) and, when 1, four f64 (left, top, zoom, unbounded), sample length u32, SYNS blob.
//!
//! Nothing is evicted. A file that cannot be read goes to `<dir>/damaged/`; a refused stroke goes to `<dir>/refused/`
//! with a `<id>.why` note. Neither folder is ever read back by `open`.
#![deny(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    clippy::cast_possible_wrap
)]
use crate::{
    CoreResult, MarkId, NoteId, SheetId, StrokeCommit,
    error::{invalid, io},
    ink::commit::crc32,
    ink::preview::{Reader, brush_bytes, bytes_id, id_bytes, read_space, space_byte},
    lock, serialised_u32, shown_u32,
};
use std::{
    collections::{HashSet, VecDeque},
    fs,
    io::Write,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};

const FILE_VERSION: u8 = 1;
const EXT: &str = "stroke";
const TMP_EXT: &str = "tmp";
const LATER_FIRST_MS: u64 = 2_000;
const LATER_MAX_MS: u64 = 30_000;
const SAFETY_NET_MS: u64 = 30_000;

/// A finished stroke and what the Mac needs to place it.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct KeptStroke {
    pub commit: StrokeCommit,
    /// The target revision the stroke began at (view-relative strokes are placed by it).
    pub rev: u64,
    /// The Mac's viewport for that revision as it echoed it: left, top, zoom, unbounded (0 or 1). Opaque to the phone.
    pub vp: Option<Vec<f64>>,
}

/// The Mac's answer to a stroke.
#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum StrokeVerdict {
    /// In the note: forget it.
    Saved,
    /// The Mac could not take it now: send it again on this connection after a delay.
    Later,
    /// The Mac will never take it: park it in `refused/`.
    Refused { reason: String },
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct OutboxCounts {
    pub waiting: u32,
    pub refused: u32,
    pub bytes_waiting: u64,
}

/// What `open` found.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct OutboxReport {
    pub loaded: u32,
    /// One line per file moved to `damaged/`.
    pub damaged: Vec<String>,
}

/// What one `persist` did.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PersistReport {
    pub written: u32,
    pub removed: u32,
    pub parked: u32,
    /// Strokes still not on disk (they stay in memory; the next `persist` tries again).
    pub failed: u32,
    /// One line per failure, without paths.
    pub errors: Vec<String>,
}

struct Entry {
    stroke: Arc<KeptStroke>,
    seq: u64,
    on_disk: bool,
    /// The connection this stroke was last handed out on; 0 when never.
    sent_conn: u64,
    /// When it was handed out and no verdict has come.
    handed_ms: Option<u64>,
    retry_at: Option<u64>,
    backoff_ms: u64,
}

struct Parked {
    id: MarkId,
    stroke: Arc<KeptStroke>,
    seq: u64,
    reason: String,
}

struct State {
    entries: VecDeque<Entry>,
    known: HashSet<MarkId>,
    next_seq: u64,
    connected: bool,
    conn: u64,
    to_remove: Vec<MarkId>,
    to_park: Vec<Parked>,
    refused: u32,
}

#[derive(uniffi::Object)]
pub struct StrokeOutbox {
    dir: PathBuf,
    state: Mutex<State>,
    persist_gate: Mutex<()>,
    report: OutboxReport,
}

fn file_name(id: &MarkId) -> String {
    format!("{id}.{EXT}")
}

fn encode_file(stroke: &KeptStroke, seq: u64) -> CoreResult<Vec<u8>> {
    let c = &stroke.commit;
    // Refused before the file is built: `keep` checks only the IDs.
    let samples_len = serialised_u32(c.samples.len(), "Stroke is too large to keep")?;
    let mut out = Vec::with_capacity(128 + c.samples.len());
    out.push(FILE_VERSION);
    out.extend_from_slice(&seq.to_le_bytes());
    out.extend_from_slice(&id_bytes(c.note_id.as_str())?);
    out.extend_from_slice(&id_bytes(c.sheet_id.as_str())?);
    out.extend_from_slice(&id_bytes(c.stroke_id.as_str())?);
    out.extend_from_slice(&brush_bytes(&c.brush));
    out.push(space_byte(c.space));
    out.extend_from_slice(&stroke.rev.to_le_bytes());
    match &stroke.vp {
        Some(vp) if vp.len() == 4 => {
            out.push(1);
            for v in vp {
                out.extend_from_slice(&v.to_bits().to_le_bytes());
            }
        }
        _ => out.push(0),
    }
    out.extend_from_slice(&samples_len.to_le_bytes());
    out.extend_from_slice(&c.samples);
    let crc = crc32(&out);
    out.extend_from_slice(&crc.to_le_bytes());
    Ok(out)
}

fn decode_file(bytes: &[u8]) -> CoreResult<(KeptStroke, u64)> {
    if bytes.len() < 5 {
        return Err(invalid("Stroke file is truncated"));
    }
    let (body, tail) = bytes.split_at(bytes.len() - 4);
    let want = u32::from_le_bytes([tail[0], tail[1], tail[2], tail[3]]);
    if crc32(body) != want {
        return Err(invalid("Stroke file failed its checksum"));
    }
    let mut r = Reader::new(body);
    if r.u8()? != FILE_VERSION {
        return Err(invalid("Unknown stroke file version"));
    }
    let seq = r.u64()?;
    let note_id = NoteId::from(bytes_id(r.take(16)?));
    let sheet_id = SheetId::from(bytes_id(r.take(16)?));
    let stroke_id = MarkId::from(bytes_id(r.take(16)?));
    let brush = crate::ink::brush::decode(&mut r)?;
    let space = read_space(&mut r)?;
    let rev = r.u64()?;
    let vp = match r.u8()? {
        0 => None,
        1 => {
            let mut v = Vec::with_capacity(4);
            for _ in 0..4 {
                let f = f64::from_bits(r.u64()?);
                if !f.is_finite() {
                    return Err(invalid("Stroke file has a bad placement"));
                }
                v.push(f);
            }
            Some(v)
        }
        _ => return Err(invalid("Stroke file has a bad placement flag")),
    };
    let len = r.u32()? as usize;
    if len != r.remaining() {
        return Err(invalid("Stroke file length mismatch"));
    }
    let samples = r.take(len)?.to_vec();
    Ok((
        KeptStroke {
            commit: StrokeCommit {
                note_id,
                sheet_id,
                stroke_id,
                brush,
                space,
                samples,
            },
            rev,
            vp,
        },
        seq,
    ))
}

/// Writes `bytes` to `<dir>/<name>` through a temporary name: sync, rename, sync the folder.
fn write_atomic(dir: &Path, name: &str, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = dir.join(format!("{name}.{TMP_EXT}"));
    let target = dir.join(name);
    {
        let mut f = fs::File::create(&tmp)?;
        f.write_all(bytes)?;
        f.sync_all()?;
    }
    fs::rename(&tmp, &target)?;
    sync_dir(dir);
    Ok(())
}

fn sync_dir(dir: &Path) {
    #[cfg(unix)]
    if let Ok(d) = fs::File::open(dir) {
        let _ = d.sync_all();
    }
    #[cfg(not(unix))]
    let _ = dir;
}

/// Moves `from` into `<dir>/<sub>/`, never overwriting a file already there.
fn move_into(dir: &Path, sub: &str, from: &Path) -> std::io::Result<PathBuf> {
    let folder = dir.join(sub);
    fs::create_dir_all(&folder)?;
    let name = from
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "file".into());
    let mut to = folder.join(&name);
    let mut n = 1;
    while to.exists() {
        to = folder.join(format!("{name}.{n}"));
        n += 1;
    }
    fs::rename(from, &to)?;
    sync_dir(&folder);
    sync_dir(dir);
    Ok(to)
}

fn count_refused(dir: &Path) -> u32 {
    fs::read_dir(dir.join("refused"))
        .map(|rd| {
            shown_u32(
                rd.filter_map(Result::ok)
                    .filter(|e| e.path().extension().is_some_and(|x| x == EXT))
                    .count(),
            )
        })
        .unwrap_or(0)
}

#[uniffi::export]
impl StrokeOutbox {
    /// Creates the folder if needed and loads every stroke kept there. Unreadable files are moved to `damaged/`.
    #[uniffi::constructor]
    pub fn open(dir: String) -> CoreResult<Arc<Self>> {
        let dir = PathBuf::from(dir);
        fs::create_dir_all(&dir).map_err(io)?;
        let mut loaded: Vec<(u64, KeptStroke)> = Vec::new();
        let mut damaged = Vec::new();
        let mut names: Vec<PathBuf> = fs::read_dir(&dir)
            .map_err(io)?
            .filter_map(Result::ok)
            .map(|e| e.path())
            .filter(|p| p.is_file())
            .collect();
        names.sort();
        for path in names {
            let ext = path.extension().map(|x| x.to_string_lossy().into_owned());
            let label = path
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default();
            match ext.as_deref() {
                Some(EXT) => match fs::read(&path).map_err(io).and_then(|b| decode_file(&b)) {
                    Ok((stroke, seq)) => loaded.push((seq, stroke)),
                    Err(e) => match move_into(&dir, "damaged", &path) {
                        Ok(_) => damaged.push(format!("{label}: {e}; moved to damaged/")),
                        Err(_) => damaged.push(format!("{label}: {e}; could not be moved")),
                    },
                },
                Some(TMP_EXT) => match move_into(&dir, "damaged", &path) {
                    Ok(_) => damaged.push(format!("{label}: unfinished write; moved to damaged/")),
                    Err(_) => {
                        damaged.push(format!("{label}: unfinished write; could not be moved"))
                    }
                },
                _ => {}
            }
        }
        loaded.sort_by_key(|(seq, _)| *seq);
        let mut state = State {
            entries: VecDeque::new(),
            known: HashSet::new(),
            next_seq: 1,
            connected: false,
            conn: 0,
            to_remove: Vec::new(),
            to_park: Vec::new(),
            refused: count_refused(&dir),
        };
        let count = shown_u32(loaded.len());
        for (seq, stroke) in loaded {
            // `seq` is whatever a file holds: at the top of u64 the order stops rising instead of overflowing.
            state.next_seq = state.next_seq.max(seq.saturating_add(1));
            if !state.known.insert(stroke.commit.stroke_id.clone()) {
                continue;
            }
            state.entries.push_back(Entry {
                stroke: Arc::new(stroke),
                seq,
                on_disk: true,
                sent_conn: 0,
                handed_ms: None,
                retry_at: None,
                backoff_ms: LATER_FIRST_MS,
            });
        }
        Ok(Arc::new(StrokeOutbox {
            dir,
            state: Mutex::new(state),
            persist_gate: Mutex::new(()),
            report: OutboxReport {
                loaded: count,
                damaged,
            },
        }))
    }

    /// What `open` found.
    pub fn open_report(&self) -> OutboxReport {
        self.report.clone()
    }

    /// The folder refused strokes are parked in.
    pub fn refused_dir(&self) -> String {
        self.dir.join("refused").to_string_lossy().into_owned()
    }

    /// Memory only. `false` when this stroke ID is already kept (a no-op); an error for an ID that is not one.
    pub fn keep(&self, stroke: KeptStroke) -> CoreResult<bool> {
        id_bytes(stroke.commit.note_id.as_str())?;
        id_bytes(stroke.commit.sheet_id.as_str())?;
        id_bytes(stroke.commit.stroke_id.as_str())?;
        let mut stroke = stroke;
        if stroke
            .vp
            .as_ref()
            .is_some_and(|v| v.len() != 4 || v.iter().any(|f| !f.is_finite()))
        {
            stroke.vp = None;
        }
        let mut s = lock(&self.state);
        if !s.known.insert(stroke.commit.stroke_id.clone()) {
            return Ok(false);
        }
        let seq = s.next_seq;
        s.next_seq = seq.saturating_add(1);
        s.entries.push_back(Entry {
            stroke: Arc::new(stroke),
            seq,
            on_disk: false,
            sent_conn: 0,
            handed_ms: None,
            retry_at: None,
            backoff_ms: LATER_FIRST_MS,
        });
        Ok(true)
    }

    /// Writes every kept stroke not yet on disk, removes the files of resolved ones and parks refused ones. Call it off the
    /// link thread; disk work happens outside the state lock. A write that fails leaves the stroke in memory for the next call.
    pub fn persist(&self) -> PersistReport {
        let _gate = lock(&self.persist_gate);
        let (writes, removes, parks) = {
            let mut s = lock(&self.state);
            let writes: Vec<(MarkId, Arc<KeptStroke>, u64)> = s
                .entries
                .iter()
                .filter(|e| !e.on_disk)
                .map(|e| (e.stroke.commit.stroke_id.clone(), e.stroke.clone(), e.seq))
                .collect();
            (
                writes,
                std::mem::take(&mut s.to_remove),
                std::mem::take(&mut s.to_park),
            )
        };
        let mut report = PersistReport {
            written: 0,
            removed: 0,
            parked: 0,
            failed: 0,
            errors: Vec::new(),
        };
        let mut written_ids = Vec::new();
        for (id, stroke, seq) in &writes {
            let result = encode_file(stroke, *seq)
                .map_err(|e| e.to_string())
                .and_then(|bytes| {
                    write_atomic(&self.dir, &file_name(id), &bytes)
                        .map_err(|e| format!("write failed ({:?})", e.kind()))
                });
            match result {
                Ok(()) => {
                    report.written += 1;
                    written_ids.push(id.clone());
                }
                Err(e) => {
                    report.failed += 1;
                    report
                        .errors
                        .push(format!("{}: {e}", &id.as_str()[..id.as_str().len().min(8)]));
                }
            }
        }
        let mut retry_remove = Vec::new();
        for id in removes {
            match fs::remove_file(self.dir.join(file_name(&id))) {
                Ok(()) => report.removed += 1,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => {
                    report.errors.push(format!(
                        "{}: remove failed ({:?})",
                        &id.as_str()[..id.as_str().len().min(8)],
                        e.kind()
                    ));
                    retry_remove.push(id);
                }
            }
        }
        let mut retry_park = Vec::new();
        for p in parks {
            let refused = self.dir.join("refused");
            let name = file_name(&p.id);
            let ok = (|| -> std::io::Result<()> {
                fs::create_dir_all(&refused)?;
                let from = self.dir.join(&name);
                if from.exists() {
                    move_into(&self.dir, "refused", &from)?;
                } else {
                    let bytes = encode_file(&p.stroke, p.seq)
                        .map_err(|_| std::io::Error::other("encode"))?;
                    write_atomic(&refused, &name, &bytes)?;
                }
                let _ = fs::write(
                    refused.join(format!("{}.why", p.id)),
                    format!("{}\n", p.reason),
                );
                Ok(())
            })();
            match ok {
                Ok(()) => report.parked += 1,
                Err(e) => {
                    report.errors.push(format!(
                        "{}: park failed ({:?})",
                        &p.id.as_str()[..p.id.as_str().len().min(8)],
                        e.kind()
                    ));
                    retry_park.push(p);
                }
            }
        }
        let mut s = lock(&self.state);
        for e in s.entries.iter_mut() {
            if written_ids.contains(&e.stroke.commit.stroke_id) {
                e.on_disk = true;
            }
        }
        s.to_remove.extend(retry_remove);
        s.refused = s.refused.saturating_add(report.parked);
        s.to_park.extend(retry_park);
        report
    }

    /// A connection reached `welcome` with a Mac that confirms strokes: every kept stroke is due once on it.
    pub fn connected(&self, now_ms: u64) {
        let mut s = lock(&self.state);
        s.connected = true;
        s.conn += 1;
        for e in s.entries.iter_mut() {
            e.handed_ms = None;
            e.retry_at = None;
            e.backoff_ms = LATER_FIRST_MS;
        }
        let _ = now_ms;
    }

    /// The connection ended.
    pub fn disconnected(&self) {
        let mut s = lock(&self.state);
        s.connected = false;
        for e in s.entries.iter_mut() {
            e.handed_ms = None;
            e.retry_at = None;
        }
    }

    /// Strokes to send now, oldest first, marked as sent: those not yet sent on this connection, those the Mac answered "later"
    /// whose time has come, and those with no verdict 30 s after they were handed out.
    pub fn due(&self, now_ms: u64) -> Vec<KeptStroke> {
        let mut s = lock(&self.state);
        if !s.connected {
            return Vec::new();
        }
        let conn = s.conn;
        let mut out = Vec::new();
        for e in s.entries.iter_mut() {
            let due = if e.sent_conn != conn {
                true
            } else if let Some(t) = e.retry_at {
                now_ms >= t
            } else if let Some(h) = e.handed_ms {
                now_ms.saturating_sub(h) >= SAFETY_NET_MS
            } else {
                false
            };
            if due {
                e.sent_conn = conn;
                e.handed_ms = Some(now_ms);
                e.retry_at = None;
                out.push((*e.stroke).clone());
            }
        }
        out
    }

    /// The Mac's verdict. `false` when the stroke is not kept (an answer to a duplicate, say).
    pub fn resolve(&self, stroke_id: MarkId, verdict: StrokeVerdict, now_ms: u64) -> bool {
        let mut s = lock(&self.state);
        let Some(pos) = s
            .entries
            .iter()
            .position(|e| e.stroke.commit.stroke_id == stroke_id)
        else {
            return false;
        };
        match verdict {
            StrokeVerdict::Saved => {
                s.entries.remove(pos);
                s.known.remove(&stroke_id);
                s.to_remove.push(stroke_id);
            }
            StrokeVerdict::Later => {
                let e = &mut s.entries[pos];
                e.handed_ms = None;
                e.retry_at = Some(now_ms + e.backoff_ms);
                e.backoff_ms = (e.backoff_ms * 2).min(LATER_MAX_MS);
            }
            StrokeVerdict::Refused { reason } => {
                let e = s.entries.remove(pos).expect("position found");
                // The ID stays known: the same stroke kept again is still the refused one.
                s.to_park.push(Parked {
                    id: stroke_id,
                    stroke: e.stroke,
                    seq: e.seq,
                    reason,
                });
            }
        }
        true
    }

    pub fn counts(&self) -> OutboxCounts {
        let s = lock(&self.state);
        OutboxCounts {
            waiting: shown_u32(s.entries.len()),
            // Both are only shown, so the sum stops at the top too.
            refused: s.refused.saturating_add(shown_u32(s.to_park.len())),
            bytes_waiting: s
                .entries
                .iter()
                .map(|e| e.stroke.commit.samples.len() as u64)
                .sum(),
        }
    }
}
