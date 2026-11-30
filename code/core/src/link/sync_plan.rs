//! Note sync policy (deepen-link P.3): which note to ask for, announce and send, on both sides.
//!
//! [`SyncPlan`] decides; the platform does. It lives as long as the app, with a role. Per-connection state is reset by
//! [`SyncPlan::connected`] and [`SyncPlan::closed`]; what must outlive a connection (the "nothing to gain" set) stays.
//!
//! Every event is a method that returns the [`SyncAction`]s the platform should carry out, in order. The plan never blocks and never
//! calls back: work that takes time (reading digests or heads, exporting, merging) is an action that carries a `ticket`, and its
//! result comes back as an event with that ticket. A ticket from before the last `connected` or `closed` is not known any more, so a
//! late result is dropped. Time is `now_ms`, supplied by the caller.
//!
//! An incoming file is the one thing the platform drives in steps of its own: each chunk, the end, then the hash of what it wrote.
//! The plan judges each ([`IncomingStep`]), so it never takes the platform's word that a file is whole; a hash given before the end
//! was accepted is the one call refused by name ([`SyncOrderError`]).
//!
//! The platform keeps sockets, files, hashing, chunk streaming, the disk backlog, the editor, and every executor hop. Transfers are one
//! at a time in each direction. Pushing, delta, the bounce guard and the answer timeout are decided here, once, for both roles.
//! Link v0 peers have no digests: a note is then announced by sequence, and only the phone serves one.
#![deny(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    clippy::cast_possible_wrap
)]
use crate::{
    LinkMessage, LinkRole, LinkTimings, NoteEntry,
    link::incoming::IncomingFile,
    link::link_policy::link_timings,
    link::wire::{
        FileOffer, MAX_FILE_BYTES, MAX_FILE_CHUNK_DATA, MAX_NOTE_TITLE, MAX_TRASH_SENT,
        NOTES_BATCH_BYTES, NOTES_PER_MESSAGE, valid_hex, valid_id,
    },
    lock, shown_u32,
};
use std::{
    collections::{BTreeMap, HashMap, HashSet, VecDeque},
    sync::{Arc, Mutex},
};

/// At most this many notes wait to be sent to the peer.
const MAX_QUEUE: usize = 2_000;
type Heads = HashMap<String, String>;

/// What outlives a connection: per note, the peer's operation set whose copy merged nothing new (the "nothing to gain" set). Plans
/// made for successive connections share one, so a copy that gained nothing is not asked for again on the next connection.
#[derive(uniffi::Object)]
pub struct SyncMemory {
    fruitless: Mutex<HashMap<String, String>>,
}

#[uniffi::export]
impl SyncMemory {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            fruitless: Mutex::new(HashMap::new()),
        })
    }

    /// How many notes are settled.
    pub fn fruitless_count(&self) -> u32 {
        shown_u32(lock(&self.fruitless).len())
    }
}

/// One of this side's own digests, as the platform read it.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct OwnDigest {
    pub id: String,
    pub digest: String,
    pub ops: u64,
}

/// What exporting a note for the peer came to.
#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum ExportResult {
    /// A staged file, `chunks` of the platform's chunk size. `heads`: what this side held per author when it exported.
    Ready {
        seq: u64,
        size: u64,
        sha256: String,
        chunks: u64,
        delta: bool,
        heads: Option<HashMap<String, String>>,
        digest: Option<String>,
    },
    /// A push of nothing: the peer already holds every operation.
    Nothing,
    /// There is no such note.
    Gone,
    Failed {
        reason: String,
    },
}

/// What putting a verified incoming file into the library came to.
#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum ApplyResult {
    /// Installed or merged. `rejected`: operations of the peer's that did not apply. `nothing_new`: nothing applied and something
    /// was rejected, so asking for this operation set again would change nothing.
    Applied {
        seq: u64,
        digest: Option<String>,
        ops: Option<u64>,
        rejected: u32,
        nothing_new: bool,
    },
    /// This side already holds that sequence or a newer one (a link v0 answer).
    Current {
        seq: u64,
    },
    /// A delta merged but left the note short of the peer's, or could not be applied: ask for the whole note.
    DeltaShort,
    /// The editor never went quiet: not a delta that fell short.
    EditorBusy,
    Refused {
        reason: String,
    },
}

/// What a chunk, the end or the hash of an incoming file came to.
#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum IncomingStep {
    /// Not about the file being received (a late chunk of an abandoned transfer, or an answer given twice): do nothing.
    Ignore,
    /// A chunk: write it. The end: every chunk is in, so hash what was written. The hash: it matches, and `actions` merge the
    /// file. `actions` is empty but for the hash.
    Take { actions: Vec<SyncAction> },
    /// The file is refused: delete what was staged of it, then carry out `actions` (the peer is told).
    Refused { actions: Vec<SyncAction> },
}

/// A call made out of its order. Stale and repeated calls are not errors: they are expected, and answered with nothing.
#[derive(Debug, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum SyncOrderError {
    /// `incoming_hashed` for the file being received, before `incoming_end` found it whole.
    #[error("The incoming file has not ended")]
    IncomingNotEnded,
}

