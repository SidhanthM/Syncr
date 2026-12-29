//! SyncPlan: who asks for what, and what is announced, sent and refused. Merge and delta effects are in
//! `library/sync_tests.rs`. Rules shared by both sides run once per role. Each side is a [`Dialogue`]: a supplied clock, with
//! the peer and the platform's work played by the test.
use crate::{
    ApplyResult, ExportResult, IncomingStep, LinkMessage, LinkRole, NoteEntry, OwnDigest,
    SyncAction, SyncMemory, encode_link_message, link::wire::MAX_NOTE_TITLE, link_timings,
    test_support::sync::*,
};
use std::collections::HashMap;

const ROLES: [LinkRole; 2] = [LinkRole::Phone, LinkRole::Mac];

// The bounce guard.

#[test]
fn a_note_is_not_asked_for_more_than_three_times_a_minute_in_either_direction() {
    for role in ROLES {
        // Asking: the same note and operation set, three times in a minute and no more; tried again once the minute has passed.
        let p = Dialogue::new(role);
        for i in 0..3 {
            let got = p.ask_via_have("a", "D1", 1_000 + i * 100);
            assert_eq!(got.wanted(), vec!["a"], "{role:?} ask {i}");
        }
        let held = p.ask_via_have("a", "D1", 1_400);
        assert!(held.wanted().is_empty(), "{role:?} the fourth is held back");
        assert_eq!(held.logged(), vec!["guard id=a direction=in held-back"]);
        assert_eq!(p.held_back(), 1);
        assert!(
            p.nothing_held(p.tick(30_000)).wanted().is_empty(),
            "{role:?} still held at half a minute"
        );
        let freed = p.nothing_held(p.tick(61_001));
        assert_eq!(
            freed.wanted(),
            vec!["a"],
            "{role:?} tried again when a slot frees"
        );
        assert_eq!(p.held_back(), 0);
        // Another operation set of the same note is another key.
        assert_eq!(p.ask_via_have("a", "D2", 61_100).wanted(), vec!["a"]);

        // Sending: the same note and operation set is not sent more than three times a minute; a held-back one is exported again later.
        let p = Dialogue::new(role);
        for i in 0..3u64 {
            let started = p.peer_want(vec!["c".into()], None);
            let (ticket, ..) = started.export().expect("export");
            let offer = p
                .export_done(ticket, ready(5, Some("D"), false, None), 2_000 + i * 100)
                .offer()
                .expect("offered");
            p.peer_have("c".into(), 5, Some("D".into()));
            assert_eq!(offer.id, "c");
        }
        let started = p.peer_want(vec!["c".into()], None);
        let (ticket, ..) = started.export().expect("export");
        let refused = p.export_done(ticket, ready(5, Some("D"), false, None), 2_400);
        assert_eq!(refused.logged(), vec!["guard id=c direction=out held-back"]);
        assert!(
            refused.contains(&SyncAction::Discard { ticket }),
            "the staged file is dropped"
        );
        assert!(refused.offer().is_none());
        assert_eq!(p.held_back(), 1);
        assert!(p.tick(30_000).export().is_none());
        assert_eq!(
            p.tick(62_001).export().map(|e| e.1),
            Some("c".into()),
            "{role:?} exported again when a slot frees"
        );
        // With no digest the key is the sequence.
        let p = Dialogue::new(role);
        for i in 0..3u64 {
            let started = p.peer_want(vec!["d".into()], None);
            let (ticket, ..) = started.export().expect("export");
            assert!(
                p.export_done(ticket, ready(9, None, false, None), 3_000 + i)
                    .offer()
                    .is_some()
            );
            p.peer_have("d".into(), 9, None);
        }
        let started = p.peer_want(vec!["d".into()], None);
        let (ticket, ..) = started.export().expect("export");
        assert!(
            p.export_done(ticket, ready(9, None, false, None), 3_100)
                .offer()
                .is_none(),
            "{role:?} same note and sequence"
        );
    }
}

#[test]
fn a_changed_note_is_announced_when_its_digest_differs_and_its_sequence_has_not_gone_backwards() {
    for role in ROLES {
        let p = Dialogue::new(role);
        let first = p.tell(
            vec![note("a", 1, Some("D1")), note("b", 1, Some("E1"))],
            true,
            true,
        );
        assert_eq!(
            first.announced(),
            vec!["a", "b"],
            "{role:?} the whole list at the start"
        );
        // A newer sequence with the same digest says nothing new.
        assert!(
            p.local_notes(vec![note("a", 2, Some("D1"))], false, false)
                .announced()
                .is_empty(),
            "{role:?}"
        );
        // A different digest does.
        let changed = p.local_notes(vec![note("a", 3, Some("D2"))], false, false);
        assert_eq!(changed.announced(), vec!["a"]);
        // A listing that lags a save (an older sequence with another digest) says nothing.
        assert!(
            p.local_notes(vec![note("a", 2, Some("D3"))], false, false)
                .announced()
                .is_empty(),
            "{role:?} lag"
        );
        // The same digest again, however often it is listed, is silent.
        assert!(
            p.local_notes(vec![note("a", 3, Some("D2"))], false, false)
                .announced()
                .is_empty()
        );
        // A digest the peer confirmed with `have` is not announced either.
        p.peer_have("b".into(), 1, Some("E2".into()));
        assert!(
            p.local_notes(vec![note("b", 2, Some("E2"))], false, false)
                .announced()
                .is_empty(),
            "{role:?} confirmed by the peer"
        );
        assert_eq!(
            p.local_notes(vec![note("b", 3, Some("E3"))], false, false)
                .announced(),
            vec!["b"]
        );
    }
}

