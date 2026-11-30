//! Live ink fixtures shared by the preview codec's tests and the `InkOut`/`InkIn` tests.
use crate::*;

pub(crate) const NOTE: &str = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
pub(crate) const SHEET: &str = "01BX5ZZKBKACTAV9WEVGEMMVRY";
pub(crate) const S1: &str = "01H8XGJWBWBAQ4Z4V9FQ8Q0K3D";

pub(crate) fn stroke(n: u32) -> MarkId {
    ulid::Ulid::from_parts(1_700_000_000_000, u128::from(n))
        .to_string()
        .into()
}
pub(crate) fn brush() -> Brush {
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
            brush: brush(),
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
        brush: brush(),
        space: CoordinateSpace::ViewRelative,
        samples: encode_samples(chans(0, n, true)).unwrap(),
    }
}
