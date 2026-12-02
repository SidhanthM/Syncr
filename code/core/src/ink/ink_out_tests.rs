//! The phone's `InkOut` and `InkStroke`: the frames they queue, the samples they keep for the commit, and the datagrams
//! and Bluetooth payloads they put beside each frame, against today's frame codec and the shared datagram vectors.
//! Bluetooth payloads are read with the exported `decode_bluetooth_ink`. Datagrams have no exported codec:
//! `write_datagram` makes the expected bytes, and only the datagram layout vectors call the parser. `InkStroke::held` is
//! the one way to see what a collector keeps in memory.
use crate::{
    ink::ink_compact,
    ink::ink_out::write_datagram,
    ink::preview::{MAX_FRAME_BYTES, MAX_QUEUED_PREVIEW_BYTES},
    test_support::{hex, ink::*, unhex},
    *,
};

fn drain(q: &InkOut) -> Vec<PreviewFrame> {
    let mut out = vec![];
    while let Some(s) = q.pop() {
        let m = message(&s);
        assert!(m.len() <= MAX_FRAME_BYTES);
        out.push(decode_preview_frame(m).unwrap());
    }
    out
}

#[test]
fn a_packed_batch_is_the_frame_encode_preview_frame_makes() {
    let id: MarkId = S1.into();
    let frames = vec![
        begin(&id, 0),
        samples_frame(&id, 1, 0, 3),
        frame(
            Some(id.clone()),
            2,
            PreviewBody::Samples {
                first_index: 3,
                channels: chans(3, 64, true),
            },
        ),
        end(&id, 3, 67),
        frame(Some(id.clone()), 4, PreviewBody::Cancel),
        hover(5, 10.5),
    ];
    for f in &frames {
        let q = InkOut::new();
        assert!(offer(&q, f), "{f:?}");
        let sent = q.pop().unwrap();
        assert_eq!(sent.datagram_len, 0, "no second path");
        assert_eq!(
            message(&sent),
            encode_preview_frame(f.clone()).unwrap(),
            "{f:?}"
        );
        let kind = match f.body {
            PreviewBody::Begin { .. } => 1,
            PreviewBody::Samples { .. } => 2,
            PreviewBody::End { .. } => 3,
            PreviewBody::Cancel => 4,
            PreviewBody::Hover { .. } => 5,
        };
        assert_eq!(sent.body, kind);
        assert!(q.pop().is_none());
    }
}

#[test]
fn refused_frames_queue_nothing() {
    let q = InkOut::new();
    assert!(!q.hover(7, NOTE.into(), SHEET.into(), 1, f32::NAN, 0.0, 0));
    assert!(
        !q.hover(7, "note-1".into(), SHEET.into(), 1, 1.0, 0.0, 0),
        "an ID that is not one"
    );
    let bad = InkStroke::new(
        "note-1".into(),
        SHEET.into(),
        S1.into(),
        blue_brush(),
        CoordinateSpace::Canvas,
        0,
        7,
        false,
        false,
    );
    assert!(!q.begin(bad.clone(), 0, 0));
    let mut c = chans(0, 4, false);
    c.pressure[2] = 1.5;
    assert!(
        !q.samples(
            live_stroke(&MarkId::from(S1), false),
            pack(0, &c),
            1,
            0,
            true,
            false
        ),
        "pressure out of range"
    );
    assert!(
        !q.samples(
            live_stroke(&MarkId::from(S1), false),
            pack(0, &chans(0, 2, true)),
            1,
            0,
            true,
            false
        ),
        "channels differ from the stroke's"
    );
    assert!(q.pop().is_none());
    assert_eq!(q.queued_preview_bytes(), 0);
}

#[test]
fn queue_is_fifo_and_empty_pops_none() {
    let q = InkOut::new();
    assert!(q.pop().is_none());
    let id: MarkId = S1.into();
    for f in [begin(&id, 0), samples_frame(&id, 1, 0, 2), end(&id, 2, 2)] {
        assert!(offer(&q, &f));
    }
    let seqs: Vec<_> = drain(&q).iter().map(|f| f.sequence).collect();
    assert_eq!(seqs, vec![0, 1, 2]);
    assert_eq!(q.queued_preview_bytes(), 0);
}

