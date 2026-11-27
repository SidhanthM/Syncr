//! Live ink out (deepen-link I.1): the phone's one object between its pen ring and the socket.
//!
//! The link thread hands each pen batch over once, packed in the Samples body's own layout (`preview.rs`): first index u32,
//! count u16, channel mask u8, then x, y, pressure (f32), elapsed ms (u32), tilt, orientation, little-endian, `count` values
//! each. A stroke's IDs, brush, space, revision and epoch are given once, when its [`InkStroke`] is made.
//!
//! [`InkOut`] encodes a frame once, when it is queued, with the stream's 4-byte length already in front; those bytes are what
//! [`InkOut::pop`] hands back. While the second path is on, the same call appends the datagram (key, frame number, the
//! previous frame and this one), and while the third path is on, the Bluetooth LE payload (Bluetooth ink v1 B.1: the datagram
//! layout with as many of the latest frames as the link's payload takes). Frames are numbered from [`InkOut::welcomed`], the
//! same point the Mac counts from.
//!
//! [`InkStroke`] collects the samples of a stroke that will be committed, whatever happens to its preview, and builds the
//! `StrokeCommit` at pen-up, repairing values the sample format refuses (deepen-link S.2.4).
use crate::{
    Brush, CoordinateSpace, CoreError, CoreResult, Id, SampleChannels,
    commit::StrokeCommit,
    error::{invalid, limit},
    ink_in::DATAGRAM_FRAMES,
    preview::{
        BODY_BEGIN, BODY_CANCEL, BODY_END, BODY_HOVER, BODY_SAMPLES, HEADER, KIND_PREVIEW,
        MAX_FRAME_BYTES, MAX_QUEUED_DURABLE_BYTES, MAX_QUEUED_PREVIEW_BYTES,
        PREVIEW_PROTOCOL_VERSION, SAMPLES_FIXED, brush_bytes, id_bytes, lock, space_byte,
    },
    samples,
};
use std::{
    collections::{HashMap, VecDeque},
    f32::consts::{FRAC_PI_2, PI},
    sync::{Arc, Mutex},
};

/// The stream's length prefix.
const PREFIX: usize = 4;
/// Key u64 and first frame number u32 in front of a datagram's frames.
const DATAGRAM_HEADER: usize = 12;

// ---------------------------------------------------------------- packed batches

/// What a packed batch's 7-byte head says.
#[derive(Clone, Copy)]
struct BatchHead {
    first: u32,
    count: usize,
    mask: u8,
}

fn channels_of(mask: u8) -> usize {
    4 + usize::from(mask & 1 != 0) + usize::from(mask & 2 != 0)
}

/// Reads and checks a packed batch's head and length (not its values).
fn batch_head(batch: &[u8], mask: u8) -> CoreResult<BatchHead> {
    if batch.len() < SAMPLES_FIXED {
        return Err(invalid("Truncated sample batch"));
    }
    let first = u32::from_le_bytes([batch[0], batch[1], batch[2], batch[3]]);
    let count = usize::from(u16::from_le_bytes([batch[4], batch[5]]));
    let got = batch[6];
    if got != mask {
        return Err(invalid("Sample batch channels differ from the stroke's"));
    }
    if count == 0 {
        return Err(invalid("Samples frame must not be empty"));
    }
    if first.checked_add(count as u32).is_none() {
        return Err(limit("Sample index overflow"));
    }
    if batch.len() != SAMPLES_FIXED + count * 4 * channels_of(mask) {
        return Err(invalid("Sample batch length does not match its count"));
    }
    Ok(BatchHead { first, count, mask })
}

fn word(b: &[u8], i: usize) -> [u8; 4] {
    [b[i], b[i + 1], b[i + 2], b[i + 3]]
}

/// The `n` values of channel `c` (0 x, 1 y, 2 pressure, 3 elapsed, 4.. tilt then orientation) of a batch body.
fn channel(batch: &[u8], n: usize, c: usize) -> impl Iterator<Item = [u8; 4]> + '_ {
    let at = SAMPLES_FIXED + c * n * 4;
    (0..n).map(move |i| word(batch, at + i * 4))
}