/// What the platform is to do next.
#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum SyncAction {
    /// Queue a control message.
    Send { message: LinkMessage },
    /// One log line (the platform adds its own prefix).
    Log { line: String },
    /// Read the digests of these notes (and, when asked, the Recently deleted list) off the link thread, then `digests_read`.
    ReadDigests {
        ticket: u64,
        ids: Vec<String>,
        trash: bool,
    },
    /// Say which of `notes` differ from this side's copy (and are not in this side's Recently deleted), then `compared`.
    /// `from_have`: the one note is the peer's `have`, not a list it announced.
    Compare {
        ticket: u64,
        notes: Vec<NoteEntry>,
        from_have: bool,
    },
    /// Read the newest operation per author this side holds for `id`, then `heads_read`.
    ReadHeads { ticket: u64, id: String },
    /// Stage a copy of `id`, or only what the peer lacks when `base` says what it holds, then `export_done`. `pushed`: unasked.
    Export {
        ticket: u64,
        id: String,
        base: Option<HashMap<String, String>>,
        pushed: bool,
    },
    /// Send the `file` message for the export of `ticket` and start streaming its chunks, then `transfer_sent`.
    Offer {
        ticket: u64,
        offer: FileOffer,
        pushed: bool,
    },
    /// The export of `ticket` will not be sent: delete its file.
    Discard { ticket: u64 },
    /// The outgoing transfer `xfer` is over (confirmed, refused or timed out): stop streaming and delete its file.
    EndTransfer { xfer: i64 },
    /// Stage the incoming file `offer`; chunks follow, each judged by `incoming_chunk`. Failing to, call `incoming_failed`.
    AcceptFile { offer: FileOffer },
    /// Merge the verified incoming file for `offer`, then `applied`.
    Apply { ticket: u64, offer: FileOffer },
    /// The peer confirmed a note with `have`.
    Delivered { id: String, seq: i64 },
    /// A delta pushed unasked was refused: this note must be announced the ordinary way.
    PushRefused { id: String },
}

/// The result of an attempt to push.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PushOutcome {
    pub pushed: bool,
    pub actions: Vec<SyncAction>,
}

struct Outgoing {
    xfer: i64,
    id: String,
    seq: i64,
    heads: Heads,
    pushed: bool,
    sent_at: Option<u64>,
}

struct Exporting {
    ticket: u64,
    id: String,
    base: Option<Heads>,
    pushed: bool,
}

struct Held {
    key: String,
    base: Option<Heads>,
    pushed: bool,
}

struct Verifying {
    offer: FileOffer,
    applying: Option<u64>,
}

struct PendingDigests {
    notes: Vec<NoteEntry>,
    first: bool,
}

#[derive(Default)]
struct PlanState {
    /// What this side holds, as last listed.
    known: BTreeMap<String, NoteEntry>,

    // One connection.
    connected: bool,
    version: i32,
    delta: bool,
    push: bool,
    next_ticket: u64,
    next_xfer: i64,

    // What this side told the peer.
    seen_seq: HashMap<String, i64>,
    announced: HashMap<String, String>,
    confirmed_digest: HashMap<String, String>,
    pending_digests: HashMap<u64, PendingDigests>,
    peer_trash: HashSet<String>,

    // Asking.
    peer_digest: HashMap<String, String>,
    requested: HashMap<String, String>,
    in_stamps: HashMap<String, Vec<u64>>,
    held_in: BTreeMap<String, (NoteEntry, bool)>,
    full_only: HashSet<String>,
    pending_compare: HashMap<u64, (Vec<NoteEntry>, bool)>,
    pending_heads: HashMap<u64, String>,

    // An incoming file.
    inbound: Option<IncomingFile>,
    verifying: Option<Verifying>,

    // Sending.
    queue: VecDeque<String>,
    bases: HashMap<String, Heads>,
    pushing: HashSet<String>,
    push_later: HashSet<String>,
    peer_heads: HashMap<String, Heads>,
    retried: HashSet<String>,
    out_stamps: HashMap<String, Vec<u64>>,
    held_out: BTreeMap<String, Held>,
    confirmed_seq: HashMap<String, i64>,
    exporting: Option<Exporting>,
    active: Option<Outgoing>,
}

#[derive(uniffi::Object)]
pub struct SyncPlan {
    role: LinkRole,
    t: LinkTimings,
    memory: Arc<SyncMemory>,
    state: Mutex<PlanState>,
}

fn send(message: LinkMessage) -> SyncAction {
    SyncAction::Send { message }
}

fn log(line: String) -> SyncAction {
    SyncAction::Log { line }
}

fn entry_key(note: &NoteEntry, peer: Option<&String>) -> String {
    match note.digest.as_ref().or(peer) {
        Some(d) => format!("{}|{}", note.id, d),
        None => format!("{}|{}", note.id, note.seq),
    }
}

#[uniffi::export]
impl SyncPlan {
    /// A plan with the standard timings. `memory` is shared by the plans of successive connections.
    #[uniffi::constructor]
    pub fn new(role: LinkRole, memory: Arc<SyncMemory>) -> Arc<Self> {
        Self::with_timings(role, memory, link_timings())
    }

    #[uniffi::constructor]
    pub fn with_timings(
        role: LinkRole,
        memory: Arc<SyncMemory>,
        timings: LinkTimings,
    ) -> Arc<Self> {
        Arc::new(Self {
            role,
            t: timings,
            memory,
            state: Mutex::new(PlanState::default()),
        })
    }

    // ------------------------------------------------------------------ the connection

    /// A connection reached `welcome` speaking link `version`. `delta`: the peer takes and asks for deltas. `push`: it takes a
    /// delta nobody asked for. Everything per-connection starts clean; what this side holds ([`SyncPlan::local_notes`]) and the
    /// "nothing to gain" set stay.
    pub fn connected(&self, version: i32, delta: bool, push: bool) {
        let mut s = lock(&self.state);
        Self::reset(&mut s);
        s.connected = true;
        s.version = version;
        s.delta = version >= 1 && delta;
        s.push = s.delta && push;
    }

    /// The connection ended. Late results of work started on it are dropped.
    pub fn closed(&self) {
        let mut s = lock(&self.state);
        Self::reset(&mut s);
    }

    // ------------------------------------------------------------------ this side's notes

