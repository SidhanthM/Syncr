//! What one frame of live ink costs the core on each side. A long pad stroke (view-relative, tilt and orientation, four
//! samples a frame) is sent whole, many times over:
//!
//! - phone: [`InkOut::samples`] (encode and collect) and the [`InkOut::pop`] that hands the frame back, with the stream
//!   alone and with the datagram and Bluetooth paths on;
//! - Mac: [`InkIn::accept_stream`] and the [`InkIn::wet_take`] after it, one frame a drain.
//!
//! These are the Rust calls alone: what UniFFI adds to each call from Kotlin or Swift is not in them.
//!
//! Each figure is per frame, in microseconds: the p50, p95 and mean of one pass over the stroke, then the median of that
//! figure over the measured passes, so one disturbed pass does not move it. The clock ticks every 42 ns on Apple silicon.
//! Run: `cargo bench --locked --bench ink_cost`.
use std::{hint::black_box, time::Instant};
use syncr_core::*;

const SAMPLES: u32 = 4_000;
const PER_FRAME: u32 = 4;
const FRAMES: u32 = SAMPLES / PER_FRAME;
const WARM_UP: usize = 3;
const PASSES: usize = 30;
const EPOCH: u32 = 7;
const KEY: u64 = 0x5359_4e43_5249_4e4b;

/// The packed batch of `PER_FRAME` samples from `first`, as the phone's pen ring hands it over (`ink_out.rs`): a
/// wandering line with changing pressure, 4 ms a sample.
fn batch(first: u32) -> Vec<u8> {
    let mut b = Vec::new();
    b.extend_from_slice(&first.to_le_bytes());
    b.extend_from_slice(&(PER_FRAME as u16).to_le_bytes());
    b.push(3);
    let mut channel = |value: &dyn Fn(f32) -> [u8; 4]| {
        for i in first..first + PER_FRAME {
            b.extend_from_slice(&value(i as f32));
        }
    };
    channel(&|i| (i * 0.9 % 1500.0).to_le_bytes());
    channel(&|i| ((i / 1650.0).floor() * 80.0 + 40.0 * (i / 23.0).sin() + 100.0).to_le_bytes());
    channel(&|i| (0.5 + 0.4 * (i / 37.0).sin()).to_le_bytes());
    channel(&|i| (i as u32 * 4).to_le_bytes());
    channel(&|i| (0.4 + 0.1 * (i / 50.0).sin()).to_le_bytes());
    channel(&|i| (i / 90.0).sin().to_le_bytes());
    b
}

struct Stroke {
    note: NoteId,
    sheet: SheetId,
    id: MarkId,
    batches: Vec<Vec<u8>>,
}

impl Stroke {
    fn ink(&self) -> std::sync::Arc<InkStroke> {
        InkStroke::new(
            self.note.clone(),
            self.sheet.clone(),
            self.id.clone(),
            Brush::plain(BrushFamily::Pen, BrushSize::Medium, InkColour::Ink),
            CoordinateSpace::ViewRelative,
            1,
            EPOCH,
            true,
            true,
        )
    }
}

/// One pass on the phone: the time of each frame's `samples` and `pop`, and the frames as the stream carries them
/// (Begin first).
fn phone(stroke: &Stroke, all_paths: bool) -> (Vec<f64>, Vec<Vec<u8>>) {
    let ink = stroke.ink();
    let out = InkOut::new();
    out.welcomed();
    if all_paths {
        out.second_path(KEY);
        out.bluetooth_path(KEY, 512);
    }
    let frame_of = |send: InkSend| send.bytes[4..send.stream_len as usize].to_vec();
    assert!(out.begin(ink.clone(), 0, 0));
    let mut frames = vec![frame_of(out.pop().unwrap())];
    let mut times = Vec::with_capacity(stroke.batches.len());
    for (i, b) in stroke.batches.iter().enumerate() {
        let (n, b) = (i as u32 + 1, b.clone());
        let ink = ink.clone();
        let start = Instant::now();
        let queued = out.samples(ink, b, n, u64::from(n) * 16, true, true);
        let send = out.pop();
        times.push(micros(start));
        assert!(queued);
        let send = send.unwrap();
        assert_eq!(send.datagram_len > 0, all_paths);
        assert_eq!(send.bluetooth_len > 0, all_paths);
        frames.push(frame_of(send));
    }
    black_box(ink.finish().unwrap());
    (times, frames)
}