/// The same value rules as `samples::validate`, read in place: no channel arrays are made.
fn check_values(batch: &[u8], h: BatchHead) -> CoreResult<()> {
    let n = h.count;
    let f = |c| channel(batch, n, c).map(f32::from_le_bytes);
    if f(0).chain(f(1)).any(|v| !v.is_finite()) {
        return Err(invalid("Sample coordinates must be finite"));
    }
    if f(2).any(|v| !v.is_finite() || !(0.0..=1.0).contains(&v)) {
        return Err(invalid("Pressure must be finite and in [0,1]"));
    }
    let mut last = 0u32;
    for (i, t) in channel(batch, n, 3).map(u32::from_le_bytes).enumerate() {
        if i > 0 && t < last {
            return Err(invalid("Sample times must be nondecreasing"));
        }
        last = t;
    }
    let mut c = 4;
    if h.mask & 1 != 0 {
        if f(c).any(|v| !v.is_finite() || !(0.0..=FRAC_PI_2).contains(&v)) {
            return Err(invalid("Tilt must be finite and in [0,pi/2]"));
        }
        c += 1;
    }
    if h.mask & 2 != 0 && f(c).any(|v| !v.is_finite() || !(-PI..=PI).contains(&v)) {
        return Err(invalid("Orientation must be finite and in [-pi,pi]"));
    }
    Ok(())
}

// ---------------------------------------------------------------- the stroke

/// A stroke's samples as collected, in its own coordinate space; tilt and orientation only when the stroke has them.
#[derive(Default)]
struct Collected {
    x: Vec<f32>,
    y: Vec<f32>,
    pressure: Vec<f32>,
    elapsed: Vec<u32>,
    tilt: Vec<f32>,
    orientation: Vec<f32>,
    /// A batch did not follow on from the last one: the stroke is not whole and is never committed.
    broken: bool,
}

/// What pen-up gives: the commit, or none when no sample could be used; `kept` of `total` samples are in it (fewer when
/// some had values the sample format refuses: those are dropped, the rest clamped into range).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct StrokeFinish {
    pub commit: Option<StrokeCommit>,
    pub kept: u32,
    pub total: u32,
}

/// One pen stroke on the phone: what every frame of it says (given once), and, for a stroke that will be committed, its
/// samples. Made on the link thread at Begin; never fails (frames of a stroke whose IDs are not valid are refused when queued).
#[derive(uniffi::Object)]
pub struct InkStroke {
    note_id: Id,
    sheet_id: Id,
    stroke_id: Id,
    brush: Brush,
    space: CoordinateSpace,
    revision: u32,
    epoch: u32,
    mask: u8,
    /// Note, sheet and stroke IDs as raw ULID bytes; None when one is not a valid ID.
    ids: Option<[u8; 48]>,
    collected: Mutex<Collected>,
}

fn three_ids(note: &str, sheet: &str, stroke: Option<&str>) -> Option<[u8; 48]> {
    let mut out = [0u8; 48];
    out[..16].copy_from_slice(&id_bytes(note).ok()?);
    out[16..32].copy_from_slice(&id_bytes(sheet).ok()?);
    if let Some(stroke) = stroke {
        out[32..].copy_from_slice(&id_bytes(stroke).ok()?);
    }
    Some(out)
}

#[uniffi::export]
impl InkStroke {
    #[allow(clippy::too_many_arguments)]
    #[uniffi::constructor]
    pub fn new(
        note_id: Id,
        sheet_id: Id,
        stroke_id: Id,
        brush: Brush,
        space: CoordinateSpace,
        revision: u32,
        epoch: u32,
        has_tilt: bool,
        has_orientation: bool,
    ) -> Arc<Self> {
        let ids = three_ids(&note_id, &sheet_id, Some(&stroke_id));
        Arc::new(InkStroke {
            note_id,
            sheet_id,
            stroke_id,
            brush,
            space,
            revision,
            epoch,
            mask: u8::from(has_tilt) | (u8::from(has_orientation) << 1),
            ids,
            collected: Mutex::new(Collected::default()),
        })
    }

    /// Adds a packed batch to what will be committed. Values are kept as they are (the commit repairs them). False when the
    /// batch does not follow on from the last one or does not read: the stroke is then marked not whole.
    pub fn collect(&self, batch: Vec<u8>) -> bool {
        self.collect_batch(&batch)
    }

