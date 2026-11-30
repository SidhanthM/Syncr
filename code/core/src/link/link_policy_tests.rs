//! LinkWatch and link_timings (deepen-link P.1, P.2). A supplied clock, no sleeps.
use crate::{LinkRole, LinkTimings, LinkWatch, WatchAction, WatchClose, WatchPass, link_timings};
use std::sync::Arc;

const ROLES: [LinkRole; 2] = [LinkRole::Phone, LinkRole::Mac];

fn pass(now_ms: u64, last_inbound_ms: u64) -> WatchPass {
    WatchPass {
        now_ms,
        last_inbound_ms,
        last_file_inbound_ms: 0,
        pad_open: false,
        pointer_open: false,
        pen_active: false,
        transfer: false,
        disk_held: false,
    }
}

/// A welcomed watch whose connection began at 1000 ms.
fn welcomed(role: LinkRole) -> Arc<LinkWatch> {
    let w = LinkWatch::new(role, 1_000);
    if role == LinkRole::Phone {
        w.hello_sent(1_000);
    }
    w.hello_done();
    w.welcome(1_000);
    w
}

/// Runs passes every 250 ms from `from` up to and including `to`; the first close, with its time.
fn run(
    w: &LinkWatch,
    from: u64,
    to: u64,
    inbound: u64,
    tweak: impl Fn(&mut WatchPass),
) -> Option<(u64, WatchClose)> {
    let mut now = from;
    while now <= to {
        let mut p = pass(now, inbound);
        tweak(&mut p);
        if let WatchAction::Close { reason } = w.pass(p) {
            return Some((now, reason));
        }
        now += 250;
    }
    None
}

#[test]
fn the_timings_are_the_contracts() {
    let t = link_timings();
    assert_eq!((t.dead_idle_ms, t.dead_active_ms), (12_000, 5_000));
    assert_eq!(
        (t.ping_idle_ms, t.ping_active_ms, t.watch_pass_ms),
        (2_000, 1_000, 250)
    );
    assert_eq!((t.stall_grace_ms, t.disk_forgive_ms), (1_500, 30_000));
    assert_eq!(
        (t.hello_unanswered_ms, t.hello_not_received_ms, t.probe_ms),
        (5_000, 10_000, 2_500)
    );
    assert_eq!(
        (t.answer_timeout_ms, t.bounce_limit, t.bounce_window_ms),
        (60_000, 3, 60_000)
    );
    assert_eq!(t.receive_backlog_bytes, 4 << 20);
    assert_eq!(
        (
            t.phone_hold_ms,
            t.phone_open_stroke_hold_ms,
            t.phone_small_transfer_bytes
        ),
        (400, 3_000, 16_384)
    );
    assert_eq!((t.mac_hold_ms, t.mac_small_transfer_bytes), (2_500, 65_536));
    assert_eq!((t.pointer_max_age_ms, t.pointer_queue_max), (200, 64));
    assert_eq!(t.hitch_gap_us, 33_400);
}

#[test]
fn an_idle_link_is_dead_after_twelve_seconds_and_an_active_one_after_five() {
    for role in ROLES {
        let idle = welcomed(role);
        let (at, why) = run(&idle, 1_250, 20_000, 1_000, |_| {}).expect("idle link closes");
        assert_eq!(why, WatchClose::Silent);
        assert!(at > 13_000 && at <= 13_250, "{role:?} idle closed at {at}");

        let active = welcomed(role);
        let (at, _) =
            run(&active, 1_250, 20_000, 1_000, |p| p.pad_open = true).expect("pad link closes");
        assert!(at > 6_000 && at <= 6_250, "{role:?} active closed at {at}");

        // Every one of the other reasons to be active gives the short limit too.
        for tweak in [
            (|p: &mut WatchPass| p.pointer_open = true) as fn(&mut WatchPass),
            |p| p.pen_active = true,
            |p| p.transfer = true,
            |p| p.last_file_inbound_ms = p.now_ms - 100,
        ] {
            let w = welcomed(role);
            let (at, _) = run(&w, 1_250, 20_000, 1_000, tweak).expect("closes");
            assert!(at <= 6_250, "{role:?} closed at {at}");
        }
    }
}

#[test]
fn file_bytes_seen_three_seconds_ago_no_longer_make_the_link_active() {
    let w = welcomed(LinkRole::Phone);
    // Last file bytes at 1000: active until 4000, then idle (12 s limit from the last byte at 1000).
    let closed = run(&w, 1_250, 20_000, 1_000, |p| p.last_file_inbound_ms = 1_000).expect("closes");
    assert!(closed.0 > 13_000, "closed at {}", closed.0);
}

