//! Crash tests: a child process exits at a fault point (see `fault.rs`) and the parent
//! checks what a reopened library sees.
use crate::{
    test_support::{ink::brush, path},
    *,
};
use std::{path::Path, process::Command as ProcessCommand, sync::Arc};
const CREATE: &str = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
const NOTE: &str = "01ARZ3NDEKTSV4RRFFQ69G5FAW";
const SHEET: &str = "01ARZ3NDEKTSV4RRFFQ69G5FAX";
const ADD: &str = "01ARZ3NDEKTSV4RRFFQ69G5FAY";
const MARK: &str = "01ARZ3NDEKTSV4RRFFQ69G5FAZ";
fn request() -> CreateNoteRequest {
    CreateNoteRequest {
        operation_id: CREATE.into(),
        note_id: NOTE.into(),
        first_sheet_id: SHEET.into(),
        title: "Crash test".into(),
        notebook: None,
        kind: NoteKind::Note,
    }
}
fn command() -> Command {
    Command {
        operation_id: ADD.into(),
        dependencies: vec![CREATE.into()],
        body: CommandBody::Marks {
            mutations: vec![MarkMutation::AddStroke {
                mark_id: MARK.into(),
                sheet_id: SHEET.into(),
                samples: encode_samples(SampleChannels {
                    x: vec![-0.0],
                    y: vec![2.0],
                    pressure: vec![0.5],
                    elapsed_ms: vec![0],
                    tilt: None,
                    orientation: None,
                })
                .unwrap(),
                brush: brush(),
            }],
        },
    }
}
/// A logged stroke payload omits its samples (they stay in the `samples` table). Replaying the log from empty matches
/// `load`, and the reopened note still has the stroke and its samples.
#[test]
fn a_stroke_payload_without_samples_parses_and_replays() {
    let root = tempfile::tempdir().unwrap();
    let lib = open_library(path(root.path())).unwrap();
    lib.create_note(request()).unwrap();
    let note = lib.open_note(NOTE.into()).unwrap();
    note.submit(command()).unwrap();
    let want = note.snapshot().unwrap();
    note.close_note().unwrap();
    drop((note, lib));
    let file = crate::files::doc_file(root.path(), &NOTE.into());
    {
        let db = store::open(&file, false).unwrap();
        let payload: String = db
            .query_row("SELECT payload FROM operations WHERE id=?1", [ADD], |r| {
                r.get(0)
            })
            .unwrap();
        assert!(!payload.contains("\"samples\""), "{payload}");
        let replayed = store::replay(&db).unwrap();
        assert_eq!(replayed.strokes.len(), 1);
        assert_eq!(
            store::json(&replayed).unwrap(),
            store::json(&store::load(&db).unwrap()).unwrap()
        );
    }
    let lib = open_library(path(root.path())).unwrap();
    let note = lib.open_note(NOTE.into()).unwrap();
    assert_eq!(note.snapshot().unwrap().strokes, want.strokes);
    let MarkMutation::AddStroke { samples, .. } = (match command().body {
        CommandBody::Marks { mut mutations } => mutations.remove(0),
        _ => unreachable!(),
    }) else {
        unreachable!()
    };
    assert_eq!(note.get_samples(MARK.into()).unwrap(), samples);
}
/// Runs [crash_probe] in a child process and asserts that it died at `stage`.
pub(crate) fn run_crash_probe(root: &Path, stage: &str, note: Option<&str>) {
    let mut child = ProcessCommand::new(std::env::current_exe().unwrap());
    child
        .args(["--exact", "library::failure_tests::crash_probe"])
        .env("SYNCR_CRASH_ROOT", root)
        .env("SYNCR_CRASH_STAGE", stage);
    if let Some(note) = note {
        child.env("SYNCR_CRASH_NOTE", note);
    }
    let result = child.output().unwrap();
    assert_eq!(
        result.status.code(),
        Some(91),
        "{stage}: {}",
        String::from_utf8_lossy(&result.stderr)
    );
}
/// Child-process entry point: does the operation that reaches `SYNCR_CRASH_STAGE`. A no-op
/// in a normal test run.
#[test]
fn crash_probe() {
    let Ok(root) = std::env::var("SYNCR_CRASH_ROOT") else {
        return;
    };
    let lib = open_library(root.clone()).unwrap();
    let stage = std::env::var("SYNCR_CRASH_STAGE").unwrap();
    if stage.starts_with("upgrade_") {
        let note = std::env::var("SYNCR_CRASH_NOTE").unwrap();
        lib.open_note(note.into()).unwrap();
    } else if stage.starts_with("delete_") {
        lib.delete_note(NOTE.into()).unwrap();
    } else if stage.starts_with("restore_") {
        lib.restore_note(NOTE.into()).unwrap();
    } else if stage.starts_with("purge_") {
        lib.purge_note(NOTE.into()).unwrap();
    } else if stage == "typing_then_kill" {
        // remaining-v1 L.3: many commits, most without a stored projection, then a kill.
        let note = lib.open_note(NOTE.into()).unwrap();
        for i in 0..TYPED {
            note.submit(typed(i)).unwrap();
        }
        std::process::exit(91);
    } else if let Some((exported, n)) = close_kill_stage(&stage) {
        // A burst of commits, then a close (as the Mac does after each save), then the process dies.
        let note = lib.open_note(NOTE.into()).unwrap();
        for i in 0..n {
            note.submit(typed(i)).unwrap();
        }
        if exported {
            // The old way: the projection is current whatever close does.
            let copies = Path::new(&root).join("copies");
            std::fs::create_dir_all(&copies).unwrap();
            note.export_copy(path(&copies.join("copy.syncr"))).unwrap();
        }
        note.close_note().unwrap();
        std::process::exit(91);
    } else if stage.starts_with("command_") {
        lib.open_note(NOTE.into())
            .unwrap()
            .submit(command())
            .unwrap();
    } else {
        lib.create_note(request()).unwrap();
    }
    panic!("Crash fault was not reached");
}
const TYPED: usize = 150;
/// `close_kill_<n>` and `export_close_kill_<n>`: whether the probe exports before closing, and how many commits it makes.
fn close_kill_stage(stage: &str) -> Option<(bool, usize)> {
    let (exported, n) = match stage.strip_prefix("export_close_kill_") {
        Some(n) => (true, n),
        None => (false, stage.strip_prefix("close_kill_")?),
    };
    Some((exported, n.parse().ok()?))
}
/// The `i`th of [TYPED] strokes, each its own commit, as a stand-in for typed text commits.
fn typed(i: usize) -> Command {
    let mut c = command();
    c.operation_id = format!("01ARZ3NDEKTSV4RRFFQ7{i:06}").into();
    if let CommandBody::Marks { mutations } = &mut c.body
        && let MarkMutation::AddStroke { mark_id, .. } = &mut mutations[0]
    {
        *mark_id = format!("01ARZ3NDEKTSV4RRFFQ8{i:06}").into();
    }
    c
}

