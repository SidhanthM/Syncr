//! Live ink in (deepen-link I.2): the Mac's one object for live ink bytes, from either path.
//!
//! Preview frames arrive twice: on the connection (always, in order) and as datagrams of the second path (sooner when the
//! connection stalls on a lost packet, but possibly lost, repeated or out of order). Both sides number the preview frames of a
//! connection from zero at `welcome`; each frame is handed on once, in order, from whichever path brings it first. Nothing is
//! dropped by this: the connection delivers every frame eventually. Durable stroke chunks come on the connection only.
//!
//! One call per frame or datagram ([`InkIn::accept_stream`], [`InkIn::accept_datagram`]) returns what happened as
//! [`InkEvent`]s. Limits are checked inside. No clocks (callers pass `now_ms`), no sockets, no disk.
use crate::{
    Brush, CoordinateSpace, Id, PreviewDropReason, SampleChannels,
    commit::{KIND_CHUNK, Reassembly, StrokeCommit, chunk_stroke_id},
    preview::{KIND_PREVIEW, MAX_FRAME_BYTES, PreviewEvent, RecvState, decode_frame, lock},
    validation,
};
use std::{
    collections::HashMap,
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

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum InkEvent {
    StrokeStarted {
        stroke_id: Id,
        note_id: Id,
        sheet_id: Id,
        brush: Brush,
        viewport_revision: u32,
        space: CoordinateSpace,
    },
    /// `sent_ms` is the sender's monotonic time of the frame (earliest merged frame).
    SamplesAppended {
        stroke_id: Id,
        first_index: u32,
        channels: SampleChannels,
        sent_ms: u64,
    },
    StrokeEnded {
        stroke_id: Id,
        total_samples: u32,
    },
    /// Remove this stroke's preview and never invent its geometry. Once per stroke.
    Dropped {
        stroke_id: Id,
        reason: PreviewDropReason,
    },
    HoverMoved {
        note_id: Id,
        sheet_id: Id,
        x: f32,
        y: f32,
        sent_ms: u64,
    },
    /// A durable stroke arrived whole and verified.
    CommitReady {
        commit: StrokeCommit,
    },
    /// A chunk of this stroke was refused because another stroke's transfer is open (or it would not fit): the phone is to
    /// send it again later.
    CommitRefused {
        stroke_id: Id,
    },
    /// A frame or chunk that does not read; nothing changed.
    Malformed,
}

fn event(e: PreviewEvent) -> InkEvent {
    match e {
        PreviewEvent::StrokeStarted {
            stroke_id,
            note_id,
            sheet_id,
            brush,
            viewport_revision,
            space,
        } => InkEvent::StrokeStarted {
            stroke_id,
            note_id,
            sheet_id,
            brush,
            viewport_revision,
            space,
        },
        PreviewEvent::SamplesAppended {
            stroke_id,
            first_index,
            channels,
            sent_ms,
        } => InkEvent::SamplesAppended {
            stroke_id,
            first_index,
            channels,
            sent_ms,
        },
        PreviewEvent::StrokeEnded {
            stroke_id,
            total_samples,
        } => InkEvent::StrokeEnded {
            stroke_id,
            total_samples,
        },
        PreviewEvent::Dropped { stroke_id, reason } => InkEvent::Dropped { stroke_id, reason },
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

/// The ordering of the two paths. Numbers wrap like the phone's u32 counter.
#[derive(Default)]
struct Race {
    /// The next frame to hand on.
    next: u32,
    /// Preview frames read from the connection so far.
    streamed: u32,
    early: HashMap<u32, Vec<u8>>,
    from_datagrams: u64,
}

struct InState {
    recv: RecvState,
    reassembly: Reassembly,
    race: Race,
    /// The connection's epoch: only its preview frames take part in the race.
    epoch: u32,
    /// The connection's datagram key; 0 takes none.
    key: u64,
}

impl InState {
    fn frame(&mut self, bytes: &[u8], now_ms: u64, out: &mut Vec<InkEvent>) {
        match decode_frame(bytes) {
            Ok(f) => out.extend(self.recv.handle(f, now_ms).into_iter().map(event)),
            Err(_) => out.push(InkEvent::Malformed),
        }
    }

    /// Hands on the frames held for the gap that just closed.
    fn drain(&mut self, now_ms: u64, out: &mut Vec<InkEvent>) {
        while let Some(f) = self.race.early.remove(&self.race.next) {
            self.race.next = self.race.next.wrapping_add(1);
            self.race.from_datagrams += 1;
            if f.first() == Some(&KIND_PREVIEW) {
                self.frame(&f, now_ms, out);
            }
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
                    self.frame(bytes, now_ms, &mut out);
                    return out;
                }
                let seq = self.race.streamed;
                self.race.streamed = seq.wrapping_add(1);
                if seq < self.race.next {
                    return out; // a datagram brought it first
                }
                self.race.next = seq.wrapping_add(1);
                let next = self.race.next;
                self.race.early.retain(|&k, _| k >= next);
                self.frame(bytes, now_ms, &mut out);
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

    fn datagram(&mut self, datagram: &[u8], now_ms: u64) -> Vec<InkEvent> {
        let mut out = vec![];
        if datagram.len() <= 8 || datagram.len() > MAX_DATAGRAM_IN || self.key == 0 {
            return out;
        }
        let mut key = [0u8; 8];
        key.copy_from_slice(&datagram[..8]);
        if u64::from_be_bytes(key) != self.key {
            return out;
        }
        // Anything malformed is ignored: the connection still has it all.
        let Some((first, frames)) = parse_datagram(&datagram[8..]) else {
            return out;
        };
        for (i, f) in frames.into_iter().enumerate() {
            let seq = first.wrapping_add(i as u32);
            if seq < self.race.next {
                continue;
            }
            if seq == self.race.next {
                self.race.next = seq.wrapping_add(1);
                self.race.from_datagrams += 1;
                if f[0] == KIND_PREVIEW {
                    self.frame(f, now_ms, &mut out);
                }
                self.drain(now_ms, &mut out);
            } else if seq - self.race.next <= RACE_WINDOW && self.race.early.len() < RACE_HELD {
                self.race.early.insert(seq, f.to_vec());
            }
        }
        out
    }
}

/// The Mac's live ink input: preview frames from either path, durable chunks from the connection, in arrival order, on one
/// queue. Owns the receiver (`PreviewReceiver`'s rules), the reassembler (`StrokeReassembler`'s) and the ordering of the two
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
                reassembly: Reassembly::default(),
                race: Race::default(),
                epoch,
                key: 0,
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

    /// Expires live previews with no frame for 5 s, and ended previews 10 s after End.
    pub fn tick(&self, now_ms: u64) -> Vec<InkEvent> {
        lock(&self.state)
            .recv
            .tick(now_ms)
            .into_iter()
            .map(event)
            .collect()
    }

    /// The durable stroke exists: drop its preview (if any) and ignore its late frames.
    pub fn commit(&self, stroke_id: Id) -> Vec<InkEvent> {
        if validation::id(&stroke_id).is_err() {
            return vec![];
        }
        lock(&self.state)
            .recv
            .commit(&stroke_id)
            .into_iter()
            .map(event)
            .collect()
    }

    /// A new connection was welcomed (or a disconnect): every preview is dropped (`Reset`), a transfer in progress is
    /// abandoned, the numbering of both paths starts again, and `epoch` and the datagram `key` (0: none) are adopted.
    pub fn reset(&self, epoch: u32, key: u64) -> Vec<InkEvent> {
        let mut s = lock(&self.state);
        s.reassembly.reset();
        s.race = Race::default();
        s.epoch = epoch;
        s.key = key;
        s.recv.clear(epoch).into_iter().map(event).collect()
    }

    pub fn epoch(&self) -> u32 {
        lock(&self.state).recv.epoch()
    }

    /// Frames the datagrams brought before the connection did, since the last reset (for the disconnect line).
    pub fn datagram_frames(&self) -> u64 {
        lock(&self.state).race.from_datagrams
    }
}