#[test]
fn merging_under_pressure_keeps_every_sample_in_order() {
    let q = InkOut::new();
    let a: MarkId = S1.into();
    let b = stroke(2);
    offer(&q, &begin(&a, 0));
    offer(&q, &begin(&b, 0));
    // Two strokes interleaved in many small frames: about 290 KiB before merging.
    let per = 2u32;
    let frames_per_stroke = 1400u32;
    for i in 0..frames_per_stroke {
        assert!(offer(&q, &samples_frame(&a, 1 + i, i * per, per)));
        assert!(offer(&q, &samples_frame(&b, 1 + i, i * per, per)));
    }
    offer(&q, &end(&a, 5000, frames_per_stroke * per));
    offer(&q, &end(&b, 5000, frames_per_stroke * per));
    assert!(q.queued_preview_bytes() as usize <= MAX_QUEUED_PREVIEW_BYTES);
    assert_eq!(q.dropped_preview_frames(), 0, "merging alone was enough");
    let out = drain(&q);
    assert!(out.len() < 2 + 2 * 1400 + 2);
    for id in [&a, &b] {
        let mut next = 0;
        let mut xs: Vec<f32> = vec![];
        for f in out.iter().filter(|f| f.stroke_id.as_ref() == Some(id)) {
            if let PreviewBody::Samples {
                first_index,
                channels,
            } = &f.body
            {
                assert_eq!(*first_index, next);
                next += channels.x.len() as u32;
                xs.extend(&channels.x);
                // A merged frame is exactly what encoding its samples whole makes.
                assert_eq!(
                    encode_preview_frame(f.clone()).unwrap().len(),
                    68 + 7 + channels.x.len() * 16
                );
            }
        }
        assert_eq!(next, frames_per_stroke * per);
        assert_eq!(xs, chans(0, next, false).x);
        let mine: Vec<_> = out
            .iter()
            .filter(|f| f.stroke_id.as_ref() == Some(id))
            .collect();
        assert!(matches!(
            mine.first().unwrap().body,
            PreviewBody::Begin { .. }
        ));
        assert!(matches!(mine.last().unwrap().body, PreviewBody::End { .. }));
        assert!(mine.windows(2).all(|w| w[0].sequence < w[1].sequence));
    }
    // The Mac takes the merged run without a gap.
    let r = InkIn::new(7);
    for f in &out {
        let ev = r.accept_stream(encode_preview_frame(f.clone()).unwrap(), 0);
        assert!(
            !ev.iter()
                .any(|e| matches!(e, InkEvent::Dropped { .. } | InkEvent::Malformed)),
            "{ev:?}"
        );
    }
}

#[test]
fn merged_frames_respect_the_frame_limit_and_channel_sets() {
    let q = InkOut::new();
    let id: MarkId = S1.into();
    for i in 0..2000u32 {
        offer(&q, &samples_frame(&id, 1 + i * 2, i * 3, 3));
    }
    // Frames with tilt and orientation never merge into core-only frames.
    offer(
        &q,
        &frame(
            Some(id.clone()),
            9000,
            PreviewBody::Samples {
                first_index: 6000,
                channels: chans(6000, 3, true),
            },
        ),
    );
    let out = drain(&q);
    let total: usize = out
        .iter()
        .map(|f| match &f.body {
            PreviewBody::Samples { channels, .. } => channels.x.len(),
            _ => 0,
        })
        .sum();
    assert_eq!(total, 6003);
    assert!(
        matches!(&out.last().unwrap().body, PreviewBody::Samples { channels, .. } if channels.tilt.is_some())
    );
}

#[test]
fn hover_keeps_only_the_newest() {
    let q = InkOut::new();
    let id: MarkId = S1.into();
    offer(&q, &hover(1, 1.0));
    offer(&q, &begin(&id, 0));
    offer(&q, &hover(2, 2.0));
    offer(&q, &hover(3, 3.0));
    let out = drain(&q);
    assert_eq!(out.len(), 2);
    assert!(matches!(out[1].body, PreviewBody::Hover { x, .. } if x == 3.0));
}