/// The projection is stored only when it is due; the log holds each commit. A writer killed
/// between stores loses nothing: a reader sees every commit before the note is reopened, and the
/// reopened projection equals a replay of the log from empty (remaining-v1 L.3). Opening it
/// changes nothing in the file.
#[test]
fn a_kill_between_projection_stores_loses_no_commit() {
    let root = tempfile::tempdir().unwrap();
    open_library(path(root.path()))
        .unwrap()
        .create_note(request())
        .unwrap();
    run_crash_probe(root.path(), "typing_then_kill", None);
    let file = crate::files::doc_file(root.path(), &NOTE.into());
    {
        let db = store::open(&file, false).unwrap();
        let (state, behind) = store::load_behind(&db).unwrap();
        assert!(behind, "the stored projection lags the log after a kill");
        assert_eq!(state.strokes.len(), TYPED);
        assert_eq!(state.sequence, 1 + TYPED as u64);
        let replayed = store::replay(&db).unwrap();
        assert_eq!(
            store::json(&state).unwrap(),
            store::json(&replayed).unwrap(),
            "caught up equals replayed from empty"
        );
    }
    let lib = open_library(path(root.path())).unwrap();
    assert_eq!(
        lib.list_notes().unwrap()[0].local_sequence,
        1 + TYPED as u64
    );
    let note = lib.open_note(NOTE.into()).unwrap();
    let s = note.snapshot().unwrap();
    assert_eq!(
        (s.local_sequence, s.strokes.len()),
        (1 + TYPED as u64, TYPED)
    );
    assert!(note.submit(typed(7)).unwrap().duplicate);
    {
        let db = store::open(&file, false).unwrap();
        assert!(
            store::load_behind(&db).unwrap().1,
            "opening stores nothing: the caught-up projection is stored when it is due"
        );
    }
    note.close_note().unwrap();
    assert_eq!(
        stored_sequence(&file),
        1 + 128,
        "and a close that is not due leaves it where the last store put it (the 128th commit)"
    );
}