    /// This side's notes changed. `replace`: `notes` is the whole list (the phone's), not just what changed (the Mac's). `first`:
    /// the whole list goes to the peer (right after `connected`). Otherwise the notes the peer has not been told about go out, as a
    /// push when it can take one, else as an announcement.
    ///
    /// A note is told when its digest differs from the last one announced to, or confirmed by, this peer on this connection, and its
    /// sequence has not gone backwards (a listing that lags a save says nothing new). A note with no digest is told by sequence.
    pub fn local_notes(
        &self,
        notes: Vec<NoteEntry>,
        replace: bool,
        first: bool,
        now_ms: u64,
    ) -> Vec<SyncAction> {
        let _ = now_ms;
        let mut s = lock(&self.state);
        if replace {
            s.known.clear();
            let keep: HashSet<String> = notes.iter().map(|n| n.id.clone()).collect();
            s.seen_seq.retain(|id, _| keep.contains(id));
            s.announced.retain(|id, _| keep.contains(id));
        }
        for n in &notes {
            s.known.insert(n.id.clone(), n.clone());
        }
        if !s.connected || !self.announces(&s) {
            return Vec::new();
        }
        let mut candidates = Vec::new();
        for n in notes {
            if self.role == LinkRole::Mac && s.peer_trash.contains(&n.id) {
                continue;
            }
            if !first {
                let seen = s.seen_seq.get(&n.id).copied();
                let skip = match seen {
                    None => false,
                    Some(last) if n.seq < last => true,
                    Some(last) => n.digest.is_none() && n.seq == last,
                };
                if skip {
                    continue;
                }
            }
            s.seen_seq.insert(n.id.clone(), n.seq);
            candidates.push(n);
        }
        // A note the peer can be pushed is pushed at once, with no digest to read first: that path is a typist's latency.
        if !first && s.push {
            let st = &mut *s;
            candidates.retain(|n| {
                let pushable = st.peer_heads.contains_key(&n.id) && self.push_note(st, &n.id);
                if pushable {
                    st.announced.remove(&n.id);
                }
                !pushable
            });
        }
        if candidates.is_empty() && !first {
            return self.pump(&mut s);
        }
        let mut out = self.begin_tell(&mut s, candidates, first);
        out.extend(self.pump(&mut s));
        out
    }

    /// The digests (and, if it was asked for, the trash) of a `ReadDigests`. A note whose digest could not be read is told without one.
    pub fn digests_read(
        &self,
        ticket: u64,
        digests: Vec<OwnDigest>,
        trash: Option<Vec<String>>,
        now_ms: u64,
    ) -> Vec<SyncAction> {
        let _ = now_ms;
        let mut s = lock(&self.state);
        let Some(pending) = s.pending_digests.remove(&ticket) else {
            return Vec::new();
        };
        let by: HashMap<String, OwnDigest> =
            digests.into_iter().map(|d| (d.id.clone(), d)).collect();
        let mut notes = pending.notes;
        for n in &mut notes {
            if n.digest.is_none()
                && let Some(d) = by.get(&n.id)
            {
                n.digest = Some(d.digest.clone());
                n.ops = Some(i64::try_from(d.ops).unwrap_or(i64::MAX));
            }
        }
        self.tell(&mut s, notes, pending.first, trash)
    }

    /// Sends `id`'s new operations unasked, as if the peer had asked, when it takes pushes and is known to hold everything older.
    /// Not pushed: the note is for the platform to announce the ordinary way.
    pub fn try_push(&self, id: String, now_ms: u64) -> PushOutcome {
        let _ = now_ms;
        let mut s = lock(&self.state);
        if !self.push_note(&mut s, &id) {
            return PushOutcome {
                pushed: false,
                actions: Vec::new(),
            };
        }
        s.announced.remove(&id);
        s.seen_seq.remove(&id);
        PushOutcome {
            pushed: true,
            actions: self.pump(&mut s),
        }
    }

    // ------------------------------------------------------------------ asking

    /// The peer's `notes` message. A link v1 peer's notes with digests go to the platform to compare with its own (`Compare`).
    pub fn peer_notes(
        &self,
        notes: Vec<NoteEntry>,
        trash: Option<Vec<String>>,
        now_ms: u64,
    ) -> Vec<SyncAction> {
        let _ = now_ms;
        let mut s = lock(&self.state);
        if !s.connected || !self.asks(&s) || s.version < 1 {
            return Vec::new();
        }
        if let Some(trash) = trash {
            s.peer_trash = trash.into_iter().collect();
        }
        let mut seen = HashSet::new();
        let mut candidates = Vec::new();
        for n in notes {
            if let Some(d) = &n.digest {
                s.peer_digest.insert(n.id.clone(), d.clone());
                if seen.insert(n.id.clone()) {
                    candidates.push(n);
                }
            }
        }
        // The Mac answers a phone's first message (even a bare trash list) by telling its own notes: always asked.
        if candidates.is_empty() && self.role == LinkRole::Phone {
            return Vec::new();
        }
        let ticket = Self::ticket(&mut s);
        s.pending_compare
            .insert(ticket, (candidates.clone(), false));
        vec![SyncAction::Compare {
            ticket,
            notes: candidates,
            from_have: false,
        }]
    }

