//! Live ink in (deepen-link I.2): the Mac's one object for live ink bytes, from any path.
//!
//! Preview frames arrive on the connection (always, in order) and, when they are on, as datagrams of the second path and as
//! Bluetooth LE payloads of the third (Bluetooth ink v1; the same key, the compact layout of `ink_compact.rs`, each frame
//! rebuilt as the connection carries it). Those two come sooner when the
//! connection stalls on a lost packet, but possibly lost, repeated or out of order. Both sides number the preview frames of a
//! connection from zero at `welcome`; each frame is handed on once, in order, from whichever path brings it first. Nothing is
//! dropped by this: the connection delivers every frame eventually. Durable stroke chunks come on the connection only.
//!
//! One call per frame, datagram or payload ([`InkIn::accept_stream`], [`InkIn::accept_datagram`],
//! [`InkIn::accept_bluetooth`]) returns what happened as
//! [`InkEvent`]s. Limits are checked inside. No clocks (callers pass `now_ms`), no sockets, no disk.
//!
//! Wet ink (deepen-link I.3): the samples of each live stroke stay here, and [`InkIn::wet_take`] turns what changed into mesh
//! pieces once per drain. The core tessellates a whole stroke from its samples, so a live stroke is cut into windows: the tail
//! window is tessellated again when samples arrive, and once it reaches 64 samples it is frozen as a finished piece and a new tail
//! starts up to 32 samples back, far enough to cover the start and end tapers, so each piece's tapered ends lie under its
//! neighbour's full-width body and the union looks like one stroke. The cost per update is bounded by the window, not the stroke.
//! The committed stroke is later tessellated whole from disk; the live joins are only a preview.
#![deny(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    clippy::cast_possible_wrap
)]
use crate::{
    Affine, Brush, CoordinateSpace, MarkId, NoteId, PreviewDropReason, SampleChannels, SheetId,
    StrokeMesh, StrokeStyle,
    ink::commit::{KIND_CHUNK, Reassembly, StrokeCommit, chunk_stroke_id},
    ink::mesh::{CurveMemo, default_stroke_style, tessellate_channels_with},
    ink::preview::{
        KIND_PREVIEW, MAX_FRAME_BYTES, PreviewBody, PreviewEvent, PreviewFrame, RecvState,
        decode_frame,
    },
    ink::samples,
    lock,
    model::validation,
};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    sync::{Arc, Mutex},
};

/// Frames past a gap are held while their number is at most this far ahead.
pub(crate) const RACE_WINDOW: u32 = 512;
/// Frames held for a gap, at most.
pub(crate) const RACE_HELD: usize = 64;
/// Frames in one datagram, at most.
pub(crate) const DATAGRAM_FRAMES: usize = 16;
/// The largest datagram taken (the phone sends at most `wire_limits().max_datagram`).
const MAX_DATAGRAM_IN: usize = 1500;

/// The path that brought a preview frame first.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum InkPath {
    /// The connection.
    Stream,
    /// A datagram of the second path (UDP over Wi-Fi).
    Datagram,
    /// A Bluetooth LE payload of the third path.
    Bluetooth,
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum InkEvent {
    StrokeStarted {
        stroke_id: MarkId,
        note_id: NoteId,
        sheet_id: SheetId,
        brush: Brush,
        viewport_revision: u32,
        space: CoordinateSpace,
    },
    /// `count` samples from `first_index` arrived; they are kept here for [`InkIn::wet_take`]. `sent_ms` is the sender's
    /// monotonic time of the frame (earliest merged frame). `frame` is the frame's number in this connection (the phone's
    /// [`crate::InkSend::number`]), None for a frame of another connection; `path` is the path that brought it first.
    SamplesAppended {
        stroke_id: MarkId,
        first_index: u32,
        count: u32,
        sent_ms: u64,
        frame: Option<u32>,
        path: InkPath,
    },
    StrokeEnded {
        stroke_id: MarkId,
        total_samples: u32,
    },
    /// Remove this stroke's preview and never invent its geometry. Once per stroke.
    Dropped {
        stroke_id: MarkId,
        reason: PreviewDropReason,
    },
    HoverMoved {
        note_id: NoteId,
        sheet_id: SheetId,
        x: f32,
        y: f32,
        sent_ms: u64,
    },
    /// A durable stroke arrived whole and verified.
    CommitReady { commit: StrokeCommit },
    /// A chunk of this stroke was refused because another stroke's transfer is open (or it would not fit): the phone is to
    /// send it again later.
    CommitRefused { stroke_id: MarkId },
    /// A frame or chunk that does not read; nothing changed.
    Malformed,
}

