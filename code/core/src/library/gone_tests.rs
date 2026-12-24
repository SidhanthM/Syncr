//! Deleted is gone (answers-v1): two made-up libraries in temporary folders, the old bin emptied once, and deletes that
//! travel. The seven tests of the design note come first.
use super::failure_tests::{request, run_crash_probe};
use super::trash::Trashed;
use crate::test_support::ink::{add_stroke, blob};
use crate::test_support::*;
use crate::*;
use rusqlite::Connection;
use std::{path::Path, sync::Arc};

/// One device: a library of its own.
struct Side {
    root: tempfile::TempDir,
    lib: Option<Arc<SyncrLibrary>>,
}

impl Side {
    fn new() -> Side {
        let root = tempfile::tempdir().unwrap();
        let lib = Some(open_library(path(root.path())).unwrap());
        Side { root, lib }
    }
    fn lib(&self) -> &Arc<SyncrLibrary> {
        self.lib.as_ref().unwrap()
    }
    fn restart(&mut self) {
        self.lib = None;
        self.lib = Some(open_library(path(self.root.path())).unwrap());
    }
    /// Leaves the library as the build before final deletes left it, then starts the new build on it.
    fn update(&mut self) {
        self.lib = None;
        as_before_the_update(self.root.path());
        self.restart();
    }
    fn make(&self) -> NoteId {
        let request = CreateNoteRequest {
            operation_id: new_id().into(),
            note_id: new_id().into(),
            first_sheet_id: new_id().into(),
            title: "n".into(),
            notebook: None,
            kind: NoteKind::Note,
        };
        self.lib().create_note(request.clone()).unwrap();
        write(self, &request.note_id);
        request.note_id
    }
    fn file(&self, id: &NoteId) -> std::path::PathBuf {
        self.root.path().join(format!("{id}.snote"))
    }
    fn has(&self, id: &NoteId) -> bool {
        self.lib().list_notes().unwrap().iter().any(|n| n.id == *id)
    }
    fn digest(&self, id: &NoteId) -> SyncDigest {
        self.lib().note_sync_digest(id.clone()).unwrap()
    }
}

/// One stroke more, then closed.
fn write(side: &Side, id: &NoteId) {
    let note = side.lib().open_note(id.clone()).unwrap();
    let sheet = note.snapshot().unwrap().sheets[0].clone();
    note.submit(marks(
        vec![add_stroke(
            new_id().into(),
            sheet.id,
            blob(&[(0.0, 0.0, 1.0, 0), (10.0, 10.0, 1.0, 5)]),
        )],
        vec![sheet.creation_operation_id],
    ))
    .unwrap();
    note.close_note().unwrap();
}

/// `to` installs `from`'s copy, as a sync sends a whole note.
fn give(from: &Side, to: &Side, id: &NoteId) -> CoreResult<NoteSummary> {
    let note = from.lib().open_note(id.clone()).unwrap();
    let temp = tempfile::tempdir().unwrap();
    let copy = temp.path().join("copy.snote");
    note.export_copy(path(&copy)).unwrap();
    note.close_note().unwrap();
    to.lib().install_copy(path(&copy))
}

/// A delete as it arrives: through the link's bytes.
fn over_the_wire(delete: GoneNote) -> GoneNote {
    let bytes = encode_link_message(LinkMessage::Gone {
        notes: vec![delete],
    })
    .unwrap();
    match decode_link_message(bytes).unwrap().message {
        Some(LinkMessage::Gone { mut notes }) => notes.pop().expect("the delete reads back"),
        other => panic!("{other:?}"),
    }
}

/// What a connection does about deletes, both ways: each side tells its own, and what one keeps the other takes back whole.
fn connect(a: &Side, b: &Side) {
    for (from, to) in [(a, b), (b, a)] {
        for delete in from.lib().deletes_to_send().unwrap() {
            let id = delete.id.clone();
            if to.lib().apply_peer_delete(over_the_wire(delete)).unwrap() == PeerDelete::Kept {
                assert!(from.lib().take_back_note(id.clone()).unwrap());
                give(to, from, &id).unwrap();
            }
        }
    }
}

