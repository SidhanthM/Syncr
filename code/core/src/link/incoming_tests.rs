//! The judging of an incoming file, driven through [`SyncPlan`] by `code/shared/link-v1/incoming-v1.json`, and its one
//! call out of order. The apps' own tests prove what they do with each verdict.
use crate::{
    IncomingStep, LinkMessage, LinkRole, SyncAction, SyncMemory, SyncOrderError, SyncPlan,
    link::wire::FileOffer,
};
use serde_json::Value;
use std::sync::Arc;

/// A SHA-256 as the wire writes one: `byte` (two hex digits) 32 times.
fn digest(byte: &str) -> String {
    byte.repeat(32)
}

fn offer(xfer: i64, size: i64, chunks: i64) -> FileOffer {
    FileOffer {
        xfer,
        id: "a".into(),
        seq: 1,
        size,
        sha256: digest("AB"),
        chunks,
        delta: false,
        heads: None,
    }
}

fn plan(role: LinkRole) -> Arc<SyncPlan> {
    let p = SyncPlan::new(role, SyncMemory::new());
    p.connected(1, false, false);
    p
}

/// A step as the table writes it: `ignore`, `take` (with `apply` when it merges), or the reason it was refused.
fn named(step: &IncomingStep, xfer: i64) -> String {
    match step {
        IncomingStep::Ignore => "ignore".into(),
        IncomingStep::Take { actions } if actions.is_empty() => "take".into(),
        IncomingStep::Take { actions } => {
            assert!(
                matches!(actions.as_slice(), [SyncAction::Apply { offer, .. }] if offer.xfer == xfer),
                "{actions:?}"
            );
            "apply".into()
        }
        IncomingStep::Refused { actions } => {
            let told: Vec<&String> = actions
                .iter()
                .filter_map(|a| match a {
                    SyncAction::Send {
                        message:
                            LinkMessage::FileError {
                                xfer: of, reason, ..
                            },
                    } if *of == xfer => Some(reason),
                    _ => None,
                })
                .collect();
            assert_eq!(told.len(), 1, "the peer is told once: {actions:?}");
            told[0].clone()
        }
    }
}

#[test]
fn every_row_of_the_incoming_table_is_judged_as_written() {
    let table: Value =
        serde_json::from_str(include_str!("../../../shared/link-v1/incoming-v1.json")).unwrap();
    let rows = table["rows"].as_array().unwrap();
    assert!(rows.len() >= 15);
    for role in [LinkRole::Phone, LinkRole::Mac] {
        for row in rows {
            let name = row["name"].as_str().unwrap();
            let number = |v: &Value| v.as_i64().unwrap();
            let p = plan(role);
            let accepted = p.peer_file(
                offer(
                    5,
                    number(&row["offer"]["size"]),
                    number(&row["offer"]["chunks"]),
                ),
                0,
            );
            assert!(
                matches!(accepted.as_slice(), [SyncAction::AcceptFile { .. }]),
                "{name}: {accepted:?}"
            );
            for call in row["calls"].as_array().unwrap() {
                let xfer = call.get("xfer").map_or(5, number);
                let step = match call["call"].as_str().unwrap() {
                    "chunk" => p.incoming_chunk(
                        xfer,
                        u32::try_from(number(&call["index"])).unwrap(),
                        u32::try_from(number(&call["len"])).unwrap(),
                    ),
                    "end" => p.incoming_end(xfer),
                    "hash" => p
                        .incoming_hashed(xfer, call["sha256"].as_str().unwrap().repeat(32))
                        .unwrap(),
                    other => panic!("{name}: unknown call {other}"),
                };
                assert_eq!(
                    named(&step, xfer),
                    call["expect"].as_str().unwrap(),
                    "{role:?} {name}: {call}"
                );
            }
            assert_eq!(
                p.receiving(),
                row["receiving"].as_bool().unwrap(),
                "{role:?} {name}: receiving"
            );
        }
    }
}

/// The one order a caller could get wrong: a hash before the end was accepted. It is refused by name and changes nothing.
#[test]
fn a_hash_before_the_end_is_refused_by_name_and_the_file_carries_on() {
    for role in [LinkRole::Phone, LinkRole::Mac] {
        let p = plan(role);
        p.peer_file(offer(5, 10, 1), 0);
        for _ in 0..2 {
            assert_eq!(
                p.incoming_hashed(5, digest("ab")),
                Err(SyncOrderError::IncomingNotEnded),
                "{role:?}"
            );
        }
        p.incoming_chunk(5, 0, 10);
        assert_eq!(
            p.incoming_hashed(5, digest("ab")),
            Err(SyncOrderError::IncomingNotEnded),
            "every chunk in is not yet the end"
        );
        // Another transfer's hash is only stale.
        assert_eq!(p.incoming_hashed(4, digest("ab")), Ok(IncomingStep::Ignore));
        assert_eq!(named(&p.incoming_end(5), 5), "take");
        assert_eq!(
            named(&p.incoming_hashed(5, digest("ab")).unwrap(), 5),
            "apply"
        );
        assert_eq!(p.incoming_hashed(5, digest("ab")), Ok(IncomingStep::Ignore));
        // After the connection ends, everything about the file is stale.
        p.closed();
        p.connected(1, false, false);
        assert_eq!(p.incoming_hashed(5, digest("ab")), Ok(IncomingStep::Ignore));
        assert_eq!(p.incoming_chunk(5, 0, 10), IncomingStep::Ignore);
        assert_eq!(p.incoming_end(5), IncomingStep::Ignore);
    }
}

#[test]
fn the_error_says_what_was_wrong() {
    assert_eq!(
        SyncOrderError::IncomingNotEnded.to_string(),
        "The incoming file has not ended"
    );
}

/// What one chunk's judgement costs. Not part of the gate:
/// `cargo test --release --lib incoming_chunk_cost -- --ignored --nocapture`.
#[test]
#[ignore = "a measurement"]
fn incoming_chunk_cost() {
    const CHUNKS: u32 = 16_000;
    let mut per_call = Vec::new();
    for _ in 0..40 {
        let p = plan(LinkRole::Phone);
        p.peer_file(offer(5, i64::from(CHUNKS) * 16_384, i64::from(CHUNKS)), 0);
        let start = std::time::Instant::now();
        for index in 0..CHUNKS {
            std::hint::black_box(p.incoming_chunk(5, std::hint::black_box(index), 16_384));
        }
        per_call.push(start.elapsed().as_nanos() as f64 / f64::from(CHUNKS));
    }
    per_call.sort_by(f64::total_cmp);
    println!(
        "incoming_chunk, ns per call over {CHUNKS} chunks, 40 rounds: median {:.1} min {:.1} max {:.1}",
        per_call[20], per_call[0], per_call[39]
    );
}
