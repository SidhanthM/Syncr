use crate::{
    MarkId, StrokeCommit, StrokeOutbox, StrokeVerdict, encode_samples, new_id,
    test_support::ink::{blue_brush, chans},
};
use std::path::Path;

fn stroke(n: u32) -> StrokeCommit {
    StrokeCommit {
        note_id: new_id().into(),
        sheet_id: new_id().into(),
        stroke_id: new_id().into(),
        brush: blue_brush(),
        samples: encode_samples(chans(0, n, false)).unwrap(),
    }
}

fn file(dir: &Path, s: &StrokeCommit) -> std::path::PathBuf {
    dir.join(format!("{}.stroke", s.stroke_id))
}

fn ids(v: &[StrokeCommit]) -> Vec<MarkId> {
    v.iter().map(|s| s.stroke_id.clone()).collect()
}

#[test]
fn kept_then_persisted_stroke_is_due_again_after_reopen() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("outbox");
    let a = stroke(5);
    let b = stroke(9);
    {
        let o = StrokeOutbox::open(dir.to_string_lossy().into()).unwrap();
        assert!(o.keep(a.clone()).unwrap());
        assert!(o.keep(b.clone()).unwrap());
        assert!(!o.keep(a.clone()).unwrap(), "same ID twice is a no-op");
        let r = o.persist();
        assert_eq!((r.written, r.failed), (2, 0));
    }
    let o = StrokeOutbox::open(dir.to_string_lossy().into()).unwrap();
    assert_eq!(o.open_report().loaded, 2);
    o.connected();
    let due = o.due(0);
    assert_eq!(ids(&due), ids(&[a.clone(), b.clone()]), "oldest first");
    assert_eq!(due[0], a, "everything round-trips");
    assert_eq!(due[1], b);
}

#[test]
fn keep_without_persist_is_absent_after_reopen_and_others_are_intact() {
    let tmp = tempfile::tempdir().unwrap();
    let d = tmp.path().to_string_lossy().to_string();
    let a = stroke(3);
    let b = stroke(3);
    {
        let o = StrokeOutbox::open(d.clone()).unwrap();
        o.keep(a.clone()).unwrap();
        o.persist();
        o.keep(b.clone()).unwrap();
    }
    let o = StrokeOutbox::open(d).unwrap();
    o.connected();
    assert_eq!(ids(&o.due(0)), ids(&[a]));
}

/// The kept order is a `u64` read back from the file. A file that checks out but holds the largest one must not
/// overflow the next number, at opening or at the next stroke kept.
#[test]
fn a_file_with_the_largest_sequence_opens_and_takes_another_stroke() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().to_str().unwrap().to_string();
    let first = stroke(3);
    let outbox = StrokeOutbox::open(path.clone()).unwrap();
    outbox.keep(first.clone()).unwrap();
    assert_eq!(outbox.persist().written, 1);
    drop(outbox);
    // Bytes 1..9 are the sequence; the last four are the CRC of the rest.
    let mut bytes = std::fs::read(file(dir.path(), &first)).unwrap();
    bytes[1..9].copy_from_slice(&u64::MAX.to_le_bytes());
    let body = bytes.len() - 4;
    let crc = crate::ink::commit::crc32(&bytes[..body]);
    bytes[body..].copy_from_slice(&crc.to_le_bytes());
    std::fs::write(file(dir.path(), &first), bytes).unwrap();

    let outbox = StrokeOutbox::open(path.clone()).unwrap();
    assert_eq!(outbox.open_report().loaded, 1);
    assert!(outbox.keep(stroke(3)).unwrap());
    assert!(outbox.keep(stroke(3)).unwrap());
    assert_eq!(outbox.persist().written, 2);
    drop(outbox);
    let reopened = StrokeOutbox::open(path).unwrap();
    assert_eq!(reopened.open_report().loaded, 3);
    assert!(reopened.open_report().damaged.is_empty());
}

/// A stroke still waiting when the app is updated was written by the build before: its file has a space, a revision and a placement after
/// the brush. In canvas units it is sent as ever; in the Mac's old view units it cannot be placed, and is kept in `damaged/`.
#[test]
fn a_file_of_the_first_version_is_still_read() {
    for (space, placed, loaded) in [(0u8, false, 1), (0, true, 1), (1, true, 0)] {
        let tmp = tempfile::tempdir().unwrap();
        let a = stroke(6);
        let outbox = StrokeOutbox::open(tmp.path().to_string_lossy().into()).unwrap();
        outbox.keep(a.clone()).unwrap();
        outbox.persist();
        drop(outbox);
        let path = file(tmp.path(), &a);
        let now = std::fs::read(&path).unwrap();
        let brush_end = 57 + crate::ink::preview::brush_bytes(&a.brush).len();
        let mut old = vec![1u8];
        old.extend_from_slice(&now[1..brush_end]);
        old.push(space);
        old.extend_from_slice(&7u64.to_le_bytes());
        old.push(u8::from(placed));
        if placed {
            old.extend_from_slice(&[0u8; 32]);
        }
        old.extend_from_slice(&now[brush_end..now.len() - 4]);
        old.extend_from_slice(&crate::ink::commit::crc32(&old).to_le_bytes());
        std::fs::write(&path, old).unwrap();
        let reopened = StrokeOutbox::open(tmp.path().to_string_lossy().into()).unwrap();
        assert_eq!(
            reopened.open_report().loaded,
            loaded,
            "space {space}, placed {placed}"
        );
        reopened.connected();
        if loaded == 1 {
            assert_eq!(reopened.due(0), vec![a]);
        } else {
            assert_eq!(reopened.open_report().damaged.len(), 1);
        }
    }
}

