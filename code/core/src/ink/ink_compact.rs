//! Bluetooth ink v1, compact frames: the third path's payload.
//!
//! A preview frame on the connection stands alone: 68 bytes of header (kind, epoch, the note, sheet and stroke IDs, sent time,
//! sequence) before a body that, for one pen sample, is 31 bytes. A Bluetooth LE link carries far less than Wi-Fi, so its copy
//! says what a stroke's frames share once per write, and each frame adds only what changed. Nothing is rounded: the Mac rebuilds
//! every frame byte for byte and races it as before.
//!
//! One write: key u64 BE, first frame number u32 BE, then what the frames share (epoch u32 LE, the three IDs), then the running
//! values before the first frame (sent ms u64, sequence u32, next sample index u32, channel mask u8, little-endian), then one
//! item per frame, numbered on from the first. An item is a flags byte (bits 0 to 2 the body kind, [`RUN`], [`ABSOLUTE`]); the
//! sent time as one byte of milliseconds after the running one, the sequence being the running one plus one (or, with
//! `ABSOLUTE`, both in full); then the body: with `RUN`, a Samples frame that follows on from the running index with the
//! running channels, as a count byte and the sample values alone; otherwise a u16 length and the body as it is.
//!
//! The phone's core writes one frame a payload ([`Compact::payload`]), each with the running values of the frame before it, so
//! the phone's carrier packs consecutive frames into one write by keeping the first payload whole and adding only the item of
//! each one after it ([`HEAD`] bytes in), as long as the shared part ([`SAME`] bytes after [`KEYED`]) is the same. The apps
//! read those sizes and the characteristic's UUID from [`bluetooth_ink_layout`].
#![deny(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    clippy::cast_possible_wrap
)]
use crate::ink::preview::{
    BODY_SAMPLES, HEADER, KIND_PREVIEW, PREVIEW_PROTOCOL_VERSION, Reader, SAMPLES_FIXED,
};

/// Key u64 and first frame number u32 in front of a payload.
pub(crate) const KEYED: usize = 12;
/// What the frames of one write share: epoch and the three IDs.
pub(crate) const SAME: usize = 52;
/// The running values before the first item.
const RUNNING: usize = 17;
/// Everything in front of a payload's first item.
pub(crate) const HEAD: usize = KEYED + SAME + RUNNING;
/// Item flag: a Samples frame that follows on (count u8, then the values).
const RUN: u8 = 0x08;
/// Item flag: sent ms u64 and sequence u32 in full.
const ABSOLUTE: u8 = 0x10;
/// The most frames one payload may hold.
pub(crate) const MAX_FRAMES: usize = 64;

#[derive(Clone, Copy, Debug, PartialEq)]
struct Running {
    sent_ms: u64,
    sequence: u32,
    next: u32,
    mask: u8,
}

/// A preview frame's parts, when its bytes are in the one form this layout rebuilds.
struct Parts<'a> {
    kind: u8,
    same: [u8; SAME],
    sent_ms: u64,
    sequence: u32,
    /// The body's length, which an item writes as a u16: a longer body is not a frame this layout rebuilds.
    length: u16,
    body: &'a [u8],
}

fn le32(b: &[u8]) -> u32 {
    u32::from_le_bytes([b[0], b[1], b[2], b[3]])
}

fn le64(b: &[u8]) -> u64 {
    let mut v = [0u8; 8];
    v.copy_from_slice(&b[..8]);
    u64::from_le_bytes(v)
}

fn parts(frame: &[u8]) -> Option<Parts<'_>> {
    if frame.len() < HEADER
        || frame[0] != KIND_PREVIEW
        || frame[1] != PREVIEW_PROTOCOL_VERSION
        || frame[2] > 7
        || frame[3] != 0
    {
        return None;
    }
    let length = u16::try_from(frame.len() - HEADER).ok()?;
    let mut same = [0u8; SAME];
    same[..36].copy_from_slice(&frame[4..40]);
    same[36..].copy_from_slice(&frame[52..68]);
    Some(Parts {
        kind: frame[2],
        same,
        sent_ms: le64(&frame[40..48]),
        sequence: le32(&frame[48..52]),
        length,
        body: &frame[HEADER..],
    })
}

fn channels(mask: u8) -> usize {
    4 + usize::from(mask & 1 != 0) + usize::from(mask & 2 != 0)
}

/// A Samples body's first index, count and channel mask, when the body is exactly its head and that many values.
fn samples(kind: u8, body: &[u8]) -> Option<(u32, u16, u8)> {
    if kind != BODY_SAMPLES || body.len() < SAMPLES_FIXED {
        return None;
    }
    let count = u16::from_le_bytes([body[4], body[5]]);
    let mask = body[6];
    (mask <= 3 && body.len() == SAMPLES_FIXED + usize::from(count) * channels(mask) * 4)
        .then_some((le32(body), count, mask))
}

fn after(running: Running, kind: u8, body: &[u8], sent_ms: u64, sequence: u32) -> Running {
    let s = samples(kind, body);
    Running {
        sent_ms,
        sequence,
        next: s.map_or(running.next, |(first, count, _)| {
            first.wrapping_add(u32::from(count))
        }),
        mask: s.map_or(running.mask, |(_, _, mask)| mask),
    }
}