/// The window a live stroke is drawn in: the tail is tessellated again until it holds this many samples, then frozen.
pub(crate) const WET_TAIL: usize = 64;
/// How far back, at most, a new tail starts behind a frozen piece.
pub(crate) const WET_OVERLAP: usize = 32;

/// The Mac's viewport a view-relative stroke is placed with: view units are the 4800 x 3000 reference window at `zoom`, from
/// (`left`, `top`). On a page (`unbounded` false) a point left of the paper lands on its left edge.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct WetView {
    pub left: f32,
    pub top: f32,
    pub zoom: f32,
    pub unbounded: bool,
}

impl WetView {
    /// The same arithmetic as the Mac's `Viewport.canvasPoint`, in f32, so the points are the same bits.
    fn canvas(&self, x: f32, y: f32) -> (f32, f32) {
        let cx = self.left + x / self.zoom;
        (
            if self.unbounded || cx >= 0.0 { cx } else { 0.0 },
            self.top + y / self.zoom,
        )
    }
}

/// What changed for one drawn stroke since the last [`InkIn::wet_take`]: pieces frozen since (in order), and the tail as it is
/// now. `work` is the samples tessellated. With `error` the stroke could not be tessellated and is no longer drawn.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct WetUpdate {
    pub stroke_id: MarkId,
    pub frozen: Vec<StrokeMesh>,
    pub tail: Option<StrokeMesh>,
    pub work: u32,
    pub error: Option<String>,
}

/// Samples drawn ahead of a gap (Bluetooth ink v1 K), in the same units as the stroke's own.
#[derive(Default)]
struct Run {
    x: Vec<f32>,
    y: Vec<f32>,
    pressure: Vec<f32>,
    elapsed: Vec<u32>,
}

/// At most this many samples of a stroke are drawn ahead of a gap: the race's window.
pub(crate) const WET_AHEAD: usize = RACE_WINDOW as usize;

/// Whether the Mac draws a live stroke, and how its samples are placed.
#[derive(Clone, Copy)]
enum Drawn {
    /// Not (yet): samples are kept as they came.
    No,
    /// Its samples are canvas units already.
    Canvas,
    /// View-relative, placed with this view.
    View(WetView),
}

/// One live stroke's samples, in canvas units once it is drawn (until then as they came).
struct Wet {
    style: StrokeStyle,
    overlap: f32,
    /// [`Drawn::No`] until the Mac says the stroke is drawn ([`InkIn::wet_begin`]).
    drawn: Drawn,
    x: Vec<f32>,
    y: Vec<f32>,
    pressure: Vec<f32>,
    elapsed: Vec<u32>,
    anchor: usize,
    dirty: bool,
    /// The pressure curve's answers for this stroke: the tail is modelled again on every drain.
    memo: CurveMemo,
    /// Runs of samples past a gap, by their first index (all past `x.len()`), drawn in the tail until the gap fills (K).
    ahead: BTreeMap<u32, Run>,
    ahead_samples: usize,
}

const IDENTITY: Affine = Affine {
    a: 1.0,
    b: 0.0,
    c: 0.0,
    d: 1.0,
    tx: 0.0,
    ty: 0.0,
};

impl Wet {
    fn new(brush: &Brush) -> Wet {
        let style = default_stroke_style(brush.clone());
        let overlap =
            style.size * (style.taper_start_sizes + style.taper_end_sizes) * 1.5 + style.size * 2.0;
        Wet {
            style,
            overlap,
            drawn: Drawn::No,
            x: vec![],
            y: vec![],
            pressure: vec![],
            elapsed: vec![],
            anchor: 0,
            dirty: false,
            memo: CurveMemo::new(),
            ahead: BTreeMap::new(),
            ahead_samples: 0,
        }
    }

