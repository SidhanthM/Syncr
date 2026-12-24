//! Archive (note metadata), and a deleted note staying deleted.
mod common;
use common::{base, blob, brush, path, request};
use syncr_core::*;

fn set_archived(note: &Note, archived: bool) -> Command {
    let head = note.snapshot().unwrap().metadata_head.operation_id;
    Command {
        operation_id: new_id().into(),
        dependencies: vec![head.clone()],
        body: CommandBody::SetArchived {
            archived,
            base: base(&head),
        },
    }
}
fn add_stroke(note: &Note) -> Command {
    let sheet = note.snapshot().unwrap().sheets[0].clone();
    let c = Command {
        operation_id: new_id().into(),
        dependencies: vec![sheet.creation_operation_id.clone()],
        body: CommandBody::Marks {
            mutations: vec![MarkMutation::AddStroke {
                mark_id: new_id().into(),
                sheet_id: sheet.id,
                samples: blob(),
                brush: brush(),
            }],
        },
    };
    note.submit(c.clone()).unwrap();
    c
}
fn summary(lib: &SyncrLibrary, id: &NoteId) -> Option<NoteSummary> {
    lib.list_notes().unwrap().into_iter().find(|s| s.id == *id)
}
#[test]
fn archive_uses_metadata_base_rules_stays_out_of_ink_history_and_survives_restart() {
    let root = tempfile::tempdir().unwrap();
    let r = request(Some("Physics"));
    {
        let lib = open_library(path(root.path())).unwrap();
        lib.create_note(r.clone()).unwrap();
        assert!(!summary(&lib, &r.note_id).unwrap().archived);
        let note = lib.open_note(r.note_id.clone()).unwrap();
        assert!(!note.snapshot().unwrap().archived);
        let ink = add_stroke(&note);
        let before = note.snapshot().unwrap();

        // Stale base: the metadata head is the creation, not the ink operation.
        let stale = Command {
            operation_id: new_id().into(),
            dependencies: vec![ink.operation_id.clone()],
            body: CommandBody::SetArchived {
                archived: true,
                base: base(&ink.operation_id),
            },
        };
        assert!(matches!(
            note.submit(stale),
            Err(CoreError::StaleBase { .. })
        ));
        let mut missing = set_archived(&note, true);
        missing.dependencies.clear();
        assert!(matches!(
            note.submit(missing),
            Err(CoreError::MissingDependency { .. })
        ));
        assert_eq!(note.snapshot().unwrap(), before);

        let c = set_archived(&note, true);
        let receipt = note.submit(c.clone()).unwrap();
        let retry = note.submit(c.clone()).unwrap();
        assert!(retry.duplicate);
        assert_eq!(retry.local_sequence, receipt.local_sequence);
        let mut different = c.clone();
        different.body = CommandBody::SetArchived {
            archived: false,
            base: base(&r.operation_id),
        };
        assert!(matches!(
            note.submit(different),
            Err(CoreError::IdCollision { .. })
        ));
        let after = note.snapshot().unwrap();
        assert!(after.archived);
        assert_eq!(after.metadata_head.operation_id, c.operation_id);
        assert_eq!(after.undo_target, before.undo_target);
        assert_eq!(after.undo_dependencies, before.undo_dependencies);
        assert_eq!(after.redo_target, before.redo_target);
        assert_eq!(after.strokes, before.strokes);
        assert_eq!(after.notebook.as_deref(), Some("Physics"));
        // Archive is metadata only: notebook membership and counts are unchanged.
        assert_eq!(
            lib.list_notebooks().unwrap(),
            vec![NotebookSummary {
                name: "Physics".into(),
                note_count: 1,
                glyph: "folder".into()
            }]
        );
        let s = summary(&lib, &r.note_id).unwrap();
        assert!(s.archived);
        assert_eq!(s.local_sequence, after.local_sequence);
        note.close_note().unwrap();
    }
    let lib = open_library(path(root.path())).unwrap();
    assert!(summary(&lib, &r.note_id).unwrap().archived);
    let note = lib.open_note(r.note_id.clone()).unwrap();
    assert!(note.snapshot().unwrap().archived);
    note.submit(set_archived(&note, false)).unwrap();
    assert!(!note.snapshot().unwrap().archived);
    assert!(!summary(&lib, &r.note_id).unwrap().archived);
    // Undo still targets the ink stroke, not the archive toggles.
    let s = note.snapshot().unwrap();
    assert!(s.undo_target.is_some());
    note.submit(Command {
        operation_id: new_id().into(),
        dependencies: s.undo_dependencies.clone(),
        body: CommandBody::Undo {
            target_operation_id: s.undo_target.unwrap(),
        },
    })
    .unwrap();
    assert!(note.snapshot().unwrap().strokes[0].tombstone);
    assert!(!note.snapshot().unwrap().archived);
    note.close_note().unwrap();
}

#[test]
fn a_retry_of_a_deleted_notes_creation_never_brings_it_back() {
    let root = tempfile::tempdir().unwrap();
    let r = request(None);
    let lib = open_library(path(root.path())).unwrap();
    lib.create_note(r.clone()).unwrap();
    lib.delete_note_forever(r.note_id.clone()).unwrap();
    assert_eq!(
        lib.lookup_creation(r.operation_id.clone()).unwrap(),
        OperationLookup::NotRecorded
    );
    for retry in [
        r.clone(),
        CreateNoteRequest {
            note_id: new_id().into(),
            ..r.clone()
        },
        CreateNoteRequest {
            operation_id: new_id().into(),
            ..r.clone()
        },
    ] {
        assert!(matches!(
            lib.create_note(retry),
            Err(CoreError::IdCollision { .. })
        ));
    }
    assert!(lib.list_notes().unwrap().is_empty());
    drop(lib);
    // The record survives a restart.
    let lib = open_library(path(root.path())).unwrap();
    assert!(matches!(
        lib.create_note(r),
        Err(CoreError::IdCollision { .. })
    ));
}

#[test]
fn an_unreadable_file_left_in_the_old_bin_blocks_only_its_own_id() {
    let root = tempfile::tempdir().unwrap();
    let lib = open_library(path(root.path())).unwrap();
    let corrupt_id: NoteId = new_id().into();
    std::fs::create_dir_all(root.path().join(".trash")).unwrap();
    std::fs::write(
        root.path()
            .join(".trash")
            .join(format!("{corrupt_id}.1.snote")),
        b"not a note",
    )
    .unwrap();
    let r = request(None);
    lib.create_note(r.clone()).unwrap();
    assert!(lib.create_note(r).unwrap().duplicate);
    assert!(matches!(
        lib.create_note(CreateNoteRequest {
            note_id: corrupt_id,
            ..request(None)
        }),
        Err(CoreError::IdCollision { .. })
    ));
    assert_eq!(lib.list_notes().unwrap().len(), 1);
}
