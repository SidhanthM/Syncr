//! The durable stroke commit (`commit.rs`): its CRC-32, chunking and reassembly.
use crate::{
    ink::commit::{CHUNK_DATA, Reassembly, crc32},
    ink::preview::MAX_FRAME_BYTES,
    test_support::{ink::*, is_invalid},
    *,
};

#[test]
fn crc32_matches_the_standard_check_value() {
    assert_eq!(crc32(b"123456789"), 0xCBF4_3926);
    assert_eq!(crc32(b""), 0);
}

#[test]
fn sixteen_mib_stroke_round_trips() {
    let id: MarkId = S1.into();
    // 16 MiB of samples exactly: 12 bytes header + 16 bytes x 1,048,575 = 16,777,212 (core channels).
    let n = (16 * 1024 * 1024 - 12) / 16;
    let big = StrokeCommit {
        note_id: NOTE.into(),
        sheet_id: SHEET.into(),
        stroke_id: id.clone(),
        brush: blue_brush(),
        space: CoordinateSpace::Canvas,
        samples: {
            let c = SampleChannels {
                x: (0..n).map(|i| (i % 4800) as f32).collect(),
                y: (0..n).map(|i| (i % 3000) as f32).collect(),
                pressure: (0..n).map(|i| (i % 100) as f32 / 100.0).collect(),
                elapsed_ms: (0..n).collect(),
                tilt: None,
                orientation: None,
            };
            crate::ink::samples::encode_samples_v1(&c).unwrap()
        },
    };
    assert!(big.samples.len() > 16 * 1024 * 1024 - 16);
    let frames = encode_stroke_commit(big.clone()).unwrap();
    assert!(frames.len() > 250);
    assert!(frames.iter().all(|f| f.len() <= MAX_FRAME_BYTES));
    let mut r = Reassembly::default();
    let mut result = None;
    for (i, f) in frames.iter().enumerate() {
        let got = r.accept(f, i as u64).unwrap();
        if i + 1 < frames.len() {
            assert!(got.is_none(), "no partial stroke");
            assert!(r.in_progress());
        } else {
            result = got;
        }
    }
    assert_eq!(result.unwrap(), big);
    assert!(!r.in_progress());
}

#[test]
fn strokes_above_16_mib_are_refused() {
    let id: MarkId = S1.into();
    let n = (16 * 1024 * 1024) / 16 + 1;
    let c = SampleChannels {
        x: vec![0.0; n],
        y: vec![0.0; n],
        pressure: vec![0.5; n],
        elapsed_ms: vec![0; n],
        tilt: None,
        orientation: None,
    };
    assert!(encode_samples(c).is_err());
    // A hostile header claiming a larger payload is a non-retryable limit.
    let good = encode_stroke_commit(commit_of(&id, 3)).unwrap().remove(0);
    let mut v = good.clone();
    v[20..24].copy_from_slice(&(20u32 * 1024 * 1024).to_le_bytes());
    let mut r = Reassembly::default();
    assert!(matches!(
        r.accept(&v, 0).unwrap_err(),
        CoreError::ResourceLimit {
            retryable: false,
            ..
        }
    ));
}

fn multi_chunk() -> (StrokeCommit, Vec<Vec<u8>>) {
    let c = commit_of(&MarkId::from(S1), 50_000); // > 256 KB even in SYNS v2: >= 4 chunks
    let frames = encode_stroke_commit(c.clone()).unwrap();
    assert!(frames.len() >= 4);
    (c, frames)
}

#[test]
fn chunks_may_arrive_out_of_order_and_duplicated() {
    let (c, frames) = multi_chunk();
    let mut r = Reassembly::default();
    let order: Vec<usize> = {
        let mut o: Vec<usize> = (0..frames.len()).rev().collect();
        o.insert(1, o[0]); // duplicate of the first delivered chunk
        o
    };
    let mut result = None;
    for (t, i) in order.iter().enumerate() {
        let got = r.accept(&frames[*i], t as u64).unwrap();
        if got.is_some() {
            assert_eq!(t, order.len() - 1);
            result = got;
        }
    }
    assert_eq!(result.unwrap(), c);
}

