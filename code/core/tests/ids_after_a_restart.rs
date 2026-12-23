//! In a process of its own, because the ID generator is the process's.
mod common;
use common::*;
use syncr_core::*;

#[test]
fn what_a_restarted_app_makes_comes_after_what_it_has_stored() {
    const ROOT: &str = "SYNCR_IDS_ROOT";
    // The app before the restart (this test again, in a process of its own) stores a pad stroke under the phone's ID, whose clock runs ahead.
    if let Ok(root) = std::env::var(ROOT) {
        let library = open_library(root).unwrap();
        let request = request(None);
        library.create_note(request.clone()).unwrap();
        let note = library.open_note(request.note_id).unwrap();
        let add = MarkMutation::AddStroke {
            mark_id: new_id().into(),
            sheet_id: request.first_sheet_id,
            samples: blob(),
            brush: brush(),
        };
        let mut pad = marks(vec![add], vec![request.operation_id]);
        let ahead = ulid::Ulid::generate().timestamp_ms() + 600_000;
        pad.operation_id = ulid::Ulid::from_parts(ahead, 7).to_string().into();
        note.submit(pad).unwrap();
        return;
    }
    let root = tempfile::tempdir().unwrap();
    let before = std::process::Command::new(std::env::current_exe().unwrap())
        .env(ROOT, root.path())
        .status();
    assert!(before.unwrap().success());
    let library = open_library(path(root.path())).unwrap();
    let id = library.list_notes().unwrap()[0].id.clone();
    let made = new_id();
    let note = library.open_note(id).unwrap();
    let stored = note.sync_heads().unwrap()[0].newest_id.to_string();
    assert!(made < stored, "the stroke's ID is ahead of this clock");
    assert!(new_id() > stored);
}