fn put_head(out: &mut Vec<u8>, key: u64, first: u32, same: &[u8; SAME], r: Running) {
    out.extend_from_slice(&key.to_be_bytes());
    out.extend_from_slice(&first.to_be_bytes());
    out.extend_from_slice(same);
    out.extend_from_slice(&r.sent_ms.to_le_bytes());
    out.extend_from_slice(&r.sequence.to_le_bytes());
    out.extend_from_slice(&r.next.to_le_bytes());
    out.push(r.mask);
}

/// Appends the frame's item, the running values being `r`; returns them after it.
fn put_item(out: &mut Vec<u8>, p: &Parts, r: Running) -> Running {
    // A run's count is one byte: from 1 to 255 samples that follow on.
    let run = samples(p.kind, p.body)
        .filter(|&(first, count, mask)| first == r.next && mask == r.mask && count > 0)
        .and_then(|(_, count, _)| u8::try_from(count).ok());
    // The time since the frame before is one byte when it fits one and the sequence is the next.
    let late = u8::try_from(p.sent_ms.wrapping_sub(r.sent_ms))
        .ok()
        .filter(|_| p.sent_ms >= r.sent_ms && p.sequence == r.sequence.wrapping_add(1));
    let absolute = late.is_none();
    out.push(p.kind | if run.is_some() { RUN } else { 0 } | if absolute { ABSOLUTE } else { 0 });
    match late {
        Some(late) => out.push(late),
        None => {
            out.extend_from_slice(&p.sent_ms.to_le_bytes());
            out.extend_from_slice(&p.sequence.to_le_bytes());
        }
    }
    match run {
        Some(count) => {
            out.push(count);
            out.extend_from_slice(&p.body[SAMPLES_FIXED..]);
        }
        None => {
            out.extend_from_slice(&p.length.to_le_bytes());
            out.extend_from_slice(p.body);
        }
    }
    after(r, p.kind, p.body, p.sent_ms, p.sequence)
}

/// The running values a frame with nothing before it starts from: its own, so its item is as short as one that follows on.
fn fresh(p: &Parts) -> Running {
    let s = samples(p.kind, p.body);
    Running {
        sent_ms: p.sent_ms,
        sequence: p.sequence.wrapping_sub(1),
        next: s.map_or(0, |(first, _, _)| first),
        mask: s.map_or(0, |(_, _, mask)| mask),
    }
}

/// The phone's side: one payload a frame, each starting from the running values the frame before it left.
#[derive(Default)]
pub(crate) struct Compact {
    last: Option<([u8; SAME], Running)>,
}

impl Compact {
    /// Appends `frame`'s payload (frame number `number`) to `out`. False, with nothing written, when the frame is not a preview
    /// frame this layout rebuilds or its payload would be longer than `limit`.
    pub(crate) fn payload(
        &mut self,
        out: &mut Vec<u8>,
        key: u64,
        number: u32,
        frame: &[u8],
        limit: usize,
    ) -> bool {
        let Some(p) = parts(frame) else { return false };
        let r = match self.last {
            Some((same, r)) if same == p.same => r,
            _ => fresh(&p),
        };
        let start = out.len();
        put_head(out, key, number, &p.same, r);
        let then = put_item(out, &p, r);
        if out.len() - start > limit {
            out.truncate(start);
            return false;
        }
        self.last = Some((p.same, then));
        true
    }

    pub(crate) fn reset(&mut self) {
        self.last = None;
    }
}

/// One write holding `frames`, numbered on from `first`. None when there is no frame, more than [`MAX_FRAMES`], a frame is
/// not a preview frame this layout rebuilds, or they do not share their epoch and IDs.
pub(crate) fn write(key: u64, first: u32, frames: &[&[u8]]) -> Option<Vec<u8>> {
    if frames.is_empty() || frames.len() > MAX_FRAMES {
        return None;
    }
    let p = parts(frames[0])?;
    let mut r = fresh(&p);
    let mut out = Vec::with_capacity(HEAD + frames.iter().map(|f| f.len()).sum::<usize>());
    put_head(&mut out, key, first, &p.same, r);
    for f in frames {
        let q = parts(f)?;
        if q.same != p.same {
            return None;
        }
        r = put_item(&mut out, &q, r);
    }
    Some(out)
}

