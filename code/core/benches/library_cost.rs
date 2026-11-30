//! What the library calls that look a note up cost with a shelf of notes: [`NOTES`] documents, every
//! [`INKED_EVERY`]th holding [`STROKES`] pen strokes, all closed.
//!
//! - `list_notes`;
//! - `open_note` of a closed note with ink, and of an empty one (each then closed, untimed);
//! - `note_sync_digest` and `note_sync_heads` of a closed note;
//! - `create_note` (the note is deleted and purged again, untimed).
//!
//! Each figure is the median and the p95 of [`PASSES`] calls, in milliseconds, with the files in the page cache. It also
//! prints what the note files hold on disk. Run: `cargo bench --locked --bench library_cost`.
#[path = "../tests/common/mod.rs"]
mod common;

use common::{doc_file, marks, path, request};
use std::{hint::black_box, time::Instant};
use syncr_core::*;

const NOTES: usize = 200;
const INKED_EVERY: usize = 5;
const STROKES: usize = 40;
const SAMPLES: u32 = 400;
const PASSES: usize = 30;

/// A wandering line with changing pressure, tilt and orientation, as a pen gives it.
fn stroke(n: usize) -> Vec<u8> {
    let channel = |value: &dyn Fn(f32) -> f32| (0..SAMPLES).map(|i| value(i as f32)).collect();
    encode_samples(SampleChannels {
        x: channel(&|i| 100.0 + i * 0.9 + n as f32),
        y: channel(&|i| 200.0 + 40.0 * (i / 23.0).sin() + n as f32 * 30.0),
        pressure: channel(&|i| 0.5 + 0.4 * (i / 37.0).sin()),
        elapsed_ms: (0..SAMPLES).map(|i| i * 4).collect(),
        tilt: Some(channel(&|i| 0.4 + 0.1 * (i / 50.0).sin())),
        orientation: Some(channel(&|i| (i / 90.0).sin())),
    })
    .unwrap()
}

/// Times `call` over the passes, running `after` on its result untimed, and prints the figures.
fn time<T>(name: &str, mut call: impl FnMut() -> T, mut after: impl FnMut(T)) {
    let mut times: Vec<f64> = (0..PASSES)
        .map(|_| {
            let start = Instant::now();
            let result = call();
            let took = start.elapsed().as_secs_f64() * 1e3;
            after(result);
            took
        })
        .collect();
    times.sort_by(f64::total_cmp);
    println!(
        "{name:36} median {:8.3} ms  p95 {:8.3} ms",
        times[PASSES / 2],
        times[(PASSES - 1) * 95 / 100]
    );
}

fn main() {
    let root = tempfile::tempdir().unwrap();
    let lib = open_library(path(root.path())).unwrap();
    let mut notes = Vec::with_capacity(NOTES);
    for n in 0..NOTES {
        let request = request(None);
        lib.create_note(request.clone()).unwrap();
        if n % INKED_EVERY == 0 {
            let note = lib.open_note(request.note_id.clone()).unwrap();
            let creation = note.snapshot().unwrap().sheets[0]
                .creation_operation_id
                .clone();
            for s in 0..STROKES {
                let add = MarkMutation::AddStroke {
                    mark_id: new_id().into(),
                    sheet_id: request.first_sheet_id.clone(),
                    samples: stroke(s),
                    brush: common::brush(),
                };
                black_box(
                    note.submit(marks(vec![add], vec![creation.clone()]))
                        .unwrap(),
                );
            }
            note.close_note().unwrap();
        }
        notes.push(request.note_id);
    }
    let bytes: u64 = notes
        .iter()
        .map(|id| std::fs::metadata(doc_file(root.path(), id)).unwrap().len())
        .sum();
    println!(
        "{NOTES} notes, {} with {STROKES} strokes of {SAMPLES} samples; note files {:.1} MiB; {PASSES} calls each",
        NOTES.div_ceil(INKED_EVERY),
        bytes as f64 / (1024.0 * 1024.0)
    );
    // The last note with ink, and the last empty one.
    let inked = &notes[(NOTES - 1) / INKED_EVERY * INKED_EVERY];
    let empty = &notes[NOTES - 1];

    time(
        "list_notes",
        || lib.list_notes().unwrap(),
        |notes| assert_eq!(notes.len(), NOTES),
    );
    for (name, id) in [("open_note, with ink", inked), ("open_note, empty", empty)] {
        time(
            name,
            || lib.open_note(id.clone()).unwrap(),
            |note| note.close_note().unwrap(),
        );
    }
    time(
        "note_sync_digest, closed",
        || lib.note_sync_digest(inked.clone()).unwrap(),
        drop,
    );
    time(
        "note_sync_heads, closed",
        || lib.note_sync_heads(inked.clone()).unwrap(),
        drop,
    );
    time(
        "create_note",
        || {
            let request = request(None);
            lib.create_note(request.clone()).unwrap();
            request.note_id
        },
        |id| {
            lib.delete_note(id.clone()).unwrap();
            lib.purge_note(id).unwrap();
        },
    );
}