    /// Samples collected so far.
    pub fn count(&self) -> u32 {
        lock(&self.collected).x.len() as u32
    }

    /// Pen-up: the stroke as a commit, from everything collected (which is handed over: a second call finds nothing). An
    /// error for a stroke that is not whole or too large to store.
    pub fn finish(&self) -> CoreResult<StrokeFinish> {
        let c = std::mem::take(&mut *lock(&self.collected));
        if c.broken {
            return Err(invalid("Stroke samples do not follow on"));
        }
        let total = c.x.len() as u32;
        if total == 0 {
            return Ok(StrokeFinish {
                commit: None,
                kept: 0,
                total: 0,
            });
        }
        let channels = SampleChannels {
            x: c.x,
            y: c.y,
            pressure: c.pressure,
            elapsed_ms: c.elapsed,
            tilt: (self.mask & 1 != 0).then_some(c.tilt),
            orientation: (self.mask & 2 != 0).then_some(c.orientation),
        };
        let channels = match samples::validate(&channels) {
            Ok(_) => channels,
            Err(e @ CoreError::ResourceLimit { .. }) => return Err(e),
            Err(_) => repaired(channels),
        };
        let kept = channels.x.len() as u32;
        if kept == 0 {
            return Ok(StrokeFinish {
                commit: None,
                kept,
                total,
            });
        }
        let blob = samples::encode_samples(channels)?;
        Ok(StrokeFinish {
            commit: Some(StrokeCommit {
                note_id: self.note_id.clone(),
                sheet_id: self.sheet_id.clone(),
                stroke_id: self.stroke_id.clone(),
                brush: self.brush.clone(),
                space: self.space,
                samples: blob,
            }),
            kept,
            total,
        })
    }

    pub fn note_id(&self) -> Id {
        self.note_id.clone()
    }
    pub fn sheet_id(&self) -> Id {
        self.sheet_id.clone()
    }
    pub fn stroke_id(&self) -> Id {
        self.stroke_id.clone()
    }
    pub fn brush(&self) -> Brush {
        self.brush.clone()
    }
    pub fn space(&self) -> CoordinateSpace {
        self.space
    }
    pub fn revision(&self) -> u32 {
        self.revision
    }
    pub fn epoch(&self) -> u32 {
        self.epoch
    }
}

impl InkStroke {
    fn collect_batch(&self, batch: &[u8]) -> bool {
        let mut c = lock(&self.collected);
        if c.broken {
            return false;
        }
        let h = match batch_head(batch, self.mask) {
            Ok(h) if h.first as usize == c.x.len() => h,
            _ => {
                c.broken = true;
                return false;
            }
        };
        let n = h.count;
        let f = |ch| channel(batch, n, ch).map(f32::from_le_bytes);
        c.x.extend(f(0));
        c.y.extend(f(1));
        c.pressure.extend(f(2));
        c.elapsed
            .extend(channel(batch, n, 3).map(u32::from_le_bytes));
        let mut ch = 4;
        if self.mask & 1 != 0 {
            c.tilt.extend(f(ch));
            ch += 1;
        }
        if self.mask & 2 != 0 {
            c.orientation.extend(f(ch));
        }
        true
    }
}

/// S.2.4: drops samples with a value that is not finite, clamps the rest into the valid ranges and makes time nondecreasing.
fn repaired(c: SampleChannels) -> SampleChannels {
    let keep: Vec<usize> = (0..c.x.len())
        .filter(|&i| {
            c.x[i].is_finite()
                && c.y[i].is_finite()
                && c.pressure[i].is_finite()
                && c.tilt.as_ref().is_none_or(|t| t[i].is_finite())
                && c.orientation.as_ref().is_none_or(|o| o[i].is_finite())
        })
        .collect();
    let mut last = 0u32;
    let elapsed = keep
        .iter()
        .map(|&i| {
            last = last.max(c.elapsed_ms[i]);
            last
        })
        .collect();
    SampleChannels {
        x: keep.iter().map(|&i| c.x[i]).collect(),
        y: keep.iter().map(|&i| c.y[i]).collect(),
        pressure: keep
            .iter()
            .map(|&i| c.pressure[i].clamp(0.0, 1.0))
            .collect(),
        elapsed_ms: elapsed,
        tilt: c
            .tilt
            .as_ref()
            .map(|t| keep.iter().map(|&i| t[i].clamp(0.0, FRAC_PI_2)).collect()),
        orientation: c
            .orientation
            .as_ref()
            .map(|o| keep.iter().map(|&i| o[i].clamp(-PI, PI)).collect()),
    }
}

