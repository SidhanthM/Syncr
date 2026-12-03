//! The Mac's `InkIn`: the ordering of the three paths (against the shared race vectors), commits and bad input, and the
//! wet ink of live strokes. Datagrams are made with `write_datagram`, as there is no exported codec for them.
use crate::{ink::ink_out::write_datagram, test_support::ink::*, *};

// ------------------------------------------------------------------ the paths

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

// ------------------------------------------------------------------ commits and bad input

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

// ------------------------------------------------------------------ wet ink (I.3)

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
        let blob = crate::ink::samples::encode_samples_v1(&SampleChannels {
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
            blue_brush(),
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
                brush: blue_brush(),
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
    let mut old = OldBuilder::new(&blue_brush(), Some(view));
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
                    brush: blue_brush(),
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
                brush: blue_brush(),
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
                brush: blue_brush(),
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
            brush: blue_brush(),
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
    let mut through = OldBuilder::new(&blue_brush(), None);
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
    let mut whole = OldBuilder::new(&blue_brush(), None);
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
    let mut all = OldBuilder::new(&blue_brush(), None);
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
                brush: blue_brush(),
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
    let mut old = OldBuilder::new(&blue_brush(), Some(view));
    old.append(&slice(&c, 0, 10));
    old.append(&slice(&c, 20, 10));
    old.rebuild();
    assert_eq!(got[0].tail, old.tail);
}

#[test]
fn frame_numbers_are_ordered_across_the_wrap() {
    use crate::ink::ink_in::before;
    assert!(before(0, 1) && before(u32::MAX, 0) && before(u32::MAX - 3, 5));
    assert!(!before(1, 1) && !before(1, 0) && !before(0, u32::MAX) && !before(5, u32::MAX - 3));
}