#[test]
fn a_note_without_a_digest_has_it_read_first() {
    // A phone's first list reads digests and the trash, then goes out trash first and alone.
    let p = Dialogue::new(LinkRole::Phone);
    let read = p.local_notes(vec![note("a", 1, None), note("b", 2, None)], true, true);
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
    );
    let messages = told.sent();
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
        p.local_notes(vec![note("a", 1, None), note("b", 2, None)], true, false)
            .is_empty()
    );
    let read = p.local_notes(vec![note("a", 1, None), note("b", 3, None)], true, false);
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
        let p = Dialogue::new(role);
        p.tell(vec![note("a", 5, Some("D5"))], true, true);
        let offer = p.send_note("a", 5, "D5", 10);
        let confirmed = p.peer_have("a".into(), 5, Some("PEER".into()));
        assert!(confirmed.contains(&SyncAction::EndTransfer { xfer: offer.xfer }));
        assert!(
            confirmed.compare().is_some(),
            "{role:?} nothing newer here: the digests differ for real"
        );
        assert_eq!(confirmed.compare_from_have(), Some(true));

        // Typed on since (sequence 6): the digests differ only because this side holds more.
        let p = Dialogue::new(role);
        p.tell(vec![note("a", 5, Some("D5"))], true, true);
        p.send_note("a", 5, "D5", 10);
        p.local_notes(vec![note("a", 6, Some("D6"))], false, false);
        let typed = p.peer_have("a".into(), 5, Some("PEER".into()));
        assert!(
            typed.compare().is_none(),
            "{role:?} typed on since the confirmed file"
        );

        // A push waiting (the transfer in flight when a change came in), or in flight: no fetch either.
        let p = Dialogue::new(role);
        p.tell(vec![note("a", 5, Some("D5"))], true, true);
        p.peer_want(
            vec!["a".into()],
            Some(HashMap::from([("a".to_string(), heads("x", "1"))])),
        );
        // The note is exporting now, so a second state: a push for it queues for after.
        let pushed = p.try_push("a".into());
        assert!(pushed.pushed, "{role:?} known heads allow a push");
        let during = p.peer_have("a".into(), 5, Some("PEER".into()));
        assert!(
            during.compare().is_none(),
            "{role:?} a push is waiting or in flight"
        );

        // The comparison is repeated when the answer comes back: a change in the meantime wins.
        let p = Dialogue::new(role);
        p.tell(vec![note("a", 5, Some("D5"))], true, true);
        p.send_note("a", 5, "D5", 10);
        let asked = p.peer_have("a".into(), 5, Some("PEER".into()));
        let ticket = asked.compare().expect("compared");
        p.local_notes(vec![note("a", 6, Some("D6"))], false, false);
        assert!(
            p.compared(ticket, vec!["a".into()], 30).wanted().is_empty(),
            "{role:?} typed on while the digest was read"
        );
    }
}