/// The sequence of the projection stored in `file`, as a reader that does not catch up would see it.
fn stored_sequence(file: &Path) -> u64 {
    let db = store::open(file, false).unwrap();
    let value: String = db
        .query_row("SELECT state FROM document", [], |r| r.get(0))
        .unwrap();
    store::parse::<crate::model::reducer::State>(&value)
        .unwrap()
        .sequence
}

/// Commits store the projection every `SAVE_EVERY`th time; a close stores it only when it is due by the same rule, so a closed
/// note is left fewer than `SAVE_EVERY` commits behind its log. An export always stores it: a copy leaves the library.
#[test]
fn a_close_stores_the_projection_when_due_and_an_export_always_does() {
    let root = tempfile::tempdir().unwrap();
    let lib = open_library(path(root.path())).unwrap();
    lib.create_note(request()).unwrap();
    let file = crate::files::doc_file(root.path(), &NOTE.into());
    let note = lib.open_note(NOTE.into()).unwrap();
    for i in 0..5 {
        note.submit(typed(i)).unwrap();
    }
    assert_eq!(stored_sequence(&file), 1, "five commits stored nothing");
    // Not in the root: a second document with the note's ID there would be scanned too.
    let copies = tempfile::tempdir().unwrap();
    let copy = copies.path().join("copy.syncr");
    note.export_copy(path(&copy)).unwrap();
    assert_eq!(
        stored_sequence(&copy),
        6,
        "an exported copy carries a current projection"
    );
    note.close_note().unwrap();
    assert_eq!(
        stored_sequence(&file),
        6,
        "the export stored it in the file too"
    );
    // Reopened, more commits, closed: a close that is not due leaves the file as it was.
    let note = lib.open_note(NOTE.into()).unwrap();
    for i in 5..10 {
        note.submit(typed(i)).unwrap();
    }
    note.close_note().unwrap();
    assert_eq!(
        stored_sequence(&file),
        6,
        "a close five commits behind stores nothing"
    );
    let (state, behind) = store::load_behind(&store::open(&file, false).unwrap()).unwrap();
    assert!(behind && state.sequence == 11 && state.strokes.len() == 10);
}

/// The property a read of the closed file used to rely on: after a close that left the projection behind, the next open gives the
/// snapshot and the sync digest the note had before the close, and an export of it carries a current projection.
#[test]
fn a_close_that_left_the_projection_behind_changes_neither_snapshot_nor_digest_and_export_is_current()
 {
    let root = tempfile::tempdir().unwrap();
    let lib = open_library(path(root.path())).unwrap();
    lib.create_note(request()).unwrap();
    let file = crate::files::doc_file(root.path(), &NOTE.into());
    let note = lib.open_note(NOTE.into()).unwrap();
    for i in 0..5 {
        note.submit(typed(i)).unwrap();
    }
    let seen = |note: &Note| {
        let mut snapshot = note.snapshot().unwrap();
        // The event stream is per handle: a reopen starts a new one.
        snapshot.cursor = EventCursor {
            stream_id: "STREAM".into(),
            sequence: 0,
        };
        (
            serde_json::to_string(&snapshot).unwrap(),
            note.sync_digest().unwrap(),
        )
    };
    let before = seen(&note);
    note.close_note().unwrap();
    assert_eq!(
        stored_sequence(&file),
        1,
        "the close left the projection behind"
    );
    let note = lib.open_note(NOTE.into()).unwrap();
    assert_eq!(
        seen(&note),
        before,
        "the next open reads the note as it was"
    );
    assert_eq!(stored_sequence(&file), 1, "and stored nothing");
    let copies = tempfile::tempdir().unwrap();
    let copy = copies.path().join("copy.syncr");
    note.export_copy(path(&copy)).unwrap();
    assert_eq!(
        stored_sequence(&copy),
        6,
        "the export carries a current projection"
    );
    note.close_note().unwrap();
}