#[test]
fn overflow_drops_oldest_samples_and_the_mac_sees_the_gap() {
    let q = InkOut::new();
    let id: MarkId = S1.into();
    offer(&q, &begin(&id, 0));
    for i in 0..8u32 {
        assert!(offer(&q, &samples_frame(&id, 1 + i, i * 4000, 4000)));
        assert!(q.queued_preview_bytes() as usize <= MAX_QUEUED_PREVIEW_BYTES);
    }
    offer(&q, &end(&id, 20, 32_000));
    assert!(q.dropped_preview_frames() > 0);
    let out = drain(&q);
    assert!(
        matches!(out[0].body, PreviewBody::Begin { .. }),
        "Begin survives"
    );
    assert!(
        matches!(out.last().unwrap().body, PreviewBody::End { .. }),
        "End survives"
    );
    let r = InkIn::new(7);
    let mut events = vec![];
    for f in &out {
        events.extend(r.accept_stream(encode_preview_frame(f.clone()).unwrap(), 0));
    }
    assert!(
        events.contains(&InkEvent::Dropped {
            stroke_id: id,
            reason: PreviewDropReason::Gap
        }),
        "{events:?}"
    );
}

#[test]
fn overflow_with_only_control_frames_still_stays_bounded() {
    let q = InkOut::new();
    for i in 0..6000u32 {
        offer(&q, &begin(&stroke(i), 0));
        assert!(q.queued_preview_bytes() as usize <= MAX_QUEUED_PREVIEW_BYTES);
    }
    assert!(q.dropped_preview_frames() > 0);
}

#[test]
fn commit_chunks_are_never_dropped_come_framed_and_yield_to_preview() {
    let q = InkOut::new();
    let id: MarkId = S1.into();
    let commit = commit_of(&id, 400_000);
    let chunks = encode_stroke_commit(commit.clone()).unwrap();
    assert!(chunks.len() > 30);
    q.commit(commit).unwrap();
    assert_eq!(
        q.queued_durable_bytes() as usize,
        chunks.iter().map(Vec::len).sum::<usize>()
    );
    let live = stroke(2);
    offer(&q, &begin(&live, 0));
    for i in 0..20u32 {
        offer(&q, &samples_frame(&live, 1 + i, i * 4000, 4000));
    }
    let mut durable = vec![];
    while let Some(s) = q.pop() {
        if s.body == 0 {
            durable.push(message(&s));
        } else {
            assert!(durable.is_empty(), "preview must come before durable");
        }
        assert_eq!(s.datagram_len, 0);
    }
    assert_eq!(durable, chunks);
    assert_eq!(q.queued_durable_bytes(), 0);
    // A reset forgets both.
    q.commit(commit_of(&id, 10)).unwrap();
    offer(&q, &hover(1, 1.0));
    q.reset();
    assert!(q.pop().is_none());
    // A full backlog refuses, retryably, and keeps nothing of the refused stroke.
    let q = InkOut::new();
    let big = commit_of(&id, 600_000);
    let mut queued = 0;
    let err = loop {
        match q.commit(big.clone()) {
            Ok(()) => queued += 1,
            Err(e) => break e,
        }
    };
    assert!(queued > 0);
    assert!(matches!(
        err,
        CoreError::ResourceLimit {
            retryable: true,
            ..
        }
    ));
}

// ------------------------------------------------------------------ phone: the collected stroke

#[test]
fn the_collected_commit_is_encode_samples_of_the_same_samples() {
    let id: MarkId = S1.into();
    for extra in [false, true] {
        let s = live_stroke(&id, extra);
        let q = InkOut::new();
        let all = chans(0, 300, extra);
        let mut at = 0u32;
        // Pen ring batches (some previewed, some not: a stroke on another connection), then a spill in one piece.
        for (k, n) in [64u32, 64, 1, 7, 64, 50].into_iter().enumerate() {
            let part = slice(&all, at, n);
            q.samples(s.clone(), pack(at, &part), k as u32, 0, k % 2 == 0, true);
            at += n;
        }
        assert!(s.collect(pack(at, &slice(&all, at, 300 - at))));
        assert_eq!(s.count(), 300);
        let done = s.finish().unwrap();
        assert_eq!((done.kept, done.total), (300, 300));
        let commit = done.commit.unwrap();
        assert_eq!(commit.samples, encode_samples(all).unwrap());
        assert_eq!(
            (
                commit.note_id.as_str(),
                commit.sheet_id.as_str(),
                commit.stroke_id.as_str()
            ),
            (NOTE, SHEET, id.as_str())
        );
        assert_eq!(commit.space, CoordinateSpace::Canvas);
        assert_eq!(commit.brush, blue_brush());
        // Handed over: a second finish has nothing.
        assert_eq!(s.finish().unwrap().total, 0);
    }
}

