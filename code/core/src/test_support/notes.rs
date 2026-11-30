//! Notes: libraries in temporary folders, commands and what two copies of a note share.
use super::id;
use crate::*;
use std::{path::Path, sync::Arc};

/// A path as the `String` the API takes.
pub(crate) fn path(p: &Path) -> String {
    p.to_str().unwrap().into()
}
pub(crate) fn base(op: &OperationId) -> Base {
    Base::Operation {
        operation_id: op.clone(),
    }
}
pub(crate) fn png() -> Vec<u8> {
    include_bytes!("../../fixtures/image-v2/pixel.png").to_vec()
}
/// A command with a fresh operation ID.
pub(crate) fn command(body: CommandBody, dependencies: Vec<OperationId>) -> Command {
    Command {
        operation_id: new_id().into(),
        dependencies,
        body,
    }
}
pub(crate) fn marks(mutations: Vec<MarkMutation>, dependencies: Vec<OperationId>) -> Command {
    command(CommandBody::Marks { mutations }, dependencies)
}
/// A command whose operation ID and dependencies are [`id`]s, for runs whose bytes are compared.
pub(crate) fn numbered_command(operation: u32, deps: &[u32], body: CommandBody) -> Command {
    Command {
        operation_id: id(operation),
        dependencies: deps.iter().map(|d| id(*d)).collect(),
        body,
    }
}
/// The base that is operation [`id`]`(operation)`.
pub(crate) fn at(operation: u32) -> Base {
    Base::Operation {
        operation_id: id(operation),
    }
}
/// The undo (or redo) of the user's top action, as the snapshot offers it.
pub(crate) fn history_command(note: &Note, redo: bool) -> Command {
    let s = note.snapshot().unwrap();
    Command {
        operation_id: new_id().into(),
        dependencies: if redo {
            s.redo_dependencies
        } else {
            s.undo_dependencies
        },
        body: if redo {
            CommandBody::Redo {
                target_operation_id: s.redo_target.unwrap(),
            }
        } else {
            CommandBody::Undo {
                target_operation_id: s.undo_target.unwrap(),
            }
        },
    }
}

pub(crate) type NewNote = (
    tempfile::TempDir,
    Arc<SyncrLibrary>,
    CreateNoteRequest,
    Arc<Note>,
);
/// A library in a temporary folder holding one new, open document.
pub(crate) fn new_note(title: &str, kind: NoteKind) -> NewNote {
    let root = tempfile::tempdir().unwrap();
    let lib = open_library(path(root.path())).unwrap();
    let request = CreateNoteRequest {
        operation_id: new_id().into(),
        note_id: new_id().into(),
        first_sheet_id: new_id().into(),
        title: title.into(),
        notebook: None,
        kind,
    };
    lib.create_note(request.clone()).unwrap();
    let note = lib.open_note(request.note_id.clone()).unwrap();
    (root, lib, request, note)
}

/// Merges a whole copy of `from` into `to`.
pub(crate) fn merge_copy(from: &Note, to: &Note) -> MergeReport {
    let tmp = tempfile::tempdir().unwrap();
    let copy = tmp.path().join("copy.syncr");
    from.export_copy(path(&copy)).unwrap();
    to.merge_copy(path(&copy)).unwrap()
}
/// A snapshot without what is each device's own: cursor, sequence and undo stacks.
pub(crate) fn shared_snapshot(note: &Note) -> NoteSnapshot {
    let mut s = note.snapshot().unwrap();
    s.cursor = EventCursor {
        stream_id: String::new().into(),
        sequence: 0,
    };
    s.local_sequence = 0;
    s.undo_target = None;
    s.redo_target = None;
    s.undo_dependencies.clear();
    s.redo_dependencies.clear();
    s
}