#[test]
fn missing_chunk_never_yields_and_the_transfer_can_be_abandoned() {
    let (_, frames) = multi_chunk();
    let mut r = Reassembly::default();
    for (i, f) in frames.iter().enumerate() {
        if i == 1 {
            continue;
        }
        assert!(r.accept(f, 0).unwrap().is_none());
    }
    assert!(r.in_progress());
    // Another stroke is refused, retryably, while this one holds the slot.
    let other = encode_stroke_commit(commit_of(&stroke(2), 3))
        .unwrap()
        .remove(0);
    assert!(matches!(
        r.accept(&other, 100).unwrap_err(),
        CoreError::ResourceLimit {
            retryable: true,
            ..
        }
    ));
    // The late chunk completes it.
    assert!(r.accept(&frames[1], 200).unwrap().is_some());
    // A stalled transfer is abandoned after 30 s of silence...
    let mut r = Reassembly::default();
    r.accept(&frames[0], 0).unwrap();
    assert!(r.accept(&other, 29_999).is_err());
    assert!(r.accept(&other, 59_999).unwrap().is_some());
    // ...or at once by reset.
    let mut r = Reassembly::default();
    r.accept(&frames[0], 0).unwrap();
    r.reset();
    assert!(!r.in_progress());
    assert!(r.accept(&other, 1).unwrap().is_some());
}

#[test]
fn corrupted_payload_is_rejected_and_frees_the_slot() {
    let (c, frames) = multi_chunk();
    let mut r = Reassembly::default();
    let mut bad = frames.clone();
    bad[2][100] ^= 0x01;
    let mut err = None;
    for f in &bad {
        match r.accept(f, 0) {
            Ok(None) => {}
            Ok(Some(_)) => panic!("corrupt stroke accepted"),
            Err(e) => err = Some(e),
        }
    }
    assert!(is_invalid(&err.unwrap()));
    assert!(!r.in_progress());
    // The same stroke, retransmitted clean, now succeeds.
    let mut got = None;
    for f in &frames {
        got = r.accept(f, 1).unwrap();
    }
    assert_eq!(got.unwrap(), c);
}

#[test]
fn malformed_chunks_are_typed_errors() {
    let (_, frames) = multi_chunk();
    let f = frames[0].clone();
    let mut r = Reassembly::default();
    for cut in 0..40 {
        assert!(is_invalid(&r.accept(&f[..cut], 0).unwrap_err()));
    }
    assert!(is_invalid(&r.accept(&f[..f.len() - 1], 0).unwrap_err()));
    let mut v = f.clone();
    v[1] = 9;
    assert!(matches!(
        r.accept(&v, 0).unwrap_err(),
        CoreError::UnsupportedVersion { .. }
    ));
    let mut v = f.clone();
    v[0] = 0x50;
    assert!(is_invalid(&r.accept(&v, 0).unwrap_err()));
    let mut v = f.clone();
    v[32..36].copy_from_slice(&99u32.to_le_bytes()); // index out of range
    assert!(is_invalid(&r.accept(&v, 0).unwrap_err()));
    let mut v = f.clone();
    v[28..32].copy_from_slice(&1u32.to_le_bytes()); // count inconsistent with length
    assert!(is_invalid(&r.accept(&v, 0).unwrap_err()));
    assert!(!r.in_progress(), "malformed chunks never start a transfer");
    // A header that disagrees with the transfer in progress.
    r.accept(&f, 0).unwrap();
    let mut v = frames[1].clone();
    v[24] ^= 1; // different CRC
    assert!(is_invalid(&r.accept(&v, 0).unwrap_err()));
    assert!(r.in_progress());
}

#[test]
fn commit_payload_is_validated() {
    let id: MarkId = S1.into();
    let mut c = commit_of(&id, 3);
    c.samples[0] = 0;
    assert!(is_invalid(&encode_stroke_commit(c).unwrap_err()));
    let mut c = commit_of(&id, 3);
    c.stroke_id = "x".into();
    assert!(is_invalid(&encode_stroke_commit(c).unwrap_err()));
    // A sender that CRCs garbage still cannot get it through: payload must parse and its
    // sample blob must decode.
    let mut payload = vec![0u8; 40];
    payload[36..40].copy_from_slice(&0u32.to_le_bytes());
    let mut f = vec![0x43, 1, 1, 0];
    f.extend_from_slice(&ulid::Ulid::from_string(id.as_str()).unwrap().to_bytes());
    f.extend_from_slice(&40u32.to_le_bytes());
    f.extend_from_slice(&crc32(&payload).to_le_bytes());
    f.extend_from_slice(&1u32.to_le_bytes());
    f.extend_from_slice(&0u32.to_le_bytes());
    f.extend_from_slice(&payload);
    assert!(is_invalid(
        &Reassembly::default().accept(&f, 0).unwrap_err()
    ));
    assert_eq!(CHUNK_DATA, 65_500);
}