    fn is_drawn(&self) -> bool {
        !matches!(self.drawn, Drawn::No)
    }

    fn place(&self, x: f32, y: f32) -> (f32, f32) {
        match self.drawn {
            Drawn::View(v) => v.canvas(x, y),
            Drawn::No | Drawn::Canvas => (x, y),
        }
    }

    /// K: keeps `c`, which starts at sample `first` past a gap, to be drawn now. False (nothing kept) when it would overlap
    /// samples already kept, go back in time against its neighbours, or pass the bound.
    fn ahead(&mut self, first: u32, c: &SampleChannels) -> bool {
        let n =
            c.x.len()
                .min(c.y.len())
                .min(c.pressure.len())
                .min(c.elapsed_ms.len());
        let start = first as usize;
        if n == 0 || start < self.x.len() || self.ahead_samples + n > WET_AHEAD {
            return false;
        }
        let end = start + n;
        let before = self.ahead.range(..first).next_back();
        if let Some((&k, r)) = before
            && (k as usize + r.x.len() > start
                || r.elapsed.last().is_some_and(|&t| t > c.elapsed_ms[0]))
        {
            return false;
        }
        if let Some((&k, r)) = self.ahead.range(first..).next()
            && (end > k as usize || r.elapsed.first().is_some_and(|&t| t < c.elapsed_ms[n - 1]))
        {
            return false;
        }
        if before.is_none() && self.elapsed.last().is_some_and(|&t| t > c.elapsed_ms[0]) {
            return false;
        }
        let mut run = Run::default();
        for i in 0..n {
            let (x, y) = self.place(c.x[i], c.y[i]);
            run.x.push(x);
            run.y.push(y);
        }
        run.pressure.extend_from_slice(&c.pressure[..n]);
        run.elapsed.extend_from_slice(&c.elapsed_ms[..n]);
        self.ahead.insert(first, run);
        self.ahead_samples += n;
        self.dirty |= self.is_drawn();
        true
    }

