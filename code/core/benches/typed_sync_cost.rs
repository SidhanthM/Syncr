//! What one typed keystroke costs to sync between two libraries, the way the apps do it: edit (open, splice, snapshot,
//! close), export a delta (the peer's heads, open, export, digest, heads, close), merge it on the other side (open,
//! merge, digest, close), the reads a sync makes there (list, a closed note's digest and heads) and the reload (open,
//! snapshot, close). Each library holds several notes: large ones of many small strokes, one of a few heavy pen strokes
//! (thousands of samples each, as a pad writes them), and small ones, each changed by a few commits that a close may
//! leave behind the stored projection. Every `open_note`, `list_notes` and closed-note digest or heads read scans the
//! whole library, so what a scan pays for a note whose projection is behind is paid several times per keystroke.
//!
//! Two measurements: the keystroke above (`typed`), and the Mac's stroke save (`save`). Both run unless one is named.
//! Run: `cargo bench --locked --bench typed_sync_cost [-- typed|save]`.
#[path = "../tests/common/mod.rs"]
mod common;
use common::{base, brush, marks, path};
use std::{path::Path, sync::Arc, time::Instant};
use syncr_core::*;

const LARGE_STROKES: usize = 2_000;
const LARGE_NOTES: usize = 3;
const SMALL_NOTES: usize = 4;
/// Samples in a heavy stroke: about 330 KB of payload JSON, like the pad strokes in the joined test's ink note.
const HEAVY_SAMPLES: usize = 6_000;
const HEAVY_STROKES: usize = 40;
const KEYS: usize = 80;
/// Commits made on each note before typing (the heavy note's are heavy strokes, the others' typed letters), closed,
/// then merged into the other side and closed.
const LAGS: [usize; LARGE_NOTES + 1 + SMALL_NOTES] = [17, 40, 63, 40, 1, 33, 63, 2];

struct Lib {
    _root: tempfile::TempDir,
    lib: Arc<SyncrLibrary>,
}

struct Doc {
    id: NoteId,
    sheet: SheetId,
    creation: OperationId,
    block: MarkId,
    head: OperationId,
    heavy: bool,
}

fn samples(i: usize, n: usize) -> Vec<u8> {
    let x0 = (i % 500) as f32;
    encode_samples(SampleChannels {
        x: (0..n).map(|k| x0 + (k % 300) as f32).collect(),
        y: (0..n)
            .map(|k| (i / 500) as f32 * 10.0 + k as f32 * 0.01)
            .collect(),
        pressure: vec![0.5; n],
        elapsed_ms: (0..n as u32).map(|k| k * 4).collect(),
        tilt: None,
        orientation: None,
    })
    .unwrap()
}

fn add_strokes(note: &Note, doc: &Doc, range: std::ops::Range<usize>, n: usize) {
    let mutations = range
        .map(|i| MarkMutation::AddStroke {
            mark_id: new_id().into(),
            sheet_id: doc.sheet.clone(),
            samples: samples(i, n),
            brush: brush(),
        })
        .collect();
    note.submit(marks(mutations, vec![doc.creation.clone()]))
        .unwrap();
}

fn create(lib: &Arc<SyncrLibrary>, strokes: usize, heavy: bool) -> Doc {
    let request = CreateNoteRequest {
        operation_id: new_id().into(),
        note_id: new_id().into(),
        first_sheet_id: new_id().into(),
        title: "Typed".into(),
        notebook: None,
        kind: NoteKind::Note,
    };
    lib.create_note(request.clone()).unwrap();
    let note = lib.open_note(request.note_id.clone()).unwrap();
    let block: MarkId = new_id().into();
    let add = marks(
        vec![MarkMutation::AddText {
            mark_id: block.clone(),
            sheet_id: request.first_sheet_id.clone(),
            role: TextRole::Document,
            origin_x: 0.0,
            origin_y: 0.0,
            width: 800.0,
            text: "start".into(),
            style: TextStyle {
                size: BrushSize::Medium,
                colour: InkColour::Ink,
            },
        }],
        vec![request.operation_id.clone()],
    );
    let doc = Doc {
        id: request.note_id,
        sheet: request.first_sheet_id,
        creation: request.operation_id,
        block,
        head: add.operation_id.clone(),
        heavy,
    };
    note.submit(add).unwrap();
    if heavy {
        for i in 0..strokes {
            add_strokes(&note, &doc, i..i + 1, HEAVY_SAMPLES);
        }
    } else {
        for start in (0..strokes).step_by(100) {
            add_strokes(&note, &doc, start..(start + 100).min(strokes), 30);
        }
    }
    // An export stores the projection: every note starts current.
    let scratch = tempfile::tempdir().unwrap();
    note.export_copy(path(&scratch.path().join("c.snote")))
        .unwrap();
    note.close_note().unwrap();
    doc
}

