//! SyncPlan (deepen-link P.3, P.4). Table-driven where a rule is the same on both sides: each runs once per role. A supplied clock,
//! no sleeps, and the platform's work (reading digests, exporting, merging) is played by the test.
use crate::{
    ApplyResult, ExportResult, IncomingStep, LinkMessage, LinkRole, NoteEntry, OwnDigest,
    SyncAction, SyncMemory, SyncPlan, encode_link_message,
    link::wire::{FileOffer, MAX_NOTE_TITLE},
    link_timings,
};
use std::{collections::HashMap, sync::Arc};

const ROLES: [LinkRole; 2] = [LinkRole::Phone, LinkRole::Mac];
const SHA: &str = "ab00ab00ab00ab00ab00ab00ab00ab00ab00ab00ab00ab00ab00ab00ab00ab00";

fn plan(role: LinkRole, delta: bool, push: bool) -> Arc<SyncPlan> {
    let p = SyncPlan::new(role, SyncMemory::new());
    p.connected(1, delta, push);
    p
}

fn note(id: &str, seq: i64, digest: Option<&str>) -> NoteEntry {
    NoteEntry {
        id: id.into(),
        seq,
        title: format!("Title {id}"),
        digest: digest.map(Into::into),
        ops: digest.map(|_| 3),
    }
}

fn heads(author: &str, op: &str) -> HashMap<String, String> {
    HashMap::from([(author.to_string(), op.to_string())])
}

fn sent(actions: &[SyncAction]) -> Vec<LinkMessage> {
    actions
        .iter()
        .filter_map(|a| match a {
            SyncAction::Send { message } => Some(message.clone()),
            _ => None,
        })
        .collect()
}

fn logs(actions: &[SyncAction]) -> Vec<String> {
    actions
        .iter()
        .filter_map(|a| match a {
            SyncAction::Log { line } => Some(line.clone()),
            _ => None,
        })
        .collect()
}

fn announced_ids(actions: &[SyncAction]) -> Vec<String> {
    sent(actions)
        .into_iter()
        .flat_map(|m| match m {
            LinkMessage::Notes { notes, .. } => notes.into_iter().map(|n| n.id).collect(),
            _ => Vec::new(),
        })
        .collect()
}

fn wants(actions: &[SyncAction]) -> Vec<String> {
    sent(actions)
        .into_iter()
        .flat_map(|m| match m {
            LinkMessage::Want { ids, .. } => ids,
            _ => Vec::new(),
        })
        .collect()
}

fn file_errors(actions: &[SyncAction]) -> Vec<(i64, String, String)> {
    sent(actions)
        .into_iter()
        .filter_map(|m| match m {
            LinkMessage::FileError { xfer, id, reason } => Some((xfer, id, reason)),
            _ => None,
        })
        .collect()
}

/// An `Export`: its ticket, note, base and whether it is a push.
type Exported = (u64, String, Option<HashMap<String, String>>, bool);

fn export_ticket(actions: &[SyncAction]) -> Option<Exported> {
    actions.iter().find_map(|a| match a {
        SyncAction::Export {
            ticket,
            id,
            base,
            pushed,
        } => Some((*ticket, id.clone(), base.clone(), *pushed)),
        _ => None,
    })
}

/// The comparison a `have` starts is marked as one.
fn have_compare(actions: &[SyncAction]) -> Option<bool> {
    actions.iter().find_map(|a| match a {
        SyncAction::Compare { from_have, .. } => Some(*from_have),
        _ => None,
    })
}

fn compare_ticket(actions: &[SyncAction]) -> Option<u64> {
    actions.iter().find_map(|a| match a {
        SyncAction::Compare { ticket, .. } => Some(*ticket),
        _ => None,
    })
}

fn heads_ticket(actions: &[SyncAction]) -> Option<u64> {
    actions.iter().find_map(|a| match a {
        SyncAction::ReadHeads { ticket, .. } => Some(*ticket),
        _ => None,
    })
}

fn offer_of(actions: &[SyncAction]) -> Option<FileOffer> {
    actions.iter().find_map(|a| match a {
        SyncAction::Offer { offer, .. } => Some(offer.clone()),
        _ => None,
    })
}