    /// K: runs the stroke's own samples now reach are no longer ahead (they were the same samples).
    fn settle(&mut self) {
        let len = self.x.len();
        while let Some((&k, r)) = self.ahead.first_key_value() {
            if (k as usize) >= len {
                break;
            }
            let covered = (len - k as usize).min(r.x.len());
            let mut r = self.ahead.remove(&k).unwrap_or_default();
            self.ahead_samples -= r.x.len();
            if covered < r.x.len() {
                r.x.drain(..covered);
                r.y.drain(..covered);
                r.pressure.drain(..covered);
                r.elapsed.drain(..covered);
                self.ahead_samples += r.x.len();
                #[expect(
                    clippy::cast_possible_truncation,
                    reason = "covered <= r.x.len() <= WET_AHEAD (512): Wet::ahead keeps no more samples ahead than that"
                )]
                let rest = k + covered as u32;
                self.ahead.insert(rest, r);
            }
        }
    }

    fn append(&mut self, c: &SampleChannels) {
        let n =
            c.x.len()
                .min(c.y.len())
                .min(c.pressure.len())
                .min(c.elapsed_ms.len());
        for i in 0..n {
            let (x, y) = self.place(c.x[i], c.y[i]);
            self.x.push(x);
            self.y.push(y);
        }
        self.pressure.extend_from_slice(&c.pressure[..n]);
        self.elapsed.extend_from_slice(&c.elapsed_ms[..n]);
        self.dirty |= n > 0 && self.is_drawn();
        if !self.ahead.is_empty() {
            self.settle();
        }
    }

    fn begin(&mut self, view: Option<WetView>) {
        if self.is_drawn() {
            return;
        }
        if let Some(v) = view {
            for i in 0..self.x.len() {
                (self.x[i], self.y[i]) = v.canvas(self.x[i], self.y[i]);
            }
            for r in self.ahead.values_mut() {
                for i in 0..r.x.len() {
                    (r.x[i], r.y[i]) = v.canvas(r.x[i], r.y[i]);
                }
            }
        }
        self.drawn = view.map_or(Drawn::Canvas, Drawn::View);
        self.dirty = !self.x.is_empty() || !self.ahead.is_empty();
    }

    /// The mesh of samples `from..to`, and with `ahead` every run past a gap after them, joined by straight segments (K).
    fn piece(&mut self, from: usize, to: usize, ahead: bool) -> crate::CoreResult<StrokeMesh> {
        let mut channels = SampleChannels {
            x: self.x[from..to].to_vec(),
            y: self.y[from..to].to_vec(),
            pressure: self.pressure[from..to].to_vec(),
            elapsed_ms: self.elapsed[from..to].to_vec(),
            tilt: None,
            orientation: None,
        };
        if ahead {
            for r in self.ahead.values() {
                channels.x.extend_from_slice(&r.x);
                channels.y.extend_from_slice(&r.y);
                channels.pressure.extend_from_slice(&r.pressure);
                channels.elapsed_ms.extend_from_slice(&r.elapsed);
            }
        }
        samples::validate(&channels)?;
        tessellate_channels_with(&channels, &self.style, &IDENTITY, &mut self.memo)
    }

    fn look_back(&self, end: usize) -> usize {
        let (mut i, mut distance, mut steps) = (end - 1, 0f32, 0);
        while i > 0 && steps < WET_OVERLAP && distance < self.overlap {
            distance += (self.x[i] - self.x[i - 1]).hypot(self.y[i] - self.y[i - 1]);
            i -= 1;
            steps += 1;
        }
        i
    }

    /// Tessellates whatever is new: pieces frozen on the way, then the tail. Only samples with none missing before them are
    /// frozen; the tail runs on through any samples ahead of a gap (K).
    fn rebuild(
        &mut self,
        frozen: &mut Vec<StrokeMesh>,
    ) -> crate::CoreResult<(Option<StrokeMesh>, u32)> {
        self.dirty = false;
        if self.x.is_empty() && self.ahead.is_empty() {
            return Ok((None, 0));
        }
        let mut work = 0;
        while self.x.len() - self.anchor > WET_TAIL {
            let end = self.anchor + WET_TAIL;
            frozen.push(self.piece(self.anchor, end, false)?);
            work += WET_TAIL;
            self.anchor = self.look_back(end);
        }
        let tail = self.piece(self.anchor, self.x.len(), true)?;
        work += self.x.len() - self.anchor + self.ahead_samples;
        Ok((Some(tail), crate::shown_u32(work)))
    }
}

/// Splits a datagram's payload (after its key): the first frame's number (u32 BE), then frames each with a u16 BE length.
/// None when it does not read: shorter than 6 bytes, an empty frame, a frame past the end, more than 16 frames, no frame.
pub(crate) fn parse_datagram(payload: &[u8]) -> Option<(u32, Vec<&[u8]>)> {
    if payload.len() < 6 {
        return None;
    }
    let first = u32::from_be_bytes([payload[0], payload[1], payload[2], payload[3]]);
    let mut at = 4;
    let mut frames = Vec::new();
    while at < payload.len() {
        if at + 2 > payload.len() {
            return None;
        }
        let n = usize::from(u16::from_be_bytes([payload[at], payload[at + 1]]));
        at += 2;
        if n < 1 || at + n > payload.len() || frames.len() >= DATAGRAM_FRAMES {
            return None;
        }
        frames.push(&payload[at..at + n]);
        at += n;
    }
    (!frames.is_empty()).then_some((first, frames))
}

/// Whether frame `a` comes before frame `b`. Numbers wrap like the phone's u32 counter, so "before" is less than half the
/// range behind.
pub(crate) fn before(a: u32, b: u32) -> bool {
    b.wrapping_sub(a).wrapping_sub(1) < u32::MAX / 2
}

/// A frame of the race, read once when it arrives.
enum Raced {
    Preview(Box<PreviewFrame>),
    /// A preview frame that does not read.
    Unreadable,
    /// Not a preview frame: it holds its number and nothing is handed on.
    Other,
}

impl Raced {
    fn read(bytes: &[u8]) -> Raced {
        if bytes.first() != Some(&KIND_PREVIEW) {
            return Raced::Other;
        }
        decode_frame(bytes).map_or(Raced::Unreadable, |f| Raced::Preview(Box::new(f)))
    }
}

