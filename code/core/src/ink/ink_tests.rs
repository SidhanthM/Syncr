//! Live ink seam (deepen-link I.4): the phone's `InkOut`/`InkStroke` and the Mac's `InkIn`, against today's frame codec and
//! the shared datagram and race vectors. Bluetooth payloads are read and made with the exported
//! `decode_bluetooth_ink`/`encode_bluetooth_ink`. Datagrams have no exported codec: `write_datagram` makes the inputs and
//! expected bytes `InkOut` cannot (any frames, in any grouping), and only the datagram layout vectors call the parser.
//! The Bluetooth layout's sizes are the layout's own constants. `InkStroke::held` is the one way to see what a collector
//! keeps in memory.
use crate::{
    ink::ink_compact,
    ink::ink_fixtures::*,
    ink::ink_out::write_datagram,
    ink::preview::{MAX_FRAME_BYTES, MAX_QUEUED_PREVIEW_BYTES},
    test_support::{hex, unhex},
    *,
};
use std::{path::Path, sync::Arc};

/// A batch in the Samples body's layout, as the phone packs it from a pen ring slot.
fn pack(first: u32, c: &SampleChannels) -> Vec<u8> {
    let n = c.x.len();
    let mut out = Vec::new();
    out.extend_from_slice(&first.to_le_bytes());
    out.extend_from_slice(&(n as u16).to_le_bytes());
    out.push(u8::from(c.tilt.is_some()) | (u8::from(c.orientation.is_some()) << 1));
    for ch in [&c.x, &c.y, &c.pressure] {
        ch.iter()
            .for_each(|v| out.extend_from_slice(&v.to_le_bytes()));
    }
    c.elapsed_ms
        .iter()
        .for_each(|v| out.extend_from_slice(&v.to_le_bytes()));
    for ch in [c.tilt.as_ref(), c.orientation.as_ref()]
        .into_iter()
        .flatten()
    {
        ch.iter()
            .for_each(|v| out.extend_from_slice(&v.to_le_bytes()));
    }
    out
}

fn ink(id: &MarkId, extra: bool) -> Arc<InkStroke> {
    InkStroke::new(
        NOTE.into(),
        SHEET.into(),
        id.clone(),
        brush(),
        CoordinateSpace::Canvas,
        3,
        7,
        extra,
        extra,
    )
}

/// Offers `f` to the queue the way the phone's pump does: Begin, packed Samples, End, Cancel, Hover.
fn offer(q: &InkOut, f: &PreviewFrame) -> bool {
    let sent = f.sent_ms;
    match (&f.body, &f.stroke_id) {
        (PreviewBody::Hover { x, y }, _) => q.hover(
            f.epoch,
            f.note_id.clone(),
            f.sheet_id.clone(),
            f.sequence,
            *x,
            *y,
            sent,
        ),
        (PreviewBody::Begin { .. }, Some(id)) => q.begin(ink(id, false), f.sequence, sent),
        (
            PreviewBody::Samples {
                first_index,
                channels,
            },
            Some(id),
        ) => q.samples(
            ink(id, channels.tilt.is_some()),
            pack(*first_index, channels),
            f.sequence,
            sent,
            true,
            false,
        ),
        (PreviewBody::End { total_samples }, Some(id)) => {
            q.end(ink(id, false), f.sequence, *total_samples, sent)
        }
        (PreviewBody::Cancel, Some(id)) => q.cancel(ink(id, false), f.sequence, sent),
        _ => false,
    }
}

fn stream_part(s: &InkSend) -> &[u8] {
    &s.bytes[..s.stream_len as usize]
}

/// The message after its 4-byte length, checking the length.
fn message(s: &InkSend) -> Vec<u8> {
    let b = stream_part(s);
    assert_eq!(
        u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as usize,
        b.len() - 4
    );
    b[4..].to_vec()
}

fn drain(q: &InkOut) -> Vec<PreviewFrame> {
    let mut out = vec![];
    while let Some(s) = q.pop() {
        let m = message(&s);
        assert!(m.len() <= MAX_FRAME_BYTES);
        out.push(decode_preview_frame(m).unwrap());
    }
    out
}

// ------------------------------------------------------------------ phone: frames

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
        brush(),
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
            ink(&MarkId::from(S1), false),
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
            ink(&MarkId::from(S1), false),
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
    let commit = commit_of(&id, 100_000);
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
        let s = ink(&id, extra);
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
        assert_eq!(commit.brush, brush());
        // Handed over: a second finish has nothing.
        assert_eq!(s.finish().unwrap().total, 0);
    }
}

fn slice(c: &SampleChannels, at: u32, n: u32) -> SampleChannels {
    let r = at as usize..(at + n) as usize;
    SampleChannels {
        x: c.x[r.clone()].to_vec(),
        y: c.y[r.clone()].to_vec(),
        pressure: c.pressure[r.clone()].to_vec(),
        elapsed_ms: c.elapsed_ms[r.clone()].to_vec(),
        tilt: c.tilt.as_ref().map(|t| t[r.clone()].to_vec()),
        orientation: c.orientation.as_ref().map(|o| o[r.clone()].to_vec()),
    }
}

#[test]
fn collecting_never_depends_on_the_preview_and_bad_values_are_repaired() {
    let id: MarkId = S1.into();
    let s = ink(&id, true);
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
    let s = ink(&stroke(3), false);
    let mut c = chans(0, 2, false);
    c.y = vec![f32::NAN, f32::INFINITY];
    assert!(s.collect(pack(0, &c)));
    let done = s.finish().unwrap();
    assert_eq!((done.commit, done.kept, done.total), (None, 0, 2));
}