#[test]
fn collecting_never_depends_on_the_preview_and_bad_values_are_repaired() {
    let id: MarkId = S1.into();
    let s = live_stroke(&id, true);
    let q = InkOut::new();
    let mut c = chans(0, 6, true);
    c.x[1] = f32::NAN;
    c.pressure[2] = 1.7;
    c.tilt.as_mut().unwrap()[3] = f32::INFINITY;
    c.orientation.as_mut().unwrap()[4] = 9.0;
    c.elapsed_ms[5] = 1; // goes backwards
    assert!(
        !q.samples(s.clone(), pack(0, &c), 1, 0, true, true),
        "the preview refuses it"
    );
    assert!(q.pop().is_none());
    let done = s.finish().unwrap();
    assert_eq!((done.kept, done.total), (4, 6));
    let got = decode_samples(done.commit.unwrap().samples).unwrap();
    assert_eq!(got.x, vec![c.x[0], c.x[2], c.x[4], c.x[5]]);
    assert_eq!(got.pressure[1], 1.0, "clamped");
    assert_eq!(
        got.orientation.as_ref().unwrap()[2],
        std::f32::consts::PI,
        "clamped"
    );
    assert_eq!(
        got.elapsed_ms,
        vec![0, 4, 8, 8],
        "time never goes backwards"
    );

    // Nothing usable: no commit, but the count says why.
    let s = live_stroke(&stroke(3), false);
    let mut c = chans(0, 2, false);
    c.y = vec![f32::NAN, f32::INFINITY];
    assert!(s.collect(pack(0, &c)));
    let done = s.finish().unwrap();
    assert_eq!((done.commit, done.kept, done.total), (None, 0, 2));
}

#[test]
fn a_stroke_with_a_missing_batch_is_never_committed() {
    let s = live_stroke(&MarkId::from(S1), false);
    assert!(s.collect(pack(0, &chans(0, 4, false))));
    assert!(!s.collect(pack(9, &chans(9, 4, false))), "skips 4..9");
    assert!(!s.collect(pack(4, &chans(4, 4, false))), "stays broken");
    assert!(s.finish().is_err());
    let empty = live_stroke(&stroke(4), false);
    assert_eq!(
        empty.finish().unwrap(),
        StrokeFinish {
            commit: None,
            kept: 0,
            total: 0
        }
    );
}

/// Samples that fit in one stored blob: a 12-byte header and 16 bytes a sample, 24 with tilt and orientation.
const FITS_PLAIN: u32 = (16 * 1024 * 1024 - 12) / 16;

const FITS_EXTRA: u32 = (16 * 1024 * 1024 - 12) / 24;

/// Offers `total` samples to `s` in batches of 4,096, the way the pump hands them over; false when a batch was refused.
fn offer_samples(s: &InkStroke, total: u32, extra: bool) -> bool {
    let mut at = 0;
    let mut ok = true;
    while at < total {
        let n = 4096.min(total - at);
        ok &= s.collect(pack(at, &chans(at, n, extra)));
        at += n;
    }
    ok
}

#[test]
fn a_stroke_that_fills_the_store_exactly_is_committed_and_one_sample_more_is_refused_whole() {
    for (extra, fits) in [(false, FITS_PLAIN), (true, FITS_EXTRA)] {
        let s = live_stroke(&stroke(5), extra);
        assert!(offer_samples(&s, fits, extra));
        assert_eq!(s.count(), fits);
        let done = s.finish().unwrap();
        assert_eq!((done.kept, done.total), (fits, fits));
        let blob = done.commit.unwrap().samples;
        assert!(blob.len() <= crate::ink::samples::MAX_SAMPLE_BYTES);
        assert!(
            blob.len() * 2 < crate::ink::samples::MAX_SAMPLE_BYTES,
            "v2 compresses well below the 16 MiB cap (got {} bytes)",
            blob.len()
        );

        let s = live_stroke(&stroke(6), extra);
        assert!(offer_samples(&s, fits + 1, extra));
        assert_eq!(s.count(), fits + 1);
        match s.finish() {
            Err(CoreError::ResourceLimit { detail, retryable }) => {
                assert_eq!(
                    (detail.as_str(), retryable),
                    ("Sample blob exceeds 16 MiB", false)
                );
            }
            other => panic!("expected the size limit, got {other:?}"),
        }
        assert_eq!(s.finish().unwrap().total, 0, "handed over: nothing is left");
    }
}

