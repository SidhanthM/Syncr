//! One side of a sync, scripted. A [`Dialogue`] is a `SyncPlan` with what the peer says and what this side's platform
//! answers played into it: [`note`], [`heads`], [`incoming`], [`ready`] and [`applied`] write those messages and
//! answers. [`Heard`] reads back from the plan's actions what it sent, what it had stored and what it refused. A supplied
//! clock, no sleeps, no files.
use crate::{
    ApplyResult, ExportResult, IncomingStep, LinkMessage, LinkRole, NoteEntry, SyncAction,
    SyncMemory, SyncPlan, link::wire::FileOffer,
};
use std::{collections::HashMap, ops::Deref, sync::Arc};

/// The hash every scripted file is offered with and, unless a test says otherwise, arrives with.
const SHA: &str = "ab00ab00ab00ab00ab00ab00ab00ab00ab00ab00ab00ab00ab00ab00ab00ab00";

/// A connected plan. It is used as the plan itself; these methods play several steps of one exchange.
pub(crate) struct Dialogue(Arc<SyncPlan>);

impl Deref for Dialogue {
    type Target = SyncPlan;
    fn deref(&self) -> &SyncPlan {
        &self.0
    }
}

impl Dialogue {
    /// A connection with a memory of its own.
    pub(crate) fn new(role: LinkRole) -> Dialogue {
        let d = Dialogue::unconnected(role, SyncMemory::new());
        d.connected();
        d
    }

    /// A plan on `memory` that has not connected yet.
    pub(crate) fn unconnected(role: LinkRole, memory: Arc<SyncMemory>) -> Dialogue {
        Dialogue(SyncPlan::new(role, memory))
    }

    /// `local_notes`, with the platform's reading of digests and trash (none to find) played at once, so every role
    /// gets its messages.
    pub(crate) fn tell(
        &self,
        notes: Vec<NoteEntry>,
        replace: bool,
        first: bool,
    ) -> Vec<SyncAction> {
        let mut actions = self.local_notes(notes, replace, first);
        let read = actions.iter().find_map(|a| match a {
            SyncAction::ReadDigests { ticket, trash, .. } => Some((*ticket, *trash)),
            _ => None,
        });
        if let Some((ticket, trash)) = read {
            actions.extend(self.digests_read(ticket, vec![], trash.then(Vec::new)));
        }
        actions
    }

    /// `actions`, with the platform's reading of heads (nothing held) played at once after each request for them.
    pub(crate) fn nothing_held(&self, mut actions: Vec<SyncAction>) -> Vec<SyncAction> {
        let tickets: Vec<u64> = actions
            .iter()
            .filter_map(|a| match a {
                SyncAction::ReadHeads { ticket, .. } => Some(*ticket),
                _ => None,
            })
            .collect();
        for ticket in tickets {
            actions.extend(self.heads_read(ticket, None));
        }
        actions
    }

    /// The peer announces `n` and the platform says it differs: the actions that follow (a reading of heads, or a held-back
    /// line).
    pub(crate) fn differs_in_notes(&self, n: NoteEntry, now: u64) -> Vec<SyncAction> {
        let id = n.id.clone();
        let first = self.peer_notes(vec![n], None);
        let ticket = first.compare().expect("the peer's notes are compared");
        self.compared(ticket, vec![id], now)
    }

    /// The peer confirms `have` with `digest` and the platform says it differs.
    pub(crate) fn differs_in_have(&self, id: &str, digest: &str, now: u64) -> Vec<SyncAction> {
        let first = self.peer_have(id.into(), 1, Some(digest.into()));
        match first.compare() {
            Some(t) => self.compared(t, vec![id.into()], now),
            None => Vec::new(),
        }
    }

    /// [`Dialogue::differs_in_notes`] with nothing held here: up to the `want`.
    pub(crate) fn ask_via_notes(&self, n: NoteEntry, now: u64) -> Vec<SyncAction> {
        self.nothing_held(self.differs_in_notes(n, now))
    }

    /// [`Dialogue::differs_in_have`] with nothing held here: up to the `want`.
    pub(crate) fn ask_via_have(&self, id: &str, digest: &str, now: u64) -> Vec<SyncAction> {
        self.nothing_held(self.differs_in_have(id, digest, now))
    }

    /// Every chunk and the end of the file `offer` describes (one chunk of 1,000 bytes, [`incoming`]).
    pub(crate) fn arrive(&self, xfer: i64) {
        self.incoming_chunk(xfer, 0, 1_000);
        self.incoming_end(xfer);
    }

    /// The hash of incoming file `xfer` is the offered one: what the plan then asks for.
    pub(crate) fn verify(&self, xfer: i64) -> Vec<SyncAction> {
        match self.incoming_hashed(xfer, SHA.into()) {
            Ok(IncomingStep::Take { actions }) => actions,
            Ok(IncomingStep::Ignore) => Vec::new(),
            other => panic!("{other:?}"),
        }
    }

    /// An incoming file offered, written, verified and merged with `result`; the actions that the result gave.
    pub(crate) fn receive(
        &self,
        offer: FileOffer,
        result: ApplyResult,
        now: u64,
    ) -> Vec<SyncAction> {
        let xfer = offer.xfer;
        let accepted = self.peer_file(offer);
        assert!(
            matches!(accepted.as_slice(), [SyncAction::AcceptFile { .. }]),
            "accepted: {accepted:?}"
        );
        self.arrive(xfer);
        let apply = self.verify(xfer);
        let ticket = apply.store().expect("a verified file is merged");
        self.applied(ticket, result, now)
    }