#[test]
fn a_stroke_with_a_missing_batch_is_never_committed() {
    let s = ink(&MarkId::from(S1), false);
    assert!(s.collect(pack(0, &chans(0, 4, false))));
    assert!(!s.collect(pack(9, &chans(9, 4, false))), "skips 4..9");
    assert!(!s.collect(pack(4, &chans(4, 4, false))), "stays broken");
    assert!(s.finish().is_err());
    let empty = ink(&stroke(4), false);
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
        let s = ink(&stroke(5), extra);
        assert!(offer_samples(&s, fits, extra));
        assert_eq!(s.count(), fits);
        let done = s.finish().unwrap();
        assert_eq!((done.kept, done.total), (fits, fits));
        let blob = done.commit.unwrap().samples;
        assert!(blob.len() <= crate::ink::samples::MAX_SAMPLE_BYTES);
        assert!(
            blob.len() + 24 > crate::ink::samples::MAX_SAMPLE_BYTES,
            "full to the byte"
        );

        let s = ink(&stroke(6), extra);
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
    let s = ink(&stroke(7), false);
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
    let s = ink(&stroke(8), false);
    assert!(offer_samples(&s, FITS_PLAIN + 1000, false));
    assert_eq!(s.count(), FITS_PLAIN + 1000);
    assert!(!s.collect(pack(FITS_PLAIN + 5000, &chans(FITS_PLAIN + 5000, 8, false))));
    assert!(matches!(s.finish(), Err(CoreError::InvalidInput { .. })));
}