    /// The answer to a `Compare`: the ids among its notes that differ from this side's copy and are not in its Recently deleted.
    pub fn compared(&self, ticket: u64, ids: Vec<String>, now_ms: u64) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        let Some((notes, from_have)) = s.pending_compare.remove(&ticket) else {
            return Vec::new();
        };
        let wanted: HashSet<String> = ids.into_iter().collect();
        let mut out = Vec::new();
        for note in notes.into_iter().filter(|n| wanted.contains(&n.id)) {
            // This side typed on since the file the peer confirmed: the digests differ only because it holds more.
            if from_have && self.moved_on(&s, &note.id) {
                continue;
            }
            self.ask(&mut s, note, from_have, now_ms, &mut out);
        }
        out
    }

    /// The platform decided to ask for these notes without a comparison here (a link v0 phone's, by sequence).
    pub fn ask_for(&self, notes: Vec<NoteEntry>, now_ms: u64) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        if !s.connected || !self.asks(&s) {
            return Vec::new();
        }
        let mut out = Vec::new();
        for note in notes {
            self.ask(&mut s, note, false, now_ms, &mut out);
        }
        out
    }

    /// The heads a `ReadHeads` read: what this side holds of the note. None, or none, asks for the note whole.
    pub fn heads_read(
        &self,
        ticket: u64,
        heads: Option<HashMap<String, String>>,
    ) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        let Some(id) = s.pending_heads.remove(&ticket) else {
            return Vec::new();
        };
        if !s.connected {
            return Vec::new();
        }
        let base = heads
            .filter(|h| !h.is_empty())
            .map(|h| HashMap::from([(id.clone(), h)]));
        vec![send(LinkMessage::Want {
            ids: vec![id],
            base,
        })]
    }

    // ------------------------------------------------------------------ sending

    /// The peer asked for notes (`want`); `base`: per note, what it already holds.
    pub fn peer_want(
        &self,
        ids: Vec<String>,
        base: Option<HashMap<String, HashMap<String, String>>>,
        now_ms: u64,
    ) -> Vec<SyncAction> {
        let _ = now_ms;
        let mut s = lock(&self.state);
        if !s.connected || !self.serves(&s) {
            return Vec::new();
        }
        for id in ids {
            if !valid_id(&id) {
                continue;
            }
            if let (true, Some(heads)) = (s.delta, base.as_ref().and_then(|b| b.get(&id))) {
                s.bases.insert(id.clone(), heads.clone());
                s.peer_heads.insert(id.clone(), heads.clone());
            }
            let busy = s.active.as_ref().is_some_and(|a| a.id == id);
            if !busy && !s.queue.contains(&id) && s.queue.len() < MAX_QUEUE {
                s.queue.push_back(id);
            }
        }
        self.pump(&mut s)
    }

    /// The result of an `Export`.
    pub fn export_done(&self, ticket: u64, result: ExportResult, now_ms: u64) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        let Some(ex) = s.exporting.take_if(|e| e.ticket == ticket) else {
            return if matches!(result, ExportResult::Ready { .. }) {
                vec![SyncAction::Discard { ticket }]
            } else {
                Vec::new()
            };
        };
        let mut out = Vec::new();
        match result {
            ExportResult::Ready {
                seq,
                size,
                sha256,
                chunks,
                delta,
                heads,
                digest,
            } => {
                let key = match &digest {
                    Some(d) => format!("{}|{}", ex.id, d),
                    None => format!("{}|{}", ex.id, seq),
                };
                if size == 0 || size > MAX_FILE_BYTES {
                    out.push(log(format!("export-unusable id={} size={size}", ex.id)));
                    out.push(SyncAction::Discard { ticket });
                } else if !self.allowed(&mut s.out_stamps, &key, now_ms, true) {
                    out.push(log(format!("guard id={} direction=out held-back", ex.id)));
                    out.push(SyncAction::Discard { ticket });
                    s.held_out.insert(
                        ex.id.clone(),
                        Held {
                            key,
                            base: ex.base,
                            pushed: ex.pushed,
                        },
                    );
                } else {
                    let xfer = s.next_xfer + 1;
                    s.next_xfer = xfer;
                    let heads = heads.unwrap_or_default();
                    let offer = FileOffer {
                        xfer,
                        id: ex.id.clone(),
                        seq: i64::try_from(seq).unwrap_or(i64::MAX),
                        size: i64::try_from(size).unwrap_or(i64::MAX),
                        sha256,
                        chunks: i64::try_from(chunks).unwrap_or(i64::MAX),
                        delta,
                        heads: (s.delta && !heads.is_empty()).then(|| heads.clone()),
                    };
                    s.active = Some(Outgoing {
                        xfer,
                        id: ex.id,
                        seq: offer.seq,
                        heads,
                        pushed: ex.pushed,
                        sent_at: None,
                    });
                    out.push(SyncAction::Offer {
                        ticket,
                        offer,
                        pushed: ex.pushed,
                    });
                    return out;
                }
            }
            ExportResult::Nothing => {}
            ExportResult::Gone => {}
            ExportResult::Failed { reason } => {
                out.push(log(format!("export-refused id={} reason={reason}", ex.id)))
            }
        }
        out.extend(self.pump(&mut s));
        out
    }

    /// The last chunk and `file_end` of outgoing transfer `xfer` are written: the peer's answer is awaited from now.
    pub fn transfer_sent(&self, xfer: i64, now_ms: u64) {
        let mut s = lock(&self.state);
        if let Some(a) = s.active.as_mut().filter(|a| a.xfer == xfer) {
            a.sent_at = Some(now_ms);
        }
    }

    /// The peer's `have`: it holds the note with this operation set. `digest` is absent from a link v0 peer.
    pub fn peer_have(
        &self,
        id: String,
        seq: i64,
        digest: Option<String>,
        now_ms: u64,
    ) -> Vec<SyncAction> {
        let _ = now_ms;
        let mut s = lock(&self.state);
        if !s.connected {
            return Vec::new();
        }
        let mut out = vec![SyncAction::Delivered {
            id: id.clone(),
            seq,
        }];
        if let Some(a) = s.active.take_if(|a| a.id == id) {
            // The peer applied the whole file, so it holds everything this side held when the export began.
            if !a.heads.is_empty() {
                s.peer_heads.insert(id.clone(), a.heads);
            }
            s.confirmed_seq.insert(id.clone(), a.seq);
            out.push(SyncAction::EndTransfer { xfer: a.xfer });
        }
        if s.push_later.remove(&id) {
            self.push_note(&mut s, &id);
        }
        if let Some(d) = digest {
            s.confirmed_digest.insert(id.clone(), d.clone());
            s.peer_digest.insert(id.clone(), d.clone());
            if self.asks(&s) && s.version >= 1 && !self.moved_on(&s, &id) {
                let note = NoteEntry {
                    id: id.clone(),
                    seq: i64::MAX,
                    title: String::new(),
                    digest: Some(d),
                    ops: None,
                };
                let ticket = Self::ticket(&mut s);
                s.pending_compare.insert(ticket, (vec![note.clone()], true));
                out.push(SyncAction::Compare {
                    ticket,
                    notes: vec![note],
                    from_have: true,
                });
            }
        }
        out.extend(self.pump(&mut s));
        out
    }

    /// The peer refused an outgoing transfer (`file_error`).
    pub fn peer_file_error(
        &self,
        xfer: i64,
        id: String,
        reason: String,
        now_ms: u64,
    ) -> Vec<SyncAction> {
        let _ = now_ms;
        let mut s = lock(&self.state);
        let Some(a) = s.active.take_if(|a| a.xfer == xfer) else {
            return Vec::new();
        };
        let mut out = vec![SyncAction::EndTransfer { xfer }];
        s.peer_heads.remove(&id);
        // A push the peer never asked for was refused: it has not heard the note changed, so tell it the ordinary way.
        if a.pushed {
            s.announced.remove(&id);
            s.seen_seq.remove(&id);
            s.confirmed_digest.remove(&id);
            out.push(SyncAction::PushRefused { id: id.clone() });
            if self.role == LinkRole::Phone
                && let Some(n) = s.known.get(&id).cloned()
            {
                s.seen_seq.insert(id.clone(), n.seq);
                out.extend(self.begin_tell(&mut s, vec![n], false));
            }
        }
        // The receiver is not refusing: it holds the delta and is asking for the whole note, so only the slot is freed.
        if !reason.starts_with(DELTA_SHORT) {
            if s.retried.insert(id.clone()) {
                out.push(log(format!(
                    "transfer {xfer} of {id} refused ({reason}); retrying once"
                )));
                s.queue.push_front(id);
            } else {
                out.push(log(format!(
                    "transfer of {id} refused again ({reason}); giving up until it changes"
                )));
            }
        }
        out.extend(self.pump(&mut s));
        out
    }

    /// This side could not read the file it was sending: the transfer is over and nothing is retried (the peer asks again if it
    /// still needs the note).
    pub fn outgoing_failed(&self, xfer: i64, now_ms: u64) -> Vec<SyncAction> {
        let _ = now_ms;
        let mut s = lock(&self.state);
        if s.active.take_if(|a| a.xfer == xfer).is_none() {
            return Vec::new();
        }
        let mut out = vec![SyncAction::EndTransfer { xfer }];
        out.extend(self.pump(&mut s));
        out
    }

    // ------------------------------------------------------------------ an incoming file

    /// The peer offers a file. Accepted (`AcceptFile`) or refused: "busy" while another is being received, verified or merged,
    /// "bad offer" when its numbers do not fit.
    pub fn peer_file(&self, offer: FileOffer, now_ms: u64) -> Vec<SyncAction> {
        let _ = now_ms;
        let mut s = lock(&self.state);
        if !s.connected || !self.accepts(&s) {
            return Vec::new();
        }
        if s.inbound.is_some() || s.verifying.is_some() {
            return self.refuse(&mut s, offer.xfer, offer.id, "busy");
        }
        let min_chunks =
            (offer.size + i64::from(MAX_FILE_CHUNK_DATA) - 1) / i64::from(MAX_FILE_CHUNK_DATA);
        if !valid_id(&offer.id)
            || !valid_hex(&offer.sha256, 64)
            || offer.size < 1
            || offer.size > i64::try_from(MAX_FILE_BYTES).unwrap_or(i64::MAX)
            || offer.chunks < min_chunks
            || offer.chunks > offer.size
        {
            return self.refuse(&mut s, offer.xfer, offer.id, "bad offer");
        }
        let mut offer = offer;
        offer.sha256 = offer.sha256.to_ascii_lowercase();
        s.inbound = Some(IncomingFile::new(offer.clone()));
        vec![SyncAction::AcceptFile { offer }]
    }

    /// Chunk `index` of incoming file `xfer`, `len` bytes of data, arrived. Taken when it is the next one and fits the offer;
    /// otherwise the file is refused ("chunk").
    pub fn incoming_chunk(&self, xfer: i64, index: u32, len: u32) -> IncomingStep {
        let mut s = lock(&self.state);
        let Some(file) = s.inbound.as_mut().filter(|f| f.offer.xfer == xfer) else {
            return IncomingStep::Ignore;
        };
        if file.chunk(index, len) {
            return IncomingStep::Take {
                actions: Vec::new(),
            };
        }
        self.refuse_inbound(&mut s, "chunk")
    }

    /// `file_end` of incoming file `xfer` arrived. Taken when every chunk and byte of the offer did ("size" if not); the file
    /// then waits for its hash.
    pub fn incoming_end(&self, xfer: i64) -> IncomingStep {
        let mut s = lock(&self.state);
        let Some(file) = s.inbound.take_if(|f| f.offer.xfer == xfer) else {
            return IncomingStep::Ignore;
        };
        if !file.complete() {
            s.inbound = Some(file);
            return self.refuse_inbound(&mut s, "size");
        }
        s.verifying = Some(Verifying {
            offer: file.offer,
            applying: None,
        });
        IncomingStep::Take {
            actions: Vec::new(),
        }
    }

    /// The SHA-256 (hex) of the bytes the platform wrote for incoming file `xfer`. Taken when it is the offered one: merge the
    /// file (`Apply`). Refused ("hash") when it is not.
    pub fn incoming_hashed(
        &self,
        xfer: i64,
        sha256: String,
    ) -> Result<IncomingStep, SyncOrderError> {
        let mut s = lock(&self.state);
        if s.inbound.as_ref().is_some_and(|f| f.offer.xfer == xfer) {
            return Err(SyncOrderError::IncomingNotEnded);
        }
        let ticket = Self::ticket(&mut s);
        let Some(mut v) = s
            .verifying
            .take_if(|v| v.offer.xfer == xfer && v.applying.is_none())
        else {
            return Ok(IncomingStep::Ignore);
        };
        // The offer's hash was lower-cased when it was accepted.
        if !v.offer.sha256.eq_ignore_ascii_case(&sha256) {
            let actions = self.refuse(&mut s, v.offer.xfer, v.offer.id, "hash");
            return Ok(IncomingStep::Refused { actions });
        }
        v.applying = Some(ticket);
        let offer = v.offer.clone();
        s.verifying = Some(v);
        Ok(IncomingStep::Take {
            actions: vec![SyncAction::Apply { ticket, offer }],
        })
    }

    /// The platform's side of the incoming file failed before it could be merged: `staging` or `write`, or `chunk` for a chunk
    /// message it could not read. The peer is told at once.
    pub fn incoming_failed(&self, xfer: i64, reason: String) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        let offer = match (
            s.inbound.take_if(|f| f.offer.xfer == xfer).map(|f| f.offer),
            s.verifying
                .take_if(|v| v.offer.xfer == xfer && v.applying.is_none()),
        ) {
            (Some(o), _) => o,
            (None, Some(v)) => v.offer,
            _ => return Vec::new(),
        };
        self.refuse(&mut s, offer.xfer, offer.id, &reason)
    }

    /// The result of an `Apply`.
    pub fn applied(&self, ticket: u64, result: ApplyResult, now_ms: u64) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        let Some(v) = s.verifying.take_if(|v| v.applying == Some(ticket)) else {
            return Vec::new();
        };
        let offer = v.offer;
        let id = offer.id.clone();
        s.requested.remove(&id);
        if !offer.delta {
            s.full_only.remove(&id);
        }
        let mut out = Vec::new();
        match result {
            ApplyResult::Applied {
                seq,
                digest,
                ops,
                rejected,
                nothing_new,
            } => {
                // The peer holds at least what it said it held: the next push leaves that out instead of sending it back. Only when
                // nothing was rejected: a copy that lost operations proves less.
                if s.push
                    && rejected == 0
                    && let Some(h) = offer.heads.clone()
                {
                    s.peer_heads.insert(id.clone(), h);
                }
                if nothing_new && let Some(d) = s.peer_digest.get(&id).cloned() {
                    lock(&self.memory.fruitless).insert(id.clone(), d);
                }
                out.push(send(LinkMessage::Have {
                    id,
                    seq: i64::try_from(seq).unwrap_or(i64::MAX),
                    digest: if s.version >= 1 { digest } else { None },
                    ops: if s.version >= 1 {
                        ops.map(|o| i64::try_from(o).unwrap_or(i64::MAX))
                    } else {
                        None
                    },
                }));
            }
            ApplyResult::Current { seq } => {
                out.push(send(LinkMessage::Have {
                    id,
                    seq: i64::try_from(seq).unwrap_or(i64::MAX),
                    digest: None,
                    ops: None,
                }));
            }
            ApplyResult::EditorBusy => {
                out.push(log(format!("file-busy id={id} reason=editing")));
                out.push(send(LinkMessage::FileError {
                    xfer: offer.xfer,
                    id,
                    reason: "busy".into(),
                }));
            }
            ApplyResult::DeltaShort | ApplyResult::Refused { .. } if offer.delta => {
                out.push(log(format!(
                    "delta-short id={id}; asking for the whole note"
                )));
                // Frees the sender's transfer slot, or its queue waits behind this one for the whole-note request.
                out.push(send(LinkMessage::FileError {
                    xfer: offer.xfer,
                    id: id.clone(),
                    reason: DELTA_SHORT.into(),
                }));
                s.full_only.insert(id.clone());
                let whole = NoteEntry {
                    id,
                    seq: i64::MAX,
                    title: String::new(),
                    digest: None,
                    ops: None,
                };
                self.ask(&mut s, whole, true, now_ms, &mut out);
            }
            ApplyResult::DeltaShort => {
                // A whole copy cannot fall short; treated as refused.
                out.push(send(LinkMessage::FileError {
                    xfer: offer.xfer,
                    id,
                    reason: "apply: short".into(),
                }));
            }
            ApplyResult::Refused { reason } => {
                out.push(log(format!("copy-refused id={id} reason={reason}")));
                let reason: String = reason.chars().take(200).collect();
                out.push(send(LinkMessage::FileError {
                    xfer: offer.xfer,
                    id,
                    reason,
                }));
            }
        }
        out
    }

    // ------------------------------------------------------------------ the clock

    /// A pass of the clock: requests the bounce guard held back are tried again once a slot frees, and a transfer nobody answered ends.
    pub fn tick(&self, now_ms: u64) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        if !s.connected {
            return Vec::new();
        }
        let mut out = Vec::new();
        let window = self.t.bounce_window_ms;
        {
            let st = &mut *s;
            for stamps in [&mut st.in_stamps, &mut st.out_stamps] {
                stamps.retain(|_, v| {
                    v.retain(|at| now_ms.saturating_sub(*at) < window);
                    !v.is_empty()
                });
            }
        }
        let held: Vec<(String, (NoteEntry, bool))> = s
            .held_in
            .iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        for (id, (note, _)) in held {
            let key = entry_key(&note, s.peer_digest.get(&id));
            if self.allowed(&mut s.in_stamps, &key, now_ms, false) {
                s.held_in.remove(&id);
                self.ask(&mut s, note, true, now_ms, &mut out);
            }
        }
        let waiting: Vec<(String, String)> = s
            .held_out
            .iter()
            .map(|(id, h)| (id.clone(), h.key.clone()))
            .collect();
        let mut freed = Vec::new();
        for (id, key) in waiting {
            if self.allowed(&mut s.out_stamps, &key, now_ms, false) {
                freed.push(id);
            }
        }
        for id in freed {
            if let Some(h) = s.held_out.remove(&id) {
                if let Some(b) = h.base {
                    s.bases.insert(id.clone(), b);
                }
                if h.pushed {
                    s.pushing.insert(id.clone());
                }
                s.queue.push_front(id);
            }
        }
        if let Some(a) = &s.active
            && let Some(at) = a.sent_at
            && now_ms.saturating_sub(at) > self.t.answer_timeout_ms
        {
            let (xfer, id) = (a.xfer, a.id.clone());
            s.active = None;
            out.push(log(format!(
                "no answer for transfer {xfer} of {id}; moving on"
            )));
            out.push(SyncAction::EndTransfer { xfer });
        }
        out.extend(self.pump(&mut s));
        out
    }

    // ------------------------------------------------------------------ questions

    /// A note is on its way out, or an export for one is being made.
    pub fn sending(&self) -> bool {
        let s = lock(&self.state);
        s.active.is_some() || s.exporting.is_some()
    }

    /// A note is being sent and not yet answered (the transfer slot is taken).
    pub fn transfer_open(&self) -> bool {
        lock(&self.state).active.is_some()
    }

    /// A file is arriving, being verified or being merged.
    pub fn receiving(&self) -> bool {
        let s = lock(&self.state);
        s.inbound.is_some() || s.verifying.is_some()
    }

    /// Chunks of an incoming file are still to come (not yet verifying).
    pub fn chunks_expected(&self) -> bool {
        lock(&self.state).inbound.is_some()
    }

    /// The peer's operation set for `id` is one whose copy merged nothing new.
    pub fn is_fruitless(&self, id: String, digest: String) -> bool {
        lock(&self.memory.fruitless).get(&id) == Some(&digest)
    }

    /// Notes the bounce guard is holding back, both ways.
    pub fn held_back(&self) -> u32 {
        let s = lock(&self.state);
        shown_u32(s.held_in.len() + s.held_out.len())
    }
}