#[test]
fn a_copy_whose_only_extra_operations_were_rejected_is_not_asked_for_until_the_digest_changes() {
    for role in ROLES {
        let memory = SyncMemory::new();
        let p = Dialogue::unconnected(role, memory.clone());
        p.connected();
        assert_eq!(
            p.ask_via_notes(note("a", 4, Some("P1")), 0).wanted(),
            vec!["a"]
        );
        // Its copy merged nothing new: every extra operation was rejected.
        let after = p.receive(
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
        assert_eq!(after.sent().len(), 1, "the peer is still told with `have`");
        assert!(p.is_fruitless("a", "P1"));
        // The same operation set announced again, or confirmed by `have`, is not asked for.
        assert!(
            p.ask_via_notes(note("a", 4, Some("P1")), 20)
                .wanted()
                .is_empty(),
            "{role:?} settled"
        );
        assert!(
            p.ask_via_have("a", "P1", 30).wanted().is_empty(),
            "{role:?} settled by have too"
        );
        // Another connection: still settled.
        p.closed();
        p.connected();
        assert!(
            p.ask_via_notes(note("a", 4, Some("P1")), 40)
                .wanted()
                .is_empty(),
            "{role:?} settled across a connection"
        );
        let next = Dialogue::unconnected(role, memory.clone());
        next.connected();
        assert!(
            next.ask_via_notes(note("a", 4, Some("P1")), 50)
                .wanted()
                .is_empty(),
            "{role:?} settled across plans that share memory"
        );
        // The peer's digest changed: asked for again.
        assert_eq!(
            next.ask_via_notes(note("a", 5, Some("P2")), 60).wanted(),
            vec!["a"],
            "{role:?}"
        );
        assert!(!next.is_fruitless("a", "P1"));
    }
}

#[test]
fn a_refused_transfer_is_retried_once_per_connection_per_note_and_a_short_delta_is_not_a_refusal() {
    for role in ROLES {
        let p = Dialogue::new(role);
        let first = p.send_note("a", 1, "D", 0);
        let again = p.peer_file_error(first.xfer, "a".into(), "hash".into());
        assert!(again.contains(&SyncAction::EndTransfer { xfer: first.xfer }));
        assert!(again.logged().iter().any(|l| l.contains("retrying once")));
        let (ticket, id, base, _) = again.export().expect("a fresh export");
        assert_eq!(
            (id.as_str(), base),
            ("a", None),
            "a retry sends the whole note"
        );
        let second = p
            .export_done(ticket, ready(1, Some("D2"), false, None), 20)
            .offer()
            .expect("offered");
        assert_eq!(second.xfer, first.xfer + 1);
        let gave_up = p.peer_file_error(second.xfer, "a".into(), "hash".into());
        assert!(gave_up.export().is_none(), "{role:?} once per connection");
        assert!(gave_up.logged().iter().any(|l| l.contains("giving up")));
        assert!(!p.sending());
        // Another note has its own retry; the next connection starts again.
        let other = p.send_note("b", 1, "E", 40);
        assert!(
            p.peer_file_error(other.xfer, "b".into(), "x".into())
                .export()
                .is_some()
        );
        p.closed();
        p.connected();
        let fresh = p.send_note("a", 1, "D3", 60);
        assert!(
            p.peer_file_error(fresh.xfer, "a".into(), "x".into())
                .export()
                .is_some(),
            "{role:?} per connection"
        );

        // "delta short" frees the slot and does not retry: the receiver asks for the whole note.
        let p = Dialogue::new(role);
        let started = p.peer_want(
            vec!["a".into()],
            Some(HashMap::from([("a".to_string(), heads("x", "1"))])),
        );
        let (ticket, ..) = started.export().expect("export");
        let delta = p
            .export_done(ticket, ready(2, Some("D"), true, Some(heads("x", "2"))), 5)
            .offer()
            .expect("offered");
        assert!(delta.delta);
        let short = p.peer_file_error(delta.xfer, "a".into(), "delta short".into());
        assert!(
            short.export().is_none() && short.logged().is_empty(),
            "{role:?} not a refusal"
        );
        assert!(!p.sending());
        // The receiver's request for the whole note then comes as an ordinary want.
        assert!(p.peer_want(vec!["a".into()], None).export().is_some());
    }
}

#[test]
fn a_note_that_changed_has_its_one_retry_again() {
    for role in ROLES {
        let p = Dialogue::new(role);
        p.local_notes(vec![note("a", 1, Some("D1"))], false, false);
        // Refused twice: given up. Each export has its own digest, so the bounce guard stays out of it.
        let first = p.send_note("a", 1, "E1", 0);
        let (ticket, ..) = p
            .peer_file_error(first.xfer, "a".into(), "hash".into())
            .export()
            .expect("retried");
        let second = p
            .export_done(ticket, ready(1, Some("E2"), false, None), 1)
            .offer()
            .expect("offered");
        assert!(
            p.peer_file_error(second.xfer, "a".into(), "hash".into())
                .export()
                .is_none()
        );
        // The same listing again is no change.
        p.local_notes(vec![note("a", 1, Some("D1"))], false, false);
        let third = p.send_note("a", 1, "E3", 2);
        assert!(
            p.peer_file_error(third.xfer, "a".into(), "hash".into())
                .export()
                .is_none(),
            "{role:?} unchanged"
        );
        // A change is.
        p.local_notes(vec![note("a", 2, Some("D2"))], false, false);
        let fourth = p.send_note("a", 2, "E4", 3);
        assert!(
            p.peer_file_error(fourth.xfer, "a".into(), "hash".into())
                .export()
                .is_some(),
            "{role:?} changed"
        );
    }
}

#[test]
fn a_digest_read_that_differs_at_the_same_sequence_gives_the_note_its_retry_again() {
    for role in ROLES {
        let p = Dialogue::new(role);
        // The platform lists the note without a digest, then reads `digest` for it.
        let list = |digest: &str| {
            let asked = p.local_notes(vec![note("a", 1, None)], false, true);
            let [SyncAction::ReadDigests { ticket, .. }] = asked.as_slice() else {
                panic!("digests are read: {asked:?}")
            };
            let read = OwnDigest {
                id: "a".into(),
                digest: digest.into(),
                ops: 1,
            };
            p.digests_read(*ticket, vec![read], None);
        };
        list("D1");
        // Refused twice: given up.
        let first = p.send_note("a", 1, "E1", 0);
        let (ticket, ..) = p
            .peer_file_error(first.xfer, "a".into(), "hash".into())
            .export()
            .expect("retried");
        let second = p
            .export_done(ticket, ready(1, Some("E2"), false, None), 1)
            .offer()
            .expect("offered");
        p.peer_file_error(second.xfer, "a".into(), "hash".into());
        // The same digest read again is no change.
        list("D1");
        let third = p.send_note("a", 1, "E3", 2);
        assert!(
            p.peer_file_error(third.xfer, "a".into(), "hash".into())
                .export()
                .is_none(),
            "{role:?} unchanged"
        );
        // Another one is.
        list("D2");
        let fourth = p.send_note("a", 1, "E4", 3);
        assert!(
            p.peer_file_error(fourth.xfer, "a".into(), "hash".into())
                .export()
                .is_some(),
            "{role:?} changed"
        );
    }
}

#[test]
fn a_file_this_side_cannot_read_ends_the_transfer_without_a_retry() {
    for role in ROLES {
        let p = Dialogue::new(role);
        let offer = p.send_note("a", 1, "D", 0);
        p.peer_want(vec!["b".into()], None);
        let done = p.outgoing_failed(offer.xfer);
        assert!(done.contains(&SyncAction::EndTransfer { xfer: offer.xfer }));
        // The receiver is told the file is over (it is short, so it refuses it) before the next one is offered.
        assert_eq!(
            done.sent(),
            vec![LinkMessage::FileEnd { xfer: offer.xfer }],
            "{role:?}"
        );
        assert_eq!(
            done.export().map(|e| e.1),
            Some("b".into()),
            "{role:?} the next note goes out"
        );
        assert!(p.outgoing_failed(offer.xfer).is_empty(), "once");
    }
}

#[test]
fn a_note_asked_for_while_it_is_being_sent_goes_out_again_afterwards() {
    for role in ROLES {
        let p = Dialogue::new(role);
        p.send_note("a", 1, "D", 0);
        assert!(p.peer_want(vec!["a".into()], None).export().is_none());
        let after = p.peer_have("a".into(), 1, None);
        assert_eq!(after.export().map(|e| e.1), Some("a".into()), "{role:?}");

        // The request crosses a refusal: one retry, of the whole note, not two sends.
        let p = Dialogue::new(role);
        let first = p.send_note("a", 1, "D", 0);
        p.peer_want(
            vec!["a".into()],
            Some(HashMap::from([("a".to_string(), heads("x", "1"))])),
        );
        let again = p.peer_file_error(first.xfer, "a".into(), "hash".into());
        let (ticket, _, base, _) = again.export().expect("retried");
        assert_eq!(base, None, "{role:?}");
        let second = p
            .export_done(ticket, ready(1, Some("D"), false, None), 10)
            .offer()
            .expect("offered");
        let done = p.peer_have("a".into(), 1, None);
        assert!(done.contains(&SyncAction::EndTransfer { xfer: second.xfer }));
        assert!(done.export().is_none(), "{role:?} queued once");
    }
}

#[test]
fn no_answer_after_the_last_chunk_ends_the_transfer_after_sixty_seconds() {
    for role in ROLES {
        let p = Dialogue::new(role);
        let first = p.send_note("a", 1, "D", 1_000);
        p.peer_want(vec!["b".into()], None);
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
            late.logged()
                .iter()
                .any(|l| l.contains("no answer for transfer"))
        );
        assert_eq!(
            late.export().map(|e| e.1),
            Some("b".into()),
            "the next note goes out"
        );
    }
}