/// Where each burst of commits followed by a close leaves the file's projection: behind by the commits since the last store.
#[test]
fn a_close_leaves_the_projection_behind_by_fewer_than_save_every_commits() {
    for (n, stored) in [
        (1usize, 1u64),
        (2, 1),
        (63, 1),
        (64, 65),
        (65, 65),
        (127, 65),
        (128, 129),
    ] {
        let root = killed_after_close(&format!("close_kill_{n}"));
        let file = crate::files::doc_file(root.path(), &NOTE.into());
        assert_eq!(stored_sequence(&file), stored, "{n} commits, then a close");
        let (json, _, listed) = seen_after_reopen(root.path());
        assert_eq!(listed, 1 + n as u64);
        let snapshot: NoteSnapshot = serde_json::from_str(&json).unwrap();
        assert_eq!(snapshot.strokes.len(), n);
        assert_eq!(
            stored_sequence(&file),
            stored,
            "{n}: opening, reading and closing the note stored nothing"
        );
    }
}

/// A note reopened behind its log counts from the projection in the file: the commit that makes it `SAVE_EVERY` behind stores it.
#[test]
fn a_note_reopened_behind_its_log_stores_when_it_is_sixty_four_commits_behind() {
    let root = killed_after_close("close_kill_63");
    let file = crate::files::doc_file(root.path(), &NOTE.into());
    assert_eq!(stored_sequence(&file), 1);
    let lib = open_library(path(root.path())).unwrap();
    let note = lib.open_note(NOTE.into()).unwrap();
    note.submit(typed(63)).unwrap();
    assert_eq!(
        stored_sequence(&file),
        65,
        "the 64th commit since the last store stored it"
    );
    note.submit(typed(64)).unwrap();
    assert_eq!(stored_sequence(&file), 65);
    // An export from a note that is behind carries the current projection.
    let copy = root.path().join("copies-never-scanned");
    std::fs::create_dir_all(&copy).unwrap();
    note.export_copy(path(&copy.join("c.syncr"))).unwrap();
    assert_eq!(stored_sequence(&copy.join("c.syncr")), 66);
    note.close_note().unwrap();
}

/// An AddStroke of `n` samples on the test note's sheet.
fn stroke_of(n: usize) -> Command {
    let mut c = command();
    c.operation_id = new_id().into();
    if let CommandBody::Marks { mutations } = &mut c.body
        && let MarkMutation::AddStroke {
            mark_id, samples, ..
        } = &mut mutations[0]
    {
        *mark_id = new_id().into();
        *samples = encode_samples(SampleChannels {
            x: (0..n).map(|i| i as f32).collect(),
            y: vec![2.0; n],
            pressure: vec![0.5; n],
            elapsed_ms: (0..n as u32).collect(),
            tilt: None,
            orientation: None,
        })
        .unwrap();
    }
    c
}
/// A new text block of `chars` characters on the test note's sheet: the text is in its logged payload.
fn typed_block(chars: usize) -> Command {
    let mut c = command();
    c.operation_id = new_id().into();
    if let CommandBody::Marks { mutations } = &mut c.body {
        mutations[0] = MarkMutation::AddText {
            mark_id: new_id().into(),
            sheet_id: SHEET.into(),
            role: TextRole::Free,
            origin_x: 0.0,
            origin_y: 0.0,
            width: 800.0,
            text: "a".repeat(chars),
            style: TextStyle {
                size: BrushSize::Medium,
                colour: InkColour::Ink,
            },
        };
    }
    c
}
/// The size of the projection stored in `file`, and the payload bytes of the operations logged after it.
fn stored_and_tail_bytes(file: &Path) -> (u64, u64) {
    let db = store::open(file, false).unwrap();
    let stored: String = db
        .query_row("SELECT state FROM document", [], |r| r.get(0))
        .unwrap();
    let after = stored_sequence(file).to_be_bytes();
    let tail: i64 = db
        .query_row(
            "SELECT COALESCE(SUM(LENGTH(payload)), 0) FROM operations WHERE local_sequence > ?1",
            [after.as_slice()],
            |r| r.get(0),
        )
        .unwrap();
    (stored.len() as u64, tail as u64)
}