/// `file_error` reason for a delta that fell short: the sender is released and the whole note is asked for separately.
pub const DELTA_SHORT: &str = "delta short";

impl SyncPlan {
    fn reset(s: &mut PlanState) {
        s.connected = false;
        s.version = 0;
        s.delta = false;
        s.push = false;
        s.seen_seq.clear();
        s.announced.clear();
        s.confirmed_digest.clear();
        s.pending_digests.clear();
        s.peer_trash.clear();
        s.peer_digest.clear();
        s.requested.clear();
        s.in_stamps.clear();
        s.held_in.clear();
        s.full_only.clear();
        s.pending_compare.clear();
        s.pending_heads.clear();
        s.inbound = None;
        s.verifying = None;
        s.queue.clear();
        s.bases.clear();
        s.pushing.clear();
        s.push_later.clear();
        s.peer_heads.clear();
        s.retried.clear();
        s.out_stamps.clear();
        s.held_out.clear();
        s.confirmed_seq.clear();
        s.exporting = None;
        s.active = None;
        // Tickets and transfer numbers keep counting: a result from an old connection can never match a new one.
    }

    fn ticket(s: &mut PlanState) -> u64 {
        s.next_ticket += 1;
        s.next_ticket
    }

    /// The phone tells its notes to any peer; the Mac only to one that speaks link v1.
    fn announces(&self, s: &PlanState) -> bool {
        self.role == LinkRole::Phone || s.version >= 1
    }