#[test]
fn a_stroke_over_the_limit_is_refused_even_when_bad_values_would_shrink_it() {
    let s = live_stroke(&stroke(7), false);
    assert!(s.collect(pack(0, &{
        let mut c = chans(0, 3, false);
        c.x = vec![f32::NAN, 1.0, 2.0];
        c
    })));
    assert!(offer_samples_from(&s, 3, FITS_PLAIN + 1, false));
    assert!(matches!(s.finish(), Err(CoreError::ResourceLimit { .. })));
}

/// As `offer_samples`, from sample `from`.
fn offer_samples_from(s: &InkStroke, from: u32, total: u32, extra: bool) -> bool {
    let mut at = from;
    let mut ok = true;
    while at < total {
        let n = 4096.min(total - at);
        ok &= s.collect(pack(at, &chans(at, n, extra)));
        at += n;
    }
    ok
}

#[test]
fn a_missing_batch_after_the_limit_is_still_a_stroke_that_does_not_follow_on() {
    let s = live_stroke(&stroke(8), false);
    assert!(offer_samples(&s, FITS_PLAIN + 1000, false));
    assert_eq!(s.count(), FITS_PLAIN + 1000);
    assert!(!s.collect(pack(FITS_PLAIN + 5000, &chans(FITS_PLAIN + 5000, 8, false))));
    assert!(matches!(s.finish(), Err(CoreError::InvalidInput { .. })));
}

#[test]
fn nothing_is_kept_in_memory_for_a_stroke_the_store_will_refuse() {
    let s = live_stroke(&stroke(9), true);
    assert!(offer_samples(&s, FITS_EXTRA, true));
    assert_eq!(s.held(), FITS_EXTRA as usize);
    assert!(offer_samples_from(
        &s,
        FITS_EXTRA,
        FITS_EXTRA + 100_000,
        true
    ));
    assert_eq!(s.count(), FITS_EXTRA + 100_000, "still counted");
    assert_eq!(
        s.held(),
        0,
        "past the limit what was collected is let go and nothing more is kept"
    );
}

/// `cargo test --release --lib collect_cost -- --ignored --nocapture`: nanoseconds per 64-sample batch in `InkStroke::collect`.
#[test]
#[ignore = "a measurement, not a check"]
fn collect_cost() {
    for extra in [false, true] {
        let batches: Vec<Vec<u8>> = (0..9_000u32)
            .map(|i| pack(i * 64, &chans(i * 64, 64, extra)))
            .collect();
        let mut per_batch = vec![];
        for round in 0..41 {
            let s = live_stroke(&stroke(10), extra);
            let mine: Vec<Vec<u8>> = batches.clone();
            let t = std::time::Instant::now();
            for b in mine {
                s.collect(b);
            }
            let ns = t.elapsed().as_nanos() as f64 / batches.len() as f64;
            if round > 0 {
                per_batch.push(ns);
            }
        }
        per_batch.sort_by(|a, b| a.partial_cmp(b).unwrap());
        println!(
            "collect, {} channels: median {:.0} ns per 64-sample batch (min {:.0}, max {:.0}, 40 rounds of 9,000 batches)",
            if extra { 6 } else { 4 },
            per_batch[per_batch.len() / 2],
            per_batch[0],
            per_batch[per_batch.len() - 1]
        );
    }
}

// ------------------------------------------------------------------ the second path

