//! The store's upgrade path: a note, a canvas and the library catalog in `fixtures/store-v9/`, written by the core as of
//! `aadb118`, open and read the same. Their logs hold the run of every command that `model/pinned_tests.rs` makes (the
//! same IDs), undo and redo included.
//!
//! "The same" is in bytes. What today's core makes of each stored command is the canonical bytes, payload and receipt the
//! old file holds, and what it works out from that log is the effect rows and the projection the file holds. So this pins
//! what is written as well as what is read: old files and old apps read these bytes. One difference is intended: the old
//! core also wrote a stroke's samples into the payload, and today's leaves them out, so today's payload is the old one with
//! exactly those cut. The fixtures are never rewritten; a new storage format gets a new fixture beside them.
use crate::{
    library::sync::{fill_bytes, table_fetch},
    model::{canonical, reducer::State},
    test_support::{
        command,
        ink::{add_stroke, blob},
        marks, path, png, shared_snapshot,
    },
    *,
};
use rusqlite::{Connection, OpenFlags, types::Value};
use std::{collections::BTreeSet, path::Path, sync::Arc};

const NOTE: &str = "00000000000000000000000002";
const CANVAS: &str = "00000000000000000000000061";
const FILES: [&str; 3] = [
    "00000000000000000000000002.snote",
    "00000000000000000000000061.scanvas",
    "library.sqlite3",
];
/// The installation that wrote the fixtures; the operations of its companion are another author's.
const AUTHOR: &str = "00000000000000000000000900";

/// The fixtures, copied where the core may write to them.
fn old_library() -> tempfile::TempDir {
    let from = Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures/store-v9");
    let root = tempfile::tempdir().unwrap();
    for name in FILES {
        std::fs::copy(from.join(name), root.path().join(name)).unwrap();
    }
    root
}