    /// The peer wants one note, it is exported as a whole copy of `seq`, and this is the offer (the transfer is now
    /// awaiting the peer's answer).
    pub(crate) fn send_note(&self, id: &str, seq: u64, digest: &str, now: u64) -> FileOffer {
        let started = self.peer_want(vec![id.into()], None);
        let (ticket, ..) = started.export().expect("a want starts an export");
        let done = self.export_done(ticket, ready(seq, Some(digest), false, None), now);
        done.offer().expect("the export is offered")
    }
}

// ------------------------------------------------------------------ what is said

pub(crate) fn note(id: &str, seq: i64, digest: Option<&str>) -> NoteEntry {
    NoteEntry {
        id: id.into(),
        seq,
        title: format!("Title {id}"),
        digest: digest.map(Into::into),
        ops: digest.map(|_| 3),
    }
}

pub(crate) fn heads(author: &str, op: &str) -> HashMap<String, String> {
    HashMap::from([(author.to_string(), op.to_string())])
}

/// The peer's offer of a file of `id`: one chunk of 1,000 bytes.
pub(crate) fn incoming(
    id: &str,
    xfer: i64,
    delta: bool,
    h: Option<HashMap<String, String>>,
) -> FileOffer {
    FileOffer {
        xfer,
        id: id.into(),
        seq: 4,
        size: 1_000,
        sha256: SHA.into(),
        chunks: 1,
        delta,
        heads: h,
    }
}

/// The platform's staged export.
pub(crate) fn ready(
    seq: u64,
    digest: Option<&str>,
    delta: bool,
    h: Option<HashMap<String, String>>,
) -> ExportResult {
    ExportResult::Ready {
        seq,
        size: 1_000,
        sha256: SHA.into(),
        chunks: 1,
        delta,
        heads: h,
        digest: digest.map(Into::into),
    }
}

/// The platform's merge that took every operation.
pub(crate) fn applied(seq: u64, digest: &str) -> ApplyResult {
    ApplyResult::Applied {
        seq,
        digest: Some(digest.into()),
        ops: Some(5),
        rejected: 0,
        nothing_new: false,
    }
}

// ------------------------------------------------------------------ what is heard

/// An `Export`: its ticket, note, base and whether it is a push.
pub(crate) type Exported = (u64, String, Option<HashMap<String, String>>, bool);

/// What the plan's actions say.
pub(crate) trait Heard {
    /// The control messages sent to the peer, in order.
    fn sent(&self) -> Vec<LinkMessage>;
    /// The notes announced to the peer.
    fn announced(&self) -> Vec<String>;
    /// The notes asked of the peer.
    fn wanted(&self) -> Vec<String>;
    /// The files refused, as the peer is told: transfer, note and reason.
    fn refused(&self) -> Vec<(i64, String, String)>;
    fn logged(&self) -> Vec<String>;
    /// The ticket of the merge that stores an incoming file.
    fn store(&self) -> Option<u64>;
    /// The file offered to the peer.
    fn offer(&self) -> Option<FileOffer>;
    fn export(&self) -> Option<Exported>;
    /// The ticket of a comparison with this side's copies.
    fn compare(&self) -> Option<u64>;
    /// Whether the comparison is the one a `have` starts.
    fn compare_from_have(&self) -> Option<bool>;
    /// The ticket of a reading of this side's heads.
    fn heads_ticket(&self) -> Option<u64>;
}

impl Heard for [SyncAction] {
    fn sent(&self) -> Vec<LinkMessage> {
        self.iter()
            .filter_map(|a| match a {
                SyncAction::Send { message } => Some(message.clone()),
                _ => None,
            })
            .collect()
    }
    fn announced(&self) -> Vec<String> {
        self.sent()
            .into_iter()
            .flat_map(|m| match m {
                LinkMessage::Notes { notes, .. } => notes.into_iter().map(|n| n.id).collect(),
                _ => Vec::new(),
            })
            .collect()
    }
    fn wanted(&self) -> Vec<String> {
        self.sent()
            .into_iter()
            .flat_map(|m| match m {
                LinkMessage::Want { ids, .. } => ids,
                _ => Vec::new(),
            })
            .collect()
    }
    fn refused(&self) -> Vec<(i64, String, String)> {
        self.sent()
            .into_iter()
            .filter_map(|m| match m {
                LinkMessage::FileError { xfer, id, reason } => Some((xfer, id, reason)),
                _ => None,
            })
            .collect()
    }
    fn logged(&self) -> Vec<String> {
        self.iter()
            .filter_map(|a| match a {
                SyncAction::Log { line } => Some(line.clone()),
                _ => None,
            })
            .collect()
    }
    fn store(&self) -> Option<u64> {
        self.iter().find_map(|a| match a {
            SyncAction::Apply { ticket, .. } => Some(*ticket),
            _ => None,
        })
    }
    fn offer(&self) -> Option<FileOffer> {
        self.iter().find_map(|a| match a {
            SyncAction::Offer { offer, .. } => Some(offer.clone()),
            _ => None,
        })
    }
    fn export(&self) -> Option<Exported> {
        self.iter().find_map(|a| match a {
            SyncAction::Export {
                ticket,
                id,
                base,
                pushed,
            } => Some((*ticket, id.clone(), base.clone(), *pushed)),
            _ => None,
        })
    }
    fn compare(&self) -> Option<u64> {
        self.iter().find_map(|a| match a {
            SyncAction::Compare { ticket, .. } => Some(*ticket),
            _ => None,
        })
    }
    fn compare_from_have(&self) -> Option<bool> {
        self.iter().find_map(|a| match a {
            SyncAction::Compare { from_have, .. } => Some(*from_have),
            _ => None,
        })
    }
    fn heads_ticket(&self) -> Option<u64> {
        self.iter().find_map(|a| match a {
            SyncAction::ReadHeads { ticket, .. } => Some(*ticket),
            _ => None,
        })
    }
}
