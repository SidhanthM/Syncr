//! Link policy (deepen-link P.1, P.2): every link timing in one record, and the dead-link watch.
//!
//! [`link_timings`] is read once by each platform. [`LinkWatch`] is one connection's watch: the platform tells it what happened
//! (bytes came in, hello, welcome, a pong, a network change) and asks it, on each watchdog pass, whether to do nothing, send a
//! ping or close. It holds no clock and no thread: every call carries `now_ms`, so tests run on a supplied clock.
//!
//! Alive means any byte. "Active" (the short limit and the one-second ping) is one definition for both roles: a pad or the pointer
//! open, the pen active, a note transfer in either direction, or file bytes received in the last [`LinkTimings::file_active_ms`].
#![deny(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    clippy::cast_possible_wrap
)]
use crate::lock;
use std::{
    collections::{HashMap, VecDeque},
    sync::{Arc, Mutex},
};

/// Every link timing. A platform reads it once and keeps it; nothing is typed in twice.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct LinkTimings {
    /// A connection silent this long is dead when nothing is open on it (idle) or a pad, the pointer, the pen or a transfer is (active).
    pub dead_idle_ms: u64,
    pub dead_active_ms: u64,
    /// Ping cadence, idle and active.
    pub ping_idle_ms: u64,
    pub ping_active_ms: u64,
    /// The watchdog pass runs this often on both sides.
    pub watch_pass_ms: u64,
    /// A pass that finds the watchdog itself was not run for longer than this learns nothing about the peer.
    pub stall_grace_ms: u64,
    /// The longest this side's own slow disk (the reader held) is kept from counting against the peer.
    pub disk_forgive_ms: u64,
    /// The phone's `hello` goes unanswered this long, or the Mac gets no `hello` this long.
    pub hello_unanswered_ms: u64,
    pub hello_not_received_ms: u64,
    /// After a network change the peer gets this long to answer a ping.
    pub probe_ms: u64,
    /// No answer after the last chunk of a transfer.
    pub answer_timeout_ms: u64,
    /// At most `bounce_limit` transfers of one note and operation set per `bounce_window_ms`.
    pub bounce_limit: u32,
    pub bounce_window_ms: u64,
    /// Bytes of an incoming note the disk may be behind before the reader stops.
    pub receive_backlog_bytes: u64,
    /// File bytes received within this long make the link active.
    pub file_active_ms: u64,
    /// The phone holds bulk this long after pen or pointer activity, and this long inside an open stroke; a transfer of at most
    /// `phone_small_transfer_bytes` (one chunk) goes anyway.
    pub phone_hold_ms: u64,
    pub phone_open_stroke_hold_ms: u64,
    pub phone_small_transfer_bytes: u32,
    /// The Mac holds a note transfer this long after a live frame; one of at most `mac_small_transfer_bytes` goes anyway. The two
    /// holds stay different on purpose: the phone sees its own pen, the Mac infers it from frames.
    pub mac_hold_ms: u64,
    pub mac_small_transfer_bytes: u64,
    /// A trackpad packet older than this is late: on the phone, waiting since the app handed it over; on the Mac, since the socket
    /// read or, with `ptime` and a clock offset, since the phone's `ts`. The phone then stops pointer mode; the Mac neuters the packet.
    pub pointer_max_age_ms: u64,
    /// More than this many trackpad packets waiting on the phone stops pointer mode rather than replay them.
    pub pointer_queue_max: u32,
    /// Development builds' hitch recorder (hitch-hunt H.1): while the pen is down, no new ink presented on the Mac for longer
    /// than this (two frames of a 60 Hz panel), although the pen made samples meanwhile, is a hitch. Microseconds.
    pub hitch_gap_us: u64,
}