/// The ordering of the paths.
#[derive(Default)]
struct Race {
    /// The next frame to hand on.
    next: u32,
    /// Preview frames read from the connection so far.
    streamed: u32,
    /// Frames past a gap, with the path that brought them.
    early: HashMap<u32, (Raced, InkPath)>,
    /// Frames past a gap whose samples are already drawn and reported (K): handed on later in order, quietly.
    shown: HashSet<u32>,
    from_datagrams: u64,
    from_bluetooth: u64,
}

impl Race {
    fn count(&mut self, path: InkPath) {
        match path {
            InkPath::Datagram => self.from_datagrams += 1,
            InkPath::Bluetooth => self.from_bluetooth += 1,
            InkPath::Stream => {}
        }
    }
}

struct InState {
    recv: RecvState,
    wet: HashMap<MarkId, Wet>,
    reassembly: Reassembly,
    race: Race,
    /// The connection's epoch: only its preview frames take part in the race.
    epoch: u32,
    /// The connection's key for datagrams and Bluetooth payloads; 0 takes none.
    key: u64,
    /// The number of the frame being handed to the receiver and the path that brought it; None outside the race.
    current: Option<(u32, InkPath)>,
}

impl InState {
    /// The receiver's events, handed on; a live stroke's samples are kept for its wet ink instead of going out.
    fn absorb(&mut self, events: Vec<PreviewEvent>, out: &mut Vec<InkEvent>) {
        // A frame drawn ahead of a gap (K) was reported then: in order now, its samples join the stroke's own and nothing is said.
        let shown = self
            .current
            .is_some_and(|(n, _)| self.race.shown.remove(&n));
        for e in events {
            if shown
                && let PreviewEvent::SamplesAppended {
                    stroke_id,
                    channels,
                    ..
                } = &e
            {
                if let Some(w) = self.wet.get_mut(stroke_id) {
                    w.append(channels);
                }
                continue;
            }
            out.push(match e {
                PreviewEvent::StrokeStarted {
                    stroke_id,
                    note_id,
                    sheet_id,
                    brush,
                    viewport_revision,
                    space,
                } => {
                    self.wet.insert(stroke_id.clone(), Wet::new(&brush));
                    InkEvent::StrokeStarted {
                        stroke_id,
                        note_id,
                        sheet_id,
                        brush,
                        viewport_revision,
                        space,
                    }
                }
                PreviewEvent::SamplesAppended {
                    stroke_id,
                    first_index,
                    channels,
                    sent_ms,
                } => {
                    if let Some(w) = self.wet.get_mut(&stroke_id) {
                        w.append(&channels);
                    }
                    #[expect(
                        clippy::cast_possible_truncation,
                        reason = "RecvState::handle appends only while next_index + count <= MAX_PREVIEW_SAMPLES (1,000,000)"
                    )]
                    let count = channels.x.len() as u32;
                    InkEvent::SamplesAppended {
                        stroke_id,
                        first_index,
                        count,
                        sent_ms,
                        frame: self.current.map(|(n, _)| n),
                        path: self.current.map_or(InkPath::Stream, |(_, p)| p),
                    }
                }
                PreviewEvent::StrokeEnded {
                    stroke_id,
                    total_samples,
                } => InkEvent::StrokeEnded {
                    stroke_id,
                    total_samples,
                },
                PreviewEvent::Dropped { stroke_id, reason } => {
                    self.wet.remove(&stroke_id);
                    InkEvent::Dropped { stroke_id, reason }
                }
                PreviewEvent::HoverMoved {
                    note_id,
                    sheet_id,
                    x,
                    y,
                    sent_ms,
                } => InkEvent::HoverMoved {
                    note_id,
                    sheet_id,
                    x,
                    y,
                    sent_ms,
                },
            });
        }
    }

    /// Gives a frame to the receiver.
    fn deliver(&mut self, frame: Raced, now_ms: u64, out: &mut Vec<InkEvent>) {
        match frame {
            Raced::Preview(f) => {
                let events = self.recv.handle(*f, now_ms);
                self.absorb(events, out);
            }
            Raced::Unreadable => out.push(InkEvent::Malformed),
            Raced::Other => {}
        }
    }

    /// A frame of the race, numbered `number`, brought first by `path`.
    fn numbered(
        &mut self,
        frame: Raced,
        number: u32,
        path: InkPath,
        now_ms: u64,
        out: &mut Vec<InkEvent>,
    ) {
        self.current = Some((number, path));
        self.deliver(frame, now_ms, out);
        self.current = None;
    }

    /// Hands on the frames held for the gap that just closed.
    fn drain(&mut self, now_ms: u64, out: &mut Vec<InkEvent>) {
        while let Some((frame, path)) = self.race.early.remove(&self.race.next) {
            let number = self.race.next;
            self.race.next = number.wrapping_add(1);
            if !self.race.shown.contains(&number) {
                self.race.count(path);
            }
            self.numbered(frame, number, path, now_ms, out);
        }
    }

    fn stream(&mut self, bytes: &[u8], now_ms: u64) -> Vec<InkEvent> {
        let mut out = vec![];
        if bytes.len() > MAX_FRAME_BYTES {
            out.push(InkEvent::Malformed);
            return out;
        }
        match bytes.first() {
            Some(&KIND_PREVIEW) => {
                // A frame of another connection (an older one still draining) is the receiver's to ignore; it is not counted.
                let other = bytes.len() >= 8
                    && u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]) != self.epoch;
                if other {
                    self.deliver(Raced::read(bytes), now_ms, &mut out);
                    return out;
                }
                let seq = self.race.streamed;
                self.race.streamed = seq.wrapping_add(1);
                if before(seq, self.race.next) {
                    return out; // a datagram brought it first
                }
                self.race.next = seq.wrapping_add(1);
                let next = self.race.next;
                self.race.early.retain(|&k, _| !before(k, next));
                // A frame drawn ahead whose stream copy comes now is handed on quietly here; any older mark has no frame left.
                self.race.shown.retain(|&k| !before(k, seq));
                self.numbered(Raced::read(bytes), seq, InkPath::Stream, now_ms, &mut out);
                self.drain(now_ms, &mut out);
            }
            Some(&KIND_CHUNK) => match self.reassembly.accept(bytes, now_ms) {
                Ok(Some(commit)) => out.push(InkEvent::CommitReady { commit }),
                Ok(None) => {}
                Err(crate::CoreError::ResourceLimit {
                    retryable: true, ..
                }) => match chunk_stroke_id(bytes) {
                    Some(stroke_id) => out.push(InkEvent::CommitRefused { stroke_id }),
                    None => out.push(InkEvent::Malformed),
                },
                Err(_) => out.push(InkEvent::Malformed),
            },
            _ => out.push(InkEvent::Malformed),
        }
        out
    }

    /// Whether a datagram or Bluetooth payload is this connection's: its length and its key.
    fn keyed(&self, bytes: &[u8]) -> bool {
        if bytes.len() <= 8 || bytes.len() > MAX_DATAGRAM_IN || self.key == 0 {
            return false;
        }
        let mut key = [0u8; 8];
        key.copy_from_slice(&bytes[..8]);
        u64::from_be_bytes(key) == self.key
    }

    /// Frame `seq` from a datagram or a Bluetooth payload (`path`): handed on when it is the next, held when it is past a gap,
    /// and its samples drawn at once when they may be (K).
    fn raced(&mut self, seq: u32, f: &[u8], path: InkPath, now_ms: u64, out: &mut Vec<InkEvent>) {
        if before(seq, self.race.next) {
            return;
        }
        if seq == self.race.next {
            self.race.next = seq.wrapping_add(1);
            if !self.race.shown.contains(&seq) {
                self.race.count(path);
            }
            self.numbered(Raced::read(f), seq, path, now_ms, out);
            self.drain(now_ms, out);
        } else if seq.wrapping_sub(self.race.next) <= RACE_WINDOW {
            let frame = Raced::read(f);
            if let Raced::Preview(read) = &frame
                && !self.race.shown.contains(&seq)
            {
                self.ahead(seq, read, path, out);
            }
            if self.race.early.len() < RACE_HELD {
                self.race.early.entry(seq).or_insert((frame, path));
            }
        }
    }

    /// K: a Samples frame past a gap whose stroke is drawing and whose samples could follow is drawn now and reported, once.
    fn ahead(&mut self, seq: u32, frame: &PreviewFrame, path: InkPath, out: &mut Vec<InkEvent>) {
        if !self.recv.may_draw_ahead(frame) {
            return;
        }
        let (
            Some(stroke_id),
            PreviewBody::Samples {
                first_index,
                channels,
            },
        ) = (&frame.stroke_id, &frame.body)
        else {
            return;
        };
        let Some(w) = self.wet.get_mut(stroke_id) else {
            return;
        };
        if !w.ahead(*first_index, channels) {
            return;
        }
        self.race.shown.insert(seq);
        self.race.count(path);
        #[expect(
            clippy::cast_possible_truncation,
            reason = "RecvState::may_draw_ahead passed above: first_index + count <= MAX_PREVIEW_SAMPLES (1,000,000)"
        )]
        let count = channels.x.len() as u32;
        out.push(InkEvent::SamplesAppended {
            stroke_id: stroke_id.clone(),
            first_index: *first_index,
            count,
            sent_ms: frame.sent_ms,
            frame: Some(seq),
            path,
        });
    }

    fn datagram(&mut self, datagram: &[u8], now_ms: u64) -> Vec<InkEvent> {
        let mut out = vec![];
        if !self.keyed(datagram) {
            return out;
        }
        // Anything malformed is ignored: the connection still has it all.
        let Some((first, frames)) = parse_datagram(&datagram[8..]) else {
            return out;
        };
        let mut number = first;
        for f in frames {
            self.raced(number, f, InkPath::Datagram, now_ms, &mut out);
            number = number.wrapping_add(1);
        }
        out
    }

    /// A Bluetooth payload: the compact layout, each frame rebuilt as the connection carries it.
    fn bluetooth(&mut self, payload: &[u8], now_ms: u64) -> Vec<InkEvent> {
        let mut out = vec![];
        if !self.keyed(payload) {
            return out;
        }
        let Some((_, first, frames)) = crate::ink::ink_compact::read(payload) else {
            return out;
        };
        let mut number = first;
        for f in &frames {
            self.raced(number, f, InkPath::Bluetooth, now_ms, &mut out);
            number = number.wrapping_add(1);
        }
        out
    }
}

