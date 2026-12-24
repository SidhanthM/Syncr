//! Note sync policy (deepen-link P.3): which note to ask for, announce and send, on both sides.
//!
//! [`SyncPlan`] decides; the platform does. It lives as long as the app, with a role. Everything per connection is one `Link`
//! that [`SyncPlan::connected`] and [`SyncPlan::closed`] replace whole; what must outlive a connection (the "nothing to gain" set,
//! this side's notes) is outside it.
//!
//! Every event is a method that returns the [`SyncAction`]s the platform should carry out, in order. The plan never blocks and never
//! calls back: work that takes time (reading digests or heads, exporting, merging) is an action that carries a `ticket`, and its
//! result comes back as an event with that ticket. A ticket from before the last `connected` or `closed` is not known any more, so a
//! late result is dropped. Time is `now_ms`, supplied by the caller.
//!
//! An incoming file is the one thing the platform drives in steps of its own: each chunk, the end, then the hash of what it wrote.
//! The plan judges each ([`IncomingStep`]), so it never takes the platform's word that a file is whole; a hash given before the end
//! was accepted is the one call that is an error.
//!
//! The platform keeps sockets, files, hashing, chunk streaming, the disk backlog, the editor, and every executor hop. Transfers are one
//! at a time in each direction. Pushing, delta, the bounce guard and the answer timeout are decided here, once, for both roles.
#![deny(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    clippy::cast_possible_wrap
)]
use crate::{
    CoreResult, GoneNote, LinkMessage, LinkRole, LinkTimings, NoteEntry,
    error::invalid,
    link::incoming::IncomingFile,
    link::link_policy::link_timings,
    link::wire::{
        FileOffer, MAX_FILE_BYTES, MAX_FILE_CHUNK_DATA, MAX_NOTE_TITLE, MAX_TRASH_SENT,
        NOTES_BATCH_BYTES, NOTES_PER_MESSAGE, valid_hex, valid_id,
    },
    lock,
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

/// What the platform is to do next.
#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum SyncAction {
    /// Queue a control message.
    Send { message: LinkMessage },
    /// One log line (the platform adds its own prefix).
    Log { line: String },
    /// Read the digests of these notes (and, when asked, the deleted list) off the link thread, then `digests_read`.
    ReadDigests {
        ticket: u64,
        ids: Vec<String>,
        trash: bool,
    },
    /// Say which of `notes` differ from this side's copy (and this side has not deleted), then `compared`.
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

/// How far the file being received has come. One at a time.
#[derive(Default)]
enum Incoming {
    #[default]
    Idle,
    /// Chunks are arriving.
    Receiving(IncomingFile),
    /// Every chunk and the end are in; the hash of what was written is awaited.
    Ended(FileOffer),
    /// The hash matched: the platform is merging the file for `ticket`.
    Applying { ticket: u64, offer: FileOffer },
}

struct PendingDigests {
    notes: Vec<NoteEntry>,
    first: bool,
}

/// What one connection knows of one note.
#[derive(Default)]
struct NoteSync {
    // What this side told the peer.
    seen_seq: Option<i64>,
    announced: Option<String>,
    confirmed_digest: Option<String>,
    confirmed_seq: Option<i64>,

    // Asking.
    peer_digest: Option<String>,
    requested: Option<String>,
    /// The request the bounce guard holds back.
    held_in: Option<NoteEntry>,
    full_only: bool,

    // Sending.
    base: Option<Heads>,
    pushing: bool,
    push_later: bool,
    peer_heads: Option<Heads>,
    retried: bool,
    held_out: Option<Held>,
}

/// Everything one connection holds.
#[derive(Default)]
struct Link {
    connected: bool,
    /// In id order: the clock retries what the guard held back in that order.
    notes: BTreeMap<String, NoteSync>,
    peer_trash: HashSet<String>,
    pending_digests: HashMap<u64, PendingDigests>,
    pending_compare: HashMap<u64, (Vec<NoteEntry>, bool)>,
    pending_heads: HashMap<u64, String>,
    /// The bounce guard's times, per note and operation set.
    in_stamps: HashMap<String, Vec<u64>>,
    out_stamps: HashMap<String, Vec<u64>>,
    incoming: Incoming,
    queue: VecDeque<String>,
    exporting: Option<Exporting>,
    active: Option<Outgoing>,
}

impl Link {
    fn note(&mut self, id: &str) -> &mut NoteSync {
        self.notes.entry(id.to_string()).or_default()
    }

    fn peer_digest(&self, id: &str) -> Option<&String> {
        self.notes.get(id)?.peer_digest.as_ref()
    }
}

#[derive(Default)]
struct PlanState {
    /// What this side holds, as last listed.
    known: BTreeMap<String, NoteEntry>,
    /// Tickets and transfer numbers keep counting across connections: a result from an old one can never match a new one.
    next_ticket: u64,
    next_xfer: i64,
    link: Link,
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

/// A count or sequence of this side's (`u64`) as the wire and the plan carry it (`i64`).
fn wire_int(n: u64) -> i64 {
    i64::try_from(n).unwrap_or(i64::MAX)
}

/// A note of the peer's of which only the ID, and perhaps the digest, is known: `Compare` and the bounce guard need an entry.
/// The sequence is a stand-in past any real one.
fn unlisted(id: String, digest: Option<String>) -> NoteEntry {
    NoteEntry {
        id,
        seq: i64::MAX,
        title: String::new(),
        digest,
        ops: None,
    }
}

/// Whether `new` lists a later state of a note than `old` did. A listing that lags a save (an older sequence) does not.
fn changed(old: &NoteEntry, new: &NoteEntry) -> bool {
    new.seq > old.seq
        || (new.seq == old.seq
            && matches!((&old.digest, &new.digest), (Some(a), Some(b)) if a != b))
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

    /// A connection reached `welcome`. Everything per-connection starts clean; what this side holds ([`SyncPlan::local_notes`])
    /// and the "nothing to gain" set stay.
    pub fn connected(&self) {
        lock(&self.state).link = Link {
            connected: true,
            ..Link::default()
        };
    }

    /// The connection ended. Late results of work started on it are dropped.
    pub fn closed(&self) {
        lock(&self.state).link = Link::default();
    }

    // ------------------------------------------------------------------ this side's notes

    /// This side's notes changed. `replace`: `notes` is the whole list (the phone's), not just what changed (the Mac's). `first`:
    /// the whole list goes to the peer (right after `connected`). Otherwise the notes the peer has not been told about go out, as a
    /// push when it is known to hold everything older, else as an announcement.
    ///
    /// A note is told when its digest differs from the last one announced to, or confirmed by, this peer on this connection, and its
    /// sequence has not gone backwards (a listing that lags a save says nothing new). A note with no digest is told by sequence.
    pub fn local_notes(
        &self,
        notes: Vec<NoteEntry>,
        replace: bool,
        first: bool,
    ) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        // A note that changed has its one retry again.
        for n in &notes {
            if s.known.get(&n.id).is_none_or(|old| changed(old, n))
                && let Some(note) = s.link.notes.get_mut(&n.id)
            {
                note.retried = false;
            }
        }
        if replace {
            s.known.clear();
            let keep: HashSet<&str> = notes.iter().map(|n| n.id.as_str()).collect();
            for (id, note) in s.link.notes.iter_mut() {
                if !keep.contains(id.as_str()) {
                    note.seen_seq = None;
                    note.announced = None;
                }
            }
        }
        for n in &notes {
            s.known.insert(n.id.clone(), n.clone());
        }
        if !s.link.connected {
            return Vec::new();
        }
        let mut candidates = Vec::new();
        for n in notes {
            if self.role == LinkRole::Mac && s.link.peer_trash.contains(&n.id) {
                continue;
            }
            if !first {
                let seen = s.link.notes.get(&n.id).and_then(|x| x.seen_seq);
                let skip = match seen {
                    None => false,
                    Some(last) if n.seq < last => true,
                    Some(last) => n.digest.is_none() && n.seq == last,
                };
                if skip {
                    continue;
                }
            }
            s.link.note(&n.id).seen_seq = Some(n.seq);
            candidates.push(n);
        }
        // A note the peer can be pushed is pushed at once, with no digest to read first: that path is a typist's latency.
        if !first {
            let st = &mut *s;
            candidates.retain(|n| {
                let pushable = self.push_note(st, &n.id);
                if pushable {
                    st.link.note(&n.id).announced = None;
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
    ) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        let Some(pending) = s.link.pending_digests.remove(&ticket) else {
            return Vec::new();
        };
        let by: HashMap<String, OwnDigest> =
            digests.into_iter().map(|d| (d.id.clone(), d)).collect();
        let mut notes = pending.notes;
        let st = &mut *s;
        for n in &mut notes {
            if n.digest.is_none()
                && let Some(d) = by.get(&n.id)
            {
                n.digest = Some(d.digest.clone());
                n.ops = Some(wire_int(d.ops));
                // A listing with no digest cannot show a change at the same sequence: the read does.
                let listed = st.known.get_mut(&n.id).filter(|k| k.seq == n.seq);
                let note = st.link.note(&n.id);
                let before = listed.as_ref().and_then(|k| k.digest.as_ref());
                if before
                    .or(note.announced.as_ref())
                    .is_some_and(|b| *b != d.digest)
                {
                    note.retried = false;
                }
                if let Some(k) = listed {
                    k.digest = n.digest.clone();
                    k.ops = n.ops;
                }
            }
        }
        self.tell(&mut s, notes, pending.first, trash)
    }

    /// Sends `id`'s new operations unasked, as if the peer had asked, when the peer is known to hold everything older.
    /// Not pushed: the note is for the platform to announce the ordinary way.
    pub fn try_push(&self, id: String) -> PushOutcome {
        let mut s = lock(&self.state);
        if !self.push_note(&mut s, &id) {
            return PushOutcome {
                pushed: false,
                actions: Vec::new(),
            };
        }
        let note = s.link.note(&id);
        note.announced = None;
        note.seen_seq = None;
        PushOutcome {
            pushed: true,
            actions: self.pump(&mut s),
        }
    }

    // ------------------------------------------------------------------ deleted for good

    /// Tells the peer of deletes: `deletes_to_send` on every connection, and each one right after it is made. Nothing of
    /// these notes waits to be sent any more.
    pub fn local_deletes(&self, notes: Vec<GoneNote>) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        for n in &notes {
            let id = n.id.as_str();
            s.known.remove(id);
            s.link.notes.remove(id);
            s.link.queue.retain(|q| q != id);
        }
        if !s.link.connected {
            return Vec::new();
        }
        gone_batches(notes)
            .into_iter()
            .map(|notes| send(LinkMessage::Gone { notes }))
            .collect()
    }

    /// The peer kept notes deleted here (`LinkMessage::Kept`), and `take_back_note` took their records back: asks for each
    /// whole.
    pub fn ask_for_kept(&self, ids: Vec<String>) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        if !s.link.connected || ids.is_empty() {
            return Vec::new();
        }
        for id in &ids {
            s.link.notes.remove(id);
        }
        vec![send(LinkMessage::Want { ids, base: None })]
    }

    // ------------------------------------------------------------------ asking

    /// The peer's `notes` message. Its notes with digests go to the platform to compare with its own (`Compare`).
    pub fn peer_notes(&self, notes: Vec<NoteEntry>, trash: Option<Vec<String>>) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        if !s.link.connected {
            return Vec::new();
        }
        if let Some(trash) = trash {
            s.link.peer_trash = trash.into_iter().collect();
        }
        let mut seen = HashSet::new();
        let mut candidates = Vec::new();
        for n in notes {
            // Announced, so restored if it was there: the trash list itself only comes when a connection starts.
            s.link.peer_trash.remove(&n.id);
            if let Some(d) = &n.digest {
                s.link.note(&n.id).peer_digest = Some(d.clone());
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
        s.link
            .pending_compare
            .insert(ticket, (candidates.clone(), false));
        vec![SyncAction::Compare {
            ticket,
            notes: candidates,
            from_have: false,
        }]
    }

    /// The answer to a `Compare`: the ids among its notes that differ from this side's copy and it has not deleted.
    pub fn compared(&self, ticket: u64, ids: Vec<String>, now_ms: u64) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        let Some((notes, from_have)) = s.link.pending_compare.remove(&ticket) else {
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

    /// The heads a `ReadHeads` read: what this side holds of the note. None, or none, asks for the note whole.
    pub fn heads_read(
        &self,
        ticket: u64,
        heads: Option<HashMap<String, String>>,
    ) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        let Some(id) = s.link.pending_heads.remove(&ticket) else {
            return Vec::new();
        };
        if !s.link.connected {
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
    ) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        if !s.link.connected {
            return Vec::new();
        }
        for id in ids {
            if !valid_id(&id) {
                continue;
            }
            // A note the peer asks for is not deleted there.
            s.link.peer_trash.remove(&id);
            let heads = base.as_ref().and_then(|b| b.get(&id));
            let note = s.link.note(&id);
            if let Some(heads) = heads {
                note.base = Some(heads.clone());
                note.peer_heads = Some(heads.clone());
            } else {
                // Asked for whole: what was known of the peer's copy no longer holds.
                note.base = None;
                note.peer_heads = None;
                note.pushing = false;
            }
            let busy = s.link.active.as_ref().is_some_and(|a| a.id == id);
            if !busy && !s.link.queue.contains(&id) && s.link.queue.len() < MAX_QUEUE {
                s.link.queue.push_back(id);
            }
        }
        self.pump(&mut s)
    }

    /// The result of an `Export`.
    pub fn export_done(&self, ticket: u64, result: ExportResult, now_ms: u64) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        let Some(ex) = s.link.exporting.take_if(|e| e.ticket == ticket) else {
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
                } else if !self.allowed(&mut s.link.out_stamps, &key, now_ms, true) {
                    out.push(log(format!("guard id={} direction=out held-back", ex.id)));
                    out.push(SyncAction::Discard { ticket });
                    s.link.note(&ex.id).held_out = Some(Held {
                        key,
                        base: ex.base,
                        pushed: ex.pushed,
                    });
                } else {
                    let xfer = s.next_xfer + 1;
                    s.next_xfer = xfer;
                    let heads = heads.unwrap_or_default();
                    let offer = FileOffer {
                        xfer,
                        id: ex.id.clone(),
                        seq: wire_int(seq),
                        size: wire_int(size),
                        sha256,
                        chunks: wire_int(chunks),
                        delta,
                        heads: (!heads.is_empty()).then(|| heads.clone()),
                    };
                    s.link.active = Some(Outgoing {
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
        if let Some(a) = s.link.active.as_mut().filter(|a| a.xfer == xfer) {
            a.sent_at = Some(now_ms);
        }
    }

    /// The peer's `have`: it holds the note with this operation set. `digest` is absent when it could not read one.
    pub fn peer_have(&self, id: String, seq: i64, digest: Option<String>) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        if !s.link.connected {
            return Vec::new();
        }
        let mut out = vec![SyncAction::Delivered {
            id: id.clone(),
            seq,
        }];
        if let Some(a) = s.link.active.take_if(|a| a.id == id) {
            let note = s.link.note(&id);
            // The peer applied the whole file, so it holds everything this side held when the export began.
            // It may have said it holds more since then, in a file of its own.
            for (author, newest) in a.heads {
                let known = note
                    .peer_heads
                    .get_or_insert_default()
                    .entry(author)
                    .or_default();
                if newest > *known {
                    *known = newest;
                }
            }
            note.confirmed_seq = Some(a.seq);
            out.push(SyncAction::EndTransfer { xfer: a.xfer });
        }
        if std::mem::take(&mut s.link.note(&id).push_later) {
            self.push_note(&mut s, &id);
        }
        if let Some(d) = digest {
            let note = s.link.note(&id);
            note.confirmed_digest = Some(d.clone());
            note.peer_digest = Some(d.clone());
            if !self.moved_on(&s, &id) {
                let note = unlisted(id.clone(), Some(d));
                let ticket = Self::ticket(&mut s);
                s.link
                    .pending_compare
                    .insert(ticket, (vec![note.clone()], true));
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
    pub fn peer_file_error(&self, xfer: i64, id: String, reason: String) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        let Some(a) = s.link.active.take_if(|a| a.xfer == xfer) else {
            return Vec::new();
        };
        let mut out = vec![SyncAction::EndTransfer { xfer }];
        s.link.note(&id).peer_heads = None;
        // A push the peer never asked for was refused: it has not heard the note changed, so tell it the ordinary way.
        if a.pushed {
            let note = s.link.note(&id);
            note.announced = None;
            note.seen_seq = None;
            note.confirmed_digest = None;
            out.push(SyncAction::PushRefused { id: id.clone() });
            if self.role == LinkRole::Phone
                && let Some(n) = s.known.get(&id).cloned()
            {
                s.link.note(&id).seen_seq = Some(n.seq);
                out.extend(self.begin_tell(&mut s, vec![n], false));
            }
        }
        // The receiver is not refusing: it holds the delta and is asking for the whole note, so only the slot is freed.
        if !reason.starts_with(DELTA_SHORT) {
            if !std::mem::replace(&mut s.link.note(&id).retried, true) {
                out.push(log(format!(
                    "transfer {xfer} of {id} refused ({reason}); retrying once"
                )));
                s.link.queue.push_front(id);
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
    pub fn outgoing_failed(&self, xfer: i64) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        if s.link.active.take_if(|a| a.xfer == xfer).is_none() {
            return Vec::new();
        }
        let mut out = vec![SyncAction::EndTransfer { xfer }];
        out.extend(self.pump(&mut s));
        out
    }

    // ------------------------------------------------------------------ an incoming file

    /// The peer offers a file. Accepted (`AcceptFile`) or refused: "busy" while another is being received, verified or merged,
    /// "bad offer" when its numbers do not fit.
    pub fn peer_file(&self, offer: FileOffer) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        if !s.link.connected {
            return Vec::new();
        }
        if !matches!(s.link.incoming, Incoming::Idle) {
            return self.refuse(&mut s, offer.xfer, offer.id, "busy");
        }
        let min_chunks =
            (offer.size + i64::from(MAX_FILE_CHUNK_DATA) - 1) / i64::from(MAX_FILE_CHUNK_DATA);
        if !valid_id(&offer.id)
            || !valid_hex(&offer.sha256, 64)
            || offer.size < 1
            || offer.size > wire_int(MAX_FILE_BYTES)
            || offer.chunks < min_chunks
            || offer.chunks > offer.size
        {
            return self.refuse(&mut s, offer.xfer, offer.id, "bad offer");
        }
        let mut offer = offer;
        offer.sha256 = offer.sha256.to_ascii_lowercase();
        s.link.incoming = Incoming::Receiving(IncomingFile::new(offer.clone()));
        vec![SyncAction::AcceptFile { offer }]
    }

    /// Chunk `index` of incoming file `xfer`, `len` bytes of data, arrived. Taken when it is the next one and fits the offer;
    /// otherwise the file is refused ("chunk").
    pub fn incoming_chunk(&self, xfer: i64, index: u32, len: u32) -> IncomingStep {
        let mut s = lock(&self.state);
        let fits = match &mut s.link.incoming {
            Incoming::Receiving(file) if file.offer.xfer == xfer => file.chunk(index, len),
            _ => return IncomingStep::Ignore,
        };
        if fits {
            return IncomingStep::Take {
                actions: Vec::new(),
            };
        }
        match std::mem::take(&mut s.link.incoming) {
            Incoming::Receiving(file) => IncomingStep::Refused {
                actions: self.refuse(&mut s, file.offer.xfer, file.offer.id, "chunk"),
            },
            other => {
                s.link.incoming = other;
                IncomingStep::Ignore
            }
        }
    }

    /// `file_end` of incoming file `xfer` arrived. Taken when every chunk and byte of the offer did ("size" if not); the file
    /// then waits for its hash.
    pub fn incoming_end(&self, xfer: i64) -> IncomingStep {
        let mut s = lock(&self.state);
        match std::mem::take(&mut s.link.incoming) {
            Incoming::Receiving(file) if file.offer.xfer == xfer => {
                if !file.complete() {
                    return IncomingStep::Refused {
                        actions: self.refuse(&mut s, file.offer.xfer, file.offer.id, "size"),
                    };
                }
                s.link.incoming = Incoming::Ended(file.offer);
                IncomingStep::Take {
                    actions: Vec::new(),
                }
            }
            other => {
                s.link.incoming = other;
                IncomingStep::Ignore
            }
        }
    }

    /// The SHA-256 (hex) of the bytes the platform wrote for incoming file `xfer`. Taken when it is the offered one: merge the
    /// file (`Apply`). Refused ("hash") when it is not. An error, changing nothing, while the file's chunks are still arriving
    /// (`incoming_end` has not found it whole); stale and repeated calls are expected, and answered with nothing.
    pub fn incoming_hashed(&self, xfer: i64, sha256: String) -> CoreResult<IncomingStep> {
        let mut s = lock(&self.state);
        match std::mem::take(&mut s.link.incoming) {
            Incoming::Ended(offer) if offer.xfer == xfer => {
                // The offer's hash was lower-cased when it was accepted.
                if !offer.sha256.eq_ignore_ascii_case(&sha256) {
                    let actions = self.refuse(&mut s, offer.xfer, offer.id, "hash");
                    return Ok(IncomingStep::Refused { actions });
                }
                let ticket = Self::ticket(&mut s);
                s.link.incoming = Incoming::Applying {
                    ticket,
                    offer: offer.clone(),
                };
                Ok(IncomingStep::Take {
                    actions: vec![SyncAction::Apply { ticket, offer }],
                })
            }
            other => {
                let early = matches!(&other, Incoming::Receiving(f) if f.offer.xfer == xfer);
                s.link.incoming = other;
                if early {
                    Err(invalid("The incoming file has not ended"))
                } else {
                    Ok(IncomingStep::Ignore)
                }
            }
        }
    }

    /// The platform's side of the incoming file failed before it could be merged: `staging` or `write`, or `chunk` for a chunk
    /// message it could not read. The peer is told at once.
    pub fn incoming_failed(&self, xfer: i64, reason: String) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        let offer = match std::mem::take(&mut s.link.incoming) {
            Incoming::Receiving(file) if file.offer.xfer == xfer => file.offer,
            Incoming::Ended(offer) if offer.xfer == xfer => offer,
            other => {
                s.link.incoming = other;
                return Vec::new();
            }
        };
        self.refuse(&mut s, offer.xfer, offer.id, &reason)
    }

    /// The result of an `Apply`.
    pub fn applied(&self, ticket: u64, result: ApplyResult, now_ms: u64) -> Vec<SyncAction> {
        let mut s = lock(&self.state);
        let offer = match std::mem::take(&mut s.link.incoming) {
            Incoming::Applying { ticket: t, offer } if t == ticket => offer,
            other => {
                s.link.incoming = other;
                return Vec::new();
            }
        };
        let id = offer.id.clone();
        let note = s.link.note(&id);
        note.requested = None;
        if !offer.delta {
            note.full_only = false;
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
                if rejected == 0
                    && let Some(h) = offer.heads.clone()
                {
                    s.link.note(&id).peer_heads = Some(h);
                }
                if nothing_new && let Some(d) = s.link.peer_digest(&id).cloned() {
                    lock(&self.memory.fruitless).insert(id.clone(), d);
                }
                out.push(send(LinkMessage::Have {
                    id,
                    seq: wire_int(seq),
                    digest,
                    ops: ops.map(wire_int),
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
                s.link.note(&id).full_only = true;
                self.ask(&mut s, unlisted(id, None), true, now_ms, &mut out);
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
        if !s.link.connected {
            return Vec::new();
        }
        let mut out = Vec::new();
        let window = self.t.bounce_window_ms;
        {
            let link = &mut s.link;
            for stamps in [&mut link.in_stamps, &mut link.out_stamps] {
                stamps.retain(|_, v| {
                    v.retain(|at| now_ms.saturating_sub(*at) < window);
                    !v.is_empty()
                });
            }
        }
        let held: Vec<(String, NoteEntry)> = s
            .link
            .notes
            .iter()
            .filter_map(|(id, n)| n.held_in.clone().map(|e| (id.clone(), e)))
            .collect();
        for (id, note) in held {
            let key = entry_key(&note, s.link.peer_digest(&id));
            if self.allowed(&mut s.link.in_stamps, &key, now_ms, false) {
                s.link.note(&id).held_in = None;
                self.ask(&mut s, note, true, now_ms, &mut out);
            }
        }
        let waiting: Vec<(String, String)> = s
            .link
            .notes
            .iter()
            .filter_map(|(id, n)| n.held_out.as_ref().map(|h| (id.clone(), h.key.clone())))
            .collect();
        let mut freed = Vec::new();
        for (id, key) in waiting {
            if self.allowed(&mut s.link.out_stamps, &key, now_ms, false) {
                freed.push(id);
            }
        }
        for id in freed {
            let note = s.link.note(&id);
            if let Some(h) = note.held_out.take() {
                if let Some(b) = h.base {
                    note.base = Some(b);
                }
                if h.pushed {
                    note.pushing = true;
                }
                s.link.queue.push_front(id);
            }
        }
        if let Some(a) = &s.link.active
            && let Some(at) = a.sent_at
            && now_ms.saturating_sub(at) > self.t.answer_timeout_ms
        {
            let (xfer, id) = (a.xfer, a.id.clone());
            s.link.active = None;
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
        s.link.active.is_some() || s.link.exporting.is_some()
    }

    /// A note is being sent and not yet answered (the transfer slot is taken).
    pub fn transfer_open(&self) -> bool {
        lock(&self.state).link.active.is_some()
    }

    /// A file is arriving, being verified or being merged.
    pub fn receiving(&self) -> bool {
        !matches!(lock(&self.state).link.incoming, Incoming::Idle)
    }
}

/// What only the tests look at.
#[cfg(test)]
impl SyncPlan {
    /// The peer's operation set for `id` is one whose copy merged nothing new.
    pub(crate) fn is_fruitless(&self, id: &str, digest: &str) -> bool {
        lock(&self.memory.fruitless).get(id).map(String::as_str) == Some(digest)
    }

    /// Notes the bounce guard is holding back, both ways.
    pub(crate) fn held_back(&self) -> usize {
        let s = lock(&self.state);
        let held = s.link.notes.values();
        held.map(|n| usize::from(n.held_in.is_some()) + usize::from(n.held_out.is_some()))
            .sum()
    }
}

/// `file_error` reason for a delta that fell short: the sender is released and the whole note is asked for separately.
pub const DELTA_SHORT: &str = "delta short";

impl SyncPlan {
    fn ticket(s: &mut PlanState) -> u64 {
        s.next_ticket += 1;
        s.next_ticket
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
        let note = s.link.notes.get(id);
        let pending = note.is_some_and(|n| n.push_later || n.pushing)
            || s.link.active.as_ref().is_some_and(|a| a.id == id)
            || s.link.exporting.as_ref().is_some_and(|e| e.id == id);
        if pending {
            return true;
        }
        match (note.and_then(|n| n.confirmed_seq), s.known.get(id)) {
            (Some(confirmed), Some(known)) => known.seq > confirmed,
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
        if let Some(d) = note.digest.as_ref().or(s.link.peer_digest(&id)) {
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
        let key = entry_key(&note, s.link.peer_digest(&id));
        let requested = s.link.notes.get(&id).and_then(|n| n.requested.as_ref());
        if !force && requested == Some(&key) {
            return;
        }
        if !self.allowed(&mut s.link.in_stamps, &key, now, true) {
            if s.link.note(&id).held_in.replace(note).is_none() {
                out.push(log(format!("guard id={id} direction=in held-back")));
            }
            return;
        }
        let state = s.link.note(&id);
        state.held_in = None;
        state.requested = Some(key);
        let full_only = state.full_only;
        if full_only {
            out.push(send(LinkMessage::Want {
                ids: vec![id],
                base: None,
            }));
            return;
        }
        // Say what this side already holds so the peer can send just the rest.
        let ticket = Self::ticket(s);
        s.link.pending_heads.insert(ticket, id.clone());
        out.push(SyncAction::ReadHeads { ticket, id });
    }

    fn refuse(&self, s: &mut PlanState, xfer: i64, id: String, reason: &str) -> Vec<SyncAction> {
        if let Some(note) = s.link.notes.get_mut(&id) {
            note.requested = None;
        }
        let reason: String = reason.chars().take(200).collect();
        vec![
            log(format!("file-error id={id} reason={reason}")),
            send(LinkMessage::FileError { xfer, id, reason }),
        ]
    }

    /// A note listed without a digest has it read first, off the link thread; else it is told now.
    fn begin_tell(
        &self,
        s: &mut PlanState,
        candidates: Vec<NoteEntry>,
        first: bool,
    ) -> Vec<SyncAction> {
        let ids: Vec<String> = candidates
            .iter()
            .filter(|n| n.digest.is_none())
            .map(|n| n.id.clone())
            .collect();
        let trash = first && self.role == LinkRole::Phone;
        if ids.is_empty() && !trash {
            return self.tell(s, candidates, first, None);
        }
        let ticket = Self::ticket(s);
        s.link.pending_digests.insert(
            ticket,
            PendingDigests {
                notes: candidates,
                first,
            },
        );
        vec![SyncAction::ReadDigests { ticket, ids, trash }]
    }

    /// Decides which of `notes` (digests read) the peer has not been told about, and tells it.
    fn tell(
        &self,
        s: &mut PlanState,
        notes: Vec<NoteEntry>,
        first: bool,
        trash: Option<Vec<String>>,
    ) -> Vec<SyncAction> {
        if !s.link.connected {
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
                let note = s.link.notes.get(&n.id);
                let same = n.digest.is_some()
                    && note
                        .is_some_and(|x| x.announced == n.digest || x.confirmed_digest == n.digest);
                if same {
                    continue;
                }
            }
            if let Some(d) = &n.digest {
                s.link.note(&n.id).announced = Some(d.clone());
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
            if self.push_note(s, &n.id) {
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

    /// Queues a push of `id` if the peer's heads for the note are known.
    fn push_note(&self, s: &mut PlanState, id: &str) -> bool {
        let link = &mut s.link;
        if !link.connected || !valid_id(id) {
            return false;
        }
        let Some(heads) = link.notes.get(id).and_then(|n| n.peer_heads.clone()) else {
            return false;
        };
        if link.active.as_ref().is_some_and(|a| a.id == id) {
            link.note(id).push_later = true;
            return true;
        }
        if !link.queue.iter().any(|q| q == id) && link.queue.len() < MAX_QUEUE {
            link.queue.push_back(id.to_string());
        }
        let note = link.note(id);
        note.base.get_or_insert(heads);
        note.pushing = true;
        true
    }

    /// Starts the next export when nothing is being exported or sent.
    fn pump(&self, s: &mut PlanState) -> Vec<SyncAction> {
        if !s.link.connected || s.link.exporting.is_some() || s.link.active.is_some() {
            return Vec::new();
        }
        let Some(id) = s.link.queue.pop_front() else {
            return Vec::new();
        };
        let ticket = Self::ticket(s);
        let note = s.link.note(&id);
        let base = note.base.take();
        let pushed = std::mem::take(&mut note.pushing);
        s.link.exporting = Some(Exporting {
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

/// Splits deletes into `gone` messages that fit, by the same budget as `notes`.
fn gone_batches(notes: Vec<GoneNote>) -> Vec<Vec<GoneNote>> {
    let mut out: Vec<Vec<GoneNote>> = Vec::new();
    let mut size = 0usize;
    for n in notes {
        // An ID, and per author two IDs, a count and their punctuation.
        let cost = 80 + n.heads.len() * 80;
        match out.last_mut() {
            Some(batch)
                if size + cost <= NOTES_BATCH_BYTES as usize
                    && batch.len() < NOTES_PER_MESSAGE as usize =>
            {
                batch.push(n);
                size += cost;
            }
            _ => {
                out.push(vec![n]);
                size = cost;
            }
        }
    }
    out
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