#[test]
fn any_byte_resets_the_clock() {
    for role in ROLES {
        let w = welcomed(role);
        assert_eq!(
            run(&w, 1_250, 40_000, 1_000, |_| {}).map(|c| c.1),
            Some(WatchClose::Silent)
        );
        let w = welcomed(role);
        let mut now = 1_250;
        while now <= 60_000 {
            // A byte every 4 s: alive for a minute, even with a pad open (5 s limit).
            let last = (now / 4_000) * 4_000;
            let mut p = pass(now, last.max(1_000));
            p.pad_open = true;
            assert!(
                !matches!(w.pass(p), WatchAction::Close { .. }),
                "{role:?} closed at {now}"
            );
            now += 250;
        }
        // bytes_arrived does the same as last_inbound_ms.
        let w = welcomed(role);
        w.bytes_arrived(9_000);
        // Idle: last byte at 9000, so the link lives to 21000 and no further.
        assert_eq!(run(&w, 1_250, 21_000, 0, |_| {}), None);
        assert!(run(&w, 21_250, 21_500, 0, |_| {}).is_some());
    }
}

#[test]
fn pings_every_two_seconds_idle_and_every_second_active() {
    for role in ROLES {
        let w = LinkWatch::new(role, 1_000);
        w.hello_sent(1_000);
        w.hello_done();
        let first = w.welcome(1_000);
        let mut pings = Vec::new();
        if let WatchAction::SendPing { .. } = first {
            pings.push(1_000);
        }
        let mut now = 1_250;
        while now <= 9_000 {
            if let WatchAction::SendPing { .. } = w.pass(pass(now, now)) {
                pings.push(now);
            }
            now += 250;
        }
        let gaps: Vec<u64> = pings.windows(2).map(|p| p[1] - p[0]).collect();
        assert!(
            gaps.iter().all(|g| *g == 2_000),
            "{role:?} idle gaps {gaps:?}"
        );
        // The Mac pings at welcome; the phone after the first interval.
        assert_eq!(
            pings.first().copied(),
            Some(if role == LinkRole::Mac { 1_000 } else { 3_000 })
        );

        let w = welcomed(role);
        let mut pings = Vec::new();
        let mut now = 1_250;
        while now <= 8_000 {
            let mut p = pass(now, now);
            p.pad_open = true;
            if let WatchAction::SendPing { .. } = w.pass(p) {
                pings.push(now);
            }
            now += 250;
        }
        let gaps: Vec<u64> = pings.windows(2).map(|p| p[1] - p[0]).collect();
        assert!(
            !gaps.is_empty() && gaps.iter().all(|g| *g == 1_000),
            "{role:?} active gaps {gaps:?}"
        );
    }
}

#[test]
fn a_pong_gives_the_round_trip_and_the_clock_window_chooses_the_lowest() {
    let w = LinkWatch::new(LinkRole::Mac, 0);
    w.hello_done();
    let WatchAction::SendPing { id } = w.welcome(1_000) else {
        panic!("the Mac pings at welcome")
    };
    assert_eq!(w.clock_offset_ms(), None);
    assert_eq!(w.local_ms_from_peer_ms(1.0), None);
    // Round trip 20 ms; the phone's clock read 6_010 when it answered: offset 6010 - (1000 + 10) = 5000.
    assert_eq!(w.pong(id, 6_010, 1_020.0), Some(20.0));
    assert_eq!(w.pong(id, 6_010, 1_020.0), None, "a pong is taken once");
    assert_eq!(w.clock_offset_ms(), Some(5_000.0));
    assert_eq!(w.local_ms_from_peer_ms(6_000.0), Some(1_000.0));
    // A slower round trip with a different offset does not displace the best.
    let WatchAction::SendPing { id } = w.pass(pass(3_250, 3_250)) else {
        panic!("a ping is due")
    };
    assert_eq!(w.pong(id, 9_000, 3_330.0), Some(80.0));
    assert_eq!(w.clock_best_rtt_ms(), Some(20.0));
    assert_eq!(w.clock_latest_rtt_ms(), Some(80.0));
    assert_eq!(w.clock_offset_ms(), Some(5_000.0));
    // Only the newest 32 samples count: after 32 samples at offset 140 the old best has left.
    for i in 0..32u64 {
        let now = 10_000 + i * 2_000;
        let WatchAction::SendPing { id } = w.pass(pass(now, now)) else {
            panic!("a ping is due at {now}")
        };
        w.pong(id, now + 142, (now + 4) as f64);
    }
    assert_eq!(w.clock_offset_ms().map(|o| o.round()), Some(140.0));
}