/// A close also stores the projection when what a reader would replay to catch up is heavy: the payloads logged after it
/// come to an eighth of the projection's size and at least 64 KiB. Below that a close leaves it behind; a reader that
/// catches up gets the same note either way. Typed text is in its payload and can be that heavy; a pen stroke's samples
/// are not, however many there are.
#[test]
fn a_close_stores_the_projection_when_the_payloads_after_it_are_heavy() {
    let root = tempfile::tempdir().unwrap();
    let lib = open_library(path(root.path())).unwrap();
    lib.create_note(request()).unwrap();
    let file = crate::files::doc_file(root.path(), &NOTE.into());
    let note = lib.open_note(NOTE.into()).unwrap();
    // A large projection: 2,000 one-sample strokes, stored by an export.
    for _ in 0..2_000 {
        note.submit(stroke_of(1)).unwrap();
    }
    let copies = tempfile::tempdir().unwrap();
    note.export_copy(path(&copies.path().join("c.syncr")))
        .unwrap();
    note.close_note().unwrap();
    let stored = stored_sequence(&file);
    assert_eq!(stored, 2_001);
    // An insertion above the floor but under an eighth of this projection: the close leaves the file behind.
    let note = lib.open_note(NOTE.into()).unwrap();
    note.submit(typed_block(100_000)).unwrap();
    note.close_note().unwrap();
    let (projection, tail) = stored_and_tail_bytes(&file);
    assert!(
        tail >= 64 * 1024 && tail < projection / 8,
        "{tail} of {projection}"
    );
    assert_eq!(
        stored_sequence(&file),
        stored,
        "a light tail is left behind"
    );
    // A bigger one, reopened: the tail counted from the file plus this commit passes an eighth, and the close stores it.
    let note = lib.open_note(NOTE.into()).unwrap();
    note.submit(typed_block(300_000)).unwrap();
    let mid = stored_and_tail_bytes(&file);
    assert!(mid.1 >= projection / 8, "{mid:?}");
    let before = serde_json::to_string(&note.snapshot().unwrap().strokes).unwrap();
    note.close_note().unwrap();
    assert_eq!(stored_sequence(&file), stored + 2, "a heavy tail is stored");
    // In a small note one heavy insertion is enough, and a light commit after it is left behind again.
    let note = lib.open_note(NOTE.into()).unwrap();
    assert_eq!(
        serde_json::to_string(&note.snapshot().unwrap().strokes).unwrap(),
        before
    );
    note.close_note().unwrap();
    let small = tempfile::tempdir().unwrap();
    let lib = open_library(path(small.path())).unwrap();
    lib.create_note(request()).unwrap();
    let file = crate::files::doc_file(small.path(), &NOTE.into());
    let note = lib.open_note(NOTE.into()).unwrap();
    note.submit(typed_block(100_000)).unwrap();
    note.close_note().unwrap();
    assert_eq!(
        stored_sequence(&file),
        2,
        "one heavy insertion in a small note is stored"
    );
    let note = lib.open_note(NOTE.into()).unwrap();
    note.submit(stroke_of(6_000)).unwrap();
    note.close_note().unwrap();
    assert_eq!(
        stored_sequence(&file),
        2,
        "a long pen stroke after it is a light commit, left behind"
    );
    assert!(stored_and_tail_bytes(&file).1 < 1024);
}

/// What a library that opens `root` afresh sees of the note: its snapshot (its author and cursor, which differ per root, blanked), its
/// digest, and the sequence the library's own listing reports.
fn seen_after_reopen(root: &Path) -> (String, String, u64) {
    let lib = open_library(path(root)).unwrap();
    let listed = lib.list_notes().unwrap()[0].local_sequence;
    let note = lib.open_note(NOTE.into()).unwrap();
    let mut snapshot = note.snapshot().unwrap();
    snapshot.cursor.stream_id = "STREAM".into();
    let json = serde_json::to_string(&snapshot)
        .unwrap()
        .replace(lib.author_id().as_str(), "AUTHOR");
    let digest = format!("{:?}", note.sync_digest().unwrap());
    note.close_note().unwrap();
    (json, digest, listed)
}

fn killed_after_close(stage: &str) -> tempfile::TempDir {
    let root = tempfile::tempdir().unwrap();
    open_library(path(root.path()))
        .unwrap()
        .create_note(request())
        .unwrap();
    run_crash_probe(root.path(), stage, None);
    root
}

