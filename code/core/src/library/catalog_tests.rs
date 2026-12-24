//! Which files a scan opens, counted on the calling thread. A closed file whose stamp (size, inode, modification and
//! change times) has not moved is answered from what was read of it last; every change an outsider can make shows on the
//! next call; and a scan never waits for the writer of an open note.
use super::catalog::{OPENED, SETTLED};
use crate::{
    files::doc_file,
    test_support::{
        ink::{self, add_stroke},
        *,
    },
    *,
};
use std::{
    fs::File,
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
/// Waits until the files written so far are old enough for what is read of them to be kept. (Dating one back would not
/// do: that moves its change time.)
fn settle() {
    std::thread::sleep(SETTLED * 3 / 2);
}
/// `call`'s result, and how many note files the scans it made on this thread opened.
fn opening<T>(call: impl FnOnce() -> T) -> (T, u32) {
    OPENED.set(0);
    let result = call();
    (result, OPENED.get())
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
    let (_root, lib, id, file) = library_of_one("Kept");
    settle();
    let (listed, read) = opening(|| lib.list_notes().unwrap());
    assert_eq!(read, 1);
    // Reading a note in WAL mode leaves an empty WAL beside it, which holds nothing.
    let wal = crate::files::sidecar(&file, "-wal");
    assert_eq!(std::fs::metadata(&wal).unwrap().len(), 0);
    assert_eq!(opening(|| lib.list_notes().unwrap()), (listed, 0));
    let others = opening(|| {
        lib.list_notebooks().unwrap();
        lib.note_sync_digest(id.clone()).unwrap();
        lib.note_sync_heads(id.clone()).unwrap();
    });
    assert_eq!(others.1, 0);
    // Creating a note looks every other one up, without opening it.
    assert_eq!(opening(|| create(&lib, "Beside")).1, 0);
    settle();
    assert_eq!(opening(|| titles(&lib)).1, 1, "the new file alone");
    let (note, read) = opening(|| lib.open_note(id).unwrap());
    assert_eq!(read, 0);
    note.close_note().unwrap();
}

#[test]
fn a_file_written_too_recently_to_tell_is_read_again() {
    let (_root, lib, _, file) = library_of_one("Fresh");
    // A time that is not safely past (here, ahead of the clock) vouches for nothing.
    set_modified(&file, SystemTime::now() + Duration::from_secs(60));
    settle();
    for _ in 0..2 {
        assert_eq!(opening(|| titles(&lib)), (vec!["Fresh".to_string()], 1));
    }
}

#[test]
fn an_outside_edit_under_the_same_name_is_seen() {
    let (root, lib, id, file) = library_of_one("Before");
    settle();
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
fn a_file_replaced_by_rename_with_the_same_size_and_time_is_seen() {
    let (root, lib, id, file) = library_of_one("Before");
    settle();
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
    settle();
    assert_eq!(titles(&lib), ["Here"]);
    let dropped = root.path().join(other.file_name().unwrap());
    std::fs::copy(&other, &dropped).unwrap();
    settle();
    assert_eq!(titles(&lib), ["Arrived", "Here"]);
    std::fs::remove_file(&file).unwrap();
    assert_eq!(titles(&lib), ["Arrived"]);
    drop(other_root);
}

#[test]
fn a_wal_with_frames_beside_a_closed_file_is_read() {
    let (_root, lib, id, file) = library_of_one("Main");
    settle();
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
    settle();
    assert_eq!(titles(&lib), ["One"]);
    let twin = root.path().join("twin.snote");
    std::fs::copy(&file, &twin).unwrap();
    settle();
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
    let twin = root.path().join(format!("{id}.scanvas"));
    std::fs::write(&twin, retitled(root.path(), &id, "Twin")).unwrap();
    // The `.snote` file ranks first, whether the scan had just read both or only the other.
    for _ in 0..2 {
        let note = lib.open_note(id.clone()).unwrap();
        assert_eq!(note.snapshot().unwrap().title, "Written");
        note.close_note().unwrap();
        settle();
        lib.list_notes().unwrap();
        assert!(file.is_file());
        set_modified(&twin, SystemTime::now() - Duration::from_secs(60));
    }
}

#[test]
fn a_copy_over_the_file_that_restores_its_modification_time_is_read_again() {
    use std::os::unix::fs::MetadataExt as _;
    let (root, lib, id, file) = library_of_one("Aaaa");
    settle();
    assert_eq!(titles(&lib), ["Aaaa"]);
    let other = root.path().join("another-copy");
    std::fs::write(&other, retitled(root.path(), &id, "Bbbb")).unwrap();
    set_modified(&other, modified(&file));
    let stamp = || {
        let m = std::fs::metadata(&file).unwrap();
        (m.ino(), m.len(), m.mtime(), m.mtime_nsec())
    };
    let before = stamp();
    let copied = std::process::Command::new("cp")
        .arg("-p")
        .args([&other, &file])
        .status()
        .unwrap();
    assert!(copied.success());
    // Written in place at the same size, with the old time put back: only the change time tells.
    assert_eq!(stamp(), before);
    assert_eq!(titles(&lib), ["Bbbb"]);
}

/// A scan of `lib` on a thread of its own, which must answer while this one still holds what it holds: the titles and
/// the files it opened.
fn scan_elsewhere(lib: &Arc<SyncrLibrary>) -> (Vec<String>, u32) {
    let (send, answered) = std::sync::mpsc::channel();
    let lib = lib.clone();
    std::thread::spawn(move || send.send(opening(|| titles(&lib))));
    answered
        .recv_timeout(Duration::from_secs(5))
        .expect("the scan waited for the note's writer")
}

#[test]
fn a_scan_does_not_wait_for_a_commit_and_answers_with_what_is_committed() {
    let (_root, lib, id, _) = library_of_one("Closed");
    let note = lib.open_note(id).unwrap();
    rename(&note, "Committed");
    // A commit in flight: the writer holds the note, its transaction open.
    let mut writer = note.runtime.lock().unwrap();
    let transaction = writer.db.as_mut().unwrap().transaction().unwrap();
    let changed = transaction
        .execute(
            "UPDATE operations SET payload=replace(payload, 'Committed', 'In flight')",
            [],
        )
        .unwrap();
    assert!(changed > 0);
    // The file answers, each time anew: nothing read beside a writer is kept.
    for _ in 0..2 {
        assert_eq!(scan_elsewhere(&lib), (vec!["Committed".to_string()], 1));
    }
    drop(transaction);
    drop(writer);
    assert_eq!(opening(|| titles(&lib)), (vec!["Committed".to_string()], 0));
    // Commits for real on one thread while another lists: every listing is a whole commit or the one before.
    let pen = {
        let note = note.clone();
        let sheet = note.snapshot().unwrap().sheets[0].clone();
        std::thread::spawn(move || {
            for x in 0..100 {
                let line = ink::blob(&[(x as f32, 2.0, 0.5, 0), (x as f32 + 1.0, 3.0, 0.5, 4)]);
                note.submit(marks(
                    vec![add_stroke(new_id().into(), sheet.id.clone(), line)],
                    vec![sheet.creation_operation_id.clone()],
                ))
                .unwrap();
            }
        })
    };
    let mut last = 0;
    while !pen.is_finished() {
        let listed = lib.list_notes().unwrap();
        assert!(listed[0].local_sequence >= last);
        last = listed[0].local_sequence;
    }
    pen.join().unwrap();
    assert_eq!(lib.list_notes().unwrap()[0].local_sequence, 103);
}

#[test]
fn a_scan_recovers_a_poisoned_open_note_and_answers_from_it() {
    let (_root, lib, id, _) = library_of_one("Closed");
    let note = lib.open_note(id).unwrap();
    rename(&note, "Open");
    poison(&note.runtime, |runtime| {
        runtime.state.title = "Half done".into();
    });
    assert_eq!(opening(|| titles(&lib)), (vec!["Open".to_string()], 0));
    assert!(!note.runtime.is_poisoned());
}

#[test]
fn a_digest_or_reopen_of_a_busy_note_does_not_hold_the_catalog_lock() {
    let (_root, lib, id, _) = library_of_one("Busy");
    let note = lib.open_note(id.clone()).unwrap();
    rename(&note, "Committed");
    // Hold the note's writer lock as a pen commit does across fsync.
    let writer = note.runtime.lock().unwrap();
    let (digest_done, rx) = std::sync::mpsc::channel();
    let digest_lib = lib.clone();
    let digest_id = id.clone();
    std::thread::spawn(move || {
        digest_done
            .send(digest_lib.note_sync_digest(digest_id))
            .unwrap();
    });
    // Give the digest thread time to pass through open_handle and park on note.runtime.
    std::thread::sleep(Duration::from_millis(30));
    // Catalog calls must not wait behind the busy note's writer or the parked digest.
    assert_eq!(scan_elsewhere(&lib), (vec!["Committed".to_string()], 1));
    let same = lib.open_note(id.clone()).unwrap();
    assert!(Arc::ptr_eq(&note, &same));
    assert!(matches!(
        lib.delete_note_forever(id.clone()),
        Err(CoreError::NoteLocked { .. })
    ));
    drop(writer);
    let digest = rx
        .recv_timeout(Duration::from_secs(5))
        .expect("digest finished once writer released")
        .unwrap();
    assert_eq!(digest.operation_count, 3);
}

#[test]
fn a_failed_close_keeps_the_note_open_and_a_succeeded_close_reopens_fresh() {
    let (_root, lib, id, file) = library_of_one("CloseMe");
    let note = lib.open_note(id.clone()).unwrap();
    rename(&note, "DirtyWal");
    // Pin the WAL with a read transaction on a separate connection so close_note's checkpoint fails.
    let reader = store::open(&file, false).unwrap();
    reader.execute_batch("BEGIN DEFERRED").unwrap();
    let _: i64 = reader
        .query_row("SELECT COUNT(*) FROM operations", [], |r| r.get(0))
        .unwrap();
    assert!(matches!(
        note.close_note(),
        Err(CoreError::NoteLocked { .. })
    ));
    assert!(note.is_open().unwrap());
    let shared = lib.open_note(id.clone()).unwrap();
    assert!(Arc::ptr_eq(&note, &shared));
    drop(shared);
    // Release the WAL pin: close now succeeds, and open_note creates a fresh handle.
    reader.execute_batch("ROLLBACK").unwrap();
    drop(reader);
    note.close_note().unwrap();
    assert!(!note.is_open().unwrap());
    let reopened = lib.open_note(id).unwrap();
    assert!(!Arc::ptr_eq(&note, &reopened));
    assert_eq!(reopened.snapshot().unwrap().title, "DirtyWal");
}