#[test]
fn a_ping_timed_finer_than_a_millisecond_keeps_the_offset_exact() {
    // Loopback: a 0.2 ms round trip. The pass runs at 1_000 ms (the ping really left at 1_000.6); the phone's whole-ms clock reads
    // 6_000 when it answers at 1_000.7 on ours, so the offset is 6000 - 1000.7 = 4999.3. Whole milliseconds would say 5000.
    let w = LinkWatch::new(LinkRole::Mac, 0);
    w.hello_done();
    let WatchAction::SendPing { id } = w.welcome(1_000) else {
        panic!("the Mac pings at welcome")
    };
    w.ping_sent(id, 1_000.6);
    let rtt = w.pong(id, 6_000, 1_000.8).expect("a known ping");
    assert!((rtt - 0.2).abs() < 1e-9, "round trip {rtt}");
    assert!(
        (w.clock_offset_ms().unwrap() - 4_999.3).abs() < 1e-9,
        "offset {:?}",
        w.clock_offset_ms()
    );
    // An unknown ping's send time is ignored.
    w.ping_sent(9_999, 1.0);
    assert_eq!(w.pong(9_999, 1, 2.0), None);
}

#[test]
fn a_pong_that_says_when_it_read_the_ping_leaves_the_hold_out_of_the_offset() {
    // The first ping, at welcome, waited 10 ms on the phone's busy link thread before it was answered. Same clock on both sides
    // (offset 0): it left at 1_000.0, was read at 1_000.1, answered at 1_010.1, and the pong came back at 1_010.2.
    let w = LinkWatch::new(LinkRole::Mac, 0);
    w.hello_done();
    let WatchAction::SendPing { id } = w.welcome(1_000) else {
        panic!("the Mac pings at welcome")
    };
    w.ping_sent(id, 1_000.0);
    let rtt = w
        .pong_held(id, 1_000.1, 1_010.1, 1_010.2)
        .expect("a known ping");
    assert!(
        (rtt - 0.2).abs() < 1e-9,
        "round trip without the hold: {rtt}"
    );
    assert!(
        w.clock_offset_ms().unwrap().abs() < 1e-9,
        "offset {:?}",
        w.clock_offset_ms()
    );
    // Without the read time the same pong reads +5 ms: the old answer, which `pong` still gives.
    let old = LinkWatch::new(LinkRole::Mac, 0);
    old.hello_done();
    let WatchAction::SendPing { id } = old.welcome(1_000) else {
        panic!()
    };
    old.ping_sent(id, 1_000.0);
    old.pong(id, 1_010, 1_010.2);
    assert!(
        (old.clock_offset_ms().unwrap() - 4.9).abs() < 1e-9,
        "offset {:?}",
        old.clock_offset_ms()
    );
    // A hold that runs backwards is refused, and the ping is gone.
    let WatchAction::SendPing { id } = w.welcome(2_000) else {
        panic!()
    };
    assert_eq!(w.pong_held(id, 5.0, 4.0, 2_000.5), None);
    assert_eq!(w.pong_held(id, 4.0, 5.0, 2_000.5), None);
}

#[test]
fn a_stalled_watchdog_closes_nothing() {
    for role in ROLES {
        let w = welcomed(role);
        // Passes every 250 ms until 5 s, then the whole app freezes for 20 s: the first pass after it says nothing about the peer.
        let mut now = 1_250;
        while now <= 5_000 {
            w.pass(pass(now, 1_000));
            now += 250;
        }
        let late = 25_000;
        let mut p = pass(late, 1_000);
        p.pad_open = true;
        assert!(!matches!(w.pass(p), WatchAction::Close { .. }), "{role:?}");
        // Back to normal: silence counts from that pass on.
        let (at, _) =
            run(&w, late + 250, 60_000, 1_000, |p| p.pad_open = true).expect("closes later");
        assert!(
            at > late + 5_000 - 250 && at <= late + 5_500,
            "{role:?} closed at {at}"
        );
    }
}