fn splice(note: &Note, doc: &mut Doc, letter: &str) {
    let c = marks(
        vec![MarkMutation::SpliceText {
            mark_id: doc.block.clone(),
            base: base(&doc.head),
            offset: 0,
            delete: 0,
            insert: letter.into(),
        }],
        vec![doc.head.clone()],
    );
    doc.head = c.operation_id.clone();
    note.submit(c).unwrap();
}

/// Bytes this process has written to disk so far.
fn written() -> u64 {
    let mut info: libc::rusage_info_v2 = unsafe { std::mem::zeroed() };
    let r = unsafe {
        libc::proc_pid_rusage(
            std::process::id() as i32,
            libc::RUSAGE_INFO_V2,
            &mut info as *mut _ as *mut libc::rusage_info_t,
        )
    };
    assert_eq!(r, 0);
    info.ri_diskio_byteswritten
}

#[derive(Default)]
struct Times {
    edit: Vec<f64>,
    export: Vec<f64>,
    merge: Vec<f64>,
    reads: Vec<f64>,
    reload: Vec<f64>,
    total: Vec<f64>,
}

fn ms(t: Instant) -> f64 {
    t.elapsed().as_secs_f64() * 1000.0
}

fn pct(v: &[f64], p: f64) -> f64 {
    let mut s = v.to_vec();
    s.sort_by(|a, b| a.partial_cmp(b).unwrap());
    s[((s.len() - 1) as f64 * p).round() as usize]
}

fn sync(from: &Lib, to: &Lib, id: &NoteId, delta: &Path) -> SyncDigest {
    let heads = to.lib.note_sync_heads(id.clone()).unwrap();
    let note = from.lib.open_note(id.clone()).unwrap();
    // A delta is never written over another.
    let _ = std::fs::remove_file(delta);
    assert!(note.export_delta(heads, path(delta)).unwrap().anchored);
    let digest = note.sync_digest().unwrap();
    note.sync_heads().unwrap();
    note.close_note().unwrap();
    digest
}

fn merge(to: &Lib, id: &NoteId, delta: &Path, digest: &SyncDigest) {
    let note = to.lib.open_note(id.clone()).unwrap();
    assert!(note.merge_delta(path(delta)).unwrap().complete);
    assert_eq!(note.sync_digest().unwrap(), *digest);
    note.close_note().unwrap();
}

/// One keystroke typed on `from` and synced to `to`.
fn keystroke(from: &Lib, to: &Lib, doc: &mut Doc, delta: &Path, t: &mut Times) {
    let start = Instant::now();
    let s = Instant::now();
    let note = from.lib.open_note(doc.id.clone()).unwrap();
    splice(&note, doc, "k");
    note.snapshot().unwrap();
    note.close_note().unwrap();
    t.edit.push(ms(s));

    let s = Instant::now();
    let digest = sync(from, to, &doc.id, delta);
    t.export.push(ms(s));

    let s = Instant::now();
    merge(to, &doc.id, delta, &digest);
    t.merge.push(ms(s));

    let s = Instant::now();
    to.lib.list_notes().unwrap();
    to.lib.note_sync_digest(doc.id.clone()).unwrap();
    to.lib.note_sync_heads(doc.id.clone()).unwrap();
    from.lib.note_sync_digest(doc.id.clone()).unwrap();
    t.reads.push(ms(s));

    let s = Instant::now();
    let note = to.lib.open_note(doc.id.clone()).unwrap();
    note.snapshot().unwrap();
    note.close_note().unwrap();
    t.reload.push(ms(s));
    t.total.push(ms(start));
}

fn report(label: &str, t: &Times) {
    let row = |name: &str, v: &[f64]| {
        println!(
            "{label} {name:7} p50 {:7.2} ms  p95 {:7.2} ms",
            pct(v, 0.5),
            pct(v, 0.95)
        )
    };
    row("edit", &t.edit);
    row("export", &t.export);
    row("merge", &t.merge);
    row("reads", &t.reads);
    row("reload", &t.reload);
    row("total", &t.total);
}

fn list_ms(lib: &Lib) -> f64 {
    let v: Vec<f64> = (0..9)
        .map(|_| {
            let s = Instant::now();
            lib.lib.list_notes().unwrap();
            ms(s)
        })
        .collect();
    pct(&v, 0.5)
}