/// The library file as version 3 had it: no column for heads, and so no delete that travels.
fn as_before_the_update(root: &Path) {
    let db = Connection::open(root.join("library.sqlite3")).unwrap();
    db.execute_batch(
        "CREATE TABLE old(note_id TEXT PRIMARY KEY, creation_operation_id TEXT, purged_at_ms INTEGER NOT NULL);
         INSERT INTO old SELECT note_id, creation_operation_id, purged_at_ms FROM purged;
         DROP TABLE purged; ALTER TABLE old RENAME TO purged; DROP TABLE IF EXISTS kept;",
    )
    .unwrap();
    db.pragma_update(None, "user_version", 3).unwrap();
}

/// A delete as the build before made it: the file moved into the old bin.
fn old_delete(side: &Side, id: &NoteId) {
    let trash = side.root.path().join(".trash");
    std::fs::create_dir_all(&trash).unwrap();
    std::fs::rename(side.file(id), trash.join(format!("{id}.1.snote"))).unwrap();
}

fn bin(side: &Side) -> Vec<NoteId> {
    let mut ids: Vec<NoteId> = std::fs::read_dir(side.root.path().join(".trash"))
        .into_iter()
        .flatten()
        .filter_map(|e| Trashed::from_path(e.unwrap().path()))
        .map(|t| t.note_id)
        .collect();
    ids.sort();
    ids
}

// ---- the seven tests of the design note ----------------------------------------------------------

#[test]
fn emptying_the_bin_leaves_the_librarys_notes_byte_for_byte() {
    let mut a = Side::new();
    let kept = [a.make(), a.make(), a.make()];
    let binned = [a.make(), a.make(), a.make()];
    for id in &binned {
        old_delete(&a, id);
    }
    let read = |side: &Side| {
        kept.each_ref()
            .map(|id| std::fs::read(side.file(id)).unwrap())
    };
    let before = read(&a);
    a.update();
    assert!(bin(&a).is_empty());
    assert!(read(&a) == before, "a note in the library changed");
    for id in &binned {
        assert!(a.lib().gone_notes().unwrap().contains(id));
        assert!(!a.has(id));
    }
}

#[test]
fn an_id_in_the_bin_and_in_the_library_keeps_the_librarys_note() {
    let mut a = Side::new();
    let id = a.make();
    let trash = a.root.path().join(".trash");
    std::fs::create_dir_all(&trash).unwrap();
    std::fs::copy(a.file(&id), trash.join(format!("{id}.1.snote"))).unwrap();
    let before = std::fs::read(a.file(&id)).unwrap();
    a.update();
    assert!(a.has(&id));
    assert_eq!(std::fs::read(a.file(&id)).unwrap(), before);
    assert!(!a.lib().gone_notes().unwrap().contains(&id));
}

#[test]
fn a_note_of_another_version_in_the_bin_does_not_stop_the_library() {
    let mut a = Side::new();
    let (foreign, old) = (a.make(), a.make());
    old_delete(&a, &foreign);
    old_delete(&a, &old);
    let file = std::fs::read_dir(a.root.path().join(".trash"))
        .unwrap()
        .map(|e| e.unwrap().path())
        .find(|p| p.to_str().unwrap().contains(foreign.as_str()))
        .unwrap();
    let db = Connection::open(&file).unwrap();
    db.pragma_update(None, "user_version", 11).unwrap();
    drop(db);
    a.update();
    assert!(file.is_file(), "it cannot be removed, and stays");
    assert_eq!(bin(&a), vec![foreign]);
}

#[test]
fn a_note_deleted_before_the_update_stays_on_the_other_device() {
    let (mut a, mut b) = (Side::new(), Side::new());
    // Left in the bin, and already gone for good.
    let (binned, purged) = (a.make(), a.make());
    for id in [&binned, &purged] {
        give(&a, &b, id).unwrap();
    }
    old_delete(&a, &binned);
    // Its record loses its heads with the update, as every record made before it had none.
    a.lib().delete_note_forever(purged.clone()).unwrap();
    a.update();
    b.update();
    connect(&a, &b);
    connect(&a, &b);
    for id in [&binned, &purged] {
        assert!(b.has(id), "B still has it");
        assert!(!a.has(id));
    }
    assert!(a.lib().deletes_to_send().unwrap().is_empty());
}