// ---------------------------------------------------------------- datagrams

/// Appends one datagram of the second path to `out`: `key` (u64 BE), the number of the first frame (u32 BE), then each frame
/// with its length (u16 BE). False, with nothing written, when there is no frame, a frame is empty or longer than 65,535
/// bytes, or the whole would exceed the datagram limit.
pub(crate) fn write_datagram(out: &mut Vec<u8>, key: u64, first: u32, frames: &[&[u8]]) -> bool {
    let size = DATAGRAM_HEADER + frames.iter().map(|f| 2 + f.len()).sum::<usize>();
    if frames.is_empty()
        || size > crate::wire::MAX_DATAGRAM as usize
        || frames.iter().any(|f| f.is_empty() || f.len() > 0xffff)
    {
        return false;
    }
    out.reserve(size);
    out.extend_from_slice(&key.to_be_bytes());
    out.extend_from_slice(&first.to_be_bytes());
    for f in frames {
        out.extend_from_slice(&(f.len() as u16).to_be_bytes());
        out.extend_from_slice(f);
    }
    true
}

// ---------------------------------------------------------------- the queue

/// One encoded preview frame waiting for the socket: its bytes with the length in front, and what merging needs to know.
struct Queued {
    bytes: Vec<u8>,
    body: u8,
    stroke: [u8; 16],
    epoch: u32,
    first: u32,
    count: usize,
    mask: u8,
}

impl Queued {
    /// The frame's size on the wire, without the length prefix.
    fn size(&self) -> usize {
        self.bytes.len() - PREFIX
    }
}

/// A run of Samples frames of one stroke that follow on from each other, to become one frame: the samples so far and its size.
struct Run {
    first: Queued,
    /// The frames that follow on (no allocation while there are none).
    rest: Vec<Queued>,
    count: usize,
    size: usize,
}

impl Run {
    fn takes(&self, b: &Queued) -> bool {
        let (a, last) = (&self.first, self.rest.last().unwrap_or(&self.first));
        a.body == BODY_SAMPLES
            && b.body == BODY_SAMPLES
            && a.stroke == b.stroke
            && a.epoch == b.epoch
            && u64::from(b.first) == u64::from(last.first) + last.count as u64
            && a.mask == b.mask
            && self.count + b.count <= usize::from(u16::MAX)
            && self.size + b.size() - HEADER - SAMPLES_FIXED <= MAX_FRAME_BYTES
    }

    fn add(&mut self, b: Queued) {
        self.count += b.count;
        self.size += b.size() - HEADER - SAMPLES_FIXED;
        self.rest.push(b);
    }

    /// One frame holding every item's samples in order, channel by channel, written in one pass; the first item's header
    /// (sequence, send time) is kept.
    fn into_frame(self) -> Queued {
        if self.rest.is_empty() {
            return self.first;
        }
        let a = &self.first;
        let body_at = PREFIX + HEADER;
        let mut bytes = Vec::with_capacity(PREFIX + self.size);
        bytes.extend_from_slice(&(self.size as u32).to_be_bytes());
        bytes.extend_from_slice(&a.bytes[PREFIX..body_at]);
        bytes.extend_from_slice(&a.first.to_le_bytes());
        bytes.extend_from_slice(&(self.count as u16).to_le_bytes());
        bytes.push(a.mask);
        for c in 0..channels_of(a.mask) {
            for q in std::iter::once(&self.first).chain(&self.rest) {
                let at = body_at + SAMPLES_FIXED + c * q.count * 4;
                bytes.extend_from_slice(&q.bytes[at..at + q.count * 4]);
            }
        }
        debug_assert_eq!(bytes.len(), PREFIX + self.size);
        Queued {
            bytes,
            body: BODY_SAMPLES,
            stroke: a.stroke,
            epoch: a.epoch,
            first: a.first,
            count: self.count,
            mask: a.mask,
        }
    }
}