#[test]
fn after_installing_the_peers_file_its_heads_are_trusted_only_if_nothing_was_rejected() {
    for role in ROLES {
        for (rejected, trusted) in [(0u32, true), (2, false)] {
            let p = Dialogue::new(role);
            let h = heads("x", "9");
            p.receive(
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
                p.try_push("a".into()).pushed,
                trusted,
                "{role:?} rejected={rejected}"
            );
        }
    }
}

#[test]
fn a_file_offered_while_one_is_being_merged_is_refused_busy() {
    for role in ROLES {
        let p = Dialogue::new(role);
        assert!(matches!(
            p.peer_file(incoming("a", 1, false, None)).as_slice(),
            [SyncAction::AcceptFile { .. }]
        ));
        // While chunks arrive.
        let busy = p.peer_file(incoming("b", 2, false, None));
        assert_eq!(
            busy.refused(),
            vec![(2, "b".to_string(), "busy".to_string())]
        );
        // While it is verified and while it is merged.
        p.arrive(1);
        assert_eq!(
            p.peer_file(incoming("b", 3, false, None)).refused()[0].2,
            "busy"
        );
        let apply = p.verify(1);
        let ticket = apply.store().expect("merged");
        assert_eq!(
            p.peer_file(incoming("b", 4, false, None)).refused()[0].2,
            "busy"
        );
        assert!(p.receiving());
        // Once merged, the next is taken: the sender's retry brings it back.
        p.applied(ticket, applied(4, "D"), 4);
        assert!(!p.receiving());
        assert!(
            matches!(
                p.peer_file(incoming("b", 5, false, None)).as_slice(),
                [SyncAction::AcceptFile { .. }]
            ),
            "{role:?}"
        );
    }
}

