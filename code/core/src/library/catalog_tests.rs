//! Which files a scan opens. A closed file whose stamp (size, modification time, inode) has not moved is answered from
//! what was read of it last; every change an outsider can make shows on the next call. A file that must not have been
//! opened is garbled behind its stamp: a call that read it would fail.
use crate::{files::doc_file, test_support::*, *};
use std::{
    fs::File,
    io::Write as _,
    os::unix::fs::PermissionsExt as _,
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, SystemTime},
};

fn create(lib: &Arc<SyncrLibrary>, title: &str) -> NoteId {
    let id: NoteId = new_id().into();
    lib.create_note(CreateNoteRequest {
        operation_id: new_id().into(),
        note_id: id.clone(),
        first_sheet_id: new_id().into(),
        title: title.into(),
        notebook: None,
        kind: NoteKind::Note,
    })
    .unwrap();
    id
}
fn rename(note: &Note, title: &str) {
    let head = note.snapshot().unwrap().metadata_head.operation_id;
    note.submit(command(
        CommandBody::RenameNote {
            title: title.into(),
            base: base(&head),
        },
        vec![head],
    ))
    .unwrap();
}
/// A library of one note that has been written, so its file is in WAL mode, and closed.
fn library_of_one(title: &str) -> (tempfile::TempDir, Arc<SyncrLibrary>, NoteId, PathBuf) {
    let root = tempfile::tempdir().unwrap();
    let lib = open_library(path(root.path())).unwrap();
    let id = create(&lib, "New");
    let note = lib.open_note(id.clone()).unwrap();
    rename(&note, title);
    note.close_note().unwrap();
    let file = doc_file(root.path(), &id);
    (root, lib, id, file)
}
fn titles(lib: &SyncrLibrary) -> Vec<String> {
    let mut titles: Vec<_> = lib
        .list_notes()
        .unwrap()
        .into_iter()
        .map(|n| n.title)
        .collect();
    titles.sort();
    titles
}
fn modified(file: &Path) -> SystemTime {
    std::fs::metadata(file).unwrap().modified().unwrap()
}
fn set_modified(file: &Path, at: SystemTime) {
    File::options()
        .write(true)
        .open(file)
        .unwrap()
        .set_modified(at)
        .unwrap();
}
/// Dates the file's last write well in the past, as that of a note closed a while ago.
fn age(file: &Path) {
    set_modified(file, SystemTime::now() - Duration::from_secs(60));
}
/// Overwrites the file with zeros, keeping its inode, size and modification time.
fn garble(file: &Path) {
    let at = modified(file);
    let bytes = std::fs::metadata(file).unwrap().len();
    File::options()
        .write(true)
        .open(file)
        .unwrap()
        .write_all(&vec![0; bytes as usize])
        .unwrap();
    set_modified(file, at);
}
/// The bytes the file holds with its note titled `title`, and again as it was.
fn retitled(root: &Path, id: &NoteId, title: &str) -> Vec<u8> {
    let scratch = tempfile::tempdir().unwrap();
    std::fs::copy(doc_file(root, id), scratch.path().join("x.snote")).unwrap();
    let lib = open_library(path(scratch.path())).unwrap();
    let note = lib.open_note(id.clone()).unwrap();
    rename(&note, title);
    note.close_note().unwrap();
    std::fs::read(scratch.path().join("x.snote")).unwrap()
}

#[test]
fn an_unchanged_closed_file_is_not_opened_again() {
    let (root, lib, id, file) = library_of_one("Kept");
    age(&file);
    let listed = lib.list_notes().unwrap();
    // Reading a note in WAL mode leaves an empty WAL beside it, which holds nothing.
    let wal = crate::files::sidecar(&file, "-wal");
    assert_eq!(std::fs::metadata(&wal).unwrap().len(), 0);
    garble(&file);
    assert_eq!(lib.list_notes().unwrap(), listed);
    assert!(lib.list_notebooks().unwrap().is_empty());
    // Creating a note looks every other one up, without opening it.
    create(&lib, "Beside");
    assert_eq!(titles(&lib), ["Beside", "Kept"]);
    // Whoever needs the note whole reads the file.
    assert!(lib.open_note(id).is_err());
    // As does the next scan once the time moves.
    age(&file);
    assert!(lib.list_notes().is_err());
    drop(root);
}

#[test]
fn a_file_written_too_recently_to_tell_is_read_again() {
    let (_root, lib, _, file) = library_of_one("Fresh");
    // A time that is not safely past (here, ahead of the clock) vouches for nothing.
    set_modified(&file, SystemTime::now() + Duration::from_secs(60));
    assert_eq!(titles(&lib), ["Fresh"]);
    garble(&file);
    assert!(lib.list_notes().is_err());
}

