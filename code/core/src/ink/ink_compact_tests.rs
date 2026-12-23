//! The compact layout of the Bluetooth path (`ink_compact.rs`) through the exported codec: what the phone's carrier packs
//! reads back byte for byte, and what does not read changes nothing. The layout's sizes are its own constants.
use crate::{ink::ink_compact, test_support::ink::*, *};

/// A pen stroke as the S Pen makes it: one sample a frame with tilt and orientation, a frame every 2 ms.
fn pen_frame(id: &MarkId, seq: u32) -> PreviewFrame {
    let mut f = frame(
        Some(id.clone()),
        seq,
        PreviewBody::Samples {
            first_index: seq - 1,
            channels: chans(seq - 1, 1, true),
        },
    );
    f.sent_ms = 5_000 + 2 * u64::from(seq);
    f
}

#[test]
fn packed_bluetooth_writes_rebuild_every_frame_byte_for_byte_at_a_quarter_of_the_size() {
    let q = InkOut::new();
    q.welcomed();
    q.bluetooth_path(3, 512);
    let (a, b) = (stroke(1), stroke(2));
    // Two strokes with a hover between: Begin, pen samples, End; then one that is cancelled.
    offer(&q, &begin(&a, 0));
    for seq in 1..=40 {
        offer(&q, &pen_frame(&a, seq));
    }
    offer(&q, &end(&a, 41, 40));
    offer(&q, &hover(1, 4.0));
    offer(&q, &begin(&b, 0));
    for seq in 1..=3 {
        offer(&q, &pen_frame(&b, seq));
    }
    offer(&q, &frame(Some(b.clone()), 4, PreviewBody::Cancel));
    let sends: Vec<InkSend> = std::iter::from_fn(|| q.pop()).collect();
    assert_eq!(sends.len(), 48);
    assert!(sends.iter().all(|s| s.bluetooth_len > 0));
    // A pen frame that follows on: the head, then 27 bytes (flags, time, count, six values) for a 99-byte frame.
    assert_eq!(message(&sends[5]).len(), 99);
    assert_eq!(sends[5].bluetooth_len as usize, ink_compact::HEAD + 27);

    let writes = carrier_writes(&sends, 512);
    // Stroke a (42 frames, split by the 512-byte limit), the hover, stroke b.
    let read: Vec<(u32, Vec<Vec<u8>>)> = writes
        .iter()
        .map(|w| {
            assert!(w.len() <= 512);
            let BluetoothInkFrames { key, first, frames } =
                decode_bluetooth_ink(w.clone()).unwrap();
            assert_eq!(key, 3);
            (first, frames)
        })
        .collect();
    assert_eq!(
        read.iter()
            .map(|(first, f)| (*first, f.len()))
            .collect::<Vec<_>>(),
        vec![(0, 16), (16, 15), (31, 11), (42, 1), (43, 5)]
    );
    let rebuilt: Vec<Vec<u8>> = read.into_iter().flat_map(|(_, f)| f).collect();
    assert_eq!(
        rebuilt,
        sends.iter().map(message).collect::<Vec<_>>(),
        "every frame as the connection carries it"
    );
    // The second write holds 15 pen frames in 81 + 15 x 27 bytes, where the same frames are 15 x 99 on the connection.
    assert_eq!(writes[1].len(), ink_compact::HEAD + 15 * 27);

    // The Mac takes the writes alone (no frame by the connection) and hands on every frame in order.
    let r = InkIn::new(7);
    r.reset(7, 3, false);
    let mut samples = 0;
    for w in writes {
        for e in r.accept_bluetooth(w, 0) {
            if let InkEvent::SamplesAppended { count, path, .. } = e {
                assert_eq!(path, InkPath::Bluetooth);
                samples += count;
            }
        }
    }
    assert_eq!((samples, r.bluetooth_frames()), (43, 48));
}