/// A note closed after a few commits and then killed, reopened: every commit is there, and it reads exactly as the same note closed with a
/// current projection (the old way) does: same snapshot, same digest, same listed sequence.
#[test]
fn a_note_closed_after_a_few_commits_comes_back_whole_whatever_close_stored() {
    for n in [1usize, 2, 63, 64, 65] {
        let plain = killed_after_close(&format!("close_kill_{n}"));
        let old_way = killed_after_close(&format!("export_close_kill_{n}"));
        let (json, digest, listed) = seen_after_reopen(plain.path());
        let (want_json, want_digest, want_listed) = seen_after_reopen(old_way.path());
        assert_eq!(listed, 1 + n as u64, "{n}: the listing sees every commit");
        assert_eq!(json, want_json, "{n}: same snapshot");
        assert_eq!(digest, want_digest, "{n}: same digest");
        assert_eq!(listed, want_listed);
        let snapshot: NoteSnapshot = serde_json::from_str(&json).unwrap();
        assert_eq!(
            (snapshot.strokes.len(), snapshot.local_sequence),
            (n, 1 + n as u64)
        );
        // And it equals a replay of the log from empty.
        let file = crate::files::doc_file(plain.path(), &NOTE.into());
        let db = store::open(&file, false).unwrap();
        assert_eq!(
            store::json(&store::load(&db).unwrap()).unwrap(),
            store::json(&store::replay(&db).unwrap()).unwrap(),
            "{n}: caught up equals replayed from empty"
        );
    }
}

/// A closed note is one file with no WAL beside it: copied (Finder, a backup, a peer's copy) it opens complete in another library.
#[test]
fn a_file_copied_while_closed_opens_complete() {
    for n in [1usize, 63] {
        let source = killed_after_close(&format!("close_kill_{n}"));
        let file = crate::files::doc_file(source.path(), &NOTE.into());
        let mut wal = file.clone().into_os_string();
        wal.push("-wal");
        assert!(
            !Path::new(&wal).exists() || std::fs::metadata(&wal).unwrap().len() == 0,
            "{n}: nothing is left in a WAL beside a closed note"
        );
        let (_, want_digest, _) = seen_after_reopen(source.path());
        let other = tempfile::tempdir().unwrap();
        std::fs::copy(&file, other.path().join(file.file_name().unwrap())).unwrap();
        let lib = open_library(path(other.path())).unwrap();
        assert_eq!(lib.list_notes().unwrap()[0].local_sequence, 1 + n as u64);
        let note = lib.open_note(NOTE.into()).unwrap();
        let s = note.snapshot().unwrap();
        assert_eq!((s.strokes.len(), s.local_sequence), (n, 1 + n as u64));
        assert_eq!(
            format!("{:?}", note.sync_digest().unwrap()),
            want_digest,
            "{n}: same digest"
        );
    }
}