fn ready(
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

/// `local_notes`, with the platform's reading of digests and trash (none to find) played at once, so every role gets its messages.
fn tell(
    p: &SyncPlan,
    notes: Vec<NoteEntry>,
    replace: bool,
    first: bool,
    now: u64,
) -> Vec<SyncAction> {
    let mut actions = p.local_notes(notes, replace, first, now);
    let read = actions.iter().find_map(|a| match a {
        SyncAction::ReadDigests { ticket, trash, .. } => Some((*ticket, *trash)),
        _ => None,
    });
    if let Some((ticket, trash)) = read {
        actions.extend(p.digests_read(ticket, vec![], trash.then(Vec::new), now));
    }
    actions
}

/// The peer announces `n` and the platform says it differs: the actions that follow (a `want`, or a held-back line).
fn ask_via_notes(p: &SyncPlan, n: NoteEntry, now: u64) -> Vec<SyncAction> {
    let id = n.id.clone();
    let first = p.peer_notes(vec![n], None, now);
    let ticket = compare_ticket(&first).expect("a v1 peer's notes are compared");
    p.compared(ticket, vec![id], now)
}

/// The peer confirms `have` with `digest` and the platform says it differs.
fn ask_via_have(p: &SyncPlan, id: &str, digest: &str, now: u64) -> Vec<SyncAction> {
    let first = p.peer_have(id.into(), 1, Some(digest.into()), now);
    match compare_ticket(&first) {
        Some(t) => p.compared(t, vec![id.into()], now),
        None => Vec::new(),
    }
}

/// Every chunk and the end of the file `offer` describes (one chunk of 1,000 bytes, [`incoming`]).
fn arrive(p: &SyncPlan, xfer: i64) {
    p.incoming_chunk(xfer, 0, 1_000);
    p.incoming_end(xfer);
}

/// The hash of incoming file `xfer` is the offered one: what the plan then asks for.
fn verify(p: &SyncPlan, xfer: i64) -> Vec<SyncAction> {
    match p.incoming_hashed(xfer, SHA.into()) {
        Ok(IncomingStep::Take { actions }) => actions,
        Ok(IncomingStep::Ignore) => Vec::new(),
        other => panic!("{other:?}"),
    }
}

/// An incoming file offered, written, verified and merged with `result`; the actions that the result gave.
fn receive(p: &SyncPlan, offer: FileOffer, result: ApplyResult, now: u64) -> Vec<SyncAction> {
    let xfer = offer.xfer;
    let accepted = p.peer_file(offer, now);
    assert!(
        matches!(accepted.as_slice(), [SyncAction::AcceptFile { .. }]),
        "accepted: {accepted:?}"
    );
    arrive(p, xfer);
    let apply = verify(p, xfer);
    let Some(SyncAction::Apply { ticket, .. }) = apply.first().cloned() else {
        panic!("verified file is merged: {apply:?}")
    };
    p.applied(ticket, result, now)
}

fn incoming(id: &str, xfer: i64, delta: bool, h: Option<HashMap<String, String>>) -> FileOffer {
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

fn applied(seq: u64, digest: &str) -> ApplyResult {
    ApplyResult::Applied {
        seq,
        digest: Some(digest.into()),
        ops: Some(5),
        rejected: 0,
        nothing_new: false,
    }
}

/// Wants one note, exports it as a whole copy of `seq`, and returns the offer (the transfer is now awaiting the peer's answer).
fn send_note(p: &SyncPlan, id: &str, seq: u64, digest: &str, now: u64) -> FileOffer {
    let started = p.peer_want(vec![id.into()], None, now);
    let (ticket, ..) = export_ticket(&started).expect("a want starts an export");
    let done = p.export_done(ticket, ready(seq, Some(digest), false, None), now);
    offer_of(&done).expect("the export is offered")
}

// ---------------------------------------------------------------------------------------------------------------- P.4 rows

#[test]
fn a_note_is_not_asked_for_more_than_three_times_a_minute_in_either_direction() {
    for role in ROLES {
        // Asking: the same note and operation set, three times in a minute and no more; tried again once the minute has passed.
        let p = plan(role, false, false);
        for i in 0..3 {
            let got = ask_via_have(&p, "a", "D1", 1_000 + i * 100);
            assert_eq!(wants(&got), vec!["a"], "{role:?} ask {i}");
        }
        let held = ask_via_have(&p, "a", "D1", 1_400);
        assert!(wants(&held).is_empty(), "{role:?} the fourth is held back");
        assert_eq!(logs(&held), vec!["guard id=a direction=in held-back"]);
        assert_eq!(p.held_back(), 1);
        assert!(
            wants(&p.tick(30_000)).is_empty(),
            "{role:?} still held at half a minute"
        );
        let freed = p.tick(61_001);
        assert_eq!(
            wants(&freed),
            vec!["a"],
            "{role:?} tried again when a slot frees"
        );
        assert_eq!(p.held_back(), 0);
        // Another operation set of the same note is another key.
        assert_eq!(wants(&ask_via_have(&p, "a", "D2", 61_100)), vec!["a"]);

        // A note with no digest: note and sequence.
        let p = plan(role, false, false);
        for i in 0..3u64 {
            assert_eq!(
                wants(&p.ask_for(vec![note("b", 7, None)], 1_000 + i)),
                vec!["b"]
            );
            // The copy arrives and is merged: the request is settled, but still counts toward the minute.
            receive(
                &p,
                incoming("b", 100 + i as i64, false, None),
                applied(1, "X"),
                1_000 + i,
            );
        }
        let held = p.ask_for(vec![note("b", 7, None)], 1_100);
        assert_eq!(
            logs(&held),
            vec!["guard id=b direction=in held-back"],
            "{role:?} same note and sequence"
        );
        assert_eq!(
            wants(&p.ask_for(vec![note("b", 8, None)], 1_200)),
            vec!["b"],
            "{role:?} a newer sequence is another request"
        );

        // Sending: the same note and operation set is not sent more than three times a minute; a held-back one is exported again later.
        let p = plan(role, false, false);
        for i in 0..3u64 {
            let started = p.peer_want(vec!["c".into()], None, 2_000 + i * 100);
            let (ticket, ..) = export_ticket(&started).expect("export");
            let offer =
                offer_of(&p.export_done(ticket, ready(5, Some("D"), false, None), 2_000 + i * 100))
                    .expect("offered");
            p.peer_have("c".into(), 5, Some("D".into()), 2_050 + i * 100);
            assert_eq!(offer.id, "c");
        }
        let started = p.peer_want(vec!["c".into()], None, 2_400);
        let (ticket, ..) = export_ticket(&started).expect("export");
        let refused = p.export_done(ticket, ready(5, Some("D"), false, None), 2_400);
        assert_eq!(logs(&refused), vec!["guard id=c direction=out held-back"]);
        assert!(
            refused.contains(&SyncAction::Discard { ticket }),
            "the staged file is dropped"
        );
        assert!(offer_of(&refused).is_none());
        assert_eq!(p.held_back(), 1);
        assert!(export_ticket(&p.tick(30_000)).is_none());
        assert_eq!(
            export_ticket(&p.tick(62_001)).map(|e| e.1),
            Some("c".into()),
            "{role:?} exported again when a slot frees"
        );
        // With no digest the key is the sequence.
        let p = plan(role, false, false);
        for i in 0..3u64 {
            let started = p.peer_want(vec!["d".into()], None, 3_000 + i);
            let (ticket, ..) = export_ticket(&started).expect("export");
            assert!(
                offer_of(&p.export_done(ticket, ready(9, None, false, None), 3_000 + i)).is_some()
            );
            p.peer_have("d".into(), 9, None, 3_000 + i);
        }
        let started = p.peer_want(vec!["d".into()], None, 3_100);
        let (ticket, ..) = export_ticket(&started).expect("export");
        assert!(
            offer_of(&p.export_done(ticket, ready(9, None, false, None), 3_100)).is_none(),
            "{role:?} same note and sequence"
        );
    }
}

#[test]
fn a_changed_note_is_announced_when_its_digest_differs_and_its_sequence_has_not_gone_backwards() {
    for role in ROLES {
        let p = plan(role, false, false);
        let first = tell(
            &p,
            vec![note("a", 1, Some("D1")), note("b", 1, Some("E1"))],
            true,
            true,
            100,
        );
        assert_eq!(
            announced_ids(&first),
            vec!["a", "b"],
            "{role:?} the whole list at the start"
        );
        // A newer sequence with the same digest says nothing new.
        assert!(
            announced_ids(&p.local_notes(vec![note("a", 2, Some("D1"))], false, false, 200))
                .is_empty(),
            "{role:?}"
        );
        // A different digest does.
        let changed = p.local_notes(vec![note("a", 3, Some("D2"))], false, false, 300);
        assert_eq!(announced_ids(&changed), vec!["a"]);
        // A listing that lags a save (an older sequence with another digest) says nothing.
        assert!(
            announced_ids(&p.local_notes(vec![note("a", 2, Some("D3"))], false, false, 400))
                .is_empty(),
            "{role:?} lag"
        );
        // The same digest again, however often it is listed, is silent.
        assert!(
            announced_ids(&p.local_notes(vec![note("a", 3, Some("D2"))], false, false, 500))
                .is_empty()
        );
        // A digest the peer confirmed with `have` is not announced either.
        p.peer_have("b".into(), 1, Some("E2".into()), 600);
        assert!(
            announced_ids(&p.local_notes(vec![note("b", 2, Some("E2"))], false, false, 700))
                .is_empty(),
            "{role:?} confirmed by the peer"
        );
        assert_eq!(
            announced_ids(&p.local_notes(vec![note("b", 3, Some("E3"))], false, false, 800)),
            vec!["b"]
        );
    }
}

#[test]
fn a_note_without_a_digest_is_announced_by_sequence_and_a_v1_phone_has_its_digests_read_first() {
    // A link v0 peer: no digests, by sequence, and both roles that announce at all.
    let p = SyncPlan::new(LinkRole::Phone, SyncMemory::new());
    p.connected(0, false, false);
    let first = p.local_notes(vec![note("a", 1, None)], true, true, 0);
    assert_eq!(announced_ids(&first), vec!["a"]);
    assert!(announced_ids(&p.local_notes(vec![note("a", 1, None)], true, false, 1)).is_empty());
    assert_eq!(
        announced_ids(&p.local_notes(vec![note("a", 2, None)], true, false, 2)),
        vec!["a"]
    );
    assert!(
        announced_ids(&p.local_notes(vec![note("a", 1, None)], true, false, 3)).is_empty(),
        "older sequence"
    );
    // The Mac says nothing to a v0 phone.
    let m = SyncPlan::new(LinkRole::Mac, SyncMemory::new());
    m.connected(0, false, false);
    assert!(
        m.local_notes(vec![note("a", 1, Some("D"))], false, true, 0)
            .is_empty()
    );

    // A v1 phone: the first list reads digests and the trash, then goes out trash first and alone.
    let p = plan(LinkRole::Phone, false, false);
    let read = p.local_notes(vec![note("a", 1, None), note("b", 2, None)], true, true, 0);
    let [SyncAction::ReadDigests { ticket, ids, trash }] = read.as_slice() else {
        panic!("digests are read: {read:?}")
    };
    assert_eq!(
        (ids.as_slice(), *trash),
        (["a".to_string(), "b".to_string()].as_slice(), true)
    );
    let told = p.digests_read(
        *ticket,
        vec![OwnDigest {
            id: "a".into(),
            digest: "DA".into(),
            ops: 4,
        }],
        Some(vec!["gone".into()]),
        1,
    );
    let messages = sent(&told);
    assert_eq!(
        messages[0],
        LinkMessage::Notes {
            notes: vec![],
            trash: Some(vec!["gone".into()])
        }
    );
    let LinkMessage::Notes { notes, trash: None } = &messages[1] else {
        panic!("{messages:?}")
    };
    assert_eq!(notes[0].digest.as_deref(), Some("DA"));
    assert_eq!(notes[0].ops, Some(4));
    assert_eq!(
        notes[1].digest, None,
        "a digest that could not be read goes without"
    );
    // A later change reads only what changed; an unchanged sequence reads nothing.
    assert!(
        p.local_notes(vec![note("a", 1, None), note("b", 2, None)], true, false, 2)
            .is_empty()
    );
    let read = p.local_notes(vec![note("a", 1, None), note("b", 3, None)], true, false, 3);
    let [SyncAction::ReadDigests { ids, trash, .. }] = read.as_slice() else {
        panic!("{read:?}")
    };
    assert_eq!(
        (ids.as_slice(), *trash),
        (["b".to_string()].as_slice(), false)
    );
}

#[test]
fn the_peers_have_does_not_fetch_while_this_side_holds_newer_changes_or_a_push() {
    for role in ROLES {
        // Sent and confirmed at sequence 5: a different digest means a fetch.
        let p = plan(role, true, true);
        tell(&p, vec![note("a", 5, Some("D5"))], true, true, 0);
        let offer = send_note(&p, "a", 5, "D5", 10);
        let confirmed = p.peer_have("a".into(), 5, Some("PEER".into()), 20);
        assert!(confirmed.contains(&SyncAction::EndTransfer { xfer: offer.xfer }));
        assert!(
            compare_ticket(&confirmed).is_some(),
            "{role:?} nothing newer here: the digests differ for real"
        );
        assert_eq!(have_compare(&confirmed), Some(true));

        // Typed on since (sequence 6): the digests differ only because this side holds more.
        let p = plan(role, true, true);
        tell(&p, vec![note("a", 5, Some("D5"))], true, true, 0);
        send_note(&p, "a", 5, "D5", 10);
        p.local_notes(vec![note("a", 6, Some("D6"))], false, false, 15);
        let typed = p.peer_have("a".into(), 5, Some("PEER".into()), 20);
        assert!(
            compare_ticket(&typed).is_none(),
            "{role:?} typed on since the confirmed file"
        );

        // A push waiting (the transfer in flight when a change came in), or in flight: no fetch either.
        let p = plan(role, true, true);
        tell(&p, vec![note("a", 5, Some("D5"))], true, true, 0);
        p.peer_want(
            vec!["a".into()],
            Some(HashMap::from([("a".to_string(), heads("x", "1"))])),
            5,
        );
        // The note is exporting now, so a second state: a push for it queues for after.
        let pushed = p.try_push("a".into(), 6);
        assert!(pushed.pushed, "{role:?} known heads allow a push");
        let during = p.peer_have("a".into(), 5, Some("PEER".into()), 7);
        assert!(
            compare_ticket(&during).is_none(),
            "{role:?} a push is waiting or in flight"
        );

        // The comparison is repeated when the answer comes back: a change in the meantime wins.
        let p = plan(role, true, true);
        tell(&p, vec![note("a", 5, Some("D5"))], true, true, 0);
        send_note(&p, "a", 5, "D5", 10);
        let asked = p.peer_have("a".into(), 5, Some("PEER".into()), 20);
        let ticket = compare_ticket(&asked).expect("compared");
        p.local_notes(vec![note("a", 6, Some("D6"))], false, false, 25);
        assert!(
            wants(&p.compared(ticket, vec!["a".into()], 30)).is_empty(),
            "{role:?} typed on while the digest was read"
        );
    }
}

#[test]
fn a_copy_whose_only_extra_operations_were_rejected_is_not_asked_for_until_the_digest_changes() {
    for role in ROLES {
        let memory = SyncMemory::new();
        let p = SyncPlan::new(role, memory.clone());
        p.connected(1, false, false);
        assert_eq!(
            wants(&ask_via_notes(&p, note("a", 4, Some("P1")), 0)),
            vec!["a"]
        );
        // Its copy merged nothing new: every extra operation was rejected.
        let after = receive(
            &p,
            incoming("a", 1, false, None),
            ApplyResult::Applied {
                seq: 4,
                digest: Some("MINE".into()),
                ops: Some(2),
                rejected: 3,
                nothing_new: true,
            },
            10,
        );
        assert_eq!(sent(&after).len(), 1, "the peer is still told with `have`");
        assert!(p.is_fruitless("a".into(), "P1".into()));
        // The same operation set announced again, or confirmed by `have`, is not asked for.
        assert!(
            wants(&ask_via_notes(&p, note("a", 4, Some("P1")), 20)).is_empty(),
            "{role:?} settled"
        );
        assert!(
            wants(&ask_via_have(&p, "a", "P1", 30)).is_empty(),
            "{role:?} settled by have too"
        );
        // Another connection: still settled.
        p.closed();
        p.connected(1, false, false);
        assert!(
            wants(&ask_via_notes(&p, note("a", 4, Some("P1")), 40)).is_empty(),
            "{role:?} settled across a connection"
        );
        let next = SyncPlan::new(role, memory.clone());
        next.connected(1, false, false);
        assert!(
            wants(&ask_via_notes(&next, note("a", 4, Some("P1")), 50)).is_empty(),
            "{role:?} settled across plans that share memory"
        );
        // The peer's digest changed: asked for again.
        assert_eq!(
            wants(&ask_via_notes(&next, note("a", 5, Some("P2")), 60)),
            vec!["a"],
            "{role:?}"
        );
        assert!(!next.is_fruitless("a".into(), "P1".into()));
    }
}

#[test]
fn a_refused_transfer_is_retried_once_per_connection_per_note_and_a_short_delta_is_not_a_refusal() {
    for role in ROLES {
        let p = plan(role, false, false);
        let first = send_note(&p, "a", 1, "D", 0);
        let again = p.peer_file_error(first.xfer, "a".into(), "hash".into(), 10);
        assert!(again.contains(&SyncAction::EndTransfer { xfer: first.xfer }));
        assert!(logs(&again).iter().any(|l| l.contains("retrying once")));
        let (ticket, id, base, _) = export_ticket(&again).expect("a fresh export");
        assert_eq!(
            (id.as_str(), base),
            ("a", None),
            "a retry sends the whole note"
        );
        let second = offer_of(&p.export_done(ticket, ready(1, Some("D2"), false, None), 20))
            .expect("offered");
        assert_eq!(second.xfer, first.xfer + 1);
        let gave_up = p.peer_file_error(second.xfer, "a".into(), "hash".into(), 30);
        assert!(
            export_ticket(&gave_up).is_none(),
            "{role:?} once per connection"
        );
        assert!(logs(&gave_up).iter().any(|l| l.contains("giving up")));
        assert!(!p.sending());
        // Another note has its own retry; the next connection starts again.
        let other = send_note(&p, "b", 1, "E", 40);
        assert!(
            export_ticket(&p.peer_file_error(other.xfer, "b".into(), "x".into(), 50)).is_some()
        );
        p.closed();
        p.connected(1, false, false);
        let fresh = send_note(&p, "a", 1, "D3", 60);
        assert!(
            export_ticket(&p.peer_file_error(fresh.xfer, "a".into(), "x".into(), 70)).is_some(),
            "{role:?} per connection"
        );

        // "delta short" frees the slot and does not retry: the receiver asks for the whole note.
        let p = plan(role, true, true);
        let started = p.peer_want(
            vec!["a".into()],
            Some(HashMap::from([("a".to_string(), heads("x", "1"))])),
            0,
        );
        let (ticket, ..) = export_ticket(&started).expect("export");
        let delta =
            offer_of(&p.export_done(ticket, ready(2, Some("D"), true, Some(heads("x", "2"))), 5))
                .expect("offered");
        assert!(delta.delta);
        let short = p.peer_file_error(delta.xfer, "a".into(), "delta short".into(), 10);
        assert!(
            export_ticket(&short).is_none() && logs(&short).is_empty(),
            "{role:?} not a refusal"
        );
        assert!(!p.sending());
        // The receiver's request for the whole note then comes as an ordinary want.
        assert!(export_ticket(&p.peer_want(vec!["a".into()], None, 20)).is_some());
    }
}

#[test]
fn a_file_this_side_cannot_read_ends_the_transfer_without_a_retry() {
    for role in ROLES {
        let p = plan(role, false, false);
        let offer = send_note(&p, "a", 1, "D", 0);
        p.peer_want(vec!["b".into()], None, 1);
        let done = p.outgoing_failed(offer.xfer, 2);
        assert!(done.contains(&SyncAction::EndTransfer { xfer: offer.xfer }));
        assert_eq!(
            export_ticket(&done).map(|e| e.1),
            Some("b".into()),
            "{role:?} the next note goes out"
        );
        assert!(p.outgoing_failed(offer.xfer, 3).is_empty(), "once");
    }
}

#[test]
fn no_answer_after_the_last_chunk_ends_the_transfer_after_sixty_seconds() {
    for role in ROLES {
        let p = plan(role, false, false);
        let first = send_note(&p, "a", 1, "D", 1_000);
        p.peer_want(vec!["b".into()], None, 1_000);
        // Not yet written: the wait has not begun.
        assert!(
            p.tick(500_000).is_empty(),
            "{role:?} the clock starts at the last chunk"
        );
        p.transfer_sent(first.xfer, 1_000);
        assert!(p.tick(60_999).is_empty());
        let late = p.tick(61_001);
        assert!(
            late.contains(&SyncAction::EndTransfer { xfer: first.xfer }),
            "{role:?}"
        );
        assert!(
            logs(&late)
                .iter()
                .any(|l| l.contains("no answer for transfer"))
        );
        assert_eq!(
            export_ticket(&late).map(|e| e.1),
            Some("b".into()),
            "the next note goes out"
        );
    }
}

#[test]
fn after_installing_the_peers_file_its_heads_are_trusted_only_if_nothing_was_rejected() {
    for role in ROLES {
        for (rejected, trusted) in [(0u32, true), (2, false)] {
            let p = plan(role, true, true);
            let h = heads("x", "9");
            receive(
                &p,
                incoming("a", 1, true, Some(h)),
                ApplyResult::Applied {
                    seq: 4,
                    digest: Some("D".into()),
                    ops: Some(5),
                    rejected,
                    nothing_new: false,
                },
                0,
            );
            assert_eq!(
                p.try_push("a".into(), 10).pushed,
                trusted,
                "{role:?} rejected={rejected}"
            );
        }
    }
}

#[test]
fn a_file_offered_while_one_is_being_merged_is_refused_busy() {
    for role in ROLES {
        let p = plan(role, false, false);
        assert!(matches!(
            p.peer_file(incoming("a", 1, false, None), 0).as_slice(),
            [SyncAction::AcceptFile { .. }]
        ));
        // While chunks arrive.
        let busy = p.peer_file(incoming("b", 2, false, None), 1);
        assert_eq!(
            file_errors(&busy),
            vec![(2, "b".to_string(), "busy".to_string())]
        );
        // While it is verified and while it is merged.
        arrive(&p, 1);
        assert_eq!(
            file_errors(&p.peer_file(incoming("b", 3, false, None), 2))[0].2,
            "busy"
        );
        let apply = verify(&p, 1);
        let Some(SyncAction::Apply { ticket, .. }) = apply.first().cloned() else {
            panic!("{apply:?}")
        };
        assert_eq!(
            file_errors(&p.peer_file(incoming("b", 4, false, None), 3))[0].2,
            "busy"
        );
        assert!(p.receiving());
        // Once merged, the next is taken: the sender's retry brings it back.
        p.applied(ticket, applied(4, "D"), 4);
        assert!(!p.receiving());
        assert!(
            matches!(
                p.peer_file(incoming("b", 5, false, None), 5).as_slice(),
                [SyncAction::AcceptFile { .. }]
            ),
            "{role:?}"
        );
    }
}

#[test]
fn a_chunk_that_fails_to_write_fails_the_transfer_at_once() {
    for role in ROLES {
        let p = plan(role, false, false);
        p.peer_file(incoming("a", 7, false, None), 0);
        let failed = p.incoming_failed(7, "write".into());
        assert_eq!(
            file_errors(&failed),
            vec![(7, "a".to_string(), "write".to_string())]
        );
        assert!(!p.receiving(), "{role:?} the slot is free again");
        // Failing again, or for another transfer, says nothing.
        assert!(p.incoming_failed(7, "write".into()).is_empty());
        // A file that fails its hash after the chunks.
        p.peer_file(incoming("a", 8, false, None), 1);
        arrive(&p, 8);
        let Ok(IncomingStep::Refused { actions }) = p.incoming_hashed(8, "0".repeat(64)) else {
            panic!("another hash is refused")
        };
        assert_eq!(file_errors(&actions)[0].2, "hash");
        // A bad offer.
        let mut bad = incoming("a", 9, false, None);
        bad.chunks = 0;
        assert_eq!(file_errors(&p.peer_file(bad, 2))[0].2, "bad offer");
        let mut huge = incoming("a", 10, false, None);
        huge.size = 1 << 40;
        assert_eq!(file_errors(&p.peer_file(huge, 3))[0].2, "bad offer");
        assert!(!p.receiving());
    }
}

#[test]
fn a_delta_that_falls_short_has_the_whole_note_asked_for_once() {
    for role in ROLES {
        let p = plan(role, true, true);
        let done = receive(
            &p,
            incoming("a", 1, true, Some(heads("x", "3"))),
            ApplyResult::DeltaShort,
            100,
        );
        assert_eq!(
            file_errors(&done),
            vec![(1, "a".to_string(), "delta short".to_string())]
        );
        assert_eq!(
            wants(&done),
            vec!["a"],
            "{role:?} the whole note is asked for"
        );
        assert!(
            heads_ticket(&done).is_none(),
            "{role:?} a whole copy names nothing it holds"
        );
        let LinkMessage::Want { base, .. } = sent(&done).pop().unwrap() else {
            panic!("a want")
        };
        assert_eq!(base, None);
        // A refused delta is treated the same.
        let again = receive(
            &p,
            incoming("b", 2, true, None),
            ApplyResult::Refused {
                reason: "no common ground".into(),
            },
            200,
        );
        assert_eq!(file_errors(&again)[0].2, "delta short");
        assert_eq!(wants(&again), vec!["b"]);
        // The whole copy then arriving clears the rule: the next request is for a delta again.
        receive(&p, incoming("a", 3, false, None), applied(4, "D"), 300);
        let next = ask_via_have(&p, "a", "P9", 400);
        assert!(heads_ticket(&next).is_some(), "{role:?} delta again");
    }
}

#[test]
fn a_request_names_what_this_side_holds_when_the_peer_takes_deltas() {
    for role in ROLES {
        let p = plan(role, true, true);
        let asked = ask_via_notes(&p, note("a", 4, Some("P1")), 0);
        let ticket = heads_ticket(&asked).expect("heads are read");
        let held = heads("x", "7");
        assert_eq!(
            sent(&p.heads_read(ticket, Some(held.clone()))),
            vec![LinkMessage::Want {
                ids: vec!["a".into()],
                base: Some(HashMap::from([("a".to_string(), held)]))
            }]
        );
        // Nothing held: the note is asked for whole.
        let asked = ask_via_have(&p, "b", "P2", 10);
        let ticket = heads_ticket(&asked).expect("heads are read");
        assert_eq!(
            sent(&p.heads_read(ticket, None)),
            vec![LinkMessage::Want {
                ids: vec!["b".into()],
                base: None
            }]
        );
        // A result that came from before the connection ended is dropped.
        let asked = ask_via_have(&p, "c", "P3", 20);
        let stale = heads_ticket(&asked).expect("heads are read");
        p.closed();
        p.connected(1, true, true);
        assert!(p.heads_read(stale, None).is_empty());
    }
}

// ---------------------------------------------------------------------------------------------------------------- the rest

#[test]
fn a_manifest_larger_than_one_message_splits_and_is_all_asked_for() {
    for role in ROLES {
        // The peer's list, split over several messages: every entry is compared and every different one asked for.
        let p = plan(role, false, false);
        let mut asked = Vec::new();
        for chunk in 0..6 {
            let notes: Vec<NoteEntry> = (0..500)
                .map(|i| note(&format!("n{chunk}-{i}"), 1, Some("D")))
                .collect();
            let ids: Vec<String> = notes.iter().map(|n| n.id.clone()).collect();
            let first = p.peer_notes(notes, None, 0);
            asked.extend(wants(&p.compared(
                compare_ticket(&first).expect("compare"),
                ids,
                0,
            )));
        }
        assert_eq!(asked.len(), 3_000, "{role:?}");

        // This side's list, too long for one message: split by count and bytes, nothing lost, each message fits.
        let p = plan(role, false, false);
        let notes: Vec<NoteEntry> = (0..3_000)
            .map(|i| NoteEntry {
                id: format!("{i:026}"),
                seq: i,
                title: "T".repeat(500),
                digest: Some("D".into()),
                ops: Some(1),
            })
            .collect();
        let told = tell(&p, notes, true, true, 0);
        let messages = sent(&told);
        assert!(
            messages.len() > 30,
            "{role:?} split into {} messages",
            messages.len()
        );
        let mut count = 0;
        for m in messages {
            let LinkMessage::Notes { notes, .. } = &m else {
                panic!("only notes")
            };
            count += notes.len();
            assert!(notes.len() <= 80);
            assert!(
                notes
                    .iter()
                    .all(|n| n.title.chars().count() <= MAX_NOTE_TITLE as usize),
                "titles are cut"
            );
            assert!(encode_link_message(m).expect("encodes").len() <= 65_536);
        }
        assert_eq!(count, 3_000);
    }
}

#[test]
fn a_push_of_nothing_sends_nothing() {
    for role in ROLES {
        let p = plan(role, true, true);
        let h = heads("x", "5");
        let started = p.peer_want(
            vec!["a".into()],
            Some(HashMap::from([("a".to_string(), h.clone())])),
            0,
        );
        let (ticket, id, base, pushed) = export_ticket(&started).expect("export");
        assert_eq!((id.as_str(), base, pushed), ("a", Some(h.clone()), false));
        p.export_done(ticket, ready(1, Some("D"), true, Some(h.clone())), 1);
        // The transfer is confirmed: the peer holds what this side held. A change then pushes, with that as its base.
        let a = p.peer_have("a".into(), 1, Some("D".into()), 2);
        assert!(
            a.iter()
                .any(|x| matches!(x, SyncAction::EndTransfer { .. }))
        );
        let pushed = p.try_push("a".into(), 3);
        assert!(pushed.pushed);
        let (ticket, id, base, pushed) = export_ticket(&pushed.actions).expect("a push exports");
        assert_eq!((id.as_str(), base, pushed), ("a", Some(h), true));
        // The platform finds the note holds nothing the peer lacks: nothing is offered, sent or left waiting.
        let done = p.export_done(ticket, ExportResult::Nothing, 4);
        assert!(done.is_empty(), "{role:?} {done:?}");
        assert!(!p.sending());
    }
}

#[test]
fn a_change_the_peer_can_be_pushed_goes_without_reading_a_digest() {
    for role in ROLES {
        let p = plan(role, true, true);
        tell(&p, vec![note("a", 1, Some("D1"))], true, true, 0);
        let h = heads("x", "5");
        let started = p.peer_want(
            vec!["a".into()],
            Some(HashMap::from([("a".to_string(), h.clone())])),
            1,
        );
        let (first, ..) = export_ticket(&started).expect("export");
        p.export_done(first, ready(1, Some("D1"), true, Some(h.clone())), 2);
        p.peer_have("a".into(), 1, Some("D1".into()), 3);
        // The list names no digest (the phone's never does): a push needs none, so nothing is read and nothing waits.
        let changed = p.local_notes(vec![note("a", 2, None)], true, false, 4);
        assert!(
            !changed
                .iter()
                .any(|a| matches!(a, SyncAction::ReadDigests { .. })),
            "{role:?} {changed:?}"
        );
        let (_, id, base, pushed) = export_ticket(&changed).expect("the push exports at once");
        assert_eq!((id.as_str(), base, pushed), ("a", Some(h), true));
    }
}

#[test]
fn a_push_is_announced_the_ordinary_way_when_the_peer_refuses_it() {
    for role in ROLES {
        let p = plan(role, true, true);
        tell(&p, vec![note("a", 1, Some("D1"))], true, true, 0);
        let h = heads("x", "5");
        let started = p.peer_want(
            vec!["a".into()],
            Some(HashMap::from([("a".to_string(), h.clone())])),
            1,
        );
        let (first, ..) = export_ticket(&started).expect("export");
        assert!(
            offer_of(&p.export_done(first, ready(1, Some("D1"), true, Some(h.clone())), 2))
                .is_some()
        );
        p.peer_have("a".into(), 1, Some("D1".into()), 3);
        // The peer's heads are known: a change is pushed, not announced.
        let changed = p.local_notes(vec![note("a", 2, Some("D2"))], false, false, 4);
        assert!(announced_ids(&changed).is_empty(), "{role:?} {changed:?}");
        let (second, _, base, pushed) = export_ticket(&changed).expect("a push exports");
        assert_eq!((base, pushed), (Some(h.clone()), true));
        let offer = offer_of(&p.export_done(second, ready(2, Some("D2"), true, Some(h)), 5))
            .expect("offered");
        let refused = p.peer_file_error(offer.xfer, "a".into(), "busy".into(), 6);
        assert!(
            refused.contains(&SyncAction::PushRefused { id: "a".into() }),
            "{role:?}"
        );
        // The phone tells the Mac itself; the Mac's platform lists the note again and announces it.
        assert_eq!(
            announced_ids(&refused),
            if role == LinkRole::Phone {
                vec!["a"]
            } else {
                Vec::<&str>::new()
            }
        );
        let again = p.local_notes(vec![note("a", 2, Some("D2"))], false, false, 7);
        assert_eq!(
            announced_ids(&again),
            if role == LinkRole::Mac {
                vec!["a"]
            } else {
                Vec::<&str>::new()
            },
            "{role:?} no longer pushed"
        );
    }
}

#[test]
fn trash_and_deleted_notes_are_never_asked_for_or_sent() {
    for role in ROLES {
        // Asked for: the platform leaves out what it holds in its own Recently deleted, and what it leaves out is never requested.
        let p = plan(role, false, false);
        let list = vec![note("keep", 1, Some("D")), note("trashed", 1, Some("D"))];
        let first = p.peer_notes(list, None, 0);
        let SyncAction::Compare {
            ticket,
            notes,
            from_have,
        } = first[0].clone()
        else {
            panic!("{first:?}")
        };
        assert_eq!(notes.len(), 2);
        assert!(!from_have);
        assert_eq!(
            wants(&p.compared(ticket, vec!["keep".into()], 0)),
            vec!["keep"]
        );

        // Sent: a note the platform no longer has is not offered.
        let started = p.peer_want(vec!["deleted".into()], None, 1);
        let (ticket, ..) = export_ticket(&started).expect("export");
        let done = p.export_done(ticket, ExportResult::Gone, 2);
        assert!(offer_of(&done).is_none() && !p.sending());

        // The Mac leaves out notes in the phone's trash when it tells its own.
        if role == LinkRole::Mac {
            let m = plan(LinkRole::Mac, false, false);
            m.peer_notes(vec![], Some(vec!["old".into()]), 0);
            let told = m.local_notes(
                vec![note("old", 1, Some("D")), note("new", 1, Some("D"))],
                false,
                true,
                1,
            );
            assert_eq!(announced_ids(&told), vec!["new"]);
            assert!(
                announced_ids(&m.local_notes(vec![note("old", 2, Some("D2"))], false, false, 2))
                    .is_empty()
            );
        }
    }
}

#[test]
fn a_closed_connection_drops_its_state_and_keeps_the_nothing_to_gain_set() {
    for role in ROLES {
        let memory = SyncMemory::new();
        let p = SyncPlan::new(role, memory.clone());
        p.connected(1, true, true);
        tell(&p, vec![note("a", 1, Some("D"))], true, true, 0);
        ask_via_notes(&p, note("z", 1, Some("PZ")), 1);
        receive(
            &p,
            incoming("z", 5, false, None),
            ApplyResult::Applied {
                seq: 1,
                digest: Some("M".into()),
                ops: Some(1),
                rejected: 1,
                nothing_new: true,
            },
            2,
        );
        // Work in flight in both directions, and a request waiting to be answered.
        let first = p.peer_notes(vec![note("y", 1, Some("PY"))], None, 3);
        let compare = compare_ticket(&first).unwrap();
        let started = p.peer_want(vec!["a".into(), "b".into()], None, 4);
        let (export, ..) = export_ticket(&started).unwrap();
        p.peer_file(incoming("q", 6, false, None), 5);
        assert!(p.sending() && p.receiving());

        p.closed();
        assert!(!p.sending() && !p.receiving() && !p.transfer_open() && p.held_back() == 0);
        // Answers to work from before the close are dropped, and nothing more is decided without a connection.
        assert!(p.compared(compare, vec!["y".into()], 6).is_empty());
        assert!(
            p.export_done(export, ready(1, Some("D"), false, None), 6)
                .iter()
                .all(|a| matches!(a, SyncAction::Discard { .. }))
        );
        assert!(
            p.local_notes(vec![note("a", 2, Some("D2"))], true, false, 7)
                .is_empty()
        );
        assert!(p.peer_want(vec!["a".into()], None, 8).is_empty());
        assert!(p.peer_file(incoming("q", 7, false, None), 9).is_empty());
        // What outlives it: "nothing to gain" (and what this side holds, for the next connection's list).
        assert!(p.is_fruitless("z".into(), "PZ".into()));
        assert_eq!(memory.fruitless_count(), 1);
        p.connected(1, true, true);
        assert!(!p.sending() && !p.receiving());
        assert!(
            wants(&ask_via_notes(&p, note("z", 1, Some("PZ")), 10)).is_empty(),
            "{role:?}"
        );
        // A fresh connection starts with nothing announced: the whole list goes again.
        assert_eq!(
            announced_ids(&tell(&p, vec![note("a", 2, Some("D2"))], true, true, 11)),
            vec!["a"]
        );
    }
}

#[test]
fn a_v0_peer_is_served_by_sequence_and_the_mac_asks_it_without_a_comparison() {
    // The phone serves a v0 Mac: its `want` is answered, and its `have` is a delivery.
    let p = SyncPlan::new(LinkRole::Phone, SyncMemory::new());
    p.connected(0, false, false);
    let offer = send_note(&p, "a", 5, "ignored", 0);
    let have = p.peer_have("a".into(), 5, None, 1);
    assert!(have.contains(&SyncAction::Delivered {
        id: "a".into(),
        seq: 5
    }));
    assert!(have.contains(&SyncAction::EndTransfer { xfer: offer.xfer }));
    assert!(compare_ticket(&have).is_none());
    // A v0 Mac's `notes` are not acted on by a phone.
    assert!(p.peer_notes(vec![note("a", 1, None)], None, 2).is_empty());

    // The Mac, with a v0 phone: announces nothing, serves nothing, asks by sequence the platform worked out.
    let m = SyncPlan::new(LinkRole::Mac, SyncMemory::new());
    m.connected(0, false, false);
    assert!(m.peer_notes(vec![note("a", 1, None)], None, 0).is_empty());
    assert!(m.peer_want(vec!["a".into()], None, 1).is_empty());
    assert_eq!(wants(&m.ask_for(vec![note("a", 1, None)], 2)), vec!["a"]);
    // It takes the phone's file and answers with a bare `have`.
    let done = receive(
        &m,
        incoming("a", 1, false, None),
        ApplyResult::Current { seq: 3 },
        3,
    );
    assert_eq!(
        sent(&done),
        vec![LinkMessage::Have {
            id: "a".into(),
            seq: 3,
            digest: None,
            ops: None
        }]
    );
}

#[test]
fn an_applied_file_is_answered_with_have_carrying_the_digest() {
    for role in ROLES {
        let p = plan(role, false, false);
        let done = receive(&p, incoming("a", 1, false, None), applied(7, "DIG"), 0);
        assert_eq!(
            sent(&done),
            vec![LinkMessage::Have {
                id: "a".into(),
                seq: 7,
                digest: Some("DIG".into()),
                ops: Some(5)
            }]
        );
        // An editor that never went quiet: busy, nothing asked for in return.
        let busy = receive(&p, incoming("b", 2, true, None), ApplyResult::EditorBusy, 1);
        assert_eq!(
            file_errors(&busy),
            vec![(2, "b".to_string(), "busy".to_string())]
        );
        assert!(wants(&busy).is_empty());
        // A refusal of a whole copy is passed on with its reason.
        let refused = receive(
            &p,
            incoming("c", 3, false, None),
            ApplyResult::Refused {
                reason: "apply: no".into(),
            },
            2,
        );
        assert_eq!(
            file_errors(&refused),
            vec![(3, "c".to_string(), "apply: no".to_string())]
        );
    }
}

#[test]
fn the_timings_come_from_the_core() {
    let t = link_timings();
    assert_eq!(
        (t.bounce_limit, t.bounce_window_ms, t.answer_timeout_ms),
        (3, 60_000, 60_000)
    );
}

/// A ticket exists only once the plan has asked for work, so an answer the plan does not know is old (an earlier connection) or
/// given twice. Both are expected, and say nothing.
#[test]
fn an_answer_from_an_earlier_connection_or_given_twice_says_nothing() {
    for role in ROLES {
        let p = plan(role, true, false);
        let compare = compare_ticket(&p.peer_notes(vec![note("a", 4, Some("D1"))], None, 0))
            .expect("compared");
        let heads_read = heads_ticket(&p.compared(compare, vec!["a".into()], 1)).expect("heads");
        assert!(p.compared(compare, vec!["a".into()], 2).is_empty());
        assert_eq!(wants(&p.heads_read(heads_read, None)), vec!["a"]);
        assert!(p.heads_read(heads_read, None).is_empty());

        // An export and a merge in flight when the connection ends.
        let export = export_ticket(&p.peer_want(vec!["b".into()], None, 3)).expect("export");
        p.peer_file(incoming("c", 1, false, None), 4);
        arrive(&p, 1);
        let merging = verify(&p, 1);
        let Some(SyncAction::Apply { ticket, .. }) = merging.first().cloned() else {
            panic!("{merging:?}")
        };
        p.closed();
        p.connected(1, true, false);
        assert!(p.applied(ticket, applied(4, "D"), 5).is_empty(), "{role:?}");
        assert!(p.export_done(export.0, ExportResult::Nothing, 5).is_empty());
        // A staged file nobody will send is dropped, however late.
        assert_eq!(
            p.export_done(export.0, ready(2, None, false, None), 6),
            vec![SyncAction::Discard { ticket: export.0 }]
        );
        assert!(!p.receiving());
    }
}

/// The platform's last write and the peer's `have` race: whichever comes second finds the transfer gone.
#[test]
fn what_arrives_for_a_transfer_that_is_already_over_says_nothing() {
    for role in ROLES {
        let p = plan(role, false, false);
        let offer = send_note(&p, "a", 2, "D", 0);
        p.peer_have("a".into(), 2, None, 1);
        p.transfer_sent(offer.xfer, 2);
        assert!(p.outgoing_failed(offer.xfer, 3).is_empty(), "{role:?}");
        assert!(
            p.peer_file_error(offer.xfer, "a".into(), "hash".into(), 4)
                .is_empty()
        );
        assert!(p.tick(120_000).is_empty());
        // A file being merged can no longer fail.
        p.peer_file(incoming("b", 7, false, None), 5);
        arrive(&p, 7);
        assert!(!verify(&p, 7).is_empty());
        assert!(verify(&p, 7).is_empty(), "verified once");
        assert!(p.incoming_failed(7, "write".into()).is_empty());
        assert!(p.receiving());
    }
}