#[test]
fn a_delete_reaches_a_copy_that_is_the_same_or_behind_and_it_does_not_come_back() {
    let (a, mut b) = (Side::new(), Side::new());
    let (same, behind) = (a.make(), a.make());
    give(&a, &b, &same).unwrap();
    give(&a, &b, &behind).unwrap();
    write(&a, &behind);
    let spare = Side::new();
    give(&a, &spare, &same).unwrap();
    for id in [&same, &behind] {
        a.lib().delete_note_forever(id.clone()).unwrap();
    }
    connect(&a, &b);
    b.restart();
    connect(&a, &b);
    for id in [&same, &behind] {
        assert!(!a.has(id) && !b.has(id));
        assert!(b.lib().gone_notes().unwrap().contains(id));
    }
    for side in [&a, &b] {
        assert!(matches!(
            give(&spare, side, &same),
            Err(CoreError::IdCollision { .. })
        ));
    }
    assert!(bin(&a).is_empty() && bin(&b).is_empty());
}

#[test]
fn a_copy_written_on_offline_is_kept_and_comes_back_whole() {
    let (a, b) = (Side::new(), Side::new());
    let id = a.make();
    give(&a, &b, &id).unwrap();
    write(&b, &id);
    let written = b.digest(&id);
    a.lib().delete_note_forever(id.clone()).unwrap();
    connect(&a, &b);
    assert!(b.has(&id) && a.has(&id));
    assert_eq!(a.digest(&id), written);
    assert_eq!(a.lib().kept_notes().unwrap(), vec![id.clone()]);
    assert!(a.lib().deletes_to_send().unwrap().is_empty());
    a.lib().dismiss_kept(id.clone()).unwrap();
    assert!(a.lib().kept_notes().unwrap().is_empty());
    connect(&a, &b);
    assert!(b.has(&id) && a.has(&id));
}

#[test]
fn a_crash_at_any_step_of_a_delete_is_finished_by_the_next_start() {
    for stage in [
        "gone_before_rename",
        "gone_after_rename",
        "gone_after_record",
        "gone_after_backups",
    ] {
        let mut a = Side::new();
        let id = request().note_id;
        a.lib().create_note(request()).unwrap();
        write(&a, &id);
        let b = Side::new();
        give(&a, &b, &id).unwrap();
        a.lib = None;
        run_crash_probe(a.root.path(), stage);
        a.restart();
        if stage == "gone_before_rename" {
            // Nothing had happened yet.
            assert!(a.has(&id));
            assert!(a.lib().deletes_to_send().unwrap().is_empty());
            continue;
        }
        assert!(!a.has(&id), "{stage}");
        let sent = a.lib().deletes_to_send().unwrap();
        assert_eq!(sent.len(), 1, "{stage}");
        assert!(!sent[0].heads.is_empty(), "{stage}");
        let left = std::fs::read_dir(a.root.path().join(".deleting"))
            .unwrap()
            .count();
        assert_eq!(left, 0, "{stage}");
        connect(&a, &b);
        assert!(!b.has(&id), "{stage}");
    }
}

// ---- and the rest ---------------------------------------------------------------------------------

#[test]
fn an_open_note_is_closed_before_it_is_removed_and_kept_without_that() {
    let (a, b) = (Side::new(), Side::new());
    let (same, written) = (a.make(), a.make());
    give(&a, &b, &same).unwrap();
    give(&a, &b, &written).unwrap();
    write(&b, &written);
    let open = [&same, &written].map(|id| b.lib().open_note(id.clone()).unwrap());
    let tell = |id: &NoteId| {
        let delete = a.lib().delete_note_forever(id.clone()).unwrap();
        b.lib().apply_peer_delete(delete).unwrap()
    };
    assert_eq!(tell(&written), PeerDelete::Kept);
    assert_eq!(tell(&same), PeerDelete::Open);
    open[0].close_note().unwrap();
    assert_eq!(tell(&same), PeerDelete::Removed);
    assert!(!b.has(&same) && b.has(&written));
}