#[test]
fn a_bluetooth_frame_that_does_not_follow_on_says_its_time_and_sequence_in_full() {
    let id: MarkId = S1.into();
    let mut frames = vec![];
    // Sent 300 ms later, sent earlier, a sequence that jumps, an index that jumps, other channels, 300 samples in one frame.
    for (seq, sent, first, n, extra) in [
        (1u32, 1_000u64, 0u32, 2u32, false),
        (2, 1_300, 2, 2, false),
        (3, 1_200, 4, 2, false),
        (9, 1_201, 6, 2, false),
        (10, 1_202, 20, 2, false),
        (11, 1_203, 22, 1, true),
        (12, 1_204, 23, 300, true),
    ] {
        let mut f = frame(
            Some(id.clone()),
            seq,
            PreviewBody::Samples {
                first_index: first,
                channels: chans(first, n, extra),
            },
        );
        f.sent_ms = sent;
        frames.push(encode_preview_frame(f).unwrap());
    }
    let payload = encode_bluetooth_ink(77, 5, frames.clone()).unwrap();
    assert_eq!(
        decode_bluetooth_ink(payload),
        Some(BluetoothInkFrames {
            key: 77,
            first: 5,
            frames: frames.clone()
        })
    );
    // Frames of another stroke, no frame, too many frames, bytes that are not a preview frame: no payload.
    let other = encode_preview_frame(samples_frame(&stroke(3), 1, 0, 1)).unwrap();
    assert_eq!(
        encode_bluetooth_ink(77, 5, vec![frames[0].clone(), other]),
        None
    );
    assert_eq!(encode_bluetooth_ink(77, 5, vec![]), None);
    assert_eq!(
        encode_bluetooth_ink(77, 5, vec![frames[0].clone(); 65]),
        None
    );
    assert_eq!(encode_bluetooth_ink(77, 5, vec![vec![0x43; 80]]), None);
    assert!(encode_bluetooth_ink(77, 5, vec![frames[0].clone(); 64]).is_some());
}

#[test]
fn a_bluetooth_payload_that_does_not_read_changes_nothing_and_never_panics() {
    let id: MarkId = S1.into();
    let frames: Vec<Vec<u8>> = (1..=4)
        .map(|seq| encode_preview_frame(pen_frame(&id, seq)).unwrap())
        .collect();
    let good = encode_bluetooth_ink(9, 0, frames.clone()).unwrap();
    let r = InkIn::new(7);
    r.reset(7, 9, false);
    // Cut anywhere: either it reads as fewer whole frames or it does not read; never a frame that was not sent.
    for cut in 0..good.len() {
        if let Some(BluetoothInkFrames { frames: got, .. }) =
            decode_bluetooth_ink(good[..cut].to_vec())
        {
            assert!(
                got.len() < 4 && got[..] == frames[..got.len()],
                "cut at {cut}"
            );
        }
    }
    // Every single byte spoiled, in a payload with this connection's key: handed to the receiver, nothing panics.
    for at in 8..good.len() {
        for bit in [0x01u8, 0x10, 0x80] {
            let mut bad = good.clone();
            bad[at] ^= bit;
            let _ = r.accept_bluetooth(bad, 0);
        }
    }
    // Unknown flag bits, a run that is not samples, a run of no samples, more than 64 frames: not read.
    let item = ink_compact::HEAD;
    for flags in [good[item] | 0x20, good[item] | 0x80, (good[item] & !7) | 3] {
        let mut bad = good.clone();
        bad[item] = flags;
        assert_eq!(decode_bluetooth_ink(bad), None, "flags {flags:#x}");
    }
    let mut none = good.clone();
    none[item + 2] = 0;
    assert_eq!(decode_bluetooth_ink(none), None);
    let mut many = good[..item].to_vec();
    for _ in 0..65 {
        many.extend_from_slice(&[4, 1, 0, 0]); // a Cancel 1 ms after the one before, no body
    }
    assert_eq!(decode_bluetooth_ink(many.clone()), None);
    assert_eq!(
        decode_bluetooth_ink(many[..item + 64 * 4].to_vec()).map(|p| p.frames.len()),
        Some(64)
    );
    assert_eq!(
        decode_bluetooth_ink(good[..item].to_vec()),
        None,
        "a head with no frame"
    );
    // The good payload still reads after all that.
    let fresh = InkIn::new(7);
    fresh.reset(7, 9, false);
    let events = fresh.accept_bluetooth(good, 0);
    assert!(
        !events
            .iter()
            .any(|e| matches!(e, InkEvent::SamplesAppended { .. } | InkEvent::Malformed)),
        "samples of a stroke that never began are the receiver's to refuse: {events:?}"
    );
    assert_eq!(fresh.bluetooth_frames(), 4);
}

#[test]
fn the_apps_are_told_the_layout_they_pack_by() {
    let l = crate::bluetooth_ink_layout();
    assert_eq!((l.header, l.shared, l.head), (12, 52, 81));
    assert_eq!(l.characteristic, "53796e63-0001-4b8a-9c1e-6c6976652d69");
}
