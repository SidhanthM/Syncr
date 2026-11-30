//! File types: new notes are `.snote`, new canvases `.scanvas`, and every legacy `.syncr`
//! file is read and written in place, never renamed, copied or rewritten by listing.
mod common;
use common::{base, doc_file, path, request};
use std::{collections::BTreeMap, path::Path};
use syncr_core::*;

const A: &str = "01M766N3YMGT9FX96249JW0YJ7";
const B: &str = "01M766N3ZDWTQEBXXXZMXWM5AQ";

fn fixtures() -> std::path::PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures/canvas-v2")
}
fn legacy_library() -> tempfile::TempDir {
    let root = tempfile::tempdir().unwrap();
    for id in [A, B] {
        std::fs::copy(
            fixtures().join(format!("{id}.syncr")),
            root.path().join(format!("{id}.syncr")),
        )
        .unwrap();
    }
    std::fs::copy(
        fixtures().join("library.sqlite3"),
        root.path().join("library.sqlite3"),
    )
    .unwrap();
    root
}
/// Names and bytes of every document file directly in `root`.
fn documents(root: &Path) -> BTreeMap<String, Vec<u8>> {
    std::fs::read_dir(root)
        .unwrap()
        .map(|e| e.unwrap().path())
        .filter(|p| {
            p.is_file()
                && p.extension()
                    .is_some_and(|e| ["syncr", "snote", "scanvas"].contains(&e.to_str().unwrap()))
        })
        .map(|p| {
            (
                p.file_name().unwrap().to_str().unwrap().to_owned(),
                std::fs::read(&p).unwrap(),
            )
        })
        .collect()
}
fn names(root: &Path) -> Vec<String> {
    documents(root).into_keys().collect()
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
fn ids(lib: &SyncrLibrary) -> Vec<String> {
    lib.list_notes()
        .unwrap()
        .into_iter()
        .map(|n| n.id.to_string())
        .collect()
}

#[test]
fn a_legacy_only_library_lists_opens_edits_trashes_restores_and_backs_up_in_place() {
    let root = legacy_library();
    let before = documents(root.path());
    let expected_names = vec![format!("{A}.syncr"), format!("{B}.syncr")];
    assert_eq!(before.keys().cloned().collect::<Vec<_>>(), expected_names);

    let lib = open_library(path(root.path())).unwrap();
    // Listing alone changes no byte of any note file.
    assert_eq!(lib.list_notes().unwrap().len(), 2);
    assert_eq!(documents(root.path()), before);

    // Opening upgrades a v2 note in place after a backup that keeps the `.syncr` name.
    let note = lib.open_note(A.into()).unwrap();
    note.submit(archive(&note)).unwrap();
    note.close_note().unwrap();
    drop(note);
    assert_eq!(names(root.path()), expected_names);
    let backups: Vec<_> = std::fs::read_dir(root.path().join(".backups"))
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .collect();
    assert!(
        backups
            .iter()
            .any(|n| n.starts_with(A) && n.ends_with(".syncr"))
    );

    // Trash keeps the extension; restore brings the legacy name back.
    lib.delete_note(A.into()).unwrap();
    assert_eq!(names(root.path()), vec![format!("{B}.syncr")]);
    let trashed: Vec<_> = std::fs::read_dir(root.path().join(".trash"))
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .collect();
    assert!(trashed.len() == 1 && trashed[0].starts_with(A) && trashed[0].ends_with(".syncr"));
    lib.restore_note(A.into()).unwrap();
    assert_eq!(names(root.path()), expected_names);
    assert!(ids(&lib).contains(&A.to_string()));

    // A new document beside them is `.snote`; the legacy files stay as they are.
    let fresh = make(&lib, NoteKind::Note);
    let all = names(root.path());
    assert_eq!(all.len(), 3);
    assert!(all.contains(&format!("{}.snote", fresh.note_id)));
    assert!(all.contains(&format!("{A}.syncr")) && all.contains(&format!("{B}.syncr")));
    assert!(!root.path().join(format!("{A}.snote")).exists());
    drop(lib);
    // And it all survives a restart.
    let lib = open_library(path(root.path())).unwrap();
    assert_eq!(lib.list_notes().unwrap().len(), 3);
}

#[test]
fn legacy_rebase_and_install_keep_the_file_where_it_is() {
    let root = legacy_library();
    let lib = open_library(path(root.path())).unwrap();
    let copies = tempfile::tempdir().unwrap();
    let copy = copies.path().join("mac.snote");
    export_of(&lib, &B.into(), &copy);
    // Rebase onto a copy replaces the legacy file's bytes under the same name.
    lib.rebase_onto_copy(B.into(), path(&copy)).unwrap();
    assert_eq!(
        names(root.path()),
        vec![format!("{A}.syncr"), format!("{B}.syncr")]
    );
    // Installing a copy of a note already in the library is a collision, as before.
    assert!(matches!(
        lib.install_copy(path(&copy)),
        Err(CoreError::IdCollision { .. })
    ));
    assert_eq!(names(root.path()).len(), 2);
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
fn a_mixed_library_lists_all_three_extensions() {
    let root = legacy_library();
    let lib = open_library(path(root.path())).unwrap();
    let n = make(&lib, NoteKind::Note);
    let c = make(&lib, NoteKind::Canvas);
    let listed = ids(&lib);
    assert_eq!(listed.len(), 4);
    for id in [A, B, n.note_id.as_str(), c.note_id.as_str()] {
        assert!(listed.contains(&id.to_string()));
        lib.open_note(id.into()).unwrap().close_note().unwrap();
    }
}

#[test]
fn one_id_under_two_extensions_uses_the_legacy_file_and_deletes_nothing() {
    let root = legacy_library();
    let extra = root.path().join(format!("{A}.snote"));
    std::fs::copy(root.path().join(format!("{A}.syncr")), &extra).unwrap();
    let before = documents(root.path());
    let lib = open_library(path(root.path())).unwrap();
    assert_eq!(lib.list_notes().unwrap().len(), 2);
    let found = lib
        .list_notes()
        .unwrap()
        .into_iter()
        .filter(|n| n.id == A.into())
        .count();
    assert_eq!(found, 1);
    assert_eq!(documents(root.path()), before);
    assert_eq!(
        doc_file(root.path(), &A.into()),
        root.path().join(format!("{A}.syncr"))
    );
    // Deleting moves the winner only; the twin stays put, untouched.
    lib.delete_note(A.into()).unwrap();
    assert!(extra.is_file());
    assert_eq!(
        std::fs::read(&extra).unwrap(),
        before[&format!("{A}.snote")]
    );
}

#[test]
fn two_files_of_one_extension_with_one_id_are_still_a_collision() {
    let root = legacy_library();
    std::fs::copy(
        root.path().join(format!("{A}.syncr")),
        root.path().join("copy of a.syncr"),
    )
    .unwrap();
    // Opening the library scans it, and that refuses the duplicate as it always did.
    assert!(matches!(
        open_library(path(root.path())),
        Err(CoreError::IdCollision { .. })
    ));
}

#[test]
fn a_legacy_file_imported_elsewhere_gets_its_kinds_name() {
    // A phone receiving a legacy document over the link, or an import, creates the new name.
    let source = legacy_library();
    let src = open_library(path(source.path())).unwrap();
    let copies = tempfile::tempdir().unwrap();
    let copy = copies.path().join("legacy.syncr");
    export_of(&src, &B.into(), &copy);
    let target = tempfile::tempdir().unwrap();
    let lib = open_library(path(target.path())).unwrap();
    let s = lib.install_copy(path(&copy)).unwrap();
    let want = if s.kind == NoteKind::Note {
        "snote"
    } else {
        "scanvas"
    };
    assert_eq!(names(target.path()), vec![format!("{B}.{want}")]);
    // Source untouched.
    assert_eq!(
        names(source.path()),
        vec![format!("{A}.syncr"), format!("{B}.syncr")]
    );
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