#[uniffi::export]
pub fn link_timings() -> LinkTimings {
    LinkTimings {
        dead_idle_ms: 12_000,
        dead_active_ms: 5_000,
        ping_idle_ms: 2_000,
        ping_active_ms: 1_000,
        watch_pass_ms: 250,
        stall_grace_ms: 1_500,
        disk_forgive_ms: 30_000,
        hello_unanswered_ms: 5_000,
        hello_not_received_ms: 10_000,
        probe_ms: 2_500,
        answer_timeout_ms: 60_000,
        bounce_limit: 3,
        bounce_window_ms: 60_000,
        receive_backlog_bytes: 4 * 1024 * 1024,
        file_active_ms: 3_000,
        phone_hold_ms: 400,
        phone_open_stroke_hold_ms: 3_000,
        phone_small_transfer_bytes: 16 * 1024,
        mac_hold_ms: 2_500,
        mac_small_transfer_bytes: 64 * 1024,
        pointer_max_age_ms: 200,
        pointer_queue_max: 64,
        hitch_gap_us: 33_400,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum LinkRole {
    Phone,
    Mac,
}

/// What the platform knows at a watchdog pass.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct WatchPass {
    pub now_ms: u64,
    /// When the newest byte arrived (0: none yet). The platform keeps this on its reader; a byte is life, even half a message.
    pub last_inbound_ms: u64,
    /// When the newest file chunk arrived (0: none).
    pub last_file_inbound_ms: u64,
    pub pad_open: bool,
    pub pointer_open: bool,
    pub pen_active: bool,
    /// A note is in flight in either direction (sending, awaiting its answer, or receiving).
    pub transfer: bool,
    /// The reader is held now because this side's own disk is behind.
    pub disk_held: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum WatchClose {
    /// Welcomed and silent for longer than the limit.
    Silent,
    /// The phone's hello got no answer.
    HelloUnanswered,
    /// The Mac got no hello.
    HelloMissing,
    /// A network change was followed by no byte within the probe time.
    Unproven,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum WatchAction {
    Nothing,
    SendPing { id: u64 },
    Close { reason: WatchClose },
}

const CLOCK_WINDOW: usize = 32;
const PENDING_PINGS: usize = 16;

struct WatchState {
    created_ms: u64,
    hello_sent: bool,
    hello_done: bool,
    welcomed: bool,
    last_inbound: u64,
    last_pass: u64,
    next_ping: u64,
    next_id: u64,
    /// Pings in flight: when each left (ms, sub-millisecond when the platform said so with `ping_sent`).
    pending: HashMap<u64, f64>,
    disk_since: Option<u64>,
    probe_at: Option<u64>,
    /// Round trip and offset (phone minus Mac) of the most recent pongs.
    samples: VecDeque<(f64, f64)>,
}

#[derive(uniffi::Object)]
pub struct LinkWatch {
    role: LinkRole,
    t: LinkTimings,
    state: Mutex<WatchState>,
}

#[uniffi::export]
impl LinkWatch {
    /// A watch with the standard timings, for a connection that starts at `now_ms`.
    #[uniffi::constructor]
    pub fn new(role: LinkRole, now_ms: u64) -> Arc<Self> {
        Self::with_timings(role, link_timings(), now_ms)
    }

    /// The same with other timings (tests shorten them).
    #[uniffi::constructor]
    pub fn with_timings(role: LinkRole, timings: LinkTimings, now_ms: u64) -> Arc<Self> {
        Arc::new(Self {
            role,
            t: timings,
            state: Mutex::new(WatchState {
                created_ms: now_ms,
                hello_sent: false,
                hello_done: false,
                welcomed: false,
                last_inbound: now_ms,
                last_pass: 0,
                next_ping: 0,
                next_id: 1,
                pending: HashMap::new(),
                disk_since: None,
                probe_at: None,
                samples: VecDeque::new(),
            }),
        })
    }

    /// The phone sent `hello`: from here it must be answered.
    pub fn hello_sent(&self, now_ms: u64) {
        let mut s = lock(&self.state);
        s.hello_sent = true;
        s.created_ms = now_ms;
    }

    /// The peer's first word arrived: the Mac got `hello`, or the Mac answered with `welcome`, a pairing request or a refusal.
    /// What follows (a code to type) is not the watch's business until `welcome`.
    pub fn hello_done(&self) {
        lock(&self.state).hello_done = true;
    }

    /// Bytes arrived. Platforms may instead pass `last_inbound_ms` with each pass and skip this call.
    pub fn bytes_arrived(&self, now_ms: u64) {
        let mut s = lock(&self.state);
        s.last_inbound = s.last_inbound.max(now_ms);
    }

    /// The connection is welcomed. The Mac pings at once (the returned action); the phone after one interval.
    pub fn welcome(&self, now_ms: u64) -> WatchAction {
        let mut s = lock(&self.state);
        s.welcomed = true;
        s.hello_done = true;
        s.last_pass = now_ms;
        s.last_inbound = s.last_inbound.max(now_ms);
        match self.role {
            LinkRole::Mac => self.ping(&mut s, now_ms, false),
            LinkRole::Phone => {
                s.next_ping = now_ms + self.t.ping_idle_ms;
                WatchAction::Nothing
            }
        }
    }

    /// The network changed under a live connection: ping at the next pass, and close if no byte follows within the probe time.
    pub fn network_changed(&self, now_ms: u64) {
        let mut s = lock(&self.state);
        if !s.welcomed {
            return;
        }
        s.probe_at = Some(now_ms);
        s.next_ping = 0;
    }

    /// One watchdog pass.
    pub fn pass(&self, input: WatchPass) -> WatchAction {
        let now = input.now_ms;
        let mut s = lock(&self.state);
        s.last_inbound = s.last_inbound.max(input.last_inbound_ms);
        // A pass that came late says nothing about the peer: the whole app was stalled.
        if s.last_pass != 0
            && now.saturating_sub(s.last_pass) > self.t.stall_grace_ms
            && s.last_inbound < now
        {
            s.last_inbound = s.last_inbound.max(now.saturating_sub(self.t.watch_pass_ms));
        }
        s.last_pass = now;
        if !s.welcomed {
            let waited = now.saturating_sub(s.created_ms);
            return match self.role {
                LinkRole::Phone
                    if s.hello_sent && !s.hello_done && waited > self.t.hello_unanswered_ms =>
                {
                    WatchAction::Close {
                        reason: WatchClose::HelloUnanswered,
                    }
                }
                LinkRole::Mac if !s.hello_done && waited > self.t.hello_not_received_ms => {
                    WatchAction::Close {
                        reason: WatchClose::HelloMissing,
                    }
                }
                _ => WatchAction::Nothing,
            };
        }
        // The reader held for this side's own disk is not the peer's silence, up to the forgiveness limit.
        if input.disk_held {
            let since = *s.disk_since.get_or_insert(now);
            if now.saturating_sub(since) < self.t.disk_forgive_ms {
                s.last_inbound = s.last_inbound.max(now);
            }
        } else if s.disk_since.take().is_some() {
            // Reading again: the peer gets a full window from here to show a byte.
            s.last_inbound = s.last_inbound.max(now);
        }
        let active = Self::active(&input, &self.t);
        let limit = if active {
            self.t.dead_active_ms
        } else {
            self.t.dead_idle_ms
        };
        if now.saturating_sub(s.last_inbound) > limit {
            return WatchAction::Close {
                reason: WatchClose::Silent,
            };
        }
        if let Some(probe) = s.probe_at
            && now.saturating_sub(probe) > self.t.probe_ms
            && s.last_inbound < probe
        {
            return WatchAction::Close {
                reason: WatchClose::Unproven,
            };
        }
        if now >= s.next_ping {
            return self.ping(&mut s, now, active);
        }
        WatchAction::Nothing
    }

    /// Ping `id` (asked for by a pass or `welcome`) left at `at_ms` by a clock finer than whole milliseconds. Optional: without it
    /// the pass's time counts. With it, and `pong` given the same fine clock, the round trip and the offset keep sub-millisecond
    /// precision; on a link whose round trip is under a millisecond (loopback) whole milliseconds would bias the offset by up to one.
    pub fn ping_sent(&self, id: u64, at_ms: f64) {
        if let Some(sent) = lock(&self.state).pending.get_mut(&id) {
            *sent = at_ms;
        }
    }

    /// A pong for ping `id` arrived at `now_ms` (whole ms, or finer as for `ping_sent`), carrying the peer's clock. The round trip in
    /// ms, or None for an unknown ping. The sample goes into the clock window (32 samples; the lowest round trip gives the offset).
    pub fn pong(&self, id: u64, remote_now_ms: u64, now_ms: f64) -> Option<f64> {
        let remote = remote_now_ms as f64;
        self.pong_held(id, remote, remote, now_ms)
    }

    /// The same, for a peer that said when it read the ping (`remote_got_ms`) and when it wrote the pong (`remote_sent_ms`), both
    /// on its clock and finer than whole ms (the pong's optional `got_us` and `now_us`). The time the peer held the ping is not part
    /// of the round trip, and the offset is the mean of the two legs, so a ping that waited on a busy thread before its answer
    /// (the first one, at welcome) no longer moves the offset by half that wait. The round trip in ms, or None for an unknown ping.
    pub fn pong_held(
        &self,
        id: u64,
        remote_got_ms: f64,
        remote_sent_ms: f64,
        now_ms: f64,
    ) -> Option<f64> {
        let mut s = lock(&self.state);
        let sent = s.pending.remove(&id)?;
        let held = remote_sent_ms - remote_got_ms;
        if now_ms < sent || !held.is_finite() || held < 0.0 {
            return None;
        }
        let rtt = (now_ms - sent - held).max(0.0);
        s.samples.push_back((
            rtt,
            ((remote_got_ms - sent) + (remote_sent_ms - now_ms)) / 2.0,
        ));
        while s.samples.len() > CLOCK_WINDOW {
            s.samples.pop_front();
        }
        Some(rtt)
    }

    /// Offset of the peer's clock from this one (peer minus this), from the sample with the lowest round trip.
    pub fn clock_offset_ms(&self) -> Option<f64> {
        let s = lock(&self.state);
        Self::best(&s).map(|b| b.1)
    }

    pub fn clock_best_rtt_ms(&self) -> Option<f64> {
        let s = lock(&self.state);
        Self::best(&s).map(|b| b.0)
    }

    pub fn clock_latest_rtt_ms(&self) -> Option<f64> {
        lock(&self.state).samples.back().map(|b| b.0)
    }

    /// A phone-clock time on this side's clock (ms).
    pub fn local_ms_from_peer_ms(&self, ms: f64) -> Option<f64> {
        self.clock_offset_ms().map(|o| ms - o)
    }
}

impl LinkWatch {
    fn active(input: &WatchPass, t: &LinkTimings) -> bool {
        input.pad_open
            || input.pointer_open
            || input.pen_active
            || input.transfer
            || (input.last_file_inbound_ms != 0
                && input.now_ms.saturating_sub(input.last_file_inbound_ms) < t.file_active_ms)
    }

    fn ping(&self, s: &mut WatchState, now: u64, active: bool) -> WatchAction {
        let id = s.next_id;
        s.next_id += 1;
        s.pending.insert(id, now as f64);
        if s.pending.len() > PENDING_PINGS
            && let Some(oldest) = s
                .pending
                .iter()
                .min_by(|a, b| a.1.total_cmp(b.1))
                .map(|(id, _)| *id)
        {
            s.pending.remove(&oldest);
        }
        s.next_ping = now
            + if active {
                self.t.ping_active_ms
            } else {
                self.t.ping_idle_ms
            };
        WatchAction::SendPing { id }
    }

    fn best(s: &WatchState) -> Option<(f64, f64)> {
        s.samples.iter().copied().min_by(|a, b| a.0.total_cmp(&b.0))
    }
}