/// The Mac's live ink input: preview frames from either path, durable chunks from the connection, in arrival order, on one
/// queue. Owns the receiver (`PreviewReceiver`'s rules), the reassembler (`StrokeReassembler`'s) and the ordering of the
/// paths.
#[derive(uniffi::Object)]
pub struct InkIn {
    state: Mutex<InState>,
}

#[uniffi::export]
impl InkIn {
    #[uniffi::constructor]
    pub fn new(epoch: u32) -> Arc<Self> {
        Arc::new(InkIn {
            state: Mutex::new(InState {
                recv: RecvState::new(epoch),
                wet: HashMap::new(),
                reassembly: Reassembly::default(),
                race: Race::default(),
                epoch,
                key: 0,
                current: None,
            }),
        })
    }

    /// One message read from the connection (preview frame or durable chunk, kind byte first).
    pub fn accept_stream(&self, frame: Vec<u8>, now_ms: u64) -> Vec<InkEvent> {
        lock(&self.state).stream(&frame, now_ms)
    }

    /// One datagram of the second path, key first. One that is not this connection's, or does not read, changes nothing.
    pub fn accept_datagram(&self, datagram: Vec<u8>, now_ms: u64) -> Vec<InkEvent> {
        lock(&self.state).datagram(&datagram, now_ms)
    }