/// What [`InkOut::pop`] hands the socket. `bytes` holds the stream message with its 4-byte length in front (`stream_len`
/// bytes), then, when `datagram_len` is not zero, the datagram for the second path, then, when `bluetooth_len` is not zero, the
/// Bluetooth LE payload for the third (each payload carries the latest frames that fit, so one that is not sent is covered by
/// the next). `body` is the preview frame's body kind
/// (1 Begin, 2 Samples, 3 End, 4 Cancel, 5 Hover), 0 for a durable chunk. `queued_preview` is the preview still waiting.
/// `number` is a preview frame's number from welcome (the one the Mac counts it by), None before welcome and for a chunk.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct InkSend {
    pub bytes: Vec<u8>,
    pub stream_len: u32,
    pub datagram_len: u32,
    pub body: u8,
    pub queued_preview: u64,
    pub number: Option<u32>,
    #[uniffi(default = 0)]
    pub bluetooth_len: u32,
}

#[derive(Default)]
struct OutState {
    preview: VecDeque<Queued>,
    preview_bytes: usize,
    durable: VecDeque<Vec<u8>>,
    durable_bytes: usize,
    dropped: u64,
    /// Preview frames are numbered from `welcomed`; before it they get no number and no datagram.
    welcomed: bool,
    next_number: u32,
    /// The second path's key; frames go as datagrams too while it is set.
    key: Option<u64>,
    /// The last frame handed out while the second path was on (no prefix), for the next datagram.
    previous: Vec<u8>,
    has_previous: bool,
    scratch: Vec<u8>,
    /// The third path's key and the largest payload the link takes; None while it is off.
    bluetooth: Option<(u64, usize)>,
    /// The latest frames handed out while the third path is on (no prefix), oldest first, the last numbered `next_number - 1`.
    recent: VecDeque<Vec<u8>>,
    /// Frames too large for one Bluetooth payload, left to the other paths.
    bluetooth_skipped: u64,
}

impl OutState {
    /// Merges adjacent-in-stroke Samples frames. Lossless: same samples, same order, each frame at most 64 KiB. Each merged
    /// frame is written once, from all the frames it takes.
    fn coalesce(&mut self) {
        let old = std::mem::take(&mut self.preview);
        let mut runs: Vec<Run> = Vec::with_capacity(old.len());
        let mut last: HashMap<[u8; 16], usize> = HashMap::new();
        for item in old {
            if item.body == BODY_SAMPLES {
                if let Some(&i) = last.get(&item.stroke)
                    && runs[i].takes(&item)
                {
                    runs[i].add(item);
                    continue;
                }
                last.insert(item.stroke, runs.len());
            }
            let (count, size) = (item.count, item.size());
            runs.push(Run {
                first: item,
                rest: Vec::new(),
                count,
                size,
            });
        }
        self.preview = runs.into_iter().map(Run::into_frame).collect();
        self.preview_bytes = self.preview.iter().map(Queued::size).sum();
    }

    fn drop_front(&mut self, samples_only: bool) -> bool {
        let pos = if samples_only {
            self.preview.iter().position(|i| i.body == BODY_SAMPLES)
        } else if self.preview.is_empty() {
            None
        } else {
            Some(0)
        };
        let Some(pos) = pos else { return false };
        if let Some(item) = self.preview.remove(pos) {
            self.preview_bytes -= item.size();
            self.dropped += 1;
        }
        true
    }

    /// Over budget: merge first; then drop the oldest Samples frames (the receiver sees the gap and drops that preview);
    /// only if nothing else is left, the oldest frame.
    fn relieve(&mut self) {
        if self.preview_bytes <= MAX_QUEUED_PREVIEW_BYTES {
            return;
        }
        self.coalesce();
        while self.preview_bytes > MAX_QUEUED_PREVIEW_BYTES && self.drop_front(true) {}
        while self.preview_bytes > MAX_QUEUED_PREVIEW_BYTES && self.drop_front(false) {}
    }