#[test]
fn datagram_layout_vectors() {
    // The vectors' frames are not all preview frames, and `InkIn` says nothing both for a payload it cannot read and for
    // frames it holds back, so what reads and what does not can only be seen at the parser.
    use crate::ink::ink_in::parse_datagram;
    let v = vectors();
    for d in v["datagrams"].as_array().unwrap() {
        let frames: Vec<Vec<u8>> = d["frames_hex"]
            .as_array()
            .unwrap()
            .iter()
            .map(|f| unhex(f.as_str().unwrap()))
            .collect();
        let refs: Vec<&[u8]> = frames.iter().map(Vec::as_slice).collect();
        let mut out = vec![];
        assert!(write_datagram(
            &mut out,
            key_of(&d["key_hex"]),
            d["first"].as_u64().unwrap() as u32,
            &refs
        ));
        assert_eq!(
            hex(&out),
            d["datagram_hex"].as_str().unwrap(),
            "{}",
            d["name"]
        );
        let (first, parsed) = parse_datagram(&out[8..]).unwrap();
        assert_eq!(u64::from(first), d["first"].as_u64().unwrap());
        assert_eq!(parsed, refs);
    }
    for d in v["datagrams_none"].as_array().unwrap() {
        let frames: Vec<Vec<u8>> = match d.get("frame_lengths") {
            Some(lens) => lens
                .as_array()
                .unwrap()
                .iter()
                .map(|n| vec![0x50; n.as_u64().unwrap() as usize])
                .collect(),
            None => d["frames_hex"]
                .as_array()
                .unwrap()
                .iter()
                .map(|f| unhex(f.as_str().unwrap()))
                .collect(),
        };
        let refs: Vec<&[u8]> = frames.iter().map(Vec::as_slice).collect();
        let mut out = vec![];
        assert!(
            !write_datagram(&mut out, key_of(&d["key_hex"]), 0, &refs),
            "{}",
            d["name"]
        );
        assert!(out.is_empty());
    }
    for d in v["payload_bad"].as_array().unwrap() {
        assert!(
            parse_datagram(&unhex(d["payload_hex"].as_str().unwrap())).is_none(),
            "{}",
            d["name"]
        );
    }
}

/// Frame `i` of a vector case: a Hover frame with sequence `i` and x = `i`.
fn numbered(i: u32) -> PreviewFrame {
    hover(i, i as f32)
}

#[test]
fn phone_numbering_vectors() {
    let v = vectors();
    let key = key_of(&v["key_hex"]);
    for case in v["phone"].as_array().unwrap() {
        let q = InkOut::new();
        let mut queued = 0u32;
        let mut pops = vec![];
        for step in case["steps"].as_array().unwrap() {
            match step.as_str().unwrap() {
                "frame" => {
                    assert!(offer(&q, &numbered(queued)));
                    queued += 1;
                    let s = q.pop().unwrap();
                    assert_eq!(
                        message(&s),
                        encode_preview_frame(numbered(queued - 1)).unwrap()
                    );
                    pops.push(s);
                }
                "welcomed" => q.welcomed(),
                "second_path" => q.second_path(key),
                "reset" => q.reset(),
                other => panic!("unknown step {other}"),
            }
        }
        let expect = case["pops"].as_array().unwrap();
        assert_eq!(pops.len(), expect.len(), "{}", case["name"]);
        for (s, e) in pops.iter().zip(expect) {
            if e.is_null() {
                assert_eq!(s.datagram_len, 0, "{}", case["name"]);
                continue;
            }
            let first = e[0].as_u64().unwrap() as u32;
            let frames: Vec<Vec<u8>> = e[1]
                .as_array()
                .unwrap()
                .iter()
                .map(|i| encode_preview_frame(numbered(i.as_u64().unwrap() as u32)).unwrap())
                .collect();
            let refs: Vec<&[u8]> = frames.iter().map(Vec::as_slice).collect();
            let mut want = vec![];
            assert!(write_datagram(&mut want, key, first, &refs));
            assert_eq!(
                &s.bytes[s.stream_len as usize..],
                want.as_slice(),
                "{}",
                case["name"]
            );
            assert_eq!(s.datagram_len as usize, want.len());
        }
    }
}

#[test]
fn a_frame_too_large_for_a_datagram_goes_by_the_connection_only() {
    let q = InkOut::new();
    q.welcomed();
    q.second_path(9);
    let id: MarkId = S1.into();
    offer(&q, &samples_frame(&id, 1, 0, 2));
    offer(&q, &samples_frame(&id, 2, 2, 100)); // 1,675 bytes: no datagram at all
    offer(&q, &samples_frame(&id, 3, 102, 70)); // fits alone, not with the one before
    let a = q.pop().unwrap();
    assert!(a.datagram_len > 0);
    let b = q.pop().unwrap();
    assert_eq!(b.datagram_len, 0);
    let c = q.pop().unwrap();
    assert_eq!(
        c.number,
        Some(2),
        "numbered from welcome: the third frame is number 2"
    );
    // Its datagram holds that frame alone: the key, its number, its length and the bytes the connection gets.
    let own = message(&c);
    let mut alone = 9u64.to_be_bytes().to_vec();
    alone.extend(2u32.to_be_bytes());
    alone.extend(u16::try_from(own.len()).unwrap().to_be_bytes());
    alone.extend(own);
    let from = c.stream_len as usize;
    assert_eq!(&c.bytes[from..from + c.datagram_len as usize], alone);
}