#[test]
fn a_chunk_that_fails_to_write_fails_the_transfer_at_once() {
    for role in ROLES {
        let p = Dialogue::new(role);
        p.peer_file(incoming("a", 7, false, None));
        let failed = p.incoming_failed(7, "write".into());
        assert_eq!(
            failed.refused(),
            vec![(7, "a".to_string(), "write".to_string())]
        );
        assert!(!p.receiving(), "{role:?} the slot is free again");
        // Failing again, or for another transfer, says nothing.
        assert!(p.incoming_failed(7, "write".into()).is_empty());
        // A file that fails its hash after the chunks.
        p.peer_file(incoming("a", 8, false, None));
        p.arrive(8);
        let Ok(IncomingStep::Refused { actions }) = p.incoming_hashed(8, "0".repeat(64)) else {
            panic!("another hash is refused")
        };
        assert_eq!(actions.refused()[0].2, "hash");
        // A bad offer.
        let mut bad = incoming("a", 9, false, None);
        bad.chunks = 0;
        assert_eq!(p.peer_file(bad).refused()[0].2, "bad offer");
        let mut huge = incoming("a", 10, false, None);
        huge.size = 1 << 40;
        assert_eq!(p.peer_file(huge).refused()[0].2, "bad offer");
        assert!(!p.receiving());
    }
}

#[test]
fn a_delta_that_falls_short_has_the_whole_note_asked_for_once() {
    for role in ROLES {
        let p = Dialogue::new(role);
        let done = p.receive(
            incoming("a", 1, true, Some(heads("x", "3"))),
            ApplyResult::DeltaShort,
            100,
        );
        assert_eq!(
            done.refused(),
            vec![(1, "a".to_string(), "delta short".to_string())]
        );
        assert_eq!(
            done.wanted(),
            vec!["a"],
            "{role:?} the whole note is asked for"
        );
        assert!(
            done.heads_ticket().is_none(),
            "{role:?} a whole copy names nothing it holds"
        );
        let LinkMessage::Want { base, .. } = done.sent().pop().unwrap() else {
            panic!("a want")
        };
        assert_eq!(base, None);
        // A refused delta is treated the same.
        let again = p.receive(
            incoming("b", 2, true, None),
            ApplyResult::Refused {
                reason: "no common ground".into(),
            },
            200,
        );
        assert_eq!(again.refused()[0].2, "delta short");
        assert_eq!(again.wanted(), vec!["b"]);
        // The whole copy then arriving clears the rule: the next request is for a delta again.
        p.receive(incoming("a", 3, false, None), applied(4, "D"), 300);
        let next = p.ask_via_have("a", "P9", 400);
        assert!(next.heads_ticket().is_some(), "{role:?} delta again");
    }
}

#[test]
fn a_request_names_what_this_side_holds() {
    for role in ROLES {
        let p = Dialogue::new(role);
        let asked = p.differs_in_notes(note("a", 4, Some("P1")), 0);
        let ticket = asked.heads_ticket().expect("heads are read");
        let held = heads("x", "7");
        assert_eq!(
            p.heads_read(ticket, Some(held.clone())).sent(),
            vec![LinkMessage::Want {
                ids: vec!["a".into()],
                base: Some(HashMap::from([("a".to_string(), held)]))
            }]
        );
        // Nothing held: the note is asked for whole.
        let asked = p.differs_in_have("b", "P2", 10);
        let ticket = asked.heads_ticket().expect("heads are read");
        assert_eq!(
            p.heads_read(ticket, None).sent(),
            vec![LinkMessage::Want {
                ids: vec!["b".into()],
                base: None
            }]
        );
        // A result that came from before the connection ended is dropped.
        let asked = p.differs_in_have("c", "P3", 20);
        let stale = asked.heads_ticket().expect("heads are read");
        p.closed();
        p.connected();
        assert!(p.heads_read(stale, None).is_empty());
    }
}

// The rest.