#[test]
fn deletes_that_cross_and_a_delete_told_twice_change_nothing_more() {
    let (a, b) = (Side::new(), Side::new());
    let id = a.make();
    give(&a, &b, &id).unwrap();
    let mine = a.lib().delete_note_forever(id.clone()).unwrap();
    assert_eq!(a.lib().delete_note_forever(id.clone()).unwrap(), mine);
    let theirs = b.lib().delete_note_forever(id.clone()).unwrap();
    for _ in 0..2 {
        assert_eq!(
            b.lib().apply_peer_delete(mine.clone()).unwrap(),
            PeerDelete::Nothing
        );
        assert_eq!(
            a.lib().apply_peer_delete(theirs.clone()).unwrap(),
            PeerDelete::Nothing
        );
    }
    assert!(!a.has(&id) && !b.has(&id));
}

#[test]
fn a_delete_of_a_note_this_device_never_had_keeps_it_away() {
    let (a, b) = (Side::new(), Side::new());
    let id = a.make();
    let spare = Side::new();
    give(&a, &spare, &id).unwrap();
    let delete = a.lib().delete_note_forever(id.clone()).unwrap();
    assert_eq!(
        b.lib().apply_peer_delete(delete).unwrap(),
        PeerDelete::Nothing
    );
    assert!(matches!(
        give(&spare, &b, &id),
        Err(CoreError::IdCollision { .. })
    ));
}

#[test]
fn a_connection_lost_after_the_record_is_taken_back_still_ends_with_the_note_on_both() {
    let (a, b) = (Side::new(), Side::new());
    let id = a.make();
    give(&a, &b, &id).unwrap();
    write(&b, &id);
    let delete = a.lib().delete_note_forever(id.clone()).unwrap();
    assert_eq!(
        b.lib().apply_peer_delete(delete.clone()).unwrap(),
        PeerDelete::Kept
    );
    // Nothing of the answer arrives: the next connection says the same and is answered the same.
    assert_eq!(b.lib().apply_peer_delete(delete).unwrap(), PeerDelete::Kept);
    assert!(a.lib().take_back_note(id.clone()).unwrap());
    // The note does not arrive: A says nothing about it any more, and an ordinary sync brings it.
    assert!(a.lib().deletes_to_send().unwrap().is_empty());
    assert!(!a.lib().gone_notes().unwrap().contains(&id));
    assert!(
        a.lib().kept_notes().unwrap().is_empty(),
        "no line before the note is back"
    );
    give(&b, &a, &id).unwrap();
    assert_eq!(a.lib().kept_notes().unwrap(), vec![id]);
}

#[test]
fn damaged_or_missing_heads_keep_the_note() {
    let (a, b) = (Side::new(), Side::new());
    let id = a.make();
    give(&a, &b, &id).unwrap();
    let good = a.lib().delete_note_forever(id.clone()).unwrap();
    let damaged = |change: &dyn Fn(&mut Vec<GoneHead>)| {
        let mut delete = good.clone();
        change(&mut delete.heads);
        b.lib().apply_peer_delete(delete).unwrap()
    };
    assert_eq!(damaged(&|h| h.clear()), PeerDelete::Nothing);
    assert_eq!(
        damaged(&|h| h[0].newest_id = "zzzz".into()),
        PeerDelete::Nothing
    );
    assert_eq!(
        damaged(&|h| h[0].author_id = "".into()),
        PeerDelete::Nothing
    );
    assert_eq!(damaged(&|h| h[0].count = 0), PeerDelete::Nothing);
    assert_eq!(damaged(&|h| h.push(h[0].clone())), PeerDelete::Nothing);
    assert!(b.has(&id));
    assert_eq!(
        b.lib().apply_peer_delete(good).unwrap(),
        PeerDelete::Removed
    );
}

