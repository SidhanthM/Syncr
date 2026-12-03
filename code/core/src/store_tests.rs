//! The note file's one schema: what a new document holds, and that a file of any other version is refused and left byte
//! for byte, wherever the library meets it.
use crate::{
    test_support::{new_note, path},
    *,
};
use rusqlite::{Connection, OpenFlags};
use std::path::Path;

/// The newest schema before this one, and the next.
const OTHERS: [u32; 2] = [store::NOTE_VERSION - 1, store::NOTE_VERSION + 1];

fn set_version(file: &Path, version: u32) {
    Connection::open(file)
        .unwrap()
        .pragma_update(None, "user_version", version)
        .unwrap();
}

fn refused<T>(result: CoreResult<T>) -> bool {
    matches!(result, Err(CoreError::UnsupportedVersion { .. }))
}

#[test]
fn a_new_note_and_canvas_hold_every_table_at_the_one_version() {
    for kind in [NoteKind::Note, NoteKind::Canvas] {
        let (root, _lib, request, note) = new_note("Schema", kind);
        note.close_note().unwrap();
        let file = files::doc_file(root.path(), &request.note_id);
        let db = Connection::open_with_flags(&file, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
        let version: u32 = db
            .pragma_query_value(None, "user_version", |r| r.get(0))
            .unwrap();
        assert_eq!(version, store::NOTE_VERSION);
        let tables: Vec<String> = db
            .prepare("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .collect::<Result<_, _>>()
            .unwrap();
        assert_eq!(
            tables,
            [
                "document",
                "images",
                "mark_effects",
                "operations",
                "samples",
                "text_effects"
            ]
        );
    }
}

#[test]
fn a_file_of_another_version_is_refused_and_left_byte_for_byte() {
    for version in OTHERS {
        let (root, lib, request, note) = new_note("Other", NoteKind::Note);
        let copies = tempfile::tempdir().unwrap();
        let copy = copies.path().join("copy.snote");
        note.export_copy(path(&copy)).unwrap();
        set_version(&copy, version);
        let copied = std::fs::read(&copy).unwrap();
        assert!(refused(note.merge_copy(path(&copy))));
        note.close_note().unwrap();
        assert!(refused(
            lib.rebase_onto_copy(request.note_id.clone(), path(&copy))
        ));
        let other = tempfile::tempdir().unwrap();
        let empty = open_library(path(other.path())).unwrap();
        assert!(refused(empty.install_copy(path(&copy))));
        assert!(empty.list_notes().unwrap().is_empty());
        assert_eq!(std::fs::read(&copy).unwrap(), copied);

        let file = files::doc_file(root.path(), &request.note_id);
        set_version(&file, version);
        let bytes = std::fs::read(&file).unwrap();
        assert!(refused(lib.list_notes()));
        assert!(refused(lib.open_note(request.note_id.clone())));
        assert!(refused(lib.delete_note(request.note_id.clone())));
        drop((note, lib));
        assert!(refused(open_library(path(root.path()))));
        assert!(refused(store::open(&file, true)));
        assert_eq!(std::fs::read(&file).unwrap(), bytes);
        assert!(!root.path().join(store::BACKUP_DIR).exists());
    }
}

#[test]
fn a_deleted_file_of_another_version_is_neither_restored_nor_purged() {
    for version in OTHERS {
        let (root, lib, request, note) = new_note("Deleted", NoteKind::Note);
        note.close_note().unwrap();
        lib.delete_note(request.note_id.clone()).unwrap();
        let file = std::fs::read_dir(root.path().join(".trash"))
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path();
        set_version(&file, version);
        let bytes = std::fs::read(&file).unwrap();
        assert!(refused(lib.list_deleted_notes()));
        assert!(refused(lib.restore_note(request.note_id.clone())));
        assert!(refused(lib.purge_note(request.note_id.clone())));
        assert_eq!(lib.purge_deleted_older_than(i64::MAX).unwrap(), 0);
        assert_eq!(std::fs::read(&file).unwrap(), bytes);
        assert!(lib.list_notes().unwrap().is_empty());
    }
}