#[test]
fn a_manifest_larger_than_one_message_splits_and_is_all_asked_for() {
    for role in ROLES {
        // The peer's list, split over several messages: every entry is compared and every different one asked for.
        let p = Dialogue::new(role);
        let mut asked = Vec::new();
        for chunk in 0..6 {
            let notes: Vec<NoteEntry> = (0..500)
                .map(|i| note(&format!("n{chunk}-{i}"), 1, Some("D")))
                .collect();
            let ids: Vec<String> = notes.iter().map(|n| n.id.clone()).collect();
            let first = p.peer_notes(notes, None);
            let compared = p.compared(first.compare().expect("compare"), ids, 0);
            asked.extend(p.nothing_held(compared).wanted());
        }
        assert_eq!(asked.len(), 3_000, "{role:?}");

        // This side's list, too long for one message: split by count and bytes, nothing lost, each message fits.
        let p = Dialogue::new(role);
        let notes: Vec<NoteEntry> = (0..3_000)
            .map(|i| NoteEntry {
                id: format!("{i:026}"),
                seq: i,
                title: "T".repeat(500),
                digest: Some("D".into()),
                ops: Some(1),
            })
            .collect();
        let told = p.tell(notes, true, true);
        let messages = told.sent();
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
fn a_have_for_an_older_export_does_not_forget_what_the_peer_said_it_holds_since() {
    for role in ROLES {
        let p = Dialogue::new(role);
        let (older, newer) = (heads("x", "5"), heads("x", "9"));
        let started = p.peer_want(
            vec!["a".into()],
            Some(HashMap::from([("a".to_string(), newer.clone())])),
        );
        let (ticket, ..) = started.export().expect("export");
        p.export_done(ticket, ready(1, Some("D"), true, Some(older)), 1);
        // The peer's own, newer file is merged before it answers this one.
        p.receive(
            incoming("a", 1, true, Some(newer.clone())),
            ApplyResult::Applied {
                seq: 4,
                digest: Some("E".into()),
                ops: Some(5),
                rejected: 0,
                nothing_new: false,
            },
            2,
        );
        p.peer_have("a".into(), 1, Some("E".into()));
        let push = p.try_push("a".into());
        let (_, _, base, _) = push.actions.export().expect("a push exports");
        assert_eq!(
            base,
            Some(newer),
            "{role:?}: its own operations would go back to it"
        );
    }
}

#[test]
fn a_push_of_nothing_sends_nothing() {
    for role in ROLES {
        let p = Dialogue::new(role);
        let h = heads("x", "5");
        let started = p.peer_want(
            vec!["a".into()],
            Some(HashMap::from([("a".to_string(), h.clone())])),
        );
        let (ticket, id, base, pushed) = started.export().expect("export");
        assert_eq!((id.as_str(), base, pushed), ("a", Some(h.clone()), false));
        p.export_done(ticket, ready(1, Some("D"), true, Some(h.clone())), 1);
        // The transfer is confirmed: the peer holds what this side held. A change then pushes, with that as its base.
        let a = p.peer_have("a".into(), 1, Some("D".into()));
        assert!(
            a.iter()
                .any(|x| matches!(x, SyncAction::EndTransfer { .. }))
        );
        let pushed = p.try_push("a".into());
        assert!(pushed.pushed);
        let (ticket, id, base, pushed) = pushed.actions.export().expect("a push exports");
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
        let p = Dialogue::new(role);
        p.tell(vec![note("a", 1, Some("D1"))], true, true);
        let h = heads("x", "5");
        let started = p.peer_want(
            vec!["a".into()],
            Some(HashMap::from([("a".to_string(), h.clone())])),
        );
        let (first, ..) = started.export().expect("export");
        p.export_done(first, ready(1, Some("D1"), true, Some(h.clone())), 2);
        p.peer_have("a".into(), 1, Some("D1".into()));
        // The list names no digest (the phone's never does): a push needs none, so nothing is read and nothing waits.
        let changed = p.local_notes(vec![note("a", 2, None)], true, false);
        assert!(
            !changed
                .iter()
                .any(|a| matches!(a, SyncAction::ReadDigests { .. })),
            "{role:?} {changed:?}"
        );
        let (_, id, base, pushed) = changed.export().expect("the push exports at once");
        assert_eq!((id.as_str(), base, pushed), ("a", Some(h), true));
    }
}

#[test]
fn a_push_is_announced_the_ordinary_way_when_the_peer_refuses_it() {
    for role in ROLES {
        let p = Dialogue::new(role);
        p.tell(vec![note("a", 1, Some("D1"))], true, true);
        let h = heads("x", "5");
        let started = p.peer_want(
            vec!["a".into()],
            Some(HashMap::from([("a".to_string(), h.clone())])),
        );
        let (first, ..) = started.export().expect("export");
        assert!(
            p.export_done(first, ready(1, Some("D1"), true, Some(h.clone())), 2)
                .offer()
                .is_some()
        );
        p.peer_have("a".into(), 1, Some("D1".into()));
        // The peer's heads are known: a change is pushed, not announced.
        let changed = p.local_notes(vec![note("a", 2, Some("D2"))], false, false);
        assert!(changed.announced().is_empty(), "{role:?} {changed:?}");
        let (second, _, base, pushed) = changed.export().expect("a push exports");
        assert_eq!((base, pushed), (Some(h.clone()), true));
        let offer = p
            .export_done(second, ready(2, Some("D2"), true, Some(h)), 5)
            .offer()
            .expect("offered");
        let refused = p.peer_file_error(offer.xfer, "a".into(), "busy".into());
        assert!(
            refused.contains(&SyncAction::PushRefused { id: "a".into() }),
            "{role:?}"
        );
        // The phone tells the Mac itself; the Mac's platform lists the note again and announces it.
        assert_eq!(
            refused.announced(),
            if role == LinkRole::Phone {
                vec!["a"]
            } else {
                Vec::<&str>::new()
            }
        );
        let again = p.local_notes(vec![note("a", 2, Some("D2"))], false, false);
        assert_eq!(
            again.announced(),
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
        // Asked for: the platform leaves out what it has deleted, and what it leaves out is never requested.
        let p = Dialogue::new(role);
        let list = vec![note("keep", 1, Some("D")), note("trashed", 1, Some("D"))];
        let first = p.peer_notes(list, None);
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
        let compared = p.compared(ticket, vec!["keep".into()], 0);
        assert_eq!(p.nothing_held(compared).wanted(), vec!["keep"]);

        // Sent: a note the platform no longer has is not offered.
        let started = p.peer_want(vec!["deleted".into()], None);
        let (ticket, ..) = started.export().expect("export");
        let done = p.export_done(ticket, ExportResult::Gone, 2);
        assert!(done.offer().is_none() && !p.sending());

        // The Mac leaves out notes in the phone's trash when it tells its own.
        if role == LinkRole::Mac {
            let m = Dialogue::new(LinkRole::Mac);
            m.peer_notes(vec![], Some(vec!["old".into()]));
            let told = m.local_notes(
                vec![note("old", 1, Some("D")), note("new", 1, Some("D"))],
                false,
                true,
            );
            assert_eq!(told.announced(), vec!["new"]);
            assert!(
                m.local_notes(vec![note("old", 2, Some("D2"))], false, false)
                    .announced()
                    .is_empty()
            );
        }
    }
}

#[test]
fn a_note_restored_on_the_phone_gets_the_macs_changes_again() {
    let p = Dialogue::new(LinkRole::Mac);
    p.peer_notes(vec![], Some(vec!["A".into()]));
    let told = p.local_notes(vec![note("A", 5, Some("D"))], false, true);
    assert!(
        told.announced().is_empty(),
        "in the phone's trash: not told"
    );
    // The phone restored it and says so; the trash list itself only comes when a connection starts.
    let asked = p.peer_notes(vec![note("A", 5, Some("D"))], None);
    let SyncAction::Compare { ticket, .. } = asked[0].clone() else {
        panic!("{asked:?}")
    };
    p.compared(ticket, vec![], 0);
    let told = p.local_notes(vec![note("A", 6, Some("D2"))], false, false);
    assert_eq!(told.announced(), vec!["A"]);
}

#[test]
fn a_closed_connection_drops_its_state_and_keeps_the_nothing_to_gain_set() {
    for role in ROLES {
        let memory = SyncMemory::new();
        let p = Dialogue::unconnected(role, memory.clone());
        p.connected();
        p.tell(vec![note("a", 1, Some("D"))], true, true);
        p.ask_via_notes(note("z", 1, Some("PZ")), 1);
        p.receive(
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
        let first = p.peer_notes(vec![note("y", 1, Some("PY"))], None);
        let compare = first.compare().unwrap();
        let started = p.peer_want(vec!["a".into(), "b".into()], None);
        let (export, ..) = started.export().unwrap();
        p.peer_file(incoming("q", 6, false, None));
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
            p.local_notes(vec![note("a", 2, Some("D2"))], true, false)
                .is_empty()
        );
        assert!(p.peer_want(vec!["a".into()], None).is_empty());
        assert!(p.peer_file(incoming("q", 7, false, None)).is_empty());
        // What outlives it: "nothing to gain" (and what this side holds, for the next connection's list).
        assert!(p.is_fruitless("z", "PZ"));
        p.connected();
        assert!(!p.sending() && !p.receiving());
        assert!(
            p.ask_via_notes(note("z", 1, Some("PZ")), 10)
                .wanted()
                .is_empty(),
            "{role:?}"
        );
        // A fresh connection starts with nothing announced: the whole list goes again.
        assert_eq!(
            p.tell(vec![note("a", 2, Some("D2"))], true, true)
                .announced(),
            vec!["a"]
        );
    }
}

#[test]
fn an_applied_file_is_answered_with_have_carrying_the_digest() {
    for role in ROLES {
        let p = Dialogue::new(role);
        let done = p.receive(incoming("a", 1, false, None), applied(7, "DIG"), 0);
        assert_eq!(
            done.sent(),
            vec![LinkMessage::Have {
                id: "a".into(),
                seq: 7,
                digest: Some("DIG".into()),
                ops: Some(5)
            }]
        );
        // An editor that never went quiet: busy, nothing asked for in return.
        let busy = p.receive(incoming("b", 2, true, None), ApplyResult::EditorBusy, 1);
        assert_eq!(
            busy.refused(),
            vec![(2, "b".to_string(), "busy".to_string())]
        );
        assert!(busy.wanted().is_empty());
        // A refusal of a whole copy is passed on with its reason.
        let refused = p.receive(
            incoming("c", 3, false, None),
            ApplyResult::Refused {
                reason: "apply: no".into(),
            },
            2,
        );
        assert_eq!(
            refused.refused(),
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

/// An answer the plan does not know is old (an earlier connection) or given twice. Both are expected and say nothing.
#[test]
fn an_answer_from_an_earlier_connection_or_given_twice_says_nothing() {
    for role in ROLES {
        let p = Dialogue::new(role);
        let compare = p
            .peer_notes(vec![note("a", 4, Some("D1"))], None)
            .compare()
            .expect("compared");
        let heads_read = p
            .compared(compare, vec!["a".into()], 1)
            .heads_ticket()
            .expect("heads");
        assert!(p.compared(compare, vec!["a".into()], 2).is_empty());
        assert_eq!(p.heads_read(heads_read, None).wanted(), vec!["a"]);
        assert!(p.heads_read(heads_read, None).is_empty());

        // An export and a merge in flight when the connection ends.
        let export = p
            .peer_want(vec!["b".into()], None)
            .export()
            .expect("export");
        p.peer_file(incoming("c", 1, false, None));
        p.arrive(1);
        let merging = p.verify(1);
        let ticket = merging.store().expect("merged");
        p.closed();
        p.connected();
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
        let p = Dialogue::new(role);
        let offer = p.send_note("a", 2, "D", 0);
        p.peer_have("a".into(), 2, None);
        p.transfer_sent(offer.xfer, 2);
        assert!(p.outgoing_failed(offer.xfer).is_empty(), "{role:?}");
        assert!(
            p.peer_file_error(offer.xfer, "a".into(), "hash".into())
                .is_empty()
        );
        assert!(p.tick(120_000).is_empty());
        // A file being merged can no longer fail.
        p.peer_file(incoming("b", 7, false, None));
        p.arrive(7);
        assert!(!p.verify(7).is_empty());
        assert!(p.verify(7).is_empty(), "verified once");
        assert!(p.incoming_failed(7, "write".into()).is_empty());
        assert!(p.receiving());
    }
}

// Deletes.

fn deleted(id: &str) -> crate::GoneNote {
    crate::GoneNote {
        id: id.into(),
        heads: vec![crate::GoneHead {
            author_id: "a".into(),
            newest_id: "o".into(),
            count: 1,
        }],
    }
}

#[test]
fn a_delete_is_told_and_nothing_of_the_note_is_left_waiting_to_go() {
    let d = Dialogue::new(LinkRole::Mac);
    let first = d.peer_want(vec!["x".into(), "y".into()], None);
    let (ticket, id, ..) = first.export().expect("x goes first");
    assert_eq!(id, "x");
    let told = d.local_deletes(vec![deleted("y")]);
    assert_eq!(
        told.sent(),
        vec![LinkMessage::Gone {
            notes: vec![deleted("y")]
        }]
    );
    let done = d.export_done(ticket, ExportResult::Gone, 0);
    assert!(done.export().is_none(), "{done:?}");
    d.closed();
    assert!(d.local_deletes(vec![deleted("y")]).is_empty());
}

#[test]
fn many_deletes_go_in_messages_that_can_be_written() {
    let d = Dialogue::new(LinkRole::Phone);
    let notes: Vec<_> = (0..1_000).map(|i| deleted(&format!("n{i}"))).collect();
    let told = d.local_deletes(notes).sent();
    assert!(told.len() > 1);
    let mut count = 0;
    for message in told {
        if let LinkMessage::Gone { notes } = &message {
            count += notes.len();
        }
        encode_link_message(message).unwrap();
    }
    assert_eq!(count, 1_000);
}

#[test]
fn a_kept_note_is_asked_for_whole() {
    let a = Dialogue::new(LinkRole::Phone);
    assert_eq!(
        a.ask_for_kept(vec!["x".into()]).sent(),
        vec![LinkMessage::Want {
            ids: vec!["x".into()],
            base: None
        }]
    );
    assert!(a.ask_for_kept(vec![]).is_empty());
}

#[test]
fn a_note_wanted_whole_is_not_sent_as_the_rest_of_an_older_copy() {
    let mac = Dialogue::new(LinkRole::Mac);
    let first = mac.peer_want(vec!["a".into()], None);
    mac.peer_want(
        vec!["x".into()],
        Some(HashMap::from([("x".to_string(), heads("a", "o"))])),
    );
    mac.peer_want(vec!["x".into()], None);
    let (ticket, ..) = first.export().unwrap();
    let next = mac.export_done(ticket, ExportResult::Gone, 0);
    let (_, id, base, _) = next.export().expect("x is next");
    assert_eq!((id.as_str(), base), ("x", None));
}

#[test]
fn a_note_the_peer_asks_for_is_no_longer_in_its_deleted_list() {
    let mac = Dialogue::new(LinkRole::Mac);
    mac.peer_notes(vec![], Some(vec!["x".into()]));
    assert!(
        mac.tell(vec![note("x", 1, Some("d"))], false, false)
            .announced()
            .is_empty()
    );
    mac.peer_want(vec!["x".into()], None);
    assert_eq!(
        mac.tell(vec![note("x", 2, Some("e"))], false, false)
            .announced(),
        ["x"]
    );
}