fn typed_sync_cost() {
    let side = || {
        let root = tempfile::tempdir().unwrap();
        let lib = open_library(path(root.path())).unwrap();
        Lib { _root: root, lib }
    };
    let (a, b) = (side(), side());
    let mut docs: Vec<Doc> = (0..LARGE_NOTES)
        .map(|_| create(&a.lib, LARGE_STROKES, false))
        .chain([create(&a.lib, HEAVY_STROKES, true)])
        .chain((0..SMALL_NOTES).map(|_| create(&a.lib, 10, false)))
        .collect();
    let copies = tempfile::tempdir().unwrap();
    for (i, doc) in docs.iter().enumerate() {
        let copy = copies.path().join(format!("{i}.snote"));
        let note = a.lib.open_note(doc.id.clone()).unwrap();
        note.export_copy(path(&copy)).unwrap();
        note.close_note().unwrap();
        b.lib.install_copy(path(&copy)).unwrap();
    }
    println!(
        "list_notes with every projection current: a {:.2} ms, b {:.2} ms",
        list_ms(&a),
        list_ms(&b)
    );
    let delta = copies.path().join("d.sydl");
    for (doc, lag) in docs.iter_mut().zip(LAGS) {
        let note = a.lib.open_note(doc.id.clone()).unwrap();
        for i in 0..lag {
            if doc.heavy {
                add_strokes(&note, doc, i..i + 1, HEAVY_SAMPLES);
            } else {
                splice(&note, doc, "x");
            }
        }
        note.close_note().unwrap();
        let digest = sync(&a, &b, &doc.id, &delta);
        merge(&b, &doc.id, &delta, &digest);
    }
    println!(
        "list_notes after the commits above: a {:.2} ms, b {:.2} ms",
        list_ms(&a),
        list_ms(&b)
    );
    // Typing goes on in the first large note.
    let doc = &mut docs[0];
    for (label, from, to) in [("a->b", &a, &b), ("b->a", &b, &a)] {
        let mut t = Times::default();
        let before = written();
        for _ in 0..KEYS {
            keystroke(from, to, doc, &delta, &mut t);
        }
        let bytes = written() - before;
        report(label, &t);
        println!(
            "{label} bytes written per keystroke (both sides) {:.0} KiB",
            bytes as f64 / KEYS as f64 / 1024.0
        );
    }
}

/// The Mac's stroke save (open, one stroke, close) at 100, 1,000 and 5,000 strokes: time and bytes written per save,
/// over 64 saves, so the one store in 64 that the count rule makes is included. Strokes of 30 samples (as slice 1
/// measured) and of 300 (a longer pen stroke).
fn stroke_save_cost() {
    for n in [30, 300] {
        let root = tempfile::tempdir().unwrap();
        let lib = open_library(path(root.path())).unwrap();
        let doc = create(&lib, 0, false);
        let mut have = 0;
        for size in [100, 1_000, 5_000] {
            let note = lib.open_note(doc.id.clone()).unwrap();
            for start in (have..size).step_by(100) {
                add_strokes(&note, &doc, start..(start + 100).min(size), n);
            }
            let scratch = tempfile::tempdir().unwrap();
            note.export_copy(path(&scratch.path().join("c.snote")))
                .unwrap();
            note.close_note().unwrap();
            have = size;
            let mut times = vec![];
            let before = written();
            for i in 0..64 {
                let s = Instant::now();
                let note = lib.open_note(doc.id.clone()).unwrap();
                add_strokes(&note, &doc, i..i + 1, n);
                note.close_note().unwrap();
                times.push(ms(s));
            }
            have += 64;
            println!(
                "{n:3} samples, {size:5} strokes: save p50 {:6.2} ms, bytes written per save {:6.0} KiB",
                pct(&times, 0.5),
                (written() - before) as f64 / 64.0 / 1024.0
            );
        }
    }
}

fn main() {
    // Cargo adds `--bench`; a word that is not a flag names one measurement.
    let named: Vec<String> = std::env::args()
        .skip(1)
        .filter(|a| !a.starts_with('-'))
        .collect();
    let wanted = |name: &str| named.is_empty() || named.iter().any(|a| a == name);
    assert!(
        named.iter().all(|a| a == "typed" || a == "save"),
        "the measurements are `typed` and `save`"
    );
    if wanted("typed") {
        typed_sync_cost();
    }
    if wanted("save") {
        stroke_save_cost();
    }
}