    /// One Bluetooth LE payload of the third path: key first, then the compact layout (what its frames share once, then each
    /// frame's own part). One that is not this connection's, or does not read, changes nothing.
    pub fn accept_bluetooth(&self, payload: Vec<u8>, now_ms: u64) -> Vec<InkEvent> {
        lock(&self.state).bluetooth(&payload, now_ms)
    }

    /// Expires live previews with no frame for 5 s, and ended previews 10 s after End.
    pub fn tick(&self, now_ms: u64) -> Vec<InkEvent> {
        let mut s = lock(&self.state);
        let events = s.recv.tick(now_ms);
        let mut out = vec![];
        s.absorb(events, &mut out);
        out
    }

    /// The durable stroke exists: drop its preview (if any) and ignore its late frames.
    pub fn commit(&self, stroke_id: MarkId) -> Vec<InkEvent> {
        if validation::id(stroke_id.as_str()).is_err() {
            return vec![];
        }
        let mut s = lock(&self.state);
        let events = s.recv.commit(&stroke_id);
        let mut out = vec![];
        s.absorb(events, &mut out);
        s.wet.remove(&stroke_id);
        out
    }

    /// A new connection was welcomed (or a disconnect): every preview is dropped (`Reset`), a transfer in progress is
    /// abandoned, the numbering of every path starts again, and `epoch` and the `key` of datagrams and Bluetooth payloads
    /// (0: none) are adopted.
    pub fn reset(&self, epoch: u32, key: u64) -> Vec<InkEvent> {
        let mut s = lock(&self.state);
        s.reassembly.reset();
        s.race = Race::default();
        s.epoch = epoch;
        s.key = key;
        s.wet.clear();
        let events = s.recv.clear(epoch);
        let mut out = vec![];
        s.absorb(events, &mut out);
        out
    }