/// The other device may lack an operation older than the newest it holds from the same author: one it refused.
#[test]
fn a_copy_holding_more_than_the_delete_counted_is_kept() {
    let (a, b) = (Side::new(), Side::new());
    let id = a.make();
    give(&a, &b, &id).unwrap();
    let mut delete = a.lib().delete_note_forever(id.clone()).unwrap();
    delete.heads[0].count -= 1;
    assert_eq!(b.lib().apply_peer_delete(delete).unwrap(), PeerDelete::Kept);
}

/// The Mac stores a pad stroke under the phone's ID, and the phone's clock may be behind: an older ID later in the log is
/// not newer writing when both hold it.
#[test]
fn ids_out_of_the_logs_order_are_not_newer_writing() {
    let (a, b) = (Side::new(), Side::new());
    let id = a.make();
    let note = a.lib().open_note(id.clone()).unwrap();
    let head = note.snapshot().unwrap().metadata_head;
    let mut late = command(
        CommandBody::RenameNote {
            title: "t".into(),
            base: base(&head.operation_id),
        },
        vec![head.operation_id.clone()],
    );
    late.operation_id = ulid::Ulid::from_parts(1, 1).to_string().into();
    note.submit(late).unwrap();
    note.close_note().unwrap();
    give(&a, &b, &id).unwrap();
    let delete = a.lib().delete_note_forever(id.clone()).unwrap();
    assert_eq!(
        b.lib().apply_peer_delete(delete).unwrap(),
        PeerDelete::Removed
    );
}

#[test]
fn a_peer_cannot_take_back_an_old_delete() {
    let mut a = Side::new();
    let id = a.make();
    old_delete(&a, &id);
    a.update();
    assert!(!a.lib().take_back_note(id.clone()).unwrap());
    assert!(a.lib().gone_notes().unwrap().contains(&id));
}

/// A canvas in the library with a file of it left in the bin is no delete of it.
#[test]
fn a_canvas_in_the_library_is_not_listed_as_deleted_for_a_file_in_the_bin() {
    let a = Side::new();
    let request = CreateNoteRequest {
        kind: NoteKind::Canvas,
        ..request()
    };
    a.lib().create_note(request.clone()).unwrap();
    let id = request.note_id;
    let trash = a.root.path().join(".trash");
    std::fs::create_dir_all(&trash).unwrap();
    std::fs::copy(
        a.root.path().join(format!("{id}.scanvas")),
        trash.join(format!("{id}.1.scanvas")),
    )
    .unwrap();
    assert!(a.lib().gone_notes().unwrap().is_empty());
}

#[test]
fn a_note_of_another_version_is_not_moved_by_a_delete() {
    let a = Side::new();
    let id = a.make();
    let db = Connection::open(a.file(&id)).unwrap();
    db.pragma_update(None, "user_version", 11).unwrap();
    drop(db);
    let before = std::fs::read(a.file(&id)).unwrap();
    assert!(matches!(
        a.lib().delete_note_forever(id.clone()),
        Err(CoreError::UnsupportedVersion { .. })
    ));
    assert_eq!(std::fs::read(a.file(&id)).unwrap(), before);
    assert!(a.lib().deletes_to_send().unwrap().is_empty());
}

/// Damaged where a listing does not look and a delete does: the note lists, and what it held cannot be read.
#[test]
fn a_damaged_note_stays_where_it_is_and_the_delete_says_why() {
    let a = Side::new();
    let id = a.make();
    let db = Connection::open(a.file(&id)).unwrap();
    db.execute(
        "UPDATE operations SET id=x'00' WHERE local_sequence=(SELECT MAX(local_sequence) FROM operations)",
        [],
    )
    .unwrap();
    drop(db);
    assert!(a.has(&id), "it still lists");
    let error = a.lib().delete_note_forever(id.clone()).unwrap_err();
    assert!(!matches!(error, CoreError::NotFound { .. }), "{error:?}");
    assert!(a.has(&id) && a.file(&id).is_file());
    assert!(a.lib().deletes_to_send().unwrap().is_empty());
}