#[test]
fn a_truncated_file_goes_to_damaged_and_is_not_deleted() {
    let tmp = tempfile::tempdir().unwrap();
    let d = tmp.path().to_string_lossy().to_string();
    let a = stroke(20);
    let b = stroke(4);
    {
        let o = StrokeOutbox::open(d.clone()).unwrap();
        o.keep(a.clone()).unwrap();
        o.keep(b.clone()).unwrap();
        o.persist();
    }
    let path = file(tmp.path(), &a);
    let bytes = std::fs::read(&path).unwrap();
    std::fs::write(&path, &bytes[..bytes.len() / 2]).unwrap();
    // A stray unfinished write is parked too.
    std::fs::write(tmp.path().join("half.stroke.tmp"), b"xx").unwrap();
    let o = StrokeOutbox::open(d).unwrap();
    let report = o.open_report();
    assert_eq!(report.loaded, 1);
    assert_eq!(report.damaged.len(), 2);
    assert!(!path.exists());
    assert!(
        tmp.path()
            .join("damaged")
            .join(format!("{}.stroke", a.stroke_id))
            .exists()
    );
    o.connected();
    assert_eq!(ids(&o.due(0)), ids(&[b]));
}

#[test]
fn a_flipped_byte_fails_the_checksum() {
    let tmp = tempfile::tempdir().unwrap();
    let d = tmp.path().to_string_lossy().to_string();
    let a = stroke(8);
    {
        let o = StrokeOutbox::open(d.clone()).unwrap();
        o.keep(a.clone()).unwrap();
        o.persist();
    }
    let path = file(tmp.path(), &a);
    let mut bytes = std::fs::read(&path).unwrap();
    let mid = bytes.len() / 2;
    bytes[mid] ^= 0x40;
    std::fs::write(&path, bytes).unwrap();
    let o = StrokeOutbox::open(d).unwrap();
    assert_eq!(o.open_report().loaded, 0);
    assert_eq!(o.open_report().damaged.len(), 1);
}

#[test]
fn later_retries_with_doubling_delay_on_the_same_connection() {
    let tmp = tempfile::tempdir().unwrap();
    let o = StrokeOutbox::open(tmp.path().to_string_lossy().into()).unwrap();
    let a = stroke(3);
    let id = a.stroke_id.clone();
    o.keep(a).unwrap();
    o.connected();
    assert_eq!(o.due(1_000).len(), 1);
    assert!(o.due(1_500).is_empty(), "once per connection");
    assert!(o.resolve(id.clone(), StrokeVerdict::Later, 2_000));
    assert!(o.due(3_999).is_empty());
    assert_eq!(o.due(4_000).len(), 1, "first retry after 2 s");
    o.resolve(id.clone(), StrokeVerdict::Later, 4_100);
    assert!(o.due(7_999).is_empty());
    assert_eq!(o.due(8_100).len(), 1, "then 4 s");
    let mut now = 8_100;
    for _ in 0..6 {
        o.resolve(id.clone(), StrokeVerdict::Later, now);
        now += 30_000;
        assert_eq!(o.due(now).len(), 1, "capped at 30 s");
    }
    assert_eq!(o.counts().waiting, 1);
}

#[test]
fn saved_forgets_and_removes_the_file() {
    let tmp = tempfile::tempdir().unwrap();
    let o = StrokeOutbox::open(tmp.path().to_string_lossy().into()).unwrap();
    let a = stroke(3);
    o.keep(a.clone()).unwrap();
    o.persist();
    assert!(file(tmp.path(), &a).exists());
    assert!(o.resolve(a.stroke_id.clone(), StrokeVerdict::Saved, 0));
    assert!(
        !o.resolve(a.stroke_id.clone(), StrokeVerdict::Saved, 0),
        "unknown the second time"
    );
    let r = o.persist();
    assert_eq!(r.removed, 1);
    assert!(!file(tmp.path(), &a).exists());
    assert_eq!(o.counts().waiting, 0);
}