#[test]
fn an_outside_edit_under_the_same_name_is_seen() {
    let (root, lib, id, file) = library_of_one("Before");
    age(&file);
    assert_eq!(titles(&lib), ["Before"]);
    let edited = retitled(root.path(), &id, "Edited");
    // Written over the file: the same inode, and here the same size.
    assert_eq!(edited.len() as u64, std::fs::metadata(&file).unwrap().len());
    std::fs::write(&file, edited).unwrap();
    assert_eq!(titles(&lib), ["Edited"]);
    let note = lib.open_note(id).unwrap();
    assert_eq!(note.snapshot().unwrap().title, "Edited");
}

#[test]
fn a_file_replaced_by_rename_is_seen_by_its_inode_alone() {
    let (root, lib, id, file) = library_of_one("Before");
    age(&file);
    assert_eq!(titles(&lib), ["Before"]);
    let replacement = root.path().join("replacement");
    std::fs::write(&replacement, retitled(root.path(), &id, "Placed")).unwrap();
    assert_eq!(
        std::fs::metadata(&replacement).unwrap().len(),
        std::fs::metadata(&file).unwrap().len()
    );
    set_modified(&replacement, modified(&file));
    std::fs::rename(&replacement, &file).unwrap();
    assert_eq!(titles(&lib), ["Placed"]);
}

#[test]
fn a_dropped_in_file_appears_and_a_deleted_file_goes() {
    let (root, lib, _, file) = library_of_one("Here");
    let (other_root, _other_lib, _, other) = library_of_one("Arrived");
    age(&file);
    assert_eq!(titles(&lib), ["Here"]);
    let dropped = root.path().join(other.file_name().unwrap());
    std::fs::copy(&other, &dropped).unwrap();
    age(&dropped);
    assert_eq!(titles(&lib), ["Arrived", "Here"]);
    std::fs::remove_file(&file).unwrap();
    assert_eq!(titles(&lib), ["Arrived"]);
    drop(other_root);
}

#[test]
fn a_wal_with_frames_beside_a_closed_file_is_read() {
    let (_root, lib, id, file) = library_of_one("Main");
    age(&file);
    assert_eq!(titles(&lib), ["Main"]);
    let (stamp, bytes) = (modified(&file), std::fs::read(&file).unwrap());
    // An outsider commits into the WAL and leaves it there: the main file does not move.
    let outsider = rusqlite::Connection::open(&file).unwrap();
    outsider
        .execute_batch(
            "PRAGMA wal_autocheckpoint=0;
             UPDATE operations SET payload=replace(payload, '\"title\":\"Main\"', '\"title\":\"In the WAL\"');",
        )
        .unwrap();
    assert_eq!(modified(&file), stamp);
    assert_eq!(std::fs::read(&file).unwrap(), bytes);
    assert_eq!(titles(&lib), ["In the WAL"]);
    assert_eq!(lib.note_sync_digest(id).unwrap().operation_count, 2);
    drop(outsider);
    assert_eq!(titles(&lib), ["In the WAL"]);
}

#[test]
fn an_id_collision_appearing_after_a_scan_is_caught() {
    let (root, lib, _, file) = library_of_one("One");
    age(&file);
    assert_eq!(titles(&lib), ["One"]);
    let twin = root.path().join("twin.snote");
    std::fs::copy(&file, &twin).unwrap();
    age(&twin);
    assert!(matches!(
        lib.list_notes(),
        Err(CoreError::IdCollision { .. })
    ));
    std::fs::remove_file(twin).unwrap();
    assert_eq!(titles(&lib), ["One"]);
}

#[test]
fn an_open_note_is_answered_by_its_handle_and_read_afresh_once_closed() {
    let (_root, lib, id, file) = library_of_one("Closed");
    let note = lib.open_note(id).unwrap();
    rename(&note, "Open");
    // No one else can open the file now; the writer that has it answers.
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o000)).unwrap();
    let listed = lib.list_notes();
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
    let listed = listed.unwrap();
    assert_eq!(
        (listed[0].title.as_str(), listed[0].local_sequence),
        ("Open", 3)
    );
    rename(&note, "Last");
    note.close_note().unwrap();
    assert_eq!(titles(&lib), ["Last"]);
}

#[test]
fn open_note_takes_the_file_it_chose_when_one_id_has_two() {
    let (root, lib, id, file) = library_of_one("Written");
    let legacy = root.path().join(format!("{id}.syncr"));
    std::fs::write(&legacy, retitled(root.path(), &id, "Legacy")).unwrap();
    // The legacy file ranks first, whether the scan had just read both or only the other.
    for _ in 0..2 {
        let note = lib.open_note(id.clone()).unwrap();
        assert_eq!(note.snapshot().unwrap().title, "Legacy");
        note.close_note().unwrap();
        age(&legacy);
        lib.list_notes().unwrap();
        age(&file);
    }
}