#[test]
fn a_late_pass_still_pings() {
    for role in ROLES {
        let w = welcomed(role);
        w.pass(pass(1_250, 1_250));
        let WatchAction::SendPing { .. } = w.pass(pass(5_000, 1_250)) else {
            panic!("{role:?} no ping after a stall")
        };
    }
}

#[test]
fn the_disk_hold_is_forgiven_up_to_thirty_seconds_and_no_further() {
    for role in ROLES {
        // Held for 20 s with no byte at all: not the peer's silence.
        let w = welcomed(role);
        let held = |p: &mut WatchPass| p.disk_held = true;
        assert_eq!(
            run(&w, 1_250, 21_000, 1_000, held),
            None,
            "{role:?} forgiven"
        );
        // Released: the peer gets a fresh idle window from here.
        assert_eq!(run(&w, 21_250, 21_250 + 11_000, 1_000, |_| {}), None);
        assert!(matches!(
            w.pass(pass(21_250 + 12_500, 1_000)),
            WatchAction::Close {
                reason: WatchClose::Silent
            }
        ));

        // Held beyond the limit: the forgiveness lapses at 30 s, then the silence counts.
        let w = welcomed(role);
        let (at, why) = run(&w, 1_250, 80_000, 1_000, held)
            .expect("a disk that never recovers still ends the link");
        assert_eq!(why, WatchClose::Silent);
        assert!(
            at > 1_250 + 30_000 && at <= 1_250 + 30_000 + 12_500 + 250,
            "{role:?} closed at {at}"
        );
    }
}

#[test]
fn hello_timeouts_depend_on_the_role() {
    // Phone: hello unanswered for 5 s.
    let phone = LinkWatch::new(LinkRole::Phone, 0);
    phone.hello_sent(0);
    assert_eq!(run(&phone, 250, 4_750, 0, |_| {}), None);
    assert_eq!(
        run(&phone, 5_000, 6_000, 0, |_| {}).map(|c| c.1),
        Some(WatchClose::HelloUnanswered)
    );
    // Answered (even by a request for a code): no timeout.
    let phone = LinkWatch::new(LinkRole::Phone, 0);
    phone.hello_sent(0);
    phone.hello_done();
    assert_eq!(run(&phone, 250, 60_000, 0, |_| {}), None);

    // Mac: no hello for 10 s.
    let mac = LinkWatch::new(LinkRole::Mac, 0);
    assert_eq!(
        run(&mac, 250, 9_750, 0, |_| {}),
        None,
        "5 s of waiting is fine for the Mac"
    );
    assert_eq!(
        run(&mac, 10_000, 11_000, 0, |_| {}).map(|c| c.1),
        Some(WatchClose::HelloMissing)
    );
    let mac = LinkWatch::new(LinkRole::Mac, 0);
    mac.hello_done();
    assert_eq!(
        run(&mac, 250, 60_000, 0, |_| {}),
        None,
        "waiting for a code is not a dead link"
    );
}

#[test]
fn a_network_change_asks_for_proof() {
    let w = welcomed(LinkRole::Phone);
    w.pass(pass(1_250, 1_250));
    w.network_changed(2_000);
    // A ping goes at the next pass.
    assert!(matches!(
        w.pass(pass(2_250, 1_250)),
        WatchAction::SendPing { .. }
    ));
    // No byte for the probe time: closed.
    assert_eq!(run(&w, 2_500, 4_400, 1_250, |_| {}), None);
    assert_eq!(
        run(&w, 4_500, 5_000, 1_250, |_| {}).map(|c| c.1),
        Some(WatchClose::Unproven)
    );

    // A byte after the change proves the link.
    let w = welcomed(LinkRole::Phone);
    w.network_changed(2_000);
    assert_eq!(run(&w, 2_250, 8_000, 2_400, |_| {}), None);

    // Before welcome there is nothing to prove.
    let w = LinkWatch::new(LinkRole::Phone, 0);
    w.network_changed(100);
    assert_eq!(run(&w, 250, 4_000, 0, |_| {}), None);
}

#[test]
fn shorter_timings_are_honoured() {
    let t = LinkTimings {
        dead_idle_ms: 3_000,
        dead_active_ms: 800,
        ..link_timings()
    };
    let w = LinkWatch::with_timings(LinkRole::Phone, t, 1_000);
    w.hello_sent(1_000);
    w.hello_done();
    w.welcome(1_000);
    let (at, _) = run(&w, 1_250, 10_000, 1_000, |p| p.pad_open = true).expect("closes");
    assert!(at <= 2_250);
}
