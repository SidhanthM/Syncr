//! Ink: the plain brush, stroke sample blobs, and the live-ink frames the preview, `InkOut` and `InkIn` tests share.
use crate::{ink::ink_compact, *};
use std::{path::Path, sync::Arc};

/// A plain medium pen in the theme's ink.
pub(crate) fn brush() -> Brush {
    Brush::plain(BrushFamily::Pen, BrushSize::Medium, InkColour::Ink)
}
/// A SYNS blob of `(x, y, pressure, elapsed ms)` points, without tilt or orientation.
pub(crate) fn blob(points: &[(f32, f32, f32, u32)]) -> Vec<u8> {
    encode_samples(SampleChannels {
        x: points.iter().map(|p| p.0).collect(),
        y: points.iter().map(|p| p.1).collect(),
        pressure: points.iter().map(|p| p.2).collect(),
        elapsed_ms: points.iter().map(|p| p.3).collect(),
        tilt: None,
        orientation: None,
    })
    .unwrap()
}
/// Adds a stroke of `samples` with the plain brush.
pub(crate) fn add_stroke(mark_id: MarkId, sheet_id: SheetId, samples: Vec<u8>) -> MarkMutation {
    MarkMutation::AddStroke {
        mark_id,
        sheet_id,
        samples,
        brush: brush(),
    }
}

// ------------------------------------------------------------------ live ink

pub(crate) const NOTE: &str = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
pub(crate) const SHEET: &str = "01BX5ZZKBKACTAV9WEVGEMMVRY";
pub(crate) const S1: &str = "01H8XGJWBWBAQ4Z4V9FQ8Q0K3D";

pub(crate) fn stroke(n: u32) -> MarkId {
    ulid::Ulid::from_parts(1_700_000_000_000, u128::from(n))
        .to_string()
        .into()
}
/// The brush of the live-ink frames: the pinned preview bytes carry its colour.
pub(crate) fn blue_brush() -> Brush {
    Brush::plain(BrushFamily::Pen, BrushSize::Medium, InkColour::Blue)
}
/// `n` samples starting at logical index `start`; time advances 2 ms per sample.
pub(crate) fn chans(start: u32, n: u32, extra: bool) -> SampleChannels {
    let idx = |i: u32| (start + i) as f32;
    SampleChannels {
        x: (0..n).map(|i| idx(i) * 0.5).collect(),
        y: (0..n).map(|i| idx(i) * -0.25 + 3.0).collect(),
        pressure: (0..n).map(|i| ((start + i) % 100) as f32 / 100.0).collect(),
        elapsed_ms: (0..n).map(|i| (start + i) * 2).collect(),
        tilt: extra.then(|| (0..n).map(|i| (i % 10) as f32 * 0.1).collect()),
        orientation: extra.then(|| (0..n).map(|i| (i % 10) as f32 * 0.2 - 1.0).collect()),
    }
}
pub(crate) fn frame(stroke_id: Option<MarkId>, seq: u32, body: PreviewBody) -> PreviewFrame {
    PreviewFrame {
        epoch: 7,
        note_id: NOTE.into(),
        sheet_id: SHEET.into(),
        stroke_id,
        sequence: seq,
        sent_ms: 1000 + u64::from(seq),
        body,
    }
}
pub(crate) fn begin(id: &MarkId, seq: u32) -> PreviewFrame {
    frame(
        Some(id.clone()),
        seq,
        PreviewBody::Begin {
            brush: blue_brush(),
            viewport_revision: 3,
            space: CoordinateSpace::Canvas,
        },
    )
}
pub(crate) fn samples_frame(id: &MarkId, seq: u32, first: u32, n: u32) -> PreviewFrame {
    frame(
        Some(id.clone()),
        seq,
        PreviewBody::Samples {
            first_index: first,
            channels: chans(first, n, false),
        },
    )
}
pub(crate) fn end(id: &MarkId, seq: u32, total: u32) -> PreviewFrame {
    frame(
        Some(id.clone()),
        seq,
        PreviewBody::End {
            total_samples: total,
        },
    )
}
pub(crate) fn hover(seq: u32, x: f32) -> PreviewFrame {
    frame(None, seq, PreviewBody::Hover { x, y: 2.0 })
}
pub(crate) fn commit_of(id: &MarkId, n: u32) -> StrokeCommit {
    StrokeCommit {
        note_id: NOTE.into(),
        sheet_id: SHEET.into(),
        stroke_id: id.clone(),
        brush: blue_brush(),
        space: CoordinateSpace::ViewRelative,
        samples: encode_samples(chans(0, n, true)).unwrap(),
    }
}

/// A batch in the Samples body's layout, as the phone packs it from a pen ring slot.
pub(crate) fn pack(first: u32, c: &SampleChannels) -> Vec<u8> {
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

/// The phone's stroke `id` on the live-ink note, in canvas units.
pub(crate) fn live_stroke(id: &MarkId, extra: bool) -> Arc<InkStroke> {
    InkStroke::new(
        NOTE.into(),
        SHEET.into(),
        id.clone(),
        blue_brush(),
        CoordinateSpace::Canvas,
        3,
        7,
        extra,
        extra,
    )
}

/// Offers `f` to the queue the way the phone's pump does: Begin, packed Samples, End, Cancel, Hover.
pub(crate) fn offer(q: &InkOut, f: &PreviewFrame) -> bool {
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
        (PreviewBody::Begin { .. }, Some(id)) => q.begin(live_stroke(id, false), f.sequence, sent),
        (
            PreviewBody::Samples {
                first_index,
                channels,
            },
            Some(id),
        ) => q.samples(
            live_stroke(id, channels.tilt.is_some()),
            pack(*first_index, channels),
            f.sequence,
            sent,
            true,
            false,
        ),
        (PreviewBody::End { total_samples }, Some(id)) => {
            q.end(live_stroke(id, false), f.sequence, *total_samples, sent)
        }
        (PreviewBody::Cancel, Some(id)) => q.cancel(live_stroke(id, false), f.sequence, sent),
        _ => false,
    }
}

pub(crate) fn stream_part(s: &InkSend) -> &[u8] {
    &s.bytes[..s.stream_len as usize]
}

/// The message after its 4-byte length, checking the length.
pub(crate) fn message(s: &InkSend) -> Vec<u8> {
    let b = stream_part(s);
    assert_eq!(
        u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as usize,
        b.len() - 4
    );
    b[4..].to_vec()
}

pub(crate) fn slice(c: &SampleChannels, at: u32, n: u32) -> SampleChannels {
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

pub(crate) fn vectors() -> serde_json::Value {
    let path =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../shared/link-v1/datagram-vectors.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

pub(crate) fn key_of(v: &serde_json::Value) -> u64 {
    u64::from_str_radix(v.as_str().unwrap(), 16).unwrap()
}

/// The Bluetooth payload a send carries, after the stream bytes and the datagram.
pub(crate) fn bluetooth(s: &InkSend) -> &[u8] {
    let b = &s.bytes[(s.stream_len + s.datagram_len) as usize..];
    assert_eq!(b.len(), s.bluetooth_len as usize);
    b
}

/// The writes the phone's carrier makes of these sends: the first payload whole, then the part after the head of each payload
/// that follows on (the next number, the same epoch and IDs), within `limit` bytes.
pub(crate) fn carrier_writes(sends: &[InkSend], limit: usize) -> Vec<Vec<u8>> {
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