#[test]
fn process_exit_before_after_commit_and_publication() {
    for stage in [
        "create_before_commit",
        "create_after_commit",
        "after_publication",
        "command_before_commit",
        "command_after_commit",
    ] {
        let root = tempfile::tempdir().unwrap();
        if stage.starts_with("command_") {
            open_library(path(root.path()))
                .unwrap()
                .create_note(request())
                .unwrap();
        }
        run_crash_probe(root.path(), stage, None);
        let creation_published = stage == "after_publication" || stage.starts_with("command_");
        let leftovers = |root: &Path| {
            std::fs::read_dir(root)
                .unwrap()
                .filter(|e| {
                    e.as_ref()
                        .unwrap()
                        .file_name()
                        .to_string_lossy()
                        .starts_with(".syncr-create-")
                })
                .count()
        };
        // Publication renames the temp file onto the note, so a crash after it leaves
        // no creation-prefixed alias at all; earlier crashes leave one for cleanup.
        if creation_published {
            assert_eq!(leftovers(root.path()), 0, "{stage}");
        } else {
            assert!(leftovers(root.path()) > 0, "{stage}");
        }
        let lib = open_library(path(root.path())).unwrap();
        assert_eq!(
            lib.list_notes().unwrap().len(),
            usize::from(creation_published),
            "{stage}"
        );
        assert_eq!(leftovers(root.path()), 0, "{stage}");
        if creation_published {
            assert!(matches!(
                lib.lookup_creation(CREATE.into()).unwrap(),
                OperationLookup::Committed { .. }
            ));
            let note = lib.open_note(NOTE.into()).unwrap();
            let committed = stage == "command_after_commit";
            let s = note.snapshot().unwrap();
            assert_eq!(s.local_sequence, if committed { 2 } else { 1 });
            assert_eq!(s.strokes.len(), usize::from(committed));
            assert_eq!(
                matches!(
                    note.lookup_operation(ADD.into()).unwrap(),
                    OperationLookup::Committed { .. }
                ),
                committed
            );
            if committed {
                assert!(note.submit(command()).unwrap().duplicate);
                assert_eq!(
                    note.get_samples(MARK.into()).unwrap(),
                    match &command().body {
                        CommandBody::Marks { mutations } => match &mutations[0] {
                            MarkMutation::AddStroke { samples, .. } => samples.clone(),
                            _ => unreachable!(),
                        },
                        _ => unreachable!(),
                    }
                );
            }
        } else {
            assert_eq!(
                lib.lookup_creation(CREATE.into()).unwrap(),
                OperationLookup::NotRecorded
            );
            lib.create_note(request()).unwrap();
        }
    }
}
/// Delete, restore and purge killed at each fault point leave the note in exactly one place
/// (library or Recently deleted) or, after a recorded purge, finishable by purging again.
#[test]
fn process_exit_during_delete_restore_and_purge() {
    for stage in [
        "delete_before_rename",
        "delete_after_rename",
        "restore_after_rename",
        "purge_after_record",
    ] {
        let root = tempfile::tempdir().unwrap();
        {
            let lib = open_library(path(root.path())).unwrap();
            lib.create_note(request()).unwrap();
            let note = lib.open_note(NOTE.into()).unwrap();
            note.submit(command()).unwrap();
            note.close_note().unwrap();
            if !stage.starts_with("delete_") {
                lib.delete_note(NOTE.into()).unwrap();
            }
        }
        run_crash_probe(root.path(), stage, None);
        let lib = open_library(path(root.path())).unwrap();
        let listed = lib.list_notes().unwrap().len();
        let deleted = lib.list_deleted_notes().unwrap().len();
        let expected_listed = match stage {
            "delete_before_rename" | "restore_after_rename" => 1,
            _ => 0,
        };
        assert_eq!(listed, expected_listed, "{stage}");
        if stage == "purge_after_record" {
            // Recorded but the file is still there: still listed, purge finishes it.
            assert_eq!(deleted, 1, "{stage}");
            lib.purge_note(NOTE.into()).unwrap();
            assert!(lib.list_deleted_notes().unwrap().is_empty());
            assert!(matches!(
                lib.create_note(request()),
                Err(CoreError::IdCollision { .. })
            ));
            continue;
        }
        assert_eq!(listed + deleted, 1, "{stage}");
        if listed == 0 {
            lib.restore_note(NOTE.into()).unwrap();
        }
        let note = lib.open_note(NOTE.into()).unwrap();
        let s = note.snapshot().unwrap();
        assert_eq!((s.local_sequence, s.strokes.len()), (2, 1), "{stage}");
        assert!(note.submit(command()).unwrap().duplicate);
    }
}
/// An AddStroke of 64 Ki samples (about 1 MiB), large enough to overflow a capped page count.
pub(crate) fn large_add(note: &Arc<Note>, request: &CreateNoteRequest) -> Command {
    let mut c = command();
    c.operation_id = new_id().into();
    c.dependencies = vec![request.operation_id.clone()];
    if let CommandBody::Marks { mutations } = &mut c.body
        && let MarkMutation::AddStroke {
            sheet_id,
            samples,
            mark_id,
            ..
        } = &mut mutations[0]
    {
        *sheet_id = request.first_sheet_id.clone();
        *mark_id = new_id().into();
        *samples = encode_samples(SampleChannels {
            x: vec![0.0; 65536],
            y: vec![0.0; 65536],
            pressure: vec![1.0; 65536],
            elapsed_ms: vec![0; 65536],
            tilt: None,
            orientation: None,
        })
        .unwrap();
    }
    assert_eq!(note.snapshot().unwrap().local_sequence, 1);
    c
}