    /// The phone asks only a link v1 peer; the Mac asks any (a v0 phone, by sequence).
    fn asks(&self, s: &PlanState) -> bool {
        self.role == LinkRole::Mac || s.version >= 1
    }

    /// The Mac serves only a link v1 phone.
    fn serves(&self, s: &PlanState) -> bool {
        self.role == LinkRole::Phone || s.version >= 1
    }

    fn accepts(&self, s: &PlanState) -> bool {
        self.role == LinkRole::Mac || s.version >= 1
    }

    fn allowed(
        &self,
        stamps: &mut HashMap<String, Vec<u64>>,
        key: &str,
        now: u64,
        record: bool,
    ) -> bool {
        let list = stamps.entry(key.to_string()).or_default();
        list.retain(|at| now.saturating_sub(*at) < self.t.bounce_window_ms);
        if list.len() >= self.t.bounce_limit as usize {
            return false;
        }
        if record {
            list.push(now);
        }
        true
    }

    /// True while this side holds changes newer than the file the peer last confirmed, or has a push waiting or in flight: a different
    /// digest in the peer's `have` then means nothing this side lacks.
    fn moved_on(&self, s: &PlanState, id: &str) -> bool {
        let pending = s.push_later.contains(id)
            || s.pushing.contains(id)
            || s.active.as_ref().is_some_and(|a| a.id == id)
            || s.exporting.as_ref().is_some_and(|e| e.id == id);
        if pending {
            return true;
        }
        match (s.confirmed_seq.get(id), s.known.get(id)) {
            (Some(confirmed), Some(known)) => known.seq > *confirmed,
            _ => false,
        }
    }