/// A payload's key, first frame number and frames, each rebuilt as it went on the connection. None when it does not read.
pub(crate) fn read(payload: &[u8]) -> Option<(u64, u32, Vec<Vec<u8>>)> {
    if payload.len() <= HEAD {
        return None;
    }
    let mut key = [0u8; 8];
    key.copy_from_slice(&payload[..8]);
    let first = u32::from_be_bytes([payload[8], payload[9], payload[10], payload[11]]);
    let same = &payload[KEYED..KEYED + SAME];
    let at = KEYED + SAME;
    let mut r = Running {
        sent_ms: le64(&payload[at..]),
        sequence: le32(&payload[at + 8..]),
        next: le32(&payload[at + 12..]),
        mask: payload[at + 16],
    };
    let mut rest = Reader::new(&payload[HEAD..]);
    let mut frames = Vec::new();
    loop {
        if rest.remaining() == 0 {
            break;
        }
        let flags = rest.u8().ok()?;
        if flags & !(7 | RUN | ABSOLUTE) != 0 || frames.len() >= MAX_FRAMES {
            return None;
        }
        let kind = flags & 7;
        let (sent_ms, sequence) = if flags & ABSOLUTE != 0 {
            let b = rest.take(12).ok()?;
            (le64(b), le32(&b[8..]))
        } else {
            (
                r.sent_ms.wrapping_add(u64::from(rest.u8().ok()?)),
                r.sequence.wrapping_add(1),
            )
        };
        let mut frame = Vec::with_capacity(HEADER + SAMPLES_FIXED + 24);
        frame.extend_from_slice(&[KIND_PREVIEW, PREVIEW_PROTOCOL_VERSION, kind, 0]);
        frame.extend_from_slice(&same[..36]);
        frame.extend_from_slice(&sent_ms.to_le_bytes());
        frame.extend_from_slice(&sequence.to_le_bytes());
        frame.extend_from_slice(&same[36..]);
        if flags & RUN != 0 {
            let count = rest.u8().ok()?;
            if kind != BODY_SAMPLES || count == 0 || r.mask > 3 {
                return None;
            }
            frame.extend_from_slice(&r.next.to_le_bytes());
            frame.extend_from_slice(&u16::from(count).to_le_bytes());
            frame.push(r.mask);
            frame.extend_from_slice(rest.take(usize::from(count) * channels(r.mask) * 4).ok()?);
        } else {
            let n = rest.take(2).ok()?;
            frame.extend_from_slice(
                rest.take(usize::from(u16::from_le_bytes([n[0], n[1]])))
                    .ok()?,
            );
        }
        r = after(r, kind, &frame[HEADER..], sent_ms, sequence);
        frames.push(frame);
    }
    Some((u64::from_be_bytes(key), first, frames))
}

/// The characteristic inside each connection's service that the Mac takes payloads on (write without response).
const CHARACTERISTIC: &str = "53796e63-0001-4b8a-9c1e-6c6976652d69";
/// Bluetooth only: the service a Mac with a paired phone advertises, and its characteristic to read for the number (u16, little-endian)
/// of the channel that carries the link itself.
const LINK_SERVICE: &str = "53796e63-0002-4b8a-9c1e-6c6976652d69";
const LINK_CHANNEL: &str = "53796e63-0003-4b8a-9c1e-6c6976652d69";

/// What both apps need to carry payloads over Bluetooth LE and to pack several into one write.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct BluetoothInkLayout {
    pub characteristic: String,
    /// Bytes of key u64 and first frame number u32 (big-endian) in front of a payload.
    pub header: u32,
    /// Bytes after the header for the epoch and IDs: frames go in one write only when these are the same.
    pub shared: u32,
    /// Bytes in front of a payload's first frame item: the header, the shared part and the running values.
    pub head: u32,
    /// Bluetooth only: the service to look for, and the characteristic in it that says which channel carries the link.
    pub link_service: String,
    pub link_channel: String,
}

#[uniffi::export]
pub fn bluetooth_ink_layout() -> BluetoothInkLayout {
    BluetoothInkLayout {
        characteristic: CHARACTERISTIC.into(),
        header: crate::shown_u32(KEYED),
        shared: crate::shown_u32(SAME),
        head: crate::shown_u32(HEAD),
        link_service: LINK_SERVICE.into(),
        link_channel: LINK_CHANNEL.into(),
    }
}

/// A Bluetooth LE payload of live ink, read: its key, the number of its first frame, and its frames as they went on the
/// connection.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct BluetoothInkFrames {
    pub key: u64,
    pub first: u32,
    pub frames: Vec<Vec<u8>>,
}

/// One Bluetooth LE payload holding these preview frames (each as [`crate::encode_preview_frame`] makes it), numbered on from
/// `first`: what the frames share once, then each frame's own part. None when there is no frame, more than 64, or they do not
/// share their epoch, note, sheet and stroke. The phone's [`crate::InkOut`] makes the payloads it sends; this is for tools and
/// tests.
#[uniffi::export]
pub fn encode_bluetooth_ink(key: u64, first: u32, frames: Vec<Vec<u8>>) -> Option<Vec<u8>> {
    let refs: Vec<&[u8]> = frames.iter().map(Vec::as_slice).collect();
    write(key, first, &refs)
}

/// Reads a Bluetooth LE payload of live ink without checking whose it is. None when it does not read. The Mac's
/// [`crate::InkIn::accept_bluetooth`] reads and checks the payloads it takes; this is for tools and tests.
#[uniffi::export]
pub fn decode_bluetooth_ink(payload: Vec<u8>) -> Option<BluetoothInkFrames> {
    read(&payload).map(|(key, first, frames)| BluetoothInkFrames { key, first, frames })
}