#[test]
fn refused_lands_in_refused_and_is_never_due() {
    let tmp = tempfile::tempdir().unwrap();
    let o = StrokeOutbox::open(tmp.path().to_string_lossy().into()).unwrap();
    let on_disk = stroke(3);
    let in_memory = stroke(3);
    o.keep(on_disk.clone()).unwrap();
    o.persist();
    o.keep(in_memory.clone()).unwrap();
    o.connected();
    o.due(0);
    for s in [&on_disk, &in_memory] {
        o.resolve(
            s.stroke_id.clone(),
            StrokeVerdict::Refused {
                reason: "gone".into(),
            },
            1,
        );
    }
    let r = o.persist();
    assert_eq!(r.parked, 2);
    for s in [&on_disk, &in_memory] {
        assert!(
            tmp.path()
                .join("refused")
                .join(format!("{}.stroke", s.stroke_id))
                .exists()
        );
        assert!(!file(tmp.path(), s).exists());
    }
    assert!(o.due(100_000).is_empty());
    assert_eq!(o.counts().refused, 2);
    // A reopen does not bring them back.
    let again = StrokeOutbox::open(tmp.path().to_string_lossy().into()).unwrap();
    again.connected();
    assert!(again.due(0).is_empty());
    assert_eq!(again.counts().refused, 2);
}

#[test]
fn a_stroke_is_due_once_per_connection() {
    let tmp = tempfile::tempdir().unwrap();
    let o = StrokeOutbox::open(tmp.path().to_string_lossy().into()).unwrap();
    o.keep(stroke(3)).unwrap();
    assert!(o.due(0).is_empty(), "nothing is due with no connection");
    o.connected();
    assert_eq!(o.due(0).len(), 1);
    assert!(o.due(1).is_empty());
    o.disconnected();
    assert!(o.due(2).is_empty());
    o.connected();
    assert_eq!(o.due(10).len(), 1);
}

#[test]
fn the_safety_net_sends_a_stroke_with_no_verdict_again() {
    let tmp = tempfile::tempdir().unwrap();
    let o = StrokeOutbox::open(tmp.path().to_string_lossy().into()).unwrap();
    o.keep(stroke(3)).unwrap();
    o.connected();
    assert_eq!(o.due(5_000).len(), 1);
    assert!(o.due(34_999).is_empty());
    assert_eq!(o.due(35_000).len(), 1);
    assert!(o.due(35_001).is_empty());
}

#[test]
fn a_verdict_puts_off_only_the_strokes_behind_it() {
    let tmp = tempfile::tempdir().unwrap();
    let o = StrokeOutbox::open(tmp.path().to_string_lossy().into()).unwrap();
    let (a, b, c) = (stroke(3), stroke(4), stroke(5));
    for s in [&a, &b, &c] {
        o.keep(s.clone()).unwrap();
    }
    o.connected();
    assert_eq!(o.due(0).len(), 3);
    // A slow link: the first is confirmed late, and the two still waiting their turn are not sent twice.
    assert!(o.resolve(a.stroke_id.clone(), StrokeVerdict::Saved, 20_000));
    assert!(o.due(49_999).is_empty());
    // The third is confirmed and the second never was: it keeps its time.
    assert!(o.resolve(c.stroke_id.clone(), StrokeVerdict::Saved, 45_000));
    assert_eq!(ids(&o.due(50_000)), std::slice::from_ref(&b.stroke_id));
}

#[test]
fn parking_never_overwrites_a_file_already_in_refused() {
    let tmp = tempfile::tempdir().unwrap();
    let a = stroke(3);
    let refused = tmp.path().join("refused");
    std::fs::create_dir_all(&refused).unwrap();
    std::fs::write(file(&refused, &a), b"an earlier one").unwrap();
    let o = StrokeOutbox::open(tmp.path().to_string_lossy().into()).unwrap();
    o.keep(a.clone()).unwrap();
    o.resolve(
        a.stroke_id.clone(),
        StrokeVerdict::Refused {
            reason: "gone".into(),
        },
        0,
    );
    assert_eq!(o.persist().parked, 1);
    assert_eq!(
        std::fs::read(file(&refused, &a)).unwrap(),
        b"an earlier one"
    );
    assert!(refused.join(format!("{}.stroke.1", a.stroke_id)).exists());
    assert!(!file(tmp.path(), &a).exists());
}

#[test]
fn a_thousand_strokes_are_all_kept() {
    let tmp = tempfile::tempdir().unwrap();
    let d = tmp.path().to_string_lossy().to_string();
    let o = StrokeOutbox::open(d.clone()).unwrap();
    for _ in 0..1000 {
        o.keep(stroke(4)).unwrap();
    }
    assert_eq!(o.counts().waiting, 1000);
    assert_eq!(o.persist().written, 1000);
    drop(o);
    let o = StrokeOutbox::open(d).unwrap();
    o.connected();
    assert_eq!(o.due(0).len(), 1000);
}

#[test]
fn a_failed_write_stays_in_memory_and_is_tried_again() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("box");
    let o = StrokeOutbox::open(dir.to_string_lossy().into()).unwrap();
    let a = stroke(3);
    o.keep(a.clone()).unwrap();
    // The folder vanishes (disk trouble): the write fails and is reported.
    std::fs::remove_dir_all(&dir).unwrap();
    let r = o.persist();
    assert_eq!((r.written, r.failed), (0, 1));
    assert_eq!(r.errors.len(), 1);
    o.connected();
    assert_eq!(o.due(0).len(), 1, "still sent from memory");
    std::fs::create_dir_all(&dir).unwrap();
    assert_eq!(o.persist().written, 1);
    assert!(file(&dir, &a).exists());
}