    /// Asks the peer for `note`, unless it is settled, already asked for, or the bounce guard holds it back.
    fn ask(
        &self,
        s: &mut PlanState,
        note: NoteEntry,
        force: bool,
        now: u64,
        out: &mut Vec<SyncAction>,
    ) {
        let id = note.id.clone();
        if let Some(d) = note.digest.as_ref().or(s.peer_digest.get(&id)) {
            let mut settled = lock(&self.memory.fruitless);
            match settled.get(&id) {
                Some(then) if then == d => return,
                // The peer's operation set changed: the note is worth asking for again.
                Some(_) => {
                    settled.remove(&id);
                }
                None => {}
            }
        }
        let key = entry_key(&note, s.peer_digest.get(&id));
        if !force && s.requested.get(&id) == Some(&key) {
            return;
        }
        if !self.allowed(&mut s.in_stamps, &key, now, true) {
            if s.held_in.insert(id.clone(), (note, force)).is_none() {
                out.push(log(format!("guard id={id} direction=in held-back")));
            }
            return;
        }
        s.held_in.remove(&id);
        s.requested.insert(id.clone(), key);
        if !s.delta || s.full_only.contains(&id) {
            out.push(send(LinkMessage::Want {
                ids: vec![id],
                base: None,
            }));
            return;
        }
        // Say what this side already holds so the peer can send just the rest.
        let ticket = Self::ticket(s);
        s.pending_heads.insert(ticket, id.clone());
        out.push(SyncAction::ReadHeads { ticket, id });
    }