    /// A buffer for a frame of `size` bytes, its length already in front, with room for the datagram when that will follow.
    fn buffer(&self, size: usize) -> Vec<u8> {
        let room = if self.key.is_some()
            && size + 2 + DATAGRAM_HEADER <= crate::wire::MAX_DATAGRAM as usize
        {
            crate::wire::MAX_DATAGRAM as usize
        } else {
            0
        };
        let mut bytes = Vec::with_capacity(PREFIX + size + room);
        bytes.extend_from_slice(&(size as u32).to_be_bytes());
        bytes
    }

    fn push(&mut self, item: Queued) {
        if item.body == BODY_HOVER {
            let before = self.preview.len();
            self.preview.retain(|i| i.body != BODY_HOVER);
            if self.preview.len() != before {
                self.preview_bytes = self.preview.iter().map(Queued::size).sum();
            }
        }
        self.preview_bytes += item.size();
        self.preview.push_back(item);
        self.relieve();
    }
}

fn header(out: &mut Vec<u8>, body: u8, epoch: u32, ids: &[u8; 48], sent_ms: u64, sequence: u32) {
    out.extend_from_slice(&[KIND_PREVIEW, PREVIEW_PROTOCOL_VERSION, body, 0]);
    out.extend_from_slice(&epoch.to_le_bytes());
    out.extend_from_slice(&ids[..32]);
    out.extend_from_slice(&sent_ms.to_le_bytes());
    out.extend_from_slice(&sequence.to_le_bytes());
    out.extend_from_slice(&ids[32..]);
}

/// The phone's live ink queue: frames of the pen's strokes in, bytes for the socket (and the second path) out. Preview
/// frames go first (they are perishable), then durable chunks, which are never dropped or merged. At most 256 KiB of
/// preview is queued: over that, frames are merged, then the oldest samples dropped. Called on the link thread only.
#[derive(uniffi::Object)]
pub struct InkOut {
    state: Mutex<OutState>,
}