/// One pass on the Mac: each Samples frame's `accept_stream` time, its `wet_take` time, and the two together.
fn mac(stroke: &Stroke, frames: &[Vec<u8>]) -> [Vec<f64>; 3] {
    let ink = InkIn::new(EPOCH);
    ink.reset(EPOCH, KEY);
    assert!(matches!(
        ink.accept_stream(frames[0].clone(), 0)[..],
        [InkEvent::StrokeStarted { .. }]
    ));
    ink.wet_begin(
        stroke.id.clone(),
        Some(WetView {
            left: 100.0,
            top: 200.0,
            zoom: 1.25,
            unbounded: false,
        }),
    );
    let mut times: [Vec<f64>; 3] = Default::default();
    for (i, f) in frames[1..].iter().enumerate() {
        let f = f.clone();
        let start = Instant::now();
        let events = ink.accept_stream(f, i as u64 * 16);
        let accept = micros(start);
        let start = Instant::now();
        let updates = ink.wet_take();
        let take = micros(start);
        assert!(matches!(events[..], [InkEvent::SamplesAppended { .. }]));
        assert!(matches!(
            &updates[..],
            [WetUpdate {
                tail: Some(_),
                error: None,
                ..
            }]
        ));
        black_box(updates);
        for (list, t) in times.iter_mut().zip([accept, take, accept + take]) {
            list.push(t);
        }
    }
    times
}

fn micros(since: Instant) -> f64 {
    since.elapsed().as_secs_f64() * 1e6
}

fn sorted(mut v: Vec<f64>) -> Vec<f64> {
    v.sort_by(f64::total_cmp);
    v
}

/// One row's figures over the passes.
#[derive(Default)]
struct Row {
    p50: Vec<f64>,
    p95: Vec<f64>,
    mean: Vec<f64>,
}

impl Row {
    fn pass(&mut self, times: Vec<f64>) {
        let mean = times.iter().sum::<f64>() / times.len() as f64;
        let s = sorted(times);
        self.p50.push(s[s.len() / 2]);
        self.p95.push(s[(s.len() - 1) * 95 / 100]);
        self.mean.push(mean);
    }

    fn print(self, name: &str) {
        let middle = |v: Vec<f64>| sorted(v)[PASSES / 2];
        println!(
            "{name:36} p50 {:7.2} us  p95 {:7.2} us  mean {:7.2} us",
            middle(self.p50),
            middle(self.p95),
            middle(self.mean)
        );
    }
}

fn main() {
    let stroke = Stroke {
        note: new_id().into(),
        sheet: new_id().into(),
        id: new_id().into(),
        batches: (0..FRAMES).map(|i| batch(i * PER_FRAME)).collect(),
    };
    let mut rows: [Row; 5] = Default::default();
    for pass in 0..WARM_UP + PASSES {
        let (one, frames) = phone(&stroke, false);
        let (all, _) = phone(&stroke, true);
        let [accept, take, drain] = mac(&stroke, &frames);
        if pass >= WARM_UP {
            for (row, times) in rows.iter_mut().zip([one, all, accept, take, drain]) {
                row.pass(times);
            }
        }
    }
    println!(
        "{SAMPLES} samples, {PER_FRAME} a frame ({FRAMES} frames), median of {PASSES} passes after {WARM_UP} warm-up"
    );
    let names = [
        "phone samples + pop, stream only",
        "phone samples + pop, all three paths",
        "mac accept_stream",
        "mac wet_take",
        "mac accept_stream + wet_take",
    ];
    for (row, name) in rows.into_iter().zip(names) {
        row.print(name);
    }
}