#[test]
fn nothing_is_kept_in_memory_for_a_stroke_the_store_will_refuse() {
    let s = ink(&stroke(9), true);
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
            let s = ink(&stroke(10), extra);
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

fn vectors() -> serde_json::Value {
    let path =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../shared/link-v1/datagram-vectors.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn key_of(v: &serde_json::Value) -> u64 {
    u64::from_str_radix(v.as_str().unwrap(), 16).unwrap()
}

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

/// hitch-hunt H.2: the phone's frame numbers reach the Mac's samples events, with the path that brought each frame first, so
/// the two sides' records join by number.
#[test]
fn a_samples_event_names_its_frame_number_and_the_path_that_brought_it() {
    let q = InkOut::new();
    let id: MarkId = S1.into();
    offer(&q, &begin(&id, 0));
    assert_eq!(q.pop().unwrap().number, None, "not welcomed: no number");
    q.welcomed();
    q.second_path(9);
    offer(&q, &begin(&id, 1));
    for k in 0..5u32 {
        offer(&q, &samples_frame(&id, 2 + k, k * 4, 4));
    }
    let sends: Vec<InkSend> = std::iter::from_fn(|| q.pop()).collect();
    assert_eq!(
        sends.iter().map(|s| s.number).collect::<Vec<_>>(),
        (0..6).map(Some).collect::<Vec<_>>()
    );
    let stream = |s: &InkSend| message(s);
    let datagram = |s: &InkSend| s.bytes[s.stream_len as usize..].to_vec();
    let r = InkIn::new(7);
    r.reset(7, 9);
    let mut got = vec![];
    let mut take = |ev: Vec<InkEvent>| {
        for e in ev {
            if let InkEvent::SamplesAppended {
                frame,
                path,
                first_index,
                ..
            } = e
            {
                got.push((frame, path, first_index));
            }
        }
    };
    take(r.accept_stream(stream(&sends[0]), 0)); // Begin, frame 0
    take(r.accept_datagram(datagram(&sends[1]), 0)); // frame 1 by datagram first
    take(r.accept_stream(stream(&sends[1]), 0)); // its stream copy changes nothing
    take(r.accept_stream(stream(&sends[2]), 0)); // frame 2 by the connection
    take(r.accept_datagram(datagram(&sends[4]), 0)); // frame 4's datagram (with frame 3): 3 then 4, both by datagram
    take(r.accept_stream(stream(&sends[3]), 0));
    take(r.accept_stream(stream(&sends[4]), 0));
    take(r.accept_stream(stream(&sends[5]), 0)); // frame 5 by the connection
    assert_eq!(
        got,
        vec![
            (Some(1), InkPath::Datagram, 0),
            (Some(2), InkPath::Stream, 4),
            (Some(3), InkPath::Datagram, 8),
            (Some(4), InkPath::Datagram, 12),
            (Some(5), InkPath::Stream, 16)
        ]
    );
    // Before it is drawn the samples are kept as they came; the hitch recorder reads them back.
    let kept = r.wet_samples(id.clone()).unwrap();
    assert_eq!(kept.x.len(), 20);
    assert_eq!(kept.elapsed_ms, chans(0, 20, false).elapsed_ms);
    assert!(r.wet_samples(stroke(99)).is_none());
}

#[test]
fn a_frame_of_another_connection_has_no_number() {
    let r = InkIn::new(7);
    r.reset(8, 0);
    let id: MarkId = S1.into();
    // Epoch 7 frames reach an epoch 8 receiver: the receiver's own rules decide; nothing is numbered.
    for ev in [
        r.accept_stream(encode_preview_frame(begin(&id, 0)).unwrap(), 0),
        r.accept_stream(
            encode_preview_frame(samples_frame(&id, 1, 0, 4)).unwrap(),
            0,
        ),
    ] {
        for e in ev {
            if let InkEvent::SamplesAppended { frame, .. } = e {
                assert_eq!(frame, None);
            }
        }
    }
}

/// Frame `n` of a race case: a Hover frame of `epoch` with sequence n + 1 and x = n.
fn raced(n: u32, epoch: u32) -> Vec<u8> {
    let mut f = hover(n + 1, n as f32);
    f.epoch = epoch;
    encode_preview_frame(f).unwrap()
}

#[test]
fn race_vectors() {
    let v = vectors();
    let key = key_of(&v["key_hex"]);
    for case in v["race"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let r = InkIn::new(7);
        r.reset(7, key);
        let mut events = vec![];
        for step in case["steps"].as_array().unwrap() {
            if let Some(n) = step.get("stream") {
                events.extend(r.accept_stream(raced(n.as_u64().unwrap() as u32, 7), 5));
            } else if let Some(n) = step.get("stream_other_epoch") {
                events.extend(r.accept_stream(raced(n.as_u64().unwrap() as u32, 6), 5));
            } else {
                let bluetooth = step.get("bluetooth").is_some();
                let d = if bluetooth {
                    &step["bluetooth"]
                } else {
                    &step["datagram"]
                };
                let frames: Vec<Vec<u8>> = d[1]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|n| raced(n.as_u64().unwrap() as u32, 7))
                    .collect();
                let refs: Vec<&[u8]> = frames.iter().map(Vec::as_slice).collect();
                let k = step.get("key_hex").map_or(key, key_of);
                let first = d[0].as_u64().unwrap() as u32;
                if bluetooth {
                    let payload = encode_bluetooth_ink(k, first, frames.clone()).expect(name);
                    events.extend(r.accept_bluetooth(payload, 5));
                } else {
                    let mut datagram = vec![];
                    assert!(write_datagram(&mut datagram, k, first, &refs), "{name}");
                    events.extend(r.accept_datagram(datagram, 5));
                }
            }
        }
        let delivered: Vec<u64> = events
            .iter()
            .map(|e| match e {
                InkEvent::HoverMoved { x, .. } => *x as u64,
                other => panic!("{name}: unexpected {other:?}"),
            })
            .collect();
        let want: Vec<u64> = case["delivered"]
            .as_array()
            .unwrap()
            .iter()
            .map(|n| n.as_u64().unwrap())
            .collect();
        assert_eq!(delivered, want, "{name}");
        assert_eq!(
            r.datagram_frames(),
            case["from_datagrams"].as_u64().unwrap(),
            "{name}"
        );
        assert_eq!(
            r.bluetooth_frames(),
            case.get("from_bluetooth")
                .map_or(0, |n| n.as_u64().unwrap()),
            "{name}"
        );
    }
}

// ------------------------------------------------------------------ Bluetooth ink v1: the third path, compact frames

/// The Bluetooth payload a send carries, after the stream bytes and the datagram.
fn bluetooth(s: &InkSend) -> &[u8] {
    let b = &s.bytes[(s.stream_len + s.datagram_len) as usize..];
    assert_eq!(b.len(), s.bluetooth_len as usize);
    b
}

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

/// The writes the phone's carrier makes of these sends: the first payload whole, then the part after the head of each payload
/// that follows on (the next number, the same epoch and IDs), within `limit` bytes.
fn carrier_writes(sends: &[InkSend], limit: usize) -> Vec<Vec<u8>> {
    let number = |b: &[u8]| u32::from_be_bytes(b[8..12].try_into().unwrap());
    let same = |b: &[u8]| b[ink_compact::KEYED..ink_compact::KEYED + ink_compact::SAME].to_vec();
    let mut writes: Vec<Vec<u8>> = vec![];
    let mut last: Option<(u32, Vec<u8>)> = None;
    for s in sends {
        let b = bluetooth(s);
        if b.is_empty() {
            continue;
        }
        let follows = matches!(&last, Some((n, sm)) if number(b) == n + 1 && *sm == same(b));
        match writes.last_mut() {
            Some(w) if follows && w.len() + b.len() - ink_compact::HEAD <= limit => {
                w.extend_from_slice(&b[ink_compact::HEAD..])
            }
            _ => writes.push(b.to_vec()),
        }
        last = Some((number(b), same(b)));
    }
    writes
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

#[test]
fn the_race_names_the_bluetooth_path_and_drops_a_wrong_key() {
    let q = InkOut::new();
    let id: MarkId = S1.into();
    q.welcomed();
    q.second_path(9);
    q.bluetooth_path(9, 512);
    offer(&q, &begin(&id, 0));
    for k in 0..4u32 {
        offer(&q, &samples_frame(&id, 1 + k, k * 4, 4));
    }
    let sends: Vec<InkSend> = std::iter::from_fn(|| q.pop()).collect();
    let r = InkIn::new(7);
    r.reset(7, 9);
    let mut got = vec![];
    let mut take = |ev: Vec<InkEvent>| {
        for e in ev {
            if let InkEvent::SamplesAppended { frame, path, .. } = e {
                got.push((frame.unwrap(), path));
            }
        }
    };
    let datagram = |s: &InkSend| {
        s.bytes[s.stream_len as usize..(s.stream_len + s.datagram_len) as usize].to_vec()
    };
    let mut wrong = bluetooth(&sends[2]).to_vec();
    wrong[7] ^= 1;
    take(r.accept_bluetooth(wrong, 0)); // another key: nothing
    take(r.accept_stream(message(&sends[0]), 0)); // Begin by the connection
    let packed = carrier_writes(&sends[1..3], 512); // frames 1 and 2 packed as the carrier packs them
    assert_eq!(packed.len(), 1);
    take(r.accept_bluetooth(bluetooth(&sends[0]).to_vec(), 0)); // frame 0 (Begin): the connection brought it already
    take(r.accept_bluetooth(packed[0].clone(), 0)); // 1 and 2 by Bluetooth
    take(r.accept_datagram(datagram(&sends[2]), 0)); // already there
    take(r.accept_datagram(datagram(&sends[3]), 0)); // frame 3 by datagram
    for s in &sends[1..] {
        take(r.accept_stream(message(s), 0)); // the connection's copies: only frame 4 is new
    }
    assert_eq!(
        got,
        vec![
            (1, InkPath::Bluetooth),
            (2, InkPath::Bluetooth),
            (3, InkPath::Datagram),
            (4, InkPath::Stream)
        ]
    );
    assert_eq!((r.bluetooth_frames(), r.datagram_frames()), (2, 1));
    r.reset(8, 10);
    assert_eq!(r.bluetooth_frames(), 0);
}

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
        vec![(0, 15), (15, 15), (30, 12), (42, 1), (43, 5)]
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
    r.reset(7, 3);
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
    r.reset(7, 9);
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
    fresh.reset(7, 9);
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
fn a_reset_starts_the_numbering_again_and_drops_previews() {
    let r = InkIn::new(7);
    r.reset(7, 1);
    let id: MarkId = S1.into();
    assert_eq!(
        r.accept_stream(encode_preview_frame(begin(&id, 0)).unwrap(), 0)
            .len(),
        1
    );
    let mut d = vec![];
    write_datagram(&mut d, 1, 1, &[&raced(1, 7)]);
    assert_eq!(r.accept_datagram(d.clone(), 0).len(), 1);
    let ev = r.reset(8, 2);
    assert_eq!(
        ev,
        vec![InkEvent::Dropped {
            stroke_id: id,
            reason: PreviewDropReason::Reset
        }]
    );
    assert_eq!((r.epoch(), r.datagram_frames()), (8, 0));
    assert!(
        r.accept_datagram(d, 0).is_empty(),
        "the old key is not taken"
    );
    let mut d = vec![];
    write_datagram(&mut d, 2, 0, &[&raced(0, 8)]);
    assert_eq!(
        r.accept_datagram(d, 0).len(),
        1,
        "the new connection's frame 0"
    );
}

// ------------------------------------------------------------------ the Mac: commits and bad input

#[test]
fn commits_come_whole_and_a_refused_chunk_names_its_stroke() {
    let r = InkIn::new(7);
    let a: MarkId = S1.into();
    let b = stroke(9);
    let first = encode_stroke_commit(commit_of(&a, 30_000)).unwrap();
    let other = encode_stroke_commit(commit_of(&b, 10)).unwrap();
    assert!(first.len() > 1);
    assert!(r.accept_stream(first[0].clone(), 0).is_empty());
    assert_eq!(
        r.accept_stream(other[0].clone(), 0),
        vec![InkEvent::CommitRefused {
            stroke_id: b.clone()
        }]
    );
    let mut done = vec![];
    for c in &first[1..] {
        done.extend(r.accept_stream(c.clone(), 0));
    }
    assert_eq!(
        done,
        vec![InkEvent::CommitReady {
            commit: commit_of(&a, 30_000)
        }]
    );
    assert_eq!(
        r.accept_stream(other[0].clone(), 0),
        vec![InkEvent::CommitReady {
            commit: commit_of(&b, 10)
        }]
    );
    // A commit drops the live preview and blocks its late frames.
    r.accept_stream(encode_preview_frame(begin(&stroke(5), 0)).unwrap(), 0);
    assert_eq!(
        r.commit(stroke(5)),
        vec![InkEvent::Dropped {
            stroke_id: stroke(5),
            reason: PreviewDropReason::Committed
        }]
    );
    assert!(
        r.accept_stream(
            encode_preview_frame(samples_frame(&stroke(5), 1, 0, 2)).unwrap(),
            0
        )
        .is_empty()
    );
    assert!(r.commit("not an id".into()).is_empty());
}

#[test]
fn hostile_input_is_malformed_and_never_panics() {
    let r = InkIn::new(7);
    r.reset(7, 3);
    for bad in [
        vec![],
        vec![0x50],
        vec![0x43],
        vec![0xff, 1, 2],
        vec![0x50; 200_000],
        vec![0u8; 68],
    ] {
        let ev = r.accept_stream(bad, 0);
        assert!(
            !ev.is_empty() && ev.iter().all(|e| *e == InkEvent::Malformed),
            "{ev:?}"
        );
    }
    let mut seed = 0x2545_f491_4f6c_dd1du64;
    let mut next = || {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        seed
    };
    let good = encode_preview_frame(samples_frame(&MarkId::from(S1), 1, 0, 8)).unwrap();
    for _ in 0..2000 {
        let mut f = good.clone();
        for _ in 0..(next() % 4 + 1) {
            let i = (next() as usize) % f.len();
            f[i] = next() as u8;
        }
        r.accept_stream(f.clone(), 0);
        let mut d = 3u64.to_be_bytes().to_vec();
        d.extend((0..(next() % 64)).map(|_| next() as u8));
        r.accept_datagram(d, 0);
    }
    r.tick(1_000_000);
}

// ------------------------------------------------------------------ the Mac: wet ink (I.3)

/// The Mac's wet builder as it was before I.3 (Swift `WetBuilder`), over the public calls it made: each window encoded with
/// `encode_samples` and tessellated with `tessellate_stroke`. The core's pieces must be these bytes.
struct OldBuilder {
    style: StrokeStyle,
    overlap: f32,
    view: Option<WetView>,
    x: Vec<f32>,
    y: Vec<f32>,
    pressure: Vec<f32>,
    elapsed: Vec<u32>,
    anchor: usize,
    frozen: Vec<StrokeMesh>,
    tail: Option<StrokeMesh>,
}

impl OldBuilder {
    fn new(brush: &Brush, view: Option<WetView>) -> Self {
        let style = default_stroke_style(brush.clone());
        let overlap =
            style.size * (style.taper_start_sizes + style.taper_end_sizes) * 1.5 + style.size * 2.0;
        OldBuilder {
            style,
            overlap,
            view,
            x: vec![],
            y: vec![],
            pressure: vec![],
            elapsed: vec![],
            anchor: 0,
            frozen: vec![],
            tail: None,
        }
    }
    fn append(&mut self, c: &SampleChannels) {
        for i in 0..c.x.len() {
            let (x, y) = match self.view {
                // Swift: `(unbounded ? left + x / zoom : max(0, left + x / zoom), top + y / zoom)`.
                Some(v) => {
                    let cx = v.left + c.x[i] / v.zoom;
                    // Swift's `max(0, v)` is `v >= 0 ? v : 0`.
                    let bounded = if cx >= 0.0 { cx } else { 0.0 };
                    (
                        if v.unbounded { cx } else { bounded },
                        v.top + c.y[i] / v.zoom,
                    )
                }
                None => (c.x[i], c.y[i]),
            };
            self.x.push(x);
            self.y.push(y);
            self.pressure.push(c.pressure[i]);
            self.elapsed.push(c.elapsed_ms[i]);
        }
    }
    fn piece(&self, from: usize, to: usize) -> StrokeMesh {
        let blob = encode_samples(SampleChannels {
            x: self.x[from..to].to_vec(),
            y: self.y[from..to].to_vec(),
            pressure: self.pressure[from..to].to_vec(),
            elapsed_ms: self.elapsed[from..to].to_vec(),
            tilt: None,
            orientation: None,
        })
        .unwrap();
        tessellate_stroke(
            blob,
            self.style.clone(),
            Affine {
                a: 1.0,
                b: 0.0,
                c: 0.0,
                d: 1.0,
                tx: 0.0,
                ty: 0.0,
            },
        )
        .unwrap()
    }
    fn rebuild(&mut self) {
        while self.x.len() - self.anchor > 64 {
            let end = self.anchor + 64;
            self.frozen.push(self.piece(self.anchor, end));
            let (mut i, mut distance, mut steps) = (end - 1, 0f32, 0);
            while i > 0 && steps < 32 && distance < self.overlap {
                distance += (self.x[i] - self.x[i - 1]).hypot(self.y[i] - self.y[i - 1]);
                i -= 1;
                steps += 1;
            }
            self.anchor = i;
        }
        self.tail = Some(self.piece(self.anchor, self.x.len()));
    }
}

/// A handwriting-like run: loops, pressure rising and falling, 4 ms apart.
fn written(n: u32, origin: (f32, f32)) -> SampleChannels {
    let t = |i: u32| i as f32 / n.max(2) as f32;
    SampleChannels {
        x: (0..n)
            .map(|i| origin.0 + 2200.0 * t(i) + 260.0 * (t(i) * 25.0).sin())
            .collect(),
        y: (0..n)
            .map(|i| origin.1 + 500.0 * (t(i) * 9.4).sin() + 140.0 * (t(i) * 44.0).sin())
            .collect(),
        pressure: (0..n)
            .map(|i| (0.12 + 0.8 * (t(i) * std::f32::consts::PI).sin()).clamp(0.0, 1.0))
            .collect(),
        elapsed_ms: (0..n).map(|i| i * 4).collect(),
        tilt: None,
        orientation: None,
    }
}

fn wet_frame(id: &MarkId, seq: u32, body: PreviewBody) -> Vec<u8> {
    encode_preview_frame(frame(Some(id.clone()), seq, body)).unwrap()
}

/// Feeds `c` through the Mac's object in batches, one drain per batch, and through the old builder, and compares every drain.
fn compare_with_old(
    brush: Brush,
    space: CoordinateSpace,
    view: Option<WetView>,
    c: &SampleChannels,
    batches: &[u32],
) {
    let id: MarkId = S1.into();
    let r = InkIn::new(7);
    let started = r.accept_stream(
        wet_frame(
            &id,
            0,
            PreviewBody::Begin {
                brush: brush.clone(),
                viewport_revision: 1,
                space,
            },
        ),
        0,
    );
    assert!(matches!(
        started.as_slice(),
        [InkEvent::StrokeStarted { .. }]
    ));
    r.wet_begin(id.clone(), view);
    assert!(r.wet_take().is_empty(), "nothing to draw before samples");
    let mut old = OldBuilder::new(&brush, view);
    let mut frozen: Vec<StrokeMesh> = vec![];
    let (mut at, mut k, mut seq) = (0u32, 0usize, 1u32);
    while at < c.x.len() as u32 {
        let n = batches[k % batches.len()].min(c.x.len() as u32 - at);
        let part = slice(c, at, n);
        let ev = r.accept_stream(
            wet_frame(
                &id,
                seq,
                PreviewBody::Samples {
                    first_index: at,
                    channels: part.clone(),
                },
            ),
            0,
        );
        assert_eq!(
            ev,
            vec![InkEvent::SamplesAppended {
                stroke_id: id.clone(),
                first_index: at,
                count: n,
                sent_ms: 1000 + u64::from(seq),
                frame: Some(seq),
                path: InkPath::Stream,
            }]
        );
        old.append(&part);
        old.rebuild();
        let updates = r.wet_take();
        assert_eq!(updates.len(), 1);
        let u = &updates[0];
        assert_eq!(
            (u.stroke_id.as_str(), u.error.as_ref()),
            (id.as_str(), None)
        );
        frozen.extend(u.frozen.iter().cloned());
        assert_eq!(frozen, old.frozen, "frozen pieces after {} samples", at + n);
        assert_eq!(u.tail, old.tail, "tail after {} samples", at + n);
        assert!(r.wet_take().is_empty(), "nothing new: nothing to take");
        at += n;
        k += 1;
        seq += 1;
    }
    assert!(
        old.frozen.len() >= 3,
        "the stroke froze several pieces ({})",
        old.frozen.len()
    );
}

#[test]
fn wet_pieces_are_the_bytes_the_old_builder_made() {
    let pen = Brush {
        look: Some(PenLook::Ballpoint),
        ..brush()
    };
    compare_with_old(
        pen,
        CoordinateSpace::Canvas,
        None,
        &written(432, (700.0, 1100.0)),
        &[4, 1, 9, 4, 64, 3],
    );
    let marker = Brush::plain(
        BrushFamily::Highlighter,
        BrushSize::Large,
        InkColour::Orange,
    );
    compare_with_old(
        marker,
        CoordinateSpace::Canvas,
        None,
        &written(300, (100.0, 300.0)),
        &[4],
    );
}

#[test]
fn view_relative_wet_pieces_are_placed_like_the_old_builder() {
    let c = written(260, (10.0, 1100.0));
    for view in [
        WetView {
            left: -300.0,
            top: 40.5,
            zoom: 2.0,
            unbounded: false,
        },
        WetView {
            left: -300.0,
            top: 40.5,
            zoom: 0.75,
            unbounded: true,
        },
    ] {
        compare_with_old(
            brush(),
            CoordinateSpace::ViewRelative,
            Some(view),
            &c,
            &[4, 7],
        );
    }
}

#[test]
fn samples_that_came_before_the_mac_decided_are_drawn_with_the_stroke() {
    let id: MarkId = S1.into();
    let view = WetView {
        left: 100.0,
        top: 0.0,
        zoom: 1.5,
        unbounded: false,
    };
    let c = written(90, (0.0, 0.0));
    // Datagrams bring the Begin and two batches: the Mac answers the Begin only after the call returns.
    let r = InkIn::new(7);
    r.reset(7, 5);
    let frames = [
        wet_frame(
            &id,
            0,
            PreviewBody::Begin {
                brush: brush(),
                viewport_revision: 1,
                space: CoordinateSpace::ViewRelative,
            },
        ),
        wet_frame(
            &id,
            1,
            PreviewBody::Samples {
                first_index: 0,
                channels: slice(&c, 0, 40),
            },
        ),
        wet_frame(
            &id,
            2,
            PreviewBody::Samples {
                first_index: 40,
                channels: slice(&c, 40, 50),
            },
        ),
    ];
    let refs: Vec<&[u8]> = frames.iter().map(Vec::as_slice).collect();
    let mut d = vec![];
    assert!(write_datagram(&mut d, 5, 0, &refs[..1]));
    // Frames 1 and 2 together are larger than one datagram: each goes in its own, both held until frame 0 comes.
    for (n, f) in refs[1..].iter().enumerate() {
        let mut held = vec![];
        assert!(write_datagram(&mut held, 5, 1 + n as u32, &[f]));
        assert!(
            r.accept_datagram(held, 0).is_empty(),
            "held: frame 0 has not come yet"
        );
    }
    let ev = r.accept_datagram(d, 0);
    assert_eq!(ev.len(), 3, "{ev:?}");
    assert!(r.wet_take().is_empty(), "not drawn until the Mac says so");
    r.wet_begin(id.clone(), Some(view));
    let got = r.wet_take();
    let mut old = OldBuilder::new(&brush(), Some(view));
    old.append(&c);
    old.rebuild();
    assert_eq!(got[0].frozen, old.frozen);
    assert_eq!(got[0].tail, old.tail);
}

#[test]
fn a_stroke_the_mac_does_not_draw_or_that_drops_gives_no_pieces() {
    let r = InkIn::new(7);
    let (a, b, c) = (stroke(1), stroke(2), stroke(3));
    for (i, id) in [&a, &b, &c].into_iter().enumerate() {
        r.accept_stream(
            wet_frame(
                id,
                0,
                PreviewBody::Begin {
                    brush: brush(),
                    viewport_revision: 1,
                    space: CoordinateSpace::Canvas,
                },
            ),
            0,
        );
        if i > 0 {
            r.wet_begin(id.clone(), None);
        }
    }
    r.wet_drop(b.clone());
    for id in [&a, &b, &c] {
        r.accept_stream(
            wet_frame(
                id,
                1,
                PreviewBody::Samples {
                    first_index: 0,
                    channels: chans(0, 5, false),
                },
            ),
            0,
        );
    }
    let got: Vec<MarkId> = r.wet_take().into_iter().map(|u| u.stroke_id).collect();
    assert_eq!(got, vec![c.clone()], "only the drawn stroke");
    // A gap drops the preview, and its wet ink with it.
    let ev = r.accept_stream(
        wet_frame(
            &c,
            2,
            PreviewBody::Samples {
                first_index: 9,
                channels: chans(9, 2, false),
            },
        ),
        0,
    );
    assert_eq!(
        ev,
        vec![InkEvent::Dropped {
            stroke_id: c.clone(),
            reason: PreviewDropReason::Gap
        }]
    );
    assert!(r.wet_take().is_empty());
    // A committed stroke stops too, and a cleared view stops everything.
    let d = stroke(4);
    r.accept_stream(
        wet_frame(
            &d,
            0,
            PreviewBody::Begin {
                brush: brush(),
                viewport_revision: 1,
                space: CoordinateSpace::Canvas,
            },
        ),
        0,
    );
    r.wet_begin(d.clone(), None);
    r.commit(d.clone());
    r.accept_stream(
        wet_frame(
            &d,
            1,
            PreviewBody::Samples {
                first_index: 0,
                channels: chans(0, 5, false),
            },
        ),
        0,
    );
    assert!(r.wet_take().is_empty());
    let e = stroke(5);
    r.accept_stream(
        wet_frame(
            &e,
            0,
            PreviewBody::Begin {
                brush: brush(),
                viewport_revision: 1,
                space: CoordinateSpace::Canvas,
            },
        ),
        0,
    );
    r.wet_begin(e.clone(), None);
    r.wet_clear();
    r.accept_stream(
        wet_frame(
            &e,
            1,
            PreviewBody::Samples {
                first_index: 0,
                channels: chans(0, 5, false),
            },
        ),
        0,
    );
    assert!(r.wet_take().is_empty());
}

// ------------------------------------------------------------------ Bluetooth ink v1 K: the live preview skips past a missing frame

const K_KEY: u64 = 5;

fn k_begin(id: &MarkId, seq: u32) -> Vec<u8> {
    wet_frame(
        id,
        seq,
        PreviewBody::Begin {
            brush: brush(),
            viewport_revision: 1,
            space: CoordinateSpace::Canvas,
        },
    )
}

fn k_samples(id: &MarkId, seq: u32, c: &SampleChannels, at: u32, n: u32) -> Vec<u8> {
    wet_frame(
        id,
        seq,
        PreviewBody::Samples {
            first_index: at,
            channels: slice(c, at, n),
        },
    )
}

fn k_datagram(r: &InkIn, number: u32, f: &[u8]) -> Vec<InkEvent> {
    let mut d = vec![];
    assert!(write_datagram(&mut d, K_KEY, number, &[f]));
    r.accept_datagram(d, 0)
}

/// (frame, path, first index) of every SamplesAppended, and whether a StrokeEnded came.
fn k_seen(ev: &[InkEvent]) -> (Vec<(Option<u32>, InkPath, u32)>, bool) {
    let mut got = vec![];
    let mut ended = false;
    for e in ev {
        match e {
            InkEvent::SamplesAppended {
                frame,
                path,
                first_index,
                ..
            } => got.push((*frame, *path, *first_index)),
            InkEvent::StrokeEnded { .. } => ended = true,
            _ => {}
        }
    }
    (got, ended)
}

/// Every frozen piece so far and the last tail.
#[derive(Default)]
struct Drawn {
    frozen: Vec<StrokeMesh>,
    tail: Option<StrokeMesh>,
}

impl Drawn {
    fn take(&mut self, r: &InkIn) {
        for u in r.wet_take() {
            assert!(u.error.is_none(), "{:?}", u.error);
            self.frozen.extend(u.frozen);
            self.tail = u.tail;
        }
    }
}

#[test]
fn a_frame_past_a_gap_is_drawn_at_once_and_the_gap_is_drawn_when_it_comes() {
    let id: MarkId = S1.into();
    let c = written(90, (0.0, 0.0));
    // Frame 0 Begin, frames 1..=10 nine samples each.
    let frames: Vec<Vec<u8>> = std::iter::once(k_begin(&id, 0))
        .chain((0..10u32).map(|k| k_samples(&id, k + 1, &c, k * 9, 9)))
        .collect();

    // In order, a drain after every frame: what the stroke looks like with no gap.
    let plain = InkIn::new(7);
    plain.reset(7, K_KEY);
    let mut want = Drawn::default();
    plain.accept_stream(frames[0].clone(), 0);
    plain.wet_begin(id.clone(), None);
    for f in &frames[1..] {
        plain.accept_stream(f.clone(), 0);
        want.take(&plain);
    }

    let r = InkIn::new(7);
    r.reset(7, K_KEY);
    let mut got = Drawn::default();
    r.accept_stream(frames[0].clone(), 0);
    r.wet_begin(id.clone(), None);
    assert_eq!(
        k_seen(&r.accept_stream(frames[1].clone(), 0)).0,
        vec![(Some(1), InkPath::Stream, 0)]
    );
    got.take(&r);
    // Frame 2 is lost on the fast paths: 3 by datagram and 4 by Bluetooth are drawn now, each reported once.
    assert_eq!(
        k_seen(&k_datagram(&r, 3, &frames[3])).0,
        vec![(Some(3), InkPath::Datagram, 18)]
    );
    let bt = encode_bluetooth_ink(K_KEY, 4, vec![frames[4].clone()]).unwrap();
    assert_eq!(
        k_seen(&r.accept_bluetooth(bt, 0)).0,
        vec![(Some(4), InkPath::Bluetooth, 27)]
    );
    assert!(
        k_seen(&k_datagram(&r, 4, &frames[4])).0.is_empty(),
        "a second copy is not reported again"
    );
    got.take(&r);
    // The tail reaches the newest sample, joined straight across the missing nine.
    let mut through = OldBuilder::new(&brush(), None);
    through.append(&slice(&c, 0, 9));
    through.append(&slice(&c, 18, 18));
    through.rebuild();
    assert_eq!(got.tail, through.tail);
    assert!(got.frozen.is_empty());
    // The stream brings 2: it is reported and drawn; 3 and 4 follow quietly, by the race's copies and by the stream's.
    let (seen, _) = k_seen(&r.accept_stream(frames[2].clone(), 0));
    assert_eq!(seen, vec![(Some(2), InkPath::Stream, 9)]);
    for f in &frames[3..5] {
        assert!(k_seen(&r.accept_stream(f.clone(), 0)).0.is_empty());
    }
    got.take(&r);
    let mut whole = OldBuilder::new(&brush(), None);
    whole.append(&slice(&c, 0, 36));
    whole.rebuild();
    assert_eq!(
        got.tail, whole.tail,
        "the gap filled: the tail is the stroke's real line"
    );
    for (k, f) in frames[5..].iter().enumerate() {
        assert_eq!(
            k_seen(&r.accept_stream(f.clone(), 0)).0,
            vec![(Some(5 + k as u32), InkPath::Stream, (4 + k as u32) * 9)]
        );
        got.take(&r);
    }
    assert_eq!(
        got.frozen, want.frozen,
        "frozen pieces are the same bytes as with no gap"
    );
    assert_eq!(got.tail, want.tail);
    assert_eq!(r.datagram_frames(), 1);
    assert_eq!(r.bluetooth_frames(), 1);
    assert_eq!(r.wet_samples(id).unwrap().x.len(), 90);
}

#[test]
fn a_frozen_piece_never_spans_a_gap() {
    let id: MarkId = S1.into();
    let c = written(200, (0.0, 0.0));
    let r = InkIn::new(7);
    r.reset(7, K_KEY);
    r.accept_stream(k_begin(&id, 0), 0);
    r.wet_begin(id.clone(), None);
    r.accept_stream(k_samples(&id, 1, &c, 0, 40), 0);
    // Frame 2 (40..80) missing; 3 and 4 (80..160) ahead: 120 samples in the tail, none frozen past the gap.
    k_datagram(&r, 3, &k_samples(&id, 3, &c, 80, 40));
    k_datagram(&r, 4, &k_samples(&id, 4, &c, 120, 40));
    let mut got = Drawn::default();
    got.take(&r);
    assert!(
        got.frozen.is_empty(),
        "40 samples before the gap: nothing to freeze"
    );
    // Contiguous samples would freeze at 64; across the gap the tail is all 120.
    let mut all = OldBuilder::new(&brush(), None);
    all.append(&slice(&c, 0, 40));
    all.append(&slice(&c, 80, 80));
    all.tail = Some(all.piece(0, all.x.len()));
    assert_eq!(got.tail, all.tail);
}

#[test]
fn begin_end_cancel_and_hover_past_a_gap_wait_for_it() {
    let (a, b) = (stroke(1), stroke(2));
    let c = written(30, (0.0, 0.0));
    let r = InkIn::new(7);
    r.reset(7, K_KEY);
    r.accept_stream(k_begin(&a, 0), 0);
    r.wet_begin(a.clone(), None);
    r.accept_stream(k_samples(&a, 1, &c, 0, 10), 0);
    // Frame 2 (samples 10..20) missing. End, another stroke's Begin and a hover past it say nothing yet.
    let end = wet_frame(&a, 3, PreviewBody::End { total_samples: 20 });
    assert!(k_datagram(&r, 3, &end).is_empty());
    assert!(k_datagram(&r, 4, &k_begin(&b, 0)).is_empty());
    let mut h = hover(1, 3.0);
    h.epoch = 7;
    assert!(k_datagram(&r, 5, &encode_preview_frame(h).unwrap()).is_empty());
    let ev = r.accept_stream(k_samples(&a, 2, &c, 10, 10), 0);
    let (seen, ended) = k_seen(&ev);
    assert_eq!(seen, vec![(Some(2), InkPath::Stream, 10)]);
    assert!(ended, "the End is handed on once the gap fills");
    assert!(
        ev.iter()
            .any(|e| matches!(e, InkEvent::StrokeStarted { stroke_id, .. } if *stroke_id == b))
    );
    assert!(ev.iter().any(|e| matches!(e, InkEvent::HoverMoved { .. })));
}

#[test]
fn samples_that_would_not_follow_are_not_drawn_ahead() {
    let id: MarkId = S1.into();
    let c = written(40, (0.0, 0.0));
    let r = InkIn::new(7);
    r.reset(7, K_KEY);
    r.accept_stream(k_begin(&id, 0), 0);
    r.wet_begin(id.clone(), None);
    r.accept_stream(k_samples(&id, 1, &c, 0, 20), 0);
    // An earlier time than the last accepted sample.
    let mut back = slice(&c, 20, 10);
    back.elapsed_ms = vec![1; 10];
    let f = wet_frame(
        &id,
        3,
        PreviewBody::Samples {
            first_index: 30,
            channels: back,
        },
    );
    assert!(k_seen(&k_datagram(&r, 3, &f)).0.is_empty(), "back in time");
    // Another channel set.
    let mut tilted = slice(&c, 20, 10);
    tilted.tilt = Some(vec![0.1; 10]);
    let f = wet_frame(
        &id,
        4,
        PreviewBody::Samples {
            first_index: 30,
            channels: tilted,
        },
    );
    assert!(
        k_seen(&k_datagram(&r, 4, &f)).0.is_empty(),
        "channels changed"
    );
    // Another stroke that never began.
    let f = k_samples(&stroke(9), 5, &c, 0, 10);
    assert!(k_seen(&k_datagram(&r, 5, &f)).0.is_empty(), "no Begin");
    // An index behind the stroke's own.
    let f = k_samples(&id, 6, &c, 10, 10);
    assert!(k_seen(&k_datagram(&r, 6, &f)).0.is_empty(), "behind");
    // A frame that does follow is drawn.
    let f = k_samples(&id, 7, &c, 30, 10);
    assert_eq!(
        k_seen(&k_datagram(&r, 7, &f)).0,
        vec![(Some(7), InkPath::Datagram, 30)]
    );
    // Overlapping what is already ahead.
    let f = k_samples(&id, 8, &c, 35, 5);
    assert!(k_seen(&k_datagram(&r, 8, &f)).0.is_empty(), "overlap");
}

#[test]
fn at_most_the_race_window_of_samples_is_drawn_ahead() {
    let id: MarkId = S1.into();
    let c = written(700, (0.0, 0.0));
    let r = InkIn::new(7);
    r.reset(7, K_KEY);
    r.accept_stream(k_begin(&id, 0), 0);
    r.wet_begin(id.clone(), None);
    r.accept_stream(k_samples(&id, 1, &c, 0, 50), 0);
    // Frame 2 missing; frames 3.. of 50 samples each: ten fit in 512, the eleventh waits.
    let mut drawn = 0;
    for k in 0..11u32 {
        let f = k_samples(&id, 3 + k, &c, 100 + k * 50, 50);
        drawn += k_seen(&k_datagram(&r, 3 + k, &f)).0.len();
    }
    assert_eq!(drawn, 10);
    // The gap fills; every frame is handed on and the one not drawn ahead is reported then.
    let mut ev = r.accept_stream(k_samples(&id, 2, &c, 50, 50), 0);
    for k in 0..11u32 {
        ev.extend(r.accept_stream(k_samples(&id, 3 + k, &c, 100 + k * 50, 50), 0));
    }
    let frames: Vec<u32> = k_seen(&ev).0.iter().map(|s| s.0.unwrap()).collect();
    assert_eq!(frames, vec![2, 13]);
    assert_eq!(r.wet_samples(id).unwrap().x.len(), 650);
}

#[test]
fn samples_ahead_of_a_stroke_not_yet_drawn_are_drawn_with_it() {
    let id: MarkId = S1.into();
    let c = written(30, (0.0, 0.0));
    let view = WetView {
        left: 100.0,
        top: 0.0,
        zoom: 1.5,
        unbounded: false,
    };
    let r = InkIn::new(7);
    r.reset(7, K_KEY);
    r.accept_stream(
        wet_frame(
            &id,
            0,
            PreviewBody::Begin {
                brush: brush(),
                viewport_revision: 1,
                space: CoordinateSpace::ViewRelative,
            },
        ),
        0,
    );
    r.accept_stream(k_samples(&id, 1, &c, 0, 10), 0);
    assert_eq!(
        k_seen(&k_datagram(&r, 3, &k_samples(&id, 3, &c, 20, 10)))
            .0
            .len(),
        1
    );
    assert!(r.wet_take().is_empty(), "not drawn until the Mac says so");
    r.wet_begin(id.clone(), Some(view));
    let got = r.wet_take();
    let mut old = OldBuilder::new(&brush(), Some(view));
    old.append(&slice(&c, 0, 10));
    old.append(&slice(&c, 20, 10));
    old.rebuild();
    assert_eq!(got[0].tail, old.tail);
}