#[uniffi::export]
impl InkOut {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(InkOut {
            state: Mutex::new(OutState::default()),
        })
    }

    /// Queues the stroke's Begin frame. False when it was refused (an ID that is not one).
    pub fn begin(&self, stroke: Arc<InkStroke>, sequence: u32, sent_ms: u64) -> bool {
        let Some(ids) = stroke.ids else { return false };
        let brush = brush_bytes(&stroke.brush);
        let size = HEADER + brush.len() + 5;
        let mut s = lock(&self.state);
        let mut bytes = s.buffer(size);
        header(
            &mut bytes,
            BODY_BEGIN,
            stroke.epoch,
            &ids,
            sent_ms,
            sequence,
        );
        bytes.extend_from_slice(&brush);
        bytes.push(space_byte(stroke.space));
        bytes.extend_from_slice(&stroke.revision.to_le_bytes());
        s.push(item(bytes, BODY_BEGIN, &stroke, &ids));
        true
    }

    /// One packed batch of the stroke. With `collect` it is added to what will be committed, first and whatever happens to
    /// the preview. With `preview` its Samples frame is queued: the batch bytes are the frame's body as they are. True when
    /// the frame was queued; false when it was not asked for or was refused (a value out of range, an ID that is not one).
    #[allow(clippy::too_many_arguments)]
    pub fn samples(
        &self,
        stroke: Arc<InkStroke>,
        batch: Vec<u8>,
        sequence: u32,
        sent_ms: u64,
        preview: bool,
        collect: bool,
    ) -> bool {
        if collect {
            stroke.collect_batch(&batch);
        }
        if !preview {
            return false;
        }
        let Some(ids) = stroke.ids else { return false };
        let Ok(h) = batch_head(&batch, stroke.mask) else {
            return false;
        };
        let size = HEADER + batch.len();
        if size > MAX_FRAME_BYTES || check_values(&batch, h).is_err() {
            return false;
        }
        let mut s = lock(&self.state);
        let mut bytes = s.buffer(size);
        header(
            &mut bytes,
            BODY_SAMPLES,
            stroke.epoch,
            &ids,
            sent_ms,
            sequence,
        );
        bytes.extend_from_slice(&batch);
        let mut q = item(bytes, BODY_SAMPLES, &stroke, &ids);
        q.first = h.first;
        q.count = h.count;
        s.push(q);
        true
    }

    /// Queues the stroke's End frame: `total` samples were drawn.
    pub fn end(&self, stroke: Arc<InkStroke>, sequence: u32, total: u32, sent_ms: u64) -> bool {
        let Some(ids) = stroke.ids else { return false };
        let mut s = lock(&self.state);
        let mut bytes = s.buffer(HEADER + 4);
        header(&mut bytes, BODY_END, stroke.epoch, &ids, sent_ms, sequence);
        bytes.extend_from_slice(&total.to_le_bytes());
        s.push(item(bytes, BODY_END, &stroke, &ids));
        true
    }

    /// Queues the stroke's Cancel frame: the Mac drops its preview.
    pub fn cancel(&self, stroke: Arc<InkStroke>, sequence: u32, sent_ms: u64) -> bool {
        let Some(ids) = stroke.ids else { return false };
        let mut s = lock(&self.state);
        let mut bytes = s.buffer(HEADER);
        header(
            &mut bytes,
            BODY_CANCEL,
            stroke.epoch,
            &ids,
            sent_ms,
            sequence,
        );
        s.push(item(bytes, BODY_CANCEL, &stroke, &ids));
        true
    }

    /// Queues a hover position, replacing any hover still queued. False for a position or IDs that are not valid.
    #[allow(clippy::too_many_arguments)]
    pub fn hover(
        &self,
        epoch: u32,
        note_id: Id,
        sheet_id: Id,
        sequence: u32,
        x: f32,
        y: f32,
        sent_ms: u64,
    ) -> bool {
        if !x.is_finite() || !y.is_finite() {
            return false;
        }
        let Some(ids) = three_ids(&note_id, &sheet_id, None) else {
            return false;
        };
        let mut s = lock(&self.state);
        let mut bytes = s.buffer(HEADER + 8);
        header(&mut bytes, BODY_HOVER, epoch, &ids, sent_ms, sequence);
        bytes.extend_from_slice(&x.to_le_bytes());
        bytes.extend_from_slice(&y.to_le_bytes());
        s.push(Queued {
            bytes,
            body: BODY_HOVER,
            stroke: [0; 16],
            epoch,
            first: 0,
            count: 0,
            mask: 0,
        });
        true
    }

    /// Queues every chunk of a durable stroke, in order. Never dropped or merged. If the durable backlog would exceed its
    /// bound, nothing is queued and the error is retryable.
    pub fn commit(&self, commit: StrokeCommit) -> CoreResult<()> {
        let frames = crate::commit::encode_chunks_framed(&commit)?;
        let total: usize = frames.iter().map(|f| f.len() - PREFIX).sum();
        let mut s = lock(&self.state);
        if s.durable_bytes + total > MAX_QUEUED_DURABLE_BYTES {
            return Err(CoreError::ResourceLimit {
                detail: "Durable send backlog is full".into(),
                retryable: true,
            });
        }
        s.durable_bytes += total;
        s.durable.extend(frames);
        Ok(())
    }

    /// The connection reached `welcome`: preview frames handed out from now on are numbered from zero, as the Mac counts them.
    pub fn welcomed(&self) {
        let mut s = lock(&self.state);
        s.welcomed = true;
        s.next_number = 0;
        s.has_previous = false;
        s.recent.clear();
    }

    /// The Mac takes preview frames as datagrams too, each starting with `key`.
    pub fn second_path(&self, key: u64) {
        let mut s = lock(&self.state);
        s.key = Some(key);
        s.has_previous = false;
    }

    /// The Mac takes preview frames by Bluetooth LE too: each payload starts with `key` and holds at most `payload` bytes (the
    /// link's ATT payload, capped at the datagram limit). A `payload` of 0 turns the path off.
    pub fn bluetooth_path(&self, key: u64, payload: u32) {
        let mut s = lock(&self.state);
        s.bluetooth = (payload > 0).then(|| (key, (payload as usize).min(crate::wire::MAX_DATAGRAM as usize)));
        s.recent.clear();
    }

    /// The connection ended: everything queued goes (a kept stroke is sent again at the next welcome), the numbering and the
    /// second path with it.
    pub fn reset(&self) {
        let mut s = lock(&self.state);
        s.preview.clear();
        s.preview_bytes = 0;
        s.durable.clear();
        s.durable_bytes = 0;
        s.welcomed = false;
        s.next_number = 0;
        s.key = None;
        s.has_previous = false;
        s.bluetooth = None;
        s.recent.clear();
    }

    /// The next thing to send: preview first, then durable chunks; None when nothing is queued.
    pub fn pop(&self) -> Option<InkSend> {
        let mut s = lock(&self.state);
        if let Some(item) = s.preview.pop_front() {
            s.preview_bytes -= item.size();
            let mut bytes = item.bytes;
            let stream_len = bytes.len();
            let mut datagram_len = 0;
            let mut bluetooth_len = 0;
            let mut numbered = None;
            if s.welcomed {
                let number = s.next_number;
                numbered = Some(number);
                s.next_number = number.wrapping_add(1);
                if let Some(key) = s.key {
                    let st = &mut *s;
                    st.scratch.clear();
                    st.scratch.extend_from_slice(&bytes[PREFIX..]);
                    let paired = st.has_previous
                        && write_datagram(
                            &mut bytes,
                            key,
                            number.wrapping_sub(1),
                            &[&st.previous, &st.scratch],
                        );
                    if paired || write_datagram(&mut bytes, key, number, &[&st.scratch]) {
                        datagram_len = bytes.len() - stream_len;
                    }
                    std::mem::swap(&mut st.previous, &mut st.scratch);
                    st.has_previous = true;
                }
                if let Some((key, payload)) = s.bluetooth {
                    let st = &mut *s;
                    let mut frame = if st.recent.len() >= DATAGRAM_FRAMES {
                        st.recent.pop_front().unwrap_or_default()
                    } else {
                        Vec::new()
                    };
                    frame.clear();
                    frame.extend_from_slice(&bytes[PREFIX..stream_len]);
                    st.recent.push_back(frame);
                    // As many of the latest frames as fit, newest last.
                    let mut size = DATAGRAM_HEADER;
                    let mut take = 0;
                    for f in st.recent.iter().rev() {
                        if size + 2 + f.len() > payload {
                            break;
                        }
                        size += 2 + f.len();
                        take += 1;
                    }
                    let frames: Vec<&[u8]> = st.recent.iter().skip(st.recent.len() - take).map(Vec::as_slice).collect();
                    let before = bytes.len();
                    if take > 0 && write_datagram(&mut bytes, key, number.wrapping_sub(take as u32 - 1), &frames) {
                        bluetooth_len = bytes.len() - before;
                    } else {
                        st.bluetooth_skipped += 1;
                    }
                }
            }
            return Some(InkSend {
                bytes,
                stream_len: stream_len as u32,
                datagram_len: datagram_len as u32,
                body: item.body,
                queued_preview: s.preview_bytes as u64,
                number: numbered,
                bluetooth_len: bluetooth_len as u32,
            });
        }
        let bytes = s.durable.pop_front()?;
        s.durable_bytes -= bytes.len() - PREFIX;
        Some(InkSend {
            stream_len: bytes.len() as u32,
            bytes,
            datagram_len: 0,
            body: 0,
            queued_preview: 0,
            number: None,
            bluetooth_len: 0,
        })
    }

    pub fn queued_preview_bytes(&self) -> u64 {
        lock(&self.state).preview_bytes as u64
    }

    pub fn queued_durable_bytes(&self) -> u64 {
        lock(&self.state).durable_bytes as u64
    }

    /// Preview frames discarded under pressure since creation (merged frames are not drops).
    pub fn dropped_preview_frames(&self) -> u64 {
        lock(&self.state).dropped
    }

    /// Frames too large for one Bluetooth payload since creation; they went by the other paths only.
    pub fn bluetooth_skipped_frames(&self) -> u64 {
        lock(&self.state).bluetooth_skipped
    }
}

fn item(bytes: Vec<u8>, body: u8, stroke: &InkStroke, ids: &[u8; 48]) -> Queued {
    let mut id = [0u8; 16];
    id.copy_from_slice(&ids[32..]);
    Queued {
        bytes,
        body,
        stroke: id,
        epoch: stroke.epoch,
        first: 0,
        count: 0,
        mask: stroke.mask,
    }
}