// ------------------------------------------------------------------ Bluetooth ink v1: the third path, compact frames

/// The frame numbers in a send's Bluetooth payload with key `key`, each frame being the one written to the connection.
fn payload_frames(s: &InkSend, key: u64) -> Vec<u32> {
    let b = bluetooth(s);
    if b.is_empty() {
        return vec![];
    }
    let BluetoothInkFrames {
        key: k,
        first,
        frames,
    } = decode_bluetooth_ink(b.to_vec()).unwrap();
    assert_eq!(k, key);
    assert_eq!(
        frames,
        vec![message(s)],
        "the frame written to the connection, byte for byte"
    );
    vec![first]
}

#[test]
fn each_bluetooth_payload_carries_its_own_frame_once() {
    let q = InkOut::new();
    let id: MarkId = S1.into();
    offer(&q, &begin(&id, 0));
    q.welcomed();
    let before = q.pop().unwrap();
    assert_eq!(before.bluetooth_len, 0, "not on yet");
    q.bluetooth_path(5, 512);
    for k in 0..7u32 {
        offer(&q, &samples_frame(&id, 1 + k, k * 4, 4));
    }
    let sends: Vec<InkSend> = std::iter::from_fn(|| q.pop()).collect();
    let numbers: Vec<Vec<u32>> = sends.iter().map(|s| payload_frames(s, 5)).collect();
    assert_eq!(numbers, (1..=7).map(|n| vec![n]).collect::<Vec<_>>());
    for s in &sends {
        // The head, then flags, one byte of time, the count, and four samples of four channels.
        assert_eq!(
            s.bluetooth_len as usize,
            ink_compact::HEAD + 3 + 4 * 4 * 4,
            "the frame alone, in the compact layout"
        );
        assert_eq!(s.datagram_len, 0, "the second path is off: Bluetooth alone");
    }
    assert_eq!(q.bluetooth_skipped_frames(), 0);
}

#[test]
fn a_small_payload_takes_one_frame_and_a_frame_too_large_is_left_to_the_other_paths() {
    let q = InkOut::new();
    let id: MarkId = S1.into();
    q.welcomed();
    q.second_path(9);
    q.bluetooth_path(9, (ink_compact::HEAD + 3 + 4 * 4 * 4 + 30) as u32); // a 4-sample frame fits, a 20-sample one does not
    offer(&q, &samples_frame(&id, 1, 0, 4));
    offer(&q, &samples_frame(&id, 2, 4, 4));
    offer(&q, &samples_frame(&id, 3, 8, 20)); // too large for that payload, fine for a datagram
    offer(&q, &samples_frame(&id, 4, 28, 4));
    let sends: Vec<InkSend> = std::iter::from_fn(|| q.pop()).collect();
    let numbers: Vec<Vec<u32>> = sends.iter().map(|s| payload_frames(s, 9)).collect();
    assert_eq!(numbers, vec![vec![0], vec![1], vec![], vec![3]]);
    assert!(
        sends.iter().all(|s| s.datagram_len > 0),
        "the datagrams carry on"
    );
    assert_eq!(q.bluetooth_skipped_frames(), 1);
    // The frame after the one left out does not follow on from the last one sent: it says its index and sequence in full.
    assert_eq!(
        sends[3].bluetooth_len as usize,
        ink_compact::HEAD + 1 + 12 + 2 + 7 + 4 * 4 * 4
    );
    // A payload of 0 turns the path off; a reset turns it off too.
    q.bluetooth_path(9, 0);
    offer(&q, &samples_frame(&id, 5, 32, 4));
    assert_eq!(q.pop().unwrap().bluetooth_len, 0);
    q.bluetooth_path(9, 512);
    q.reset();
    q.welcomed();
    offer(&q, &samples_frame(&id, 6, 36, 4));
    assert_eq!(
        q.pop().unwrap().bluetooth_len,
        0,
        "reset turns the third path off"
    );
}
