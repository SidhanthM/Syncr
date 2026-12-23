//! Helpers shared by the integration tests. Each test crate uses a subset.
#![allow(dead_code)]
use base64::{Engine, engine::general_purpose::STANDARD};
use std::{path::Path, sync::Arc};
use syncr_core::*;

/// A tempdir path as the `String` the API takes.
pub fn path(p: &Path) -> String {
    p.to_str().unwrap().into()
}
pub fn base(id: &OperationId) -> Base {
    Base::Operation {
        operation_id: id.clone(),
    }
}
pub fn brush() -> Brush {
    Brush::plain(BrushFamily::Pen, BrushSize::Medium, InkColour::Ink)
}
/// A `Marks` command with a fresh operation ID.
pub fn marks(mutations: Vec<MarkMutation>, dependencies: Vec<OperationId>) -> Command {
    Command {
        operation_id: new_id().into(),
        dependencies,
        body: CommandBody::Marks { mutations },
    }
}
/// A reviewed two-sample SYNS blob from the offline-v1 fixtures.
pub fn blob() -> Vec<u8> {
    STANDARD
        .decode("U1lOUwEADwACAAAAAACAPwAAAIAAAABAAABAwAAAAAAAAIA/AAAAACoAAAA=")
        .unwrap()
}
/// A creation request with fresh IDs.
pub fn request(notebook: Option<&str>) -> CreateNoteRequest {
    CreateNoteRequest {
        operation_id: new_id().into(),
        note_id: new_id().into(),
        first_sheet_id: new_id().into(),
        title: "Note".into(),
        notebook: notebook.map(Into::into),
        kind: NoteKind::Note,
    }
}

pub type NewNote = (
    tempfile::TempDir,
    Arc<SyncrLibrary>,
    CreateNoteRequest,
    Arc<Note>,
);
/// A library in a temporary folder holding one new, open note.
pub fn new_note(title: &str) -> NewNote {
    let root = tempfile::tempdir().unwrap();
    let lib = open_library(path(root.path())).unwrap();
    let request = CreateNoteRequest {
        title: title.into(),
        ..request(None)
    };
    lib.create_note(request.clone()).unwrap();
    let note = lib.open_note(request.note_id.clone()).unwrap();
    (root, lib, request, note)
}

/// The file of document `id` in a library root, whatever its extension.
pub fn doc_file(root: &Path, id: &NoteId) -> std::path::PathBuf {
    ["snote", "scanvas"]
        .into_iter()
        .map(|e| root.join(format!("{id}.{e}")))
        .find(|p| p.is_file())
        .unwrap_or_else(|| root.join(format!("{id}.snote")))
}

/// Runs `test` of this file in a process of its own, where this says true. The ID generator is the process's: a test that puts it ahead would
/// change what its neighbours see.
pub fn alone(test: &str) -> bool {
    const ALONE: &str = "SYNCR_ALONE";
    if std::env::var_os(ALONE).is_some() {
        return true;
    }
    let mut run = std::process::Command::new(std::env::current_exe().unwrap());
    let done = run
        .args([test, "--exact"])
        .env(ALONE, "1")
        .output()
        .unwrap();
    let said = String::from_utf8_lossy(&done.stdout);
    assert!(said.contains("1 passed"), "{said}");
    false
}