    /// Gives up on the file whose chunks are arriving.
    fn refuse_inbound(&self, s: &mut PlanState, reason: &str) -> IncomingStep {
        let Some(file) = s.inbound.take() else {
            return IncomingStep::Ignore;
        };
        IncomingStep::Refused {
            actions: self.refuse(s, file.offer.xfer, file.offer.id, reason),
        }
    }

    fn refuse(&self, s: &mut PlanState, xfer: i64, id: String, reason: &str) -> Vec<SyncAction> {
        s.requested.remove(&id);
        let reason: String = reason.chars().take(200).collect();
        vec![
            log(format!("file-error id={id} reason={reason}")),
            send(LinkMessage::FileError { xfer, id, reason }),
        ]
    }

    /// Link v1 tells digests: a note listed without one has it read first, off the link thread; else it is told now.
    fn begin_tell(
        &self,
        s: &mut PlanState,
        candidates: Vec<NoteEntry>,
        first: bool,
    ) -> Vec<SyncAction> {
        if s.version >= 1 {
            let ids: Vec<String> = candidates
                .iter()
                .filter(|n| n.digest.is_none())
                .map(|n| n.id.clone())
                .collect();
            let trash = first && self.role == LinkRole::Phone;
            if !ids.is_empty() || trash {
                let ticket = Self::ticket(s);
                s.pending_digests.insert(
                    ticket,
                    PendingDigests {
                        notes: candidates,
                        first,
                    },
                );
                return vec![SyncAction::ReadDigests { ticket, ids, trash }];
            }
        }
        self.tell(s, candidates, first, None)
    }

    /// Decides which of `notes` (digests read) the peer has not been told about, and tells it.
    fn tell(
        &self,
        s: &mut PlanState,
        notes: Vec<NoteEntry>,
        first: bool,
        trash: Option<Vec<String>>,
    ) -> Vec<SyncAction> {
        if !s.connected {
            return Vec::new();
        }
        let mut out = Vec::new();
        if let Some(trash) = trash {
            // The trash goes first and alone, so a long list never competes with the notes for the message limit.
            let cap = MAX_TRASH_SENT as usize;
            out.push(send(LinkMessage::Notes {
                notes: Vec::new(),
                trash: Some(trash.into_iter().take(cap).collect()),
            }));
        }
        let mut told = Vec::new();
        for n in notes {
            if !first {
                let last = s.announced.get(&n.id);
                let same = match (&n.digest, last) {
                    (Some(d), Some(l)) => d == l || s.confirmed_digest.get(&n.id) == Some(d),
                    (Some(d), None) => s.confirmed_digest.get(&n.id) == Some(d),
                    (None, _) => false,
                };
                if same {
                    continue;
                }
            }
            if let Some(d) = &n.digest {
                s.announced.insert(n.id.clone(), d.clone());
            }
            told.push(n);
        }
        out.extend(self.announce_now(s, told));
        out
    }

    /// Pushes the notes that can be pushed and announces the rest.
    fn announce_now(&self, s: &mut PlanState, notes: Vec<NoteEntry>) -> Vec<SyncAction> {
        let mut out = Vec::new();
        let mut rest = Vec::new();
        for n in notes {
            if s.push && s.connected && self.push_note(s, &n.id) {
                continue;
            }
            rest.push(n);
        }
        for batch in batches(rest) {
            out.push(send(LinkMessage::Notes {
                notes: batch,
                trash: None,
            }));
        }
        out.extend(self.pump(s));
        out
    }

    /// Queues a push of `id` if the peer takes one and its heads for the note are known.
    fn push_note(&self, s: &mut PlanState, id: &str) -> bool {
        if !s.push || !s.connected || !valid_id(id) {
            return false;
        }
        let Some(heads) = s.peer_heads.get(id).cloned() else {
            return false;
        };
        if s.active.as_ref().is_some_and(|a| a.id == id) {
            s.push_later.insert(id.to_string());
            return true;
        }
        if !s.queue.iter().any(|q| q == id) && s.queue.len() < MAX_QUEUE {
            s.queue.push_back(id.to_string());
        }
        s.bases.entry(id.to_string()).or_insert(heads);
        s.pushing.insert(id.to_string());
        true
    }

    /// Starts the next export when nothing is being exported or sent.
    fn pump(&self, s: &mut PlanState) -> Vec<SyncAction> {
        if !s.connected || s.exporting.is_some() || s.active.is_some() {
            return Vec::new();
        }
        let Some(id) = s.queue.pop_front() else {
            return Vec::new();
        };
        let ticket = Self::ticket(s);
        let base = s.bases.remove(&id);
        let pushed = s.pushing.remove(&id);
        s.exporting = Some(Exporting {
            ticket,
            id: id.clone(),
            base: base.clone(),
            pushed,
        });
        vec![SyncAction::Export {
            ticket,
            id,
            base,
            pushed,
        }]
    }
}

/// Splits notes into `notes` messages that fit: at most the entry limit and a byte budget (titles are cut, and costed at their
/// worst-case JSON escaping, plus a digest).
fn batches(notes: Vec<NoteEntry>) -> Vec<Vec<NoteEntry>> {
    let mut out = Vec::new();
    let mut batch: Vec<NoteEntry> = Vec::new();
    let mut size = 0usize;
    for mut n in notes {
        if n.title.chars().count() > MAX_NOTE_TITLE as usize {
            n.title = n.title.chars().take(MAX_NOTE_TITLE as usize).collect();
        }
        let cost = 160 + n.id.len() + n.title.chars().count() * 6;
        if !batch.is_empty()
            && (size + cost > NOTES_BATCH_BYTES as usize
                || batch.len() >= NOTES_PER_MESSAGE as usize)
        {
            out.push(std::mem::take(&mut batch));
            size = 0;
        }
        batch.push(n);
        size += cost;
    }
    if !batch.is_empty() {
        out.push(batch);
    }
    out
}
