//! File types: notes are `.snote`, canvases `.scanvas`. Nothing else in a library is a
//! document: a `.syncr` file left there is ignored and untouched.
mod common;
use common::{base, doc_file, path, request};
use std::path::Path;
use syncr_core::*;

/// The names of every file directly in `dir`, hidden ones left out.
fn names(dir: &Path) -> Vec<String> {
    let mut names: Vec<_> = std::fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap())
        .filter(|e| e.path().is_file())
        .map(|e| e.file_name().into_string().unwrap())
        .filter(|n| !n.starts_with('.') && !n.starts_with("library.sqlite3"))
        .filter(|n| !n.ends_with("-wal") && !n.ends_with("-shm"))
        .collect();
    names.sort();
    names
}
fn archive(note: &Note) -> Command {
    let head = note.snapshot().unwrap().metadata_head.operation_id;
    Command {
        operation_id: new_id().into(),
        dependencies: vec![head.clone()],
        body: CommandBody::SetArchived {
            archived: true,
            base: base(&head),
        },
    }
}
fn make(lib: &SyncrLibrary, kind: NoteKind) -> CreateNoteRequest {
    let mut r = request(None);
    r.kind = kind;
    lib.create_note(r.clone()).unwrap();
    r
}
fn export_of(lib: &std::sync::Arc<SyncrLibrary>, id: &NoteId, to: &Path) {
    let note = lib.open_note(id.clone()).unwrap();
    note.export_copy(path(to)).unwrap();
    note.close_note().unwrap();
}

#[test]
fn new_documents_take_their_kinds_extension_through_delete_and_restore() {
    let root = tempfile::tempdir().unwrap();
    let lib = open_library(path(root.path())).unwrap();
    let note = make(&lib, NoteKind::Note);
    let canvas = make(&lib, NoteKind::Canvas);
    assert!(
        root.path()
            .join(format!("{}.snote", note.note_id))
            .is_file()
    );
    assert!(
        root.path()
            .join(format!("{}.scanvas", canvas.note_id))
            .is_file()
    );
    assert_eq!(lib.list_notes().unwrap().len(), 2);
    // Both open and edit in place.
    for r in [&note, &canvas] {
        let n = lib.open_note(r.note_id.clone()).unwrap();
        n.submit(archive(&n)).unwrap();
        n.close_note().unwrap();
    }
    lib.delete_note(canvas.note_id.clone()).unwrap();
    let trashed: Vec<_> = std::fs::read_dir(root.path().join(".trash"))
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .collect();
    assert!(trashed[0].ends_with(".scanvas") && trashed[0].starts_with(canvas.note_id.as_str()));
    assert_eq!(lib.list_deleted_notes().unwrap().len(), 1);
    lib.restore_note(canvas.note_id.clone()).unwrap();
    assert!(
        root.path()
            .join(format!("{}.scanvas", canvas.note_id))
            .is_file()
    );
    assert_eq!(lib.list_notes().unwrap().len(), 2);
}

#[test]
fn one_id_under_both_extensions_uses_the_note_file_and_deletes_nothing() {
    let root = tempfile::tempdir().unwrap();
    let lib = open_library(path(root.path())).unwrap();
    let r = make(&lib, NoteKind::Note);
    let file = doc_file(root.path(), &r.note_id);
    let twin = root.path().join(format!("{}.scanvas", r.note_id));
    std::fs::copy(&file, &twin).unwrap();
    let bytes = std::fs::read(&twin).unwrap();
    assert_eq!(lib.list_notes().unwrap().len(), 1);
    // Deleting moves the winner only; the twin stays put, untouched.
    lib.delete_note(r.note_id.clone()).unwrap();
    assert!(!file.exists());
    assert_eq!(std::fs::read(&twin).unwrap(), bytes);
}

#[test]
fn two_files_of_one_extension_with_one_id_are_a_collision() {
    let root = tempfile::tempdir().unwrap();
    let lib = open_library(path(root.path())).unwrap();
    let r = make(&lib, NoteKind::Note);
    export_of(&lib, &r.note_id, &root.path().join("copy of a.snote"));
    assert!(matches!(
        lib.list_notes(),
        Err(CoreError::IdCollision { .. })
    ));
}

#[test]
fn a_syncr_file_in_the_library_or_in_recently_deleted_is_ignored_and_untouched() {
    let source = tempfile::tempdir().unwrap();
    let src = open_library(path(source.path())).unwrap();
    let r = make(&src, NoteKind::Note);
    let root = tempfile::tempdir().unwrap();
    let trash = root.path().join(".trash");
    std::fs::create_dir(&trash).unwrap();
    let left = root.path().join(format!("{}.syncr", r.note_id));
    let deleted = trash.join(format!("{}.1.syncr", r.note_id));
    export_of(&src, &r.note_id, &left);
    std::fs::copy(&left, &deleted).unwrap();
    let bytes = std::fs::read(&left).unwrap();

    let lib = open_library(path(root.path())).unwrap();
    assert!(lib.list_notes().unwrap().is_empty());
    assert!(lib.list_deleted_notes().unwrap().is_empty());
    assert_eq!(lib.purge_deleted_older_than(i64::MAX).unwrap(), 0);
    for gone in [
        lib.open_note(r.note_id.clone()).map(drop),
        lib.restore_note(r.note_id.clone()),
        lib.delete_note(r.note_id.clone()),
    ] {
        assert!(matches!(gone, Err(CoreError::NotFound { .. })));
    }
    // A copy handed over is judged by its content, and installs under its kind's name.
    lib.install_copy(path(&left)).unwrap();
    assert_eq!(
        names(root.path()),
        vec![
            format!("{}.snote", r.note_id),
            format!("{}.syncr", r.note_id)
        ]
    );
    assert_eq!(std::fs::read(&left).unwrap(), bytes);
    assert_eq!(std::fs::read(&deleted).unwrap(), bytes);
}

#[test]
fn extension_and_file_name_helpers() {
    assert_eq!(document_extension(NoteKind::Note), "snote");
    assert_eq!(document_extension(NoteKind::Canvas), "scanvas");
    assert_eq!(
        document_file_name("Physics".into(), NoteKind::Note),
        "Physics.snote"
    );
    assert_eq!(
        document_file_name("a/b\\c:d\u{7}e".into(), NoteKind::Canvas),
        "a b c d e.scanvas"
    );
    assert_eq!(
        document_file_name("  ".into(), NoteKind::Note),
        "Untitled.snote"
    );
    assert_eq!(
        document_file_name("../..".into(), NoteKind::Note),
        "Untitled.snote"
    );
    assert_eq!(
        document_file_name("".into(), NoteKind::Canvas),
        "Untitled.scanvas"
    );
    let long = "x".repeat(200);
    assert_eq!(
        document_file_name(long, NoteKind::Note).chars().count(),
        80 + 6
    );
}
