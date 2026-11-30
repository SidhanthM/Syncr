//! The numeric edges the codecs' narrow fields rest on (core-rust-v2 step D): each is the last value a field takes and
//! the first it must not. `Run::takes` is private and has its own test beside it in `ink_out.rs`. The datagram's edge is
//! tested on the private writer: `InkOut` never makes a frame that long.
use crate::{
    ink::ink_compact,
    ink::ink_fixtures::*,
    ink::ink_out::write_datagram,
    ink::preview::{HEADER, KIND_PREVIEW, PREVIEW_PROTOCOL_VERSION},
    *,
};

fn id() -> MarkId {
    S1.into()
}

/// A preview frame of `n` samples from `first`, sent at `sent_ms`.
fn encoded(sequence: u32, first: u32, n: u32, sent_ms: u64) -> Vec<u8> {
    let mut f = samples_frame(&id(), sequence, first, n);
    f.sent_ms = sent_ms;
    encode_preview_frame(f).unwrap()
}

/// One compact write of two frames, checked to read back byte for byte; its length.
fn two(a: &[u8], b: &[u8]) -> usize {
    let frames = vec![a.to_vec(), b.to_vec()];
    let payload = encode_bluetooth_ink(9, 3, frames.clone()).unwrap();
    assert_eq!(
        decode_bluetooth_ink(payload.clone()),
        Some(BluetoothInkFrames {
            key: 9,
            first: 3,
            frames
        })
    );
    payload.len()
}

/// A frame that follows on goes as a count byte and its values up to 255 samples; from 256 it goes whole.
#[test]
fn a_compact_run_holds_up_to_255_samples_and_a_longer_frame_goes_whole() {
    let head = encoded(1, 0, 2, 1_000);
    // flags, milliseconds, count, 2 samples of 16 bytes.
    let first = ink_compact::HEAD + 3 + 2 * 16;
    for n in [255, 256] {
        let item = if n <= 255 {
            // flags, milliseconds, count, values.
            3 + n * 16
        } else {
            // flags, milliseconds, u16 length, the 7-byte samples head, values.
            4 + 7 + n * 16
        };
        let next = encoded(2, 2, n as u32, 1_001);
        assert_eq!(two(&head, &next), first + item, "{n} samples");
    }
}

/// The time since the frame before is one byte up to 255 ms; past it, or backwards, time and sequence go in full.
#[test]
fn a_compact_send_time_is_one_byte_up_to_255_ms() {
    let head = encoded(1, 0, 2, 1_000);
    let near = two(&head, &encoded(2, 2, 2, 1_255));
    let far = two(&head, &encoded(2, 2, 2, 1_256));
    let back = two(&head, &encoded(2, 2, 2, 999));
    // In full: 8 bytes of time and 4 of sequence where one byte stood.
    assert_eq!((far - near, back - near), (11, 11));
}

/// An item's body length is a u16: a frame with a longer body is not written.
#[test]
fn a_compact_body_longer_than_a_u16_is_not_written() {
    let frame = |body: usize| {
        let mut f = vec![0u8; HEADER + body];
        f[0] = KIND_PREVIEW;
        f[1] = PREVIEW_PROTOCOL_VERSION;
        f[2] = 4; // Cancel: the compact layout copies its body as it is.
        f
    };
    let most = frame(usize::from(u16::MAX));
    let payload = encode_bluetooth_ink(9, 0, vec![most.clone()]).unwrap();
    assert_eq!(
        decode_bluetooth_ink(payload),
        Some(BluetoothInkFrames {
            key: 9,
            first: 0,
            frames: vec![most]
        })
    );
    assert_eq!(
        encode_bluetooth_ink(9, 0, vec![frame(usize::from(u16::MAX) + 1)]),
        None
    );
}

/// A datagram frames each of its frames with a u16 length, and writes nothing for one it cannot.
#[test]
fn a_datagram_writes_nothing_for_a_frame_longer_than_a_u16() {
    let long = vec![0u8; usize::from(u16::MAX) + 1];
    let mut out = vec![7];
    assert!(!write_datagram(&mut out, 1, 0, &[&long]));
    assert_eq!(out, [7]);
}

/// A preview frame counts its samples in a u16, but its 64 KiB limit is checked first and stops them far below that.
/// Their indexes end within a u32, refused by name.
#[test]
fn preview_sample_count_and_index_edges_are_refused_by_name() {
    let refusal = |first: u32, n: u32| {
        let mut f = samples_frame(&id(), 1, 0, n);
        let PreviewBody::Samples { first_index, .. } = &mut f.body else {
            unreachable!()
        };
        *first_index = first;
        encode_preview_frame(f)
    };
    let detail = |r: CoreResult<Vec<u8>>| match r {
        Err(CoreError::ResourceLimit { detail, .. }) => detail,
        other => panic!("{other:?}"),
    };
    for n in [4_092, 65_535, 65_536] {
        assert_eq!(detail(refusal(0, n)), "Preview frame exceeds 64 KiB", "{n}");
    }
    // The last index may be u32::MAX - 1: first plus count is a u32.
    let bytes = refusal(u32::MAX - 2, 2).unwrap();
    assert!(decode_preview_frame(bytes).is_ok());
    assert_eq!(detail(refusal(u32::MAX - 1, 2)), "Sample index overflow");
}

/// The phone's packed batch ends within a u32 too: that is what bounds the count of samples it collects.
#[test]
fn a_packed_batch_ends_within_a_u32() {
    let batch = |first: u32| {
        let mut out = first.to_le_bytes().to_vec();
        out.extend_from_slice(&1u16.to_le_bytes());
        out.push(0);
        for v in [1.0f32, 2.0, 0.5] {
            out.extend_from_slice(&v.to_le_bytes());
        }
        out.extend_from_slice(&0u32.to_le_bytes());
        out
    };
    let stroke = InkStroke::new(
        NOTE.into(),
        SHEET.into(),
        id(),
        brush(),
        CoordinateSpace::Canvas,
        3,
        7,
        false,
        false,
    );
    let ink = InkOut::new();
    assert!(ink.samples(stroke.clone(), batch(u32::MAX - 1), 1, 0, true, false));
    assert!(!ink.samples(stroke.clone(), batch(u32::MAX), 2, 0, true, false));
    // Collected, a batch must start where the stroke ends, so the count never passes what the check above allows.
    assert!(!stroke.collect(batch(u32::MAX - 1)));
    assert_eq!(stroke.count(), 0);
}