    pub fn epoch(&self) -> u32 {
        lock(&self.state).recv.epoch()
    }

    /// Frames the datagrams brought before the connection did, since the last reset (for the disconnect line).
    pub fn datagram_frames(&self) -> u64 {
        lock(&self.state).race.from_datagrams
    }

    /// Frames Bluetooth brought before any other path did, since the last reset.
    pub fn bluetooth_frames(&self) -> u64 {
        lock(&self.state).race.from_bluetooth
    }

    /// The Mac draws this stroke (told once, at its start): `view` places a view-relative stroke, None for canvas units.
    /// Samples that came before are kept and drawn with it.
    pub fn wet_begin(&self, stroke_id: MarkId, view: Option<WetView>) {
        if let Some(w) = lock(&self.state).wet.get_mut(&stroke_id) {
            w.begin(view);
        }
    }

    /// The Mac does not draw this stroke (any more): its samples go. The preview itself carries on in the receiver.
    pub fn wet_drop(&self, stroke_id: MarkId) {
        lock(&self.state).wet.remove(&stroke_id);
    }

    /// The samples kept for this live stroke (canvas units once it is drawn), None when none are. For development builds' hitch
    /// recorder, which marks the part of a stroke that arrived during a pause; release builds never call it.
    pub fn wet_samples(&self, stroke_id: MarkId) -> Option<SampleChannels> {
        let s = lock(&self.state);
        let w = s.wet.get(&stroke_id)?;
        Some(SampleChannels {
            x: w.x.clone(),
            y: w.y.clone(),
            pressure: w.pressure.clone(),
            elapsed_ms: w.elapsed.clone(),
            tilt: None,
            orientation: None,
        })
    }

    /// No stroke is drawn any more (the shown note changed); later samples of these strokes are not kept.
    pub fn wet_clear(&self) {
        lock(&self.state).wet.clear();
    }

    /// Once per drain, after every pending frame is accepted: for each drawn stroke with new samples, its newly frozen pieces
    /// and its current tail, as meshes. A stroke that cannot be tessellated is no longer drawn (`error`).
    pub fn wet_take(&self) -> Vec<WetUpdate> {
        let mut s = lock(&self.state);
        let mut out = vec![];
        let mut failed = vec![];
        for (id, w) in s.wet.iter_mut().filter(|(_, w)| w.dirty && w.is_drawn()) {
            let mut frozen = vec![];
            match w.rebuild(&mut frozen) {
                Ok((tail, work)) => out.push(WetUpdate {
                    stroke_id: id.clone(),
                    frozen,
                    tail,
                    work,
                    error: None,
                }),
                Err(e) => {
                    failed.push(id.clone());
                    out.push(WetUpdate {
                        stroke_id: id.clone(),
                        frozen: vec![],
                        tail: None,
                        work: 0,
                        error: Some(e.to_string()),
                    });
                }
            }
        }
        for id in failed {
            s.wet.remove(&id);
        }
        out
    }
}