fn read_only(file: &Path) -> Connection {
    Connection::open_with_flags(file, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap()
}

fn query<T>(
    db: &Connection,
    sql: &str,
    row: impl FnMut(&rusqlite::Row) -> rusqlite::Result<T>,
) -> Vec<T> {
    db.prepare(sql)
        .unwrap()
        .query_map([], row)
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap()
}

fn tables(db: &Connection) -> Vec<String> {
    query(
        db,
        "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name",
        |r| r.get(0),
    )
}

/// Every row of every table, values and the types SQLite holds them as.
fn everything(db: &Connection) -> Vec<(String, Vec<Value>)> {
    tables(db)
        .into_iter()
        .flat_map(|table| {
            let columns = db
                .prepare(&format!("SELECT * FROM {table}"))
                .unwrap()
                .column_count();
            query(db, &format!("SELECT * FROM {table} ORDER BY 1"), |r| {
                (0..columns).map(|i| r.get(i)).collect()
            })
            .into_iter()
            .map(move |row| (table.clone(), row))
        })
        .collect()
}

/// The types of the columns of every row, as the set of what occurs in each table.
fn column_types(db: &Connection) -> BTreeSet<String> {
    everything(db)
        .into_iter()
        .map(|(table, row)| {
            let types: Vec<_> = row.iter().map(|v| v.data_type().to_string()).collect();
            format!("{table}: {}", types.join(" "))
        })
        .collect()
}

struct Logged {
    id: OperationId,
    local_sequence: Vec<u8>,
    author: AuthorId,
    canonical: Vec<u8>,
    payload: String,
    receipt: String,
}

fn log(db: &Connection) -> Vec<Logged> {
    query(
        db,
        "SELECT id, local_sequence, author_id, canonical, payload, receipt FROM operations ORDER BY local_sequence",
        |r| {
            Ok(Logged {
                id: r.get(0)?,
                local_sequence: r.get(1)?,
                author: r.get(2)?,
                canonical: r.get(3)?,
                payload: r.get(4)?,
                receipt: r.get(5)?,
            })
        },
    )
}

/// The command a stored payload holds. A payload leaves out a picture's bytes, which have a table of their own.
fn stored_command(db: &Connection, payload: &str) -> Command {
    let mut command: Command = store::parse(payload).unwrap();
    if let CommandBody::ImageMarks { mutations } = &mut command.body {
        for mutation in mutations {
            if let ImageMutation::Add {
                image_id, bytes, ..
            } = mutation
            {
                *bytes = db
                    .query_row(
                        "SELECT bytes FROM images WHERE image_id=?1",
                        [&*image_id],
                        |r| r.get(0),
                    )
                    .unwrap();
            }
        }
    }
    command
}

/// What today's core logs for the command in `payload`, a payload of the old core: the same text, each stroke's samples
/// (which the old core wrote into it too, and the `samples` table holds) cut out.
fn without_samples(db: &Connection, payload: &str, command: &Command) -> String {
    let mut cut = payload.to_string();
    if let CommandBody::Marks { mutations } = &command.body {
        for mutation in mutations {
            if let MarkMutation::AddStroke {
                mark_id, samples, ..
            } = mutation
            {
                let stored: Vec<u8> = db
                    .query_row(
                        "SELECT bytes FROM samples WHERE mark_id=?1",
                        [mark_id],
                        |r| r.get(0),
                    )
                    .unwrap();
                assert_eq!(samples, &stored);
                let field = format!("\"samples\":{},", store::json(samples).unwrap());
                assert!(cut.contains(&field), "{payload}");
                cut = cut.replacen(&field, "", 1);
            }
        }
    }
    cut
}

/// The effect rows of `table`, by operation.
fn effect_rows(db: &Connection, table: &str) -> std::collections::HashMap<OperationId, String> {
    if !tables(db).iter().any(|t| t == table) {
        return Default::default();
    }
    query(
        db,
        &format!("SELECT operation_id, effects FROM {table}"),
        |r| Ok((r.get(0)?, r.get(1)?)),
    )
    .into_iter()
    .collect()
}

#[test]
fn an_old_log_makes_the_same_bytes_effects_and_projection_today() {
    let root = old_library();
    for file in &FILES[..2] {
        let db = read_only(&root.path().join(file));
        let log = log(&db);
        let (mut marks_left, mut text_left) = (
            effect_rows(&db, "mark_effects"),
            effect_rows(&db, "text_effects"),
        );
        let first = &log[0];
        let request: CreateNoteRequest = store::parse(&first.payload).unwrap();
        assert_eq!(store::json(&request).unwrap(), first.payload);
        assert_eq!(
            canonical::creation(&request, &first.author).unwrap(),
            first.canonical
        );
        let mut state = State::new(&request);
        for (at, row) in log.iter().enumerate() {
            let what = format!("{file}: {}", row.id);
            let receipt: Receipt = store::parse(&row.receipt).unwrap();
            assert_eq!(store::json(&receipt).unwrap(), row.receipt, "{what}");
            assert_eq!(
                (&receipt.operation_id, receipt.duplicate),
                (&row.id, false),
                "{what}"
            );
            assert_eq!(
                row.local_sequence,
                receipt.local_sequence.to_be_bytes(),
                "{what}"
            );
            if at == 0 {
                continue;
            }
            let command = stored_command(&db, &row.payload);
            let logged_today = store::json(&command).unwrap();
            assert_eq!(
                logged_today,
                without_samples(&db, &row.payload, &command),
                "{what}"
            );
            // Today's payload and the side tables give the whole command back.
            let mut read: Command = store::parse(&logged_today).unwrap();
            fill_bytes(&mut read, &mut table_fetch(&db)).unwrap();
            assert_eq!(read, command, "{what}");
            assert_eq!(
                canonical::command(&command, &request.note_id, &row.author).unwrap(),
                row.canonical,
                "{what}"
            );
            let before = state.clone();
            state.apply_logged(&command, &row.author).unwrap();
            state.sequence += 1;
            let effects = state.mark_effects_since(&before);
            assert_eq!(
                (!effects.is_empty()).then(|| store::json(&effects).unwrap()),
                marks_left.remove(&row.id),
                "{what}: mark effects"
            );
            assert_eq!(
                (!state.text_effects.is_empty()).then(|| store::json(&state.text_effects).unwrap()),
                text_left.remove(&row.id),
                "{what}: text effects"
            );
        }
        assert!(
            marks_left.is_empty() && text_left.is_empty(),
            "{file}: effect rows without an operation"
        );
        let stored: String = db
            .query_row("SELECT state FROM document", [], |r| r.get(0))
            .unwrap();
        // The state the commands build one at a time, as commits build it, is the one stored. (`store::replay` also stacks
        // the sheets of a note from before the canvas, so it is not the projection of a note with added pages.)
        assert_eq!(store::json(&state).unwrap(), stored, "{file}: projection");
        assert_eq!(
            store::json(&store::load(&db).unwrap()).unwrap(),
            stored,
            "{file}: the stored projection read back"
        );
    }
}

#[test]
fn an_old_library_opens_reads_the_same_and_takes_new_rows_of_the_same_types() {
    let root = old_library();
    let old: Vec<_> = FILES
        .iter()
        .map(|f| everything(&read_only(&root.path().join(f))))
        .collect();
    let old_types: Vec<_> = FILES
        .iter()
        .map(|f| column_types(&read_only(&root.path().join(f))))
        .collect();
    let lib = open_library(path(root.path())).unwrap();
    assert_eq!(lib.author_id().as_str(), AUTHOR);
    let listed: Vec<_> = lib
        .list_notes()
        .unwrap()
        .into_iter()
        .map(|n| (n.id.to_string(), n.title, n.kind))
        .collect();
    assert_eq!(listed.len(), 2);
    assert!(listed.contains(&(NOTE.into(), "Renamed".into(), NoteKind::Note)));
    assert!(listed.contains(&(CANVAS.into(), "Pinned".into(), NoteKind::Canvas)));
    for (id, file) in [(NOTE, FILES[0]), (CANVAS, FILES[1])] {
        let db = read_only(&root.path().join(file));
        let log = log(&db);
        let note = lib.open_note(id.into()).unwrap();
        assert_eq!(
            note.sync_digest().unwrap().operation_count as usize,
            log.len()
        );
        for row in &log {
            let receipt: Receipt = store::parse(&row.receipt).unwrap();
            assert_eq!(
                note.lookup_operation(row.id.clone()).unwrap(),
                OperationLookup::Committed {
                    receipt: receipt.clone()
                }
            );
            // A retry of a stored command is a duplicate: today's canonical bytes of it are the stored ones.
            if row.id != log[0].id {
                let command = stored_command(&db, &row.payload);
                let retried = if row.author.as_str() == AUTHOR {
                    note.submit(command)
                } else {
                    note.submit_agent(command)
                };
                assert!(retried.unwrap().duplicate, "{file}: {}", row.id);
            }
        }
        let samples: Vec<(MarkId, Vec<u8>)> =
            query(&db, "SELECT mark_id, bytes FROM samples", |r| {
                Ok((r.get(0)?, r.get(1)?))
            });
        for (mark, bytes) in samples {
            assert_eq!(note.get_samples(mark).unwrap(), bytes);
        }
        if tables(&db).iter().any(|t| t == "images") {
            let images: Vec<(MarkId, Vec<u8>)> =
                query(&db, "SELECT image_id, bytes FROM images", |r| {
                    Ok((r.get(0)?, r.get(1)?))
                });
            for (image, bytes) in images {
                assert_eq!(note.get_image_bytes(image).unwrap(), bytes);
            }
        }
        note.snapshot().unwrap();
        note.close_note().unwrap();
    }
    // The purged note's IDs stay reserved.
    let purged = CreateNoteRequest {
        operation_id: "00000000000000000000000070".into(),
        note_id: "00000000000000000000000071".into(),
        first_sheet_id: new_id().into(),
        title: "Again".into(),
        notebook: None,
        kind: NoteKind::Note,
    };
    assert!(matches!(
        lib.create_note(purged),
        Err(CoreError::IdCollision { .. })
    ));
    // Reading rewrote nothing.
    for (file, old) in FILES[..2].iter().zip(&old) {
        assert_eq!(
            &everything(&read_only(&root.path().join(file))),
            old,
            "{file}"
        );
    }
    // New rows, one for each table a command or a purge writes, hold the types the old rows do.
    let note = lib.open_note(NOTE.into()).unwrap();
    let snapshot = note.snapshot().unwrap();
    let sheet = &snapshot.sheets[0];
    let creation = vec![sheet.creation_operation_id.clone()];
    let line = blob(&[(1.0, 2.0, 0.5, 0), (3.0, 4.0, 0.5, 4)]);
    let (stroke, image): (MarkId, MarkId) = (new_id().into(), new_id().into());
    note.submit(marks(
        vec![
            add_stroke(stroke.clone(), sheet.id.clone(), line.clone()),
            MarkMutation::AddText {
                mark_id: new_id().into(),
                sheet_id: sheet.id.clone(),
                role: TextRole::Free,
                origin_x: 0.0,
                origin_y: 0.0,
                width: 100.0,
                text: "new".into(),
                style: TextStyle {
                    size: BrushSize::Small,
                    colour: InkColour::Ink,
                },
            },
        ],
        creation.clone(),
    ))
    .unwrap();
    note.submit(command(
        CommandBody::ImageMarks {
            mutations: vec![ImageMutation::Add {
                image_id: image.clone(),
                bytes: png(),
                media_type: ImageMediaType::Png,
                pixel_width: 1,
                pixel_height: 1,
                placement: ImagePlacement::Canvas {
                    sheet_id: sheet.id.clone(),
                    x: 1.0,
                    y: 2.0,
                    width: 10.0,
                    height: 10.0,
                },
            }],
        },
        creation,
    ))
    .unwrap();
    // Samples and picture bytes are stored as they were given.
    assert_eq!(note.get_samples(stroke).unwrap(), line);
    assert_eq!(note.get_image_bytes(image).unwrap(), png());
    note.close_note().unwrap();
    let named: Vec<(String, u32)> = query(
        &read_only(&root.path().join(FILES[0])),
        "SELECT DISTINCT note_id, payload_version FROM operations",
        |r| Ok((r.get(0)?, r.get(1)?)),
    );
    assert_eq!(named, [(NOTE.to_string(), 1)]);
    let gone = CreateNoteRequest {
        operation_id: new_id().into(),
        note_id: new_id().into(),
        first_sheet_id: new_id().into(),
        title: "Gone".into(),
        notebook: None,
        kind: NoteKind::Note,
    };
    lib.create_note(gone.clone()).unwrap();
    lib.delete_note(gone.note_id.clone()).unwrap();
    lib.purge_note(gone.note_id).unwrap();
    drop((note, lib));
    for (file, old_types) in FILES.iter().zip(&old_types) {
        assert_eq!(
            &column_types(&read_only(&root.path().join(file))),
            old_types,
            "{file}"
        );
    }
}

/// A library of the old fixtures' author holding only the fixture note's creation, so that the whole of the old log is new
/// to it; then the same library under an author of its own, as another device has.
fn only_the_creation() -> (tempfile::TempDir, Arc<SyncrLibrary>, Arc<Note>) {
    let root = tempfile::tempdir().unwrap();
    std::fs::copy(
        old_library().path().join(FILES[2]),
        root.path().join(FILES[2]),
    )
    .unwrap();
    // The fixtures' catalog reserves a purged note's IDs, not this note's.
    let creation = &log(&read_only(&old_library().path().join(FILES[0])))[0];
    let lib = open_library(path(root.path())).unwrap();
    lib.create_note(store::parse(&creation.payload).unwrap())
        .unwrap();
    let note = lib.open_note(NOTE.into()).unwrap();
    (root, lib, note)
}
fn under_a_new_author(
    root: &Path,
    lib: Arc<SyncrLibrary>,
    note: Arc<Note>,
) -> (Arc<SyncrLibrary>, Arc<Note>) {
    note.close_note().unwrap();
    drop((note, lib));
    Connection::open(root.join(FILES[2]))
        .unwrap()
        .execute(
            "UPDATE installation SET value=?1 WHERE key='author_id'",
            [new_id()],
        )
        .unwrap();
    let lib = open_library(path(root)).unwrap();
    let note = lib.open_note(NOTE.into()).unwrap();
    (lib, note)
}
/// Sends `to` the delta of what it lacks from `from`.
fn send_delta(from: &Note, to: &Note) -> DeltaMerge {
    let tmp = tempfile::tempdir().unwrap();
    let file = tmp.path().join("delta");
    let receipt = from
        .export_delta(to.sync_heads().unwrap(), path(&file))
        .unwrap();
    assert!(receipt.anchored);
    to.merge_delta(path(&file)).unwrap()
}
fn assert_converged(a: &Note, b: &Note) {
    assert_eq!(a.sync_digest().unwrap(), b.sync_digest().unwrap());
    // Each side holds its own new stroke first, so the strokes are compared in ID order.
    let sorted = |note| {
        let mut s = shared_snapshot(note);
        s.strokes.sort_by(|a, b| a.id.cmp(&b.id));
        s
    };
    let (a_shared, b_shared) = (sorted(a), sorted(b));
    assert_eq!(a_shared, b_shared);
    for stroke in a_shared.strokes {
        assert_eq!(
            a.get_samples(stroke.id.clone()).unwrap(),
            b.get_samples(stroke.id).unwrap()
        );
    }
}
/// The payloads in a note's file that spell out stroke samples.
fn payloads_with_samples(root: &Path) -> usize {
    log(&read_only(&root.join(FILES[0])))
        .iter()
        .filter(|row| row.payload.contains("\"samples\""))
        .count()
}

#[test]
fn an_old_format_note_exports_the_same_and_syncs_by_copy_and_by_delta_both_ways() {
    let old_root = old_library();
    let old_file = old_root.path().join(FILES[0]);
    let old_rows = everything(&read_only(&old_file));
    assert!(payloads_with_samples(old_root.path()) > 0);
    let old_lib = open_library(path(old_root.path())).unwrap();
    let old = old_lib.open_note(NOTE.into()).unwrap();
    let tmp = tempfile::tempdir().unwrap();
    let copy = tmp.path().join("copy.snote");
    old.export_copy(path(&copy)).unwrap();
    assert_eq!(everything(&read_only(&copy)), old_rows, "the export");

    // By copy: every old operation is accepted, and logged today's way.
    let (by_copy_root, _by_copy_lib, by_copy) = only_the_creation();
    let report = by_copy.merge_copy(path(&copy)).unwrap();
    assert_eq!(report.rejected, []);
    assert_eq!(by_copy.sync_digest().unwrap(), old.sync_digest().unwrap());
    assert_eq!(payloads_with_samples(by_copy_root.path()), 0);

    // By delta, from the old rows.
    let (new_root, new_lib, new) = only_the_creation();
    let merged = send_delta(&old, &new);
    assert!(merged.complete);
    assert_eq!(merged.report.rejected, []);
    assert_converged(&old, &new);
    assert_eq!(payloads_with_samples(new_root.path()), 0);
    assert_converged(&by_copy, &new);

    // Each side then draws: a delta each way between the file of old rows and the file of new ones.
    let (_new_lib, new) = under_a_new_author(new_root.path(), new_lib, new);
    let sheet = old.snapshot().unwrap().sheets[0].clone();
    for (note, x) in [(&old, 1.0), (&new, 7.0)] {
        let line = blob(&[(x, 2.0, 0.5, 0), (x + 2.0, 4.0, 0.5, 4)]);
        note.submit(marks(
            vec![add_stroke(new_id().into(), sheet.id.clone(), line)],
            vec![sheet.creation_operation_id.clone()],
        ))
        .unwrap();
    }
    for (from, to) in [(&old, &new), (&new, &old)] {
        let merged = send_delta(from, to);
        assert_eq!(
            (merged.report.applied, merged.report.rejected.len()),
            (1, 0)
        );
    }
    assert_converged(&old, &new);
    assert_eq!(payloads_with_samples(new_root.path()), 0);
    // The old file keeps its old rows as they were.
    old.close_note().unwrap();
    let rows = everything(&read_only(&old_file));
    for row in old_rows.iter().filter(|(table, _)| table == "operations") {
        assert!(rows.contains(row));
    }
}
