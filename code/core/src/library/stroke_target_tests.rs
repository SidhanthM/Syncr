//! `Note::stroke_target` answers what a snapshot would, for a fraction of it: every field is compared with the snapshot of
//! the same note, on a handle that has not taken one (the old page's height is then read from the samples).
use crate::{
    test_support::{brush, history_command, marks, new_note, path},
    *,
};
use std::sync::Arc;

fn stroke(note: &Note, sheet: &SheetView, y: f32) -> MarkId {
    let mark: MarkId = new_id().into();
    let samples = encode_samples(SampleChannels {
        x: vec![100.0, 140.0],
        y: vec![y, y + 40.0],
        pressure: vec![0.5, 0.5],
        elapsed_ms: vec![0, 8],
        tilt: None,
        orientation: None,
    })
    .unwrap();
    note.submit(marks(
        vec![MarkMutation::AddStroke {
            mark_id: mark.clone(),
            sheet_id: sheet.id.clone(),
            samples,
            brush: brush(),
        }],
        vec![sheet.creation_operation_id.clone()],
    ))
    .unwrap();
    mark
}

fn add_page(note: &Note) -> SheetId {
    let plan = plan_add_page(
        note.snapshot().unwrap(),
        PageSlot::Last,
        None,
        new_id().into(),
        new_id().into(),
    )
    .unwrap();
    note.submit(plan.command).unwrap();
    plan.sheet_id
}

/// Reopens the note and compares every field, asking for the pages first so nothing is already worked out.
fn agrees(lib: &Arc<SyncrLibrary>, note_id: &NoteId, what: &str) {
    let note = lib.open_note(note_id.clone()).unwrap();
    let unknown: MarkId = new_id().into();
    let with = note.stroke_target(unknown.clone(), true).unwrap();
    let without = note.stroke_target(unknown, false).unwrap();
    let snapshot = note.snapshot().unwrap();
    assert!(!with.known && !without.known, "{what}");
    assert_eq!(with.kind, snapshot.kind, "{what}");
    assert_eq!(with.sheets, snapshot.sheets, "{what}");
    assert_eq!(with.pages, snapshot.pages, "{what}");
    assert_eq!(
        (without.kind, &without.sheets, without.pages.len()),
        (snapshot.kind, &snapshot.sheets, 0),
        "{what}"
    );
    // Every stroke the note has, deleted ones too, is known; a text block's ID is not a stroke's.
    for s in &snapshot.strokes {
        let known = note.stroke_target(s.id.clone(), true).unwrap();
        assert!(
            known.known && known.sheets.is_empty() && known.pages.is_empty(),
            "{what}"
        );
    }
    for block in &snapshot.text_blocks {
        assert!(
            !note.stroke_target(block.id.clone(), false).unwrap().known,
            "{what}"
        );
    }
    note.close_note().unwrap();
}

#[test]
fn it_agrees_with_the_snapshot_as_a_note_grows_pages_and_loses_strokes() {
    let (_root, lib, request, note) = new_note("target", NoteKind::Note);
    let first = note.snapshot().unwrap().sheets[0].clone();
    let check = |note: Arc<Note>, what: &str| -> Arc<Note> {
        note.close_note().unwrap();
        drop(note);
        agrees(&lib, &request.note_id, what);
        lib.open_note(request.note_id.clone()).unwrap()
    };
    let note = check(note, "empty");
    // Ink far down the old page decides its height.
    stroke(&note, &first, 5_200.0);
    let note = check(note, "old page grown to its ink");
    let second = add_page(&note);
    let note = check(note, "a page after the old one");
    assert_eq!(note.snapshot().unwrap().pages.len(), 2);
    let sheet = note
        .snapshot()
        .unwrap()
        .sheets
        .into_iter()
        .find(|s| s.id == second)
        .unwrap();
    stroke(&note, &sheet, 200.0);
    note.submit(history_command(&note, false)).unwrap();
    let note = check(note, "with a deleted stroke");
    let snapshot = note.snapshot().unwrap();
    assert!(snapshot.strokes.iter().any(|s| s.tombstone));
    let page = snapshot
        .pages
        .iter()
        .find(|p| p.sheet_id == second)
        .unwrap();
    note.submit(marks(
        vec![MarkMutation::DeletePage {
            sheet_id: second.clone(),
            base: Base::Operation {
                operation_id: page.head.operation_id.clone(),
            },
        }],
        vec![page.head.operation_id.clone()],
    ))
    .unwrap();
    let note = check(note, "with a deleted page");
    assert!(note.snapshot().unwrap().pages.iter().any(|p| p.tombstone));
}

#[test]
fn it_agrees_with_the_snapshot_for_a_canvas_and_the_notes_written_before_pages() {
    let (_root, lib, request, note) = new_note("canvas", NoteKind::Canvas);
    let sheet = note.snapshot().unwrap().sheets[0].clone();
    stroke(&note, &sheet, -900.0);
    note.close_note().unwrap();
    drop(note);
    agrees(&lib, &request.note_id, "canvas");
    drop(lib);

    let root = super::canvas_tests::copy_root();
    let lib = open_library(path(root.path())).unwrap();
    let listed = lib.list_notes().unwrap();
    assert!(listed.len() >= 2);
    for entry in listed {
        agrees(&lib, &entry.id, "a canvas-v2 fixture");
    }
}
