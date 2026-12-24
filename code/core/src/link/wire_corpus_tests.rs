//! What the link codec does today, field by field, so a change to `wire.rs` shows exactly what it changed
//! (core-rust-v2 step 0a). The shared vectors do not cover malformed shapes field by field.
//!
//! Two committed tables under `corpus/`:
//! - `encode.txt`: the bytes of every message with each optional present and absent, what those bytes read back as, what
//!   the writer refuses, and every float position given a value that is not finite or overflows when it is rounded.
//! - `decode.txt`: what the reader makes of good, malformed and hostile input: the decoded value of every field (option
//!   presence included), the ignored name and skipped count, or the error with its fixed detail and retryability, and the
//!   bytes the decoded message is written back as, with and without the length prefix.
//!
//! Floats are recorded through `Debug`, which for a finite `f64` is the shortest text that reads back to the same bits and
//! keeps the sign of -0.0, so two decoded values that differ in any bit differ in the table. Maps are sorted. A line is
//! the case's name, a tab, and the outcome; an outcome over `LINE` characters is kept as its start, its length and its
//! SHA-256.
//!
//! A table that differs fails the test and names the first differing lines. Only when a change in behaviour is intended:
//! `SYNCR_BLESS=1 cargo test --locked wire_corpus`, then read the diff of the tables line by line.
use crate::library::sync::sha256_hex;
use crate::link::wire::*;
use crate::test_support::hex;
use crate::{BrushSize, CoreResult, PenLook};
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::PathBuf;

const LINE: usize = 1_600;

// ---------------------------------------------------------------------------------------------------------------------------
// Recording
// ---------------------------------------------------------------------------------------------------------------------------

fn sorted<V>(map: &HashMap<String, V>) -> BTreeMap<&String, &V> {
    map.iter().collect()
}

/// Every field of a decoded message. `Debug` covers a variant whole; the three that hold hash maps are destructured in
/// full (no `..`, so a new field does not compile until it is recorded).
fn dump(message: &LinkMessage) -> String {
    match message {
        LinkMessage::File { offer } => {
            let FileOffer {
                xfer,
                id,
                seq,
                size,
                sha256,
                chunks,
                delta,
                heads,
            } = offer;
            let heads = heads.as_ref().map(sorted);
            format!(
                "File {{ xfer: {xfer}, id: {id:?}, seq: {seq}, size: {size}, sha256: {sha256:?}, chunks: {chunks}, delta: {delta}, heads: {heads:?} }}"
            )
        }
        LinkMessage::Want { ids, base } => {
            let base = base.as_ref().map(|b| {
                b.iter()
                    .map(|(note, heads)| (note, sorted(heads)))
                    .collect::<BTreeMap<_, _>>()
            });
            format!("Want {{ ids: {ids:?}, base: {base:?} }}")
        }
        LinkMessage::Tool { tool } => {
            let PadToolMessage {
                tool,
                pen,
                sizes,
                inks,
                lasso_box,
                n,
                ack,
            } = tool;
            let sizes: BTreeMap<_, _> = sizes.iter().map(|(k, v)| (k.name(), v)).collect();
            let inks: BTreeMap<_, _> = inks.iter().map(|(k, v)| (k.name(), v)).collect();
            format!(
                "Tool {{ tool: {tool:?}, pen: {pen:?}, sizes: {sizes:?}, inks: {inks:?}, lasso_box: {lasso_box}, n: {n}, ack: {ack:?} }}"
            )
        }
        other => format!("{other:?}"),
    }
}

/// The message as both writers give it.
fn written(message: &LinkMessage) -> String {
    let plain: CoreResult<Vec<u8>> = encode_link_message(message.clone());
    let framed = encode_link_message_framed(message.clone());
    match (plain, framed) {
        (Ok(plain), Ok(framed)) => {
            assert_eq!(plain[0], KIND_CONTROL);
            let text = std::str::from_utf8(&plain[1..]).expect("the writer writes UTF-8");
            let prefix = hex(&framed[..4]);
            let same = if framed[4..] == plain[..] {
                "same"
            } else {
                "DIFFERS"
            };
            format!("bytes={text} framed={prefix}+{same}")
        }
        (plain, framed) => format!(
            "refused plain={:?} framed={:?}",
            plain.map(|b| b.len()),
            framed.map(|b| b.len())
        ),
    }
}

fn read(bytes: Vec<u8>) -> String {
    match decode_link_message(bytes) {
        Err(e) => format!("error {e:?}"),
        Ok(DecodedMessage {
            message,
            ignored,
            skipped,
        }) => match message {
            None => format!("none ignored={ignored:?} skipped={skipped}"),
            Some(m) => format!(
                "read ignored={ignored:?} skipped={skipped} {} | {}",
                dump(&m),
                written(&m)
            ),
        },
    }
}

fn compact(outcome: String) -> String {
    let chars = outcome.chars().count();
    if chars <= LINE {
        return outcome;
    }
    let start: String = outcome.chars().take(400).collect();
    format!(
        "{start}… [chars={chars} sha256={}]",
        sha256_hex(outcome.as_bytes())
    )
}

#[derive(Default)]
struct Table {
    names: BTreeSet<String>,
    lines: Vec<String>,
}

impl Table {
    fn add(&mut self, name: impl Into<String>, outcome: String) {
        let name = name.into();
        assert!(self.names.insert(name.clone()), "two cases named {name}");
        self.lines.push(format!("{name}\t{}", compact(outcome)));
    }

    /// One input, read.
    fn json(&mut self, name: impl Into<String>, body: &str) {
        self.add(name, read(control(body)));
    }

    /// Many inputs of one kind: one line per distinct outcome, naming every input that had it.
    fn grouped(&mut self, name: &str, cases: Vec<(String, String)>) {
        let mut groups: Vec<(String, Vec<String>)> = Vec::new();
        for (label, body) in cases {
            let outcome = read(control(&body));
            match groups.iter_mut().find(|(o, _)| *o == outcome) {
                Some((_, labels)) => labels.push(label),
                None => groups.push((outcome, vec![label])),
            }
        }
        for (outcome, labels) in groups {
            self.add(format!("{name} [{}]", labels.join(" ")), outcome);
        }
    }

    fn check(self, file: &str) {
        let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("src/link/corpus")
            .join(file);
        let got = self.lines.join("\n") + "\n";
        if std::env::var_os("SYNCR_BLESS").is_some_and(|v| v == "1") {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, got).unwrap();
            return;
        }
        let want =
            std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
        if want == got {
            return;
        }
        let (want, got): (Vec<_>, Vec<_>) = (want.lines().collect(), got.lines().collect());
        let differing: Vec<String> = (0..want.len().max(got.len()))
            .filter(|&i| want.get(i) != got.get(i))
            .take(5)
            .map(|i| {
                format!(
                    "line {}:\n  was: {}\n  is:  {}",
                    i + 1,
                    want.get(i).unwrap_or(&"(none)"),
                    got.get(i).unwrap_or(&"(none)")
                )
            })
            .collect();
        panic!(
            "the codec no longer does what {file} records ({} lines recorded, {} now)\n{}",
            want.len(),
            got.len(),
            differing.join("\n")
        );
    }
}

fn control(body: &str) -> Vec<u8> {
    let mut bytes = vec![KIND_CONTROL];
    bytes.extend_from_slice(body.as_bytes());
    bytes
}

// ---------------------------------------------------------------------------------------------------------------------------
// Messages to write
// ---------------------------------------------------------------------------------------------------------------------------

fn s(v: &str) -> String {
    v.to_string()
}

fn map(pairs: &[(&str, &str)]) -> HashMap<String, String> {
    pairs.iter().map(|(k, v)| (s(k), s(v))).collect()
}

fn rect(x: f64, y: f64, w: f64, h: f64) -> WireRect {
    WireRect { x, y, w, h }
}

const HEX16: &str = "0123456789abcdef";
const HEX32: &str = "0123456789abcdef0123456789abcdef";
const HEX64: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const UUID: &str = "5c1d7e4f-0a1b-4c2d-9e3f-53796e637201";
/// Every escape the writer makes, and characters it must leave alone.
const ESCAPES: &str =
    "Ünïcode “title” \"quoted\" \\ / \n \r \t \u{0} \u{8} \u{c} \u{1f} \u{7f} \u{2028} 😀";

fn block(id: &str, stamp: &str, starts: &[u32], tops: &[f64]) -> LayoutBlock {
    LayoutBlock {
        id: s(id),
        stamp: s(stamp),
        x: 100.04,
        w: 1400.06,
        starts: starts.to_vec(),
        tops: tops.to_vec(),
        text: None,
        free: false,
    }
}

fn card(id: &str, v: [f64; 4]) -> LayoutCard {
    LayoutCard {
        id: s(id),
        x: v[0],
        y: v[1],
        w: v[2],
        h: v[3],
    }
}

fn layout(scale: f64, blocks: Vec<LayoutBlock>, cards: Vec<LayoutCard>) -> LinkMessage {
    LinkMessage::Layout {
        shifts: vec![],
        note: s("N1"),
        sheet: s("S1"),
        scale,
        blocks,
        cards,
        title: None,
    }
}

/// A layout with a title and these words, the first block's the page's own and the others' free boxes'.
fn worded(words: Vec<Option<&str>>) -> LinkMessage {
    let blocks = words.iter().enumerate().map(|(i, text)| LayoutBlock {
        text: text.map(s),
        free: i > 0,
        ..block("B1", HEX16, &[0], &[1.0])
    });
    let mut m = layout(1.0, blocks.collect(), vec![]);
    if let LinkMessage::Layout { title, .. } = &mut m {
        *title = Some(s("T \"1\""));
    }
    m
}

fn info() -> TargetInfo {
    TargetInfo {
        note: s("N1"),
        sheet: s("S1"),
        writable: false,
        frame: None,
        view: None,
        page_height: None,
        paper: None,
    }
}

fn target(change: impl FnOnce(&mut TargetInfo)) -> LinkMessage {
    let mut i = info();
    change(&mut i);
    LinkMessage::Target { info: Some(i) }
}

fn tool(change: impl FnOnce(&mut PadToolMessage)) -> LinkMessage {
    let mut t = PadToolMessage {
        tool: PadTool::Pen,
        pen: PenLook::Fountain,
        sizes: HashMap::new(),
        inks: HashMap::new(),
        lasso_box: false,
        n: 0,
        ack: None,
    };
    change(&mut t);
    LinkMessage::Tool { tool: t }
}

fn path(pts: &[f64]) -> LinkMessage {
    LinkMessage::Path {
        path: PadPath {
            kind: PadPathKind::Select,
            id: s("P1"),
            note: s("N1"),
            sheet: s("S1"),
            pts: pts.to_vec(),
            phase: PadPathPhase::Move,
        },
    }
}

fn offer(delta: bool, heads: Option<HashMap<String, String>>) -> LinkMessage {
    LinkMessage::File {
        offer: FileOffer {
            xfer: 1,
            id: s("A1"),
            seq: 2,
            size: 3,
            sha256: s(HEX64),
            chunks: 4,
            delta,
            heads,
        },
    }
}

fn entry(digest: Option<&str>, ops: Option<i64>) -> NoteEntry {
    NoteEntry {
        id: s("A1"),
        seq: 42,
        title: s(ESCAPES),
        digest: digest.map(s),
        ops,
    }
}

fn hello(token: Option<&str>) -> LinkMessage {
    LinkMessage::Hello {
        device: s("Galaxy"),
        phone_id: s(HEX32),
        token: token.map(s),
        v: 1,
    }
}

fn welcome() -> LinkMessage {
    LinkMessage::Welcome {
        v: 1,
        mac: s("MacBook"),
        mac_id: s("mac-1"),
        epoch: 7,
    }
}

fn pointer(v: [f64; 4], scroll_end: bool, ts: Option<i64>, pen: Option<(f64, f64)>) -> LinkMessage {
    LinkMessage::Pointer {
        seq: 1,
        dx: v[0],
        dy: v[1],
        sx: v[2],
        sy: v[3],
        buttons: 1,
        click: 3,
        scroll_end,
        ts,
        ax: pen.map(|p| p.0),
        ay: pen.map(|p| p.1),
    }
}

/// Every message, each optional both present and absent, and some the reader would refuse: the writer is permissive.
fn messages() -> Vec<(&'static str, LinkMessage)> {
    use LinkMessage as M;
    let pong = |got_us, now_us| M::Pong {
        id: 1,
        at: 2,
        now: 3,
        got_us,
        now_us,
    };
    let have = |digest: Option<&str>, ops| M::Have {
        id: s("A1"),
        seq: 2,
        digest: digest.map(s),
        ops,
    };
    let ack = |why: Option<&str>| M::StrokeAck {
        id: s("A1"),
        ok: why.is_none(),
        why: why.map(s),
    };
    vec![
        ("hello.full", hello(Some("tok"))),
        ("hello.bare", hello(None)),
        ("hello.empty_token", hello(Some(""))),
        (
            "hello.permissive",
            M::Hello {
                device: s(ESCAPES),
                phone_id: s("NOT HEX"),
                token: None,
                v: i32::MIN,
            },
        ),
        ("welcome", welcome()),
        ("pair", M::PairRequest),
        ("code", M::Code { code: s("123456") }),
        ("paired", M::Paired { token: s("") }),
        ("denied", M::Denied { left: -1 }),
        ("bye", M::Bye { reason: s(ESCAPES) }),
        (
            "ping.extremes",
            M::Ping {
                id: i64::MIN,
                at: i64::MAX,
            },
        ),
        ("pong.full", pong(Some(0), Some(-1))),
        ("pong.bare", pong(None, None)),
        ("pong.got_only", pong(Some(4), None)),
        ("pong.now_only", pong(None, Some(5))),
        (
            "notes.full",
            M::Notes {
                notes: vec![entry(Some(HEX64), Some(9)), entry(None, None)],
                trash: Some(vec![s("T1"), s("T2")]),
            },
        ),
        (
            "notes.bare",
            M::Notes {
                notes: vec![],
                trash: None,
            },
        ),
        (
            "notes.empty_trash",
            M::Notes {
                notes: vec![entry(Some("XY"), None), entry(None, Some(-3))],
                trash: Some(vec![]),
            },
        ),
        (
            "want.full",
            M::Want {
                ids: vec![s("B"), s("A")],
                base: Some(HashMap::from([
                    (s("B"), map(&[("z", "1"), ("a", "2")])),
                    (s("A"), map(&[])),
                ])),
            },
        ),
        (
            "want.bare",
            M::Want {
                ids: vec![],
                base: None,
            },
        ),
        (
            "want.empty_base",
            M::Want {
                ids: vec![],
                base: Some(HashMap::new()),
            },
        ),
        (
            "file.full",
            offer(true, Some(map(&[("zed", "1"), ("abe", "2"), ("Zed", "3")]))),
        ),
        ("file.bare", offer(false, None)),
        ("file.empty_heads", offer(false, Some(HashMap::new()))),
        ("file_end", M::FileEnd { xfer: 9 }),
        (
            "gone",
            M::Gone {
                notes: vec![crate::GoneNote {
                    id: "A1".into(),
                    heads: vec![
                        crate::GoneHead {
                            author_id: "zed".into(),
                            newest_id: "9".into(),
                            count: 2,
                        },
                        crate::GoneHead {
                            author_id: "abe".into(),
                            newest_id: "8".into(),
                            count: 1,
                        },
                    ],
                }],
            },
        ),
        ("gone.none", M::Gone { notes: vec![] }),
        ("kept", M::Kept { ids: vec![s("A1")] }),
        ("have.full", have(Some(HEX64), Some(1))),
        ("have.bare", have(None, None)),
        (
            "file_error",
            M::FileError {
                xfer: 1,
                id: s("A1"),
                reason: s("apply: short"),
            },
        ),
        ("viewing.some", M::Viewing { id: Some(s("A1")) }),
        ("viewing.none", M::Viewing { id: None }),
        ("pad.on", M::Pad { on: true }),
        ("pad.off", M::Pad { on: false }),
        ("target.none", M::Target { info: None }),
        (
            "target.full",
            target(|i| {
                i.writable = true;
                i.frame = Some(rect(10.04, 20.06, 300.0, 150.25));
                i.view = Some(rect(-0.04, -0.05, 0.05, 1e-9));
                i.page_height = Some(1234.56);
            }),
        ),
        ("target.bare", target(|_| {})),
        (
            "target.frame_only",
            target(|i| i.frame = Some(rect(1.0, 2.0, 3.0, 4.0))),
        ),
        (
            "target.view_only",
            target(|i| i.view = Some(rect(1.0, 2.0, 3.0, 4.0))),
        ),
        ("target.page_only", target(|i| i.page_height = Some(-0.0))),
        (
            "target.paper_only",
            target(|i| i.paper = Some(rect(0.0, 0.0, 1700.0, 2200.0))),
        ),
        (
            "layout.full",
            layout(
                1.23456,
                vec![
                    block(
                        "B1",
                        "0123456789ABCDEF",
                        &[0, 10, 2_097_152],
                        &[-5.05, -5.05, 1234.56],
                    ),
                    block("B2", HEX16, &[], &[]),
                ],
                vec![card("C1", [1.04, -2.06, 3.0, 0.05])],
            ),
        ),
        ("layout.bare", layout(1.0, vec![], vec![])),
        ("layout.words", worded(vec![Some(ESCAPES), Some("")])),
        (
            "padmode.local",
            M::PadMode {
                local: true,
                aspect: 1.77777,
            },
        ),
        (
            "padmode.whole",
            M::PadMode {
                local: false,
                aspect: -0.0,
            },
        ),
        (
            "frame",
            M::Frame {
                rect: rect(-0.04, 20.06, 0.04, -150.25),
            },
        ),
        (
            "udp",
            M::Udp {
                port: -1,
                key: s("00FF10AABBCCDD01"),
            },
        ),
        (
            "bluetooth",
            M::Bluetooth {
                service: s("5C1D7E4F-0A1B-4C2D-9E3F-53796E637201"),
                key: s(HEX16),
            },
        ),
        ("paper", M::Paper { dark: true }),
        ("pointermode", M::PointerMode { v: 1, on: true }),
        (
            "pointerstate",
            M::PointerState {
                v: 1,
                ready: false,
                message: s(ESCAPES),
                aspect: None,
            },
        ),
        (
            "pointerstate.screen",
            M::PointerState {
                v: 1,
                ready: true,
                message: s(""),
                aspect: Some(1.0 / 3.0),
            },
        ),
        (
            "pointer.full",
            pointer(
                [0.123456, -3.0, -0.0, 2048.5],
                true,
                Some(99),
                Some((0.1 + 0.2, 1.0)),
            ),
        ),
        (
            "pointer.bare",
            pointer([0.0, 0.0, 0.0, 0.0], false, None, None),
        ),
        ("stroke_ack.ok", ack(None)),
        ("stroke_ack.why", ack(Some("refused"))),
        ("stroke_ack.empty_why", ack(Some(""))),
        (
            "strokes_gone",
            M::StrokesGone {
                ids: vec![s("A1"), s("A2")],
            },
        ),
        ("strokes_gone.none", M::StrokesGone { ids: vec![] }),
        (
            "tool.full",
            tool(|t| {
                t.tool = PadTool::Lasso;
                t.pen = PenLook::Fineliner;
                for (i, ink) in [
                    InkTool::Highlighter,
                    InkTool::Fineliner,
                    InkTool::Ballpoint,
                    InkTool::Fountain,
                ]
                .into_iter()
                .enumerate()
                {
                    t.sizes.insert(
                        ink,
                        [BrushSize::Small, BrushSize::Medium, BrushSize::Large][i % 3].clone(),
                    );
                    t.inks.insert(ink, format!("named:{i}"));
                }
                t.lasso_box = true;
                t.n = 3;
                t.ack = Some(2);
            }),
        ),
        ("tool.bare", tool(|_| {})),
        (
            "tool.permissive",
            tool(|t| {
                t.inks.insert(InkTool::Fountain, s(ESCAPES));
                t.n = -1;
            }),
        ),
        ("path.full", path(&[1.0, -0.0, 1e300, 0.05])),
        ("path.bare", path(&[])),
        ("path.odd", path(&[1.0])),
        ("history.redo", M::History { redo: true }),
        ("history.undo", M::History { redo: false }),
    ]
}

/// Every place a message holds an `f64`, as a message with one value put there.
type FloatPosition = (&'static str, fn(f64) -> LinkMessage);

fn float_positions() -> Vec<FloatPosition> {
    use LinkMessage as M;
    macro_rules! rects {
        ($field:ident, $part:ident) => {
            |v| {
                target(|i| {
                    let mut r = rect(1.0, 2.0, 3.0, 4.0);
                    r.$part = v;
                    i.$field = Some(r);
                })
            }
        };
    }
    macro_rules! frame {
        ($part:ident) => {
            |v| {
                let mut r = rect(1.0, 2.0, 3.0, 4.0);
                r.$part = v;
                M::Frame { rect: r }
            }
        };
    }
    macro_rules! blocks {
        ($change:expr) => {
            |v| {
                let mut b = block("B1", HEX16, &[0, 5], &[0.0, 10.0]);
                let change: fn(&mut LayoutBlock, f64) = $change;
                change(&mut b, v);
                layout(1.0, vec![b], vec![])
            }
        };
    }
    macro_rules! cards {
        ($at:expr) => {
            |v| {
                let mut c = [1.0, 2.0, 3.0, 4.0];
                c[$at] = v;
                layout(1.0, vec![], vec![card("C1", c)])
            }
        };
    }
    vec![
        ("target.frame.x", rects!(frame, x)),
        ("target.frame.y", rects!(frame, y)),
        ("target.frame.w", rects!(frame, w)),
        ("target.frame.h", rects!(frame, h)),
        ("target.view.x", rects!(view, x)),
        ("target.view.y", rects!(view, y)),
        ("target.view.w", rects!(view, w)),
        ("target.view.h", rects!(view, h)),
        ("target.page_height", |v| {
            target(|i| i.page_height = Some(v))
        }),
        ("layout.scale", |v| layout(v, vec![], vec![])),
        ("layout.block.x", blocks!(|b, v| b.x = v)),
        ("layout.block.w", blocks!(|b, v| b.w = v)),
        ("layout.block.tops.0", blocks!(|b, v| b.tops[0] = v)),
        ("layout.block.tops.1", blocks!(|b, v| b.tops[1] = v)),
        ("layout.card.x", cards!(0)),
        ("layout.card.y", cards!(1)),
        ("layout.card.w", cards!(2)),
        ("layout.card.h", cards!(3)),
        ("padmode.aspect", |v| M::PadMode {
            local: true,
            aspect: v,
        }),
        ("frame.x", frame!(x)),
        ("frame.y", frame!(y)),
        ("frame.w", frame!(w)),
        ("frame.h", frame!(h)),
        ("pointer.dx", |v| {
            pointer([v, 0.0, 0.0, 0.0], false, None, None)
        }),
        ("pointer.dy", |v| {
            pointer([0.0, v, 0.0, 0.0], false, None, None)
        }),
        ("pointer.sx", |v| {
            pointer([0.0, 0.0, v, 0.0], false, None, None)
        }),
        ("pointer.sy", |v| {
            pointer([0.0, 0.0, 0.0, v], false, None, None)
        }),
        ("pointer.ax", |v| {
            pointer([0.0; 4], false, None, Some((v, 0.5)))
        }),
        ("pointer.ay", |v| {
            pointer([0.0; 4], false, None, Some((0.5, v)))
        }),
        ("pointerstate.aspect", |v| M::PointerState {
            v: 1,
            ready: true,
            message: s(""),
            aspect: Some(v),
        }),
        ("path.pts.0", |v| path(&[v, 2.0])),
        ("path.pts.1", |v| path(&[1.0, v])),
    ]
}

/// Layouts at and past each limit the writer checks, and with more than one thing wrong.
fn layout_edges() -> Vec<(&'static str, LinkMessage)> {
    let good = || block("B1", HEX16, &[0, 5], &[0.0, 10.0]);
    let one = |b| layout(1.0, vec![b], vec![]);
    let lines = |n: u32| {
        let starts: Vec<u32> = (0..n).collect();
        let tops: Vec<f64> = (0..n).map(f64::from).collect();
        one(block("B1", HEX16, &starts, &tops))
    };
    let cards = |n: usize| {
        layout(
            1.0,
            vec![],
            (0..n).map(|_| card("C1", [1.0, 2.0, 3.0, 4.0])).collect(),
        )
    };
    let shifted = |n: usize, first: &str, last: &str, dx: f64| {
        let mut m = layout(1.0, vec![good()], vec![]);
        if let LinkMessage::Layout { shifts, .. } = &mut m {
            *shifts = vec![
                LayoutShift {
                    first: s(first),
                    last: s(last),
                    dx,
                    dy: -20.26,
                };
                n
            ];
        }
        m
    };
    vec![
        ("shifts", shifted(2, "S1", "S2", 0.0)),
        ("shifts_400", shifted(400, "S1", "S1", 1.0)),
        ("shifts_401", shifted(401, "S1", "S1", 1.0)),
        ("shift_backwards", shifted(1, "S2", "S1", 1.0)),
        ("shift_no_id", shifted(1, "", "S1", 1.0)),
        ("shift_nan", shifted(1, "S1", "S2", f64::NAN)),
        ("blocks_24", layout(1.0, vec![good(); 24], vec![])),
        ("blocks_25", layout(1.0, vec![good(); 25], vec![])),
        ("lines_1500", lines(1500)),
        ("lines_1501", lines(1501)),
        ("cards_200", cards(200)),
        ("cards_201", cards(201)),
        ("bad_block_id", one(block("b 1", HEX16, &[0], &[0.0]))),
        ("bad_stamp", one(block("B1", "xyz", &[0], &[0.0]))),
        (
            "starts_and_tops_differ",
            one(block("B1", HEX16, &[0, 1], &[0.0])),
        ),
        (
            "starts_do_not_rise",
            one(block("B1", HEX16, &[1, 1], &[0.0, 1.0])),
        ),
        ("tops_fall", one(block("B1", HEX16, &[0, 1], &[1.0, 0.8]))),
        (
            "tops_level_after_rounding",
            one(block("B1", HEX16, &[0, 1], &[1.04, 1.0])),
        ),
        ("start_over", one(block("B1", HEX16, &[2_097_153], &[0.0]))),
        (
            "top_at_bound",
            one(block("B1", HEX16, &[0, 1], &[-1e7, 1e7])),
        ),
        (
            "top_over_bound",
            one(block("B1", HEX16, &[0], &[10_000_000.000000002])),
        ),
        (
            "card_zero_width",
            layout(1.0, vec![], vec![card("C1", [0.0, 0.0, 0.0, 1.0])]),
        ),
        (
            "card_bad_id",
            layout(1.0, vec![], vec![card("", [0.0, 0.0, 1.0, 1.0])]),
        ),
        (
            "card_over_bound",
            layout(1.0, vec![], vec![card("C1", [0.0, 10_000_001.0, 1.0, 1.0])]),
        ),
        (
            "nan_scale_and_bad_block",
            layout(f64::NAN, vec![block("b 1", HEX16, &[0], &[0.0])], vec![]),
        ),
        (
            "nan_scale_and_bad_card",
            layout(f64::NAN, vec![], vec![card("C1", [0.0, 0.0, 0.0, 1.0])]),
        ),
        (
            "bad_block_and_bad_card",
            layout(
                1.0,
                vec![block("b 1", HEX16, &[0], &[0.0])],
                vec![card("", [0.0, 0.0, 1.0, 1.0])],
            ),
        ),
        // The writer is looser than the reader: it writes these, and the reader then ignores the whole layout.
        (
            "card_height_rounds_to_zero",
            layout(1.0, vec![], vec![card("C1", [0.0, 0.0, 1.0, 0.04])]),
        ),
        ("block_zero_width", one(LayoutBlock { w: 0.0, ..good() })),
        (
            "block_x_over_bound",
            one(LayoutBlock {
                x: 10_000_001.0,
                ..good()
            }),
        ),
        ("title_without_words", worded(vec![Some("a"), None])),
        ("scale_out_of_range", layout(9.0, vec![], vec![])),
        (
            "scale_overflows_in_rounding",
            layout(f64::MAX, vec![], vec![]),
        ),
    ]
}

#[test]
fn wire_corpus_every_message_is_written_and_read_back_as_recorded() {
    let mut table = Table::default();
    let record = |m: &LinkMessage| {
        let out = written(m);
        let back = match encode_link_message(m.clone()) {
            Ok(bytes) => read(bytes),
            Err(_) => s("-"),
        };
        // `read` ends with the second writing; keep only what differs from the first.
        let back = back.replace(&format!(" | {out}"), " | =");
        format!("{out}\tback: {back}")
    };
    for (name, m) in messages() {
        table.add(name, record(&m));
    }
    for (name, m) in layout_edges() {
        table.add(format!("layout.{name}"), record(&m));
    }
    for (name, make) in float_positions() {
        for (label, v) in [
            ("nan", f64::NAN),
            ("inf", f64::INFINITY),
            ("-inf", f64::NEG_INFINITY),
            ("max", f64::MAX),
            ("min", f64::MIN),
        ] {
            let m = make(v);
            if !v.is_finite() {
                assert!(
                    encode_link_message(m.clone()).is_err()
                        && encode_link_message_framed(m.clone()).is_err(),
                    "{name}: {label} was written"
                );
            }
            table.add(format!("{name}={label}"), written(&m));
        }
    }
    // The message limit, at and past it, counted without the length prefix.
    let empty = r#"{"t":"bye","reason":""}"#.len() + 1;
    for (name, n) in [("at", 65_536 - empty), ("over", 65_537 - empty)] {
        table.add(
            format!("limit.{name}"),
            written(&LinkMessage::Bye {
                reason: "x".repeat(n),
            }),
        );
    }
    table.check("encode.txt");
}

// ---------------------------------------------------------------------------------------------------------------------------
// Input to read
// ---------------------------------------------------------------------------------------------------------------------------

/// One good message of every type with every field it reads present.
fn bases() -> Vec<Value> {
    let rect = json!({"x": 1.0, "y": 2.0, "w": 3.0, "h": 4.0});
    vec![
        json!({"t":"hello","v":1,"device":"Galaxy","phone_id":HEX32,"token":"tok"}),
        json!({"t":"welcome","v":1,"mac":"MacBook","mac_id":"mac-1","epoch":7}),
        json!({"t":"pair"}),
        json!({"t":"code","code":"123456"}),
        json!({"t":"paired","token":"tok"}),
        json!({"t":"denied","left":2}),
        json!({"t":"bye","reason":"busy"}),
        json!({"t":"ping","id":1,"at":2}),
        json!({"t":"pong","id":1,"at":2,"now":3,"got_us":4,"now_us":5}),
        json!({"t":"notes","notes":[{"id":"A1","seq":1,"title":"x","digest":HEX64,"ops":2}],"trash":["T1","T2"]}),
        json!({"t":"want","ids":["A1","A2"],"base":{"A1":{"author":"op"}}}),
        json!({"t":"file","xfer":1,"id":"A1","seq":2,"size":3,"sha256":HEX64,"chunks":4,"delta":true,"heads":{"author":"op"}}),
        json!({"t":"file_end","xfer":1}),
        json!({"t":"have","id":"A1","seq":1,"digest":HEX64,"ops":2}),
        json!({"t":"file_error","xfer":1,"id":"A1","reason":"busy"}),
        json!({"t":"viewing","id":"A1"}),
        json!({"t":"pad","on":true}),
        json!({"t":"target","note":"N1","sheet":"S1","writable":true,"frame":rect,"view":rect,"page":{"w":4800,"h":3000.5}}),
        json!({"t":"layout","note":"N1","sheet":"S1","scale":1.5,"blocks":[{"id":"B1","stamp":HEX16,"x":100.0,"w":1400.0,"l":[0,2600,10,500]}],"cards":[["C1",1.0,2.0,3.0,4.0]],"shifts":[[1.0,-2.5,"S1","S2"]]}),
        json!({"t":"padmode","local":true,"aspect":2.0}),
        json!({"t":"frame","x":1.0,"y":2.0,"w":3.0,"h":4.0}),
        json!({"t":"udp","port":5000,"key":HEX16}),
        json!({"t":"bluetooth","service":UUID,"key":HEX16}),
        json!({"t":"paper","dark":true}),
        json!({"t":"pointermode","v":1,"on":true}),
        json!({"t":"pointerstate","v":1,"ready":true,"message":"ok","aspect":1.5}),
        json!({"t":"pointer","v":1,"seq":1,"dx":1.0,"dy":2.0,"sx":3.0,"sy":4.0,"buttons":1,"click":2,"se":true,"ts":5,"ax":0.25,"ay":0.75}),
        json!({"t":"stroke_ack","id":"A1","ok":false,"why":"later"}),
        json!({"t":"strokes_gone","ids":["A1","A2"]}),
        json!({"t":"tool","tool":"pen","pen":"fountain","sizes":{"fountain":"large","highlighter":"small"},"inks":{"fountain":"named:INK","ballpoint":"oklch:0.5,0.1,20"},"lassoBox":true,"n":1,"ack":0}),
        json!({"t":"path","kind":"erase","id":"P1","note":"N1","sheet":"S1","pts":[1,2,3,4],"phase":"move"}),
        json!({"t":"history","redo":true}),
    ]
}

fn base(t: &str) -> Value {
    bases()
        .into_iter()
        .find(|b| b["t"] == t)
        .unwrap_or_else(|| panic!("no base for {t}"))
}

/// JSON text put where a value was: numbers a `Value` cannot hold or would rewrite are given as text.
const REPLACEMENTS: [&str; 36] = [
    "null",
    "true",
    "false",
    "0",
    "1",
    "-1",
    "1.5",
    "2.0",
    "1e3",
    "-0.0",
    "65536",
    "2147483647",
    "2147483648",
    "4294967295",
    "4294967296",
    "9223372036854775807",
    "9223372036854775808",
    "18446744073709551615",
    "18446744073709551616",
    "-9223372036854775808",
    "-9223372036854775809",
    "9.19e18",
    "9.3e18",
    "1e308",
    "-1e308",
    "5e-324",
    "1e999",
    "NaN",
    r#""""#,
    r#""x""#,
    r#""bad id!""#,
    "[]",
    "{}",
    "[1]",
    r#"{"x":1}"#,
    r#"["x"]"#,
];

const HOLE: &str = "@@hole@@";

/// The path of every value in `value`, below the top; arrays by their first five elements.
fn paths(value: &Value, here: &str, out: &mut Vec<String>) {
    let children: Vec<(String, &Value)> = match value {
        Value::Object(m) => m.iter().map(|(k, v)| (k.clone(), v)).collect(),
        Value::Array(a) => a
            .iter()
            .take(5)
            .enumerate()
            .map(|(i, v)| (i.to_string(), v))
            .collect(),
        _ => return,
    };
    for (key, child) in children {
        let path = format!("{here}/{key}");
        out.push(path.clone());
        paths(child, &path, out);
    }
}

fn with_text(message: &Value, path: &str, text: &str) -> String {
    let mut changed = message.clone();
    *changed.pointer_mut(path).unwrap() = Value::String(s(HOLE));
    changed.to_string().replace(&format!("\"{HOLE}\""), text)
}

fn without(message: &Value, path: &str) -> String {
    let mut changed = message.clone();
    let (parent, key) = path.rsplit_once('/').unwrap();
    match changed.pointer_mut(parent).unwrap() {
        Value::Object(m) => {
            m.remove(key);
        }
        Value::Array(a) => {
            a.remove(key.parse().unwrap());
        }
        _ => unreachable!(),
    }
    changed.to_string()
}

/// The same content in another shape: a decoder that is loose about shapes would still read it.
fn shapes(message: &Value, path: &str) -> Vec<(String, String)> {
    let value = message.pointer(path).unwrap();
    let mut out = vec![(s("wrapped_in_array"), json!([value]).to_string())];
    match value {
        Value::Object(m) => {
            let values: Vec<&Value> = m.values().collect();
            out.push((s("as_array_of_values"), json!(values).to_string()));
        }
        Value::Array(a) => {
            let indexed: Map<String, Value> = a
                .iter()
                .enumerate()
                .map(|(i, v)| (i.to_string(), v.clone()))
                .collect();
            out.push((s("as_indexed_object"), Value::Object(indexed).to_string()));
        }
        Value::String(v) => {
            out.push((s("as_unit_variant"), format!("{{{}:null}}", json!(v))));
        }
        _ => {}
    }
    out.into_iter()
        .map(|(label, text)| (label, with_text(message, path, &text)))
        .collect()
}

#[test]
fn wire_corpus_each_field_replaced_removed_or_reshaped_reads_as_recorded() {
    let mut table = Table::default();
    for message in bases() {
        let t = message["t"].as_str().unwrap();
        table.json(format!("{t} base"), &message.to_string());
        let mut extra = message.clone();
        extra["extra"] = json!({"a": [1, null]});
        table.json(format!("{t} extra_field"), &extra.to_string());
        let mut all = Vec::new();
        paths(&message, "", &mut all);
        for path in all {
            let mut cases = vec![(s("removed"), without(&message, &path))];
            for text in REPLACEMENTS {
                cases.push((s(text), with_text(&message, &path, text)));
            }
            cases.extend(shapes(&message, &path));
            table.grouped(&format!("{t}{path}"), cases);
        }
    }
    table.check("decode_fields.txt");
}

/// Which complaint wins when several things are wrong, at the top of a message and inside the nested ones.
fn several_bad(table: &mut Table) {
    let over = json!("é".repeat(2_000)).to_string();
    let kinds: [(&str, Option<&str>); 5] = [
        ("missing", None),
        ("null", Some("null")),
        ("object", Some("{}")),
        ("long_string", Some(&over)),
        ("negative", Some("-1")),
    ];
    let spoil = |message: &Value, path: &str, text: Option<&str>| -> Value {
        let mut changed = message.clone();
        match text {
            Some(text) => {
                *changed.pointer_mut(path).unwrap() = serde_json::from_str(text).unwrap();
            }
            None => {
                let (parent, key) = path.rsplit_once('/').unwrap();
                changed
                    .pointer_mut(parent)
                    .and_then(Value::as_object_mut)
                    .unwrap()
                    .remove(key);
            }
        }
        changed
    };
    let mut nested: Vec<(Value, String)> =
        bases().into_iter().map(|m| (m, String::new())).collect();
    for (t, at) in [
        ("notes", "/notes/0"),
        ("target", "/frame"),
        ("layout", "/blocks/0"),
    ] {
        nested.push((base(t), s(at)));
    }
    for (message, at) in nested {
        let t = message["t"].as_str().unwrap();
        let object = message.pointer(&at).unwrap().as_object().unwrap();
        let keys: Vec<String> = object
            .keys()
            .filter(|k| *k != "t")
            .map(|k| format!("{at}/{k}"))
            .collect();
        if keys.len() < 2 {
            continue;
        }
        for (label, text) in kinds {
            let mut all = message.clone();
            for key in &keys {
                all = spoil(&all, key, text);
            }
            table.json(format!("{t}{at} all_{label}"), &all.to_string());
        }
        // Each pair, one wrong each of two different ways, both ways round.
        let mut cases = Vec::new();
        for (i, a) in keys.iter().enumerate() {
            for (j, b) in keys.iter().enumerate() {
                if i == j {
                    continue;
                }
                for (first, second) in [(0, 3), (2, 4)] {
                    let both = spoil(&spoil(&message, a, kinds[first].1), b, kinds[second].1);
                    let (a, b) = (a.rsplit('/').next().unwrap(), b.rsplit('/').next().unwrap());
                    cases.push((
                        format!("{a}={},{b}={}", kinds[first].0, kinds[second].0),
                        both.to_string(),
                    ));
                }
            }
        }
        table.grouped(&format!("{t}{at} pairs"), cases);
    }
}

fn duplicate_keys(table: &mut Table) {
    for message in bases() {
        let t = message["t"].as_str().unwrap();
        let object = message.as_object().unwrap();
        let text = message.to_string();
        for bad in ["null", "{}", r#""x""#] {
            let (mut last, mut first) = (Vec::new(), Vec::new());
            for key in object.keys() {
                let pair = format!("{}:{bad}", json!(key));
                last.push((key.clone(), format!("{},{pair}}}", &text[..text.len() - 1])));
                first.push((key.clone(), format!("{{{pair},{}", &text[1..])));
            }
            table.grouped(&format!("{t} dup_bad_last={bad}"), last);
            table.grouped(&format!("{t} dup_bad_first={bad}"), first);
        }
    }
    for (name, body) in [
        (
            "two_types",
            r#"{"t":"ping","id":1,"at":2,"t":"pad","on":true}"#,
        ),
        (
            "entry",
            r#"{"t":"notes","notes":[{"id":"A1","seq":1,"id":"bad id!"},{"id":"bad id!","seq":1,"id":"A2"}]}"#,
        ),
        ("rect", r#"{"t":"frame","x":1,"y":2,"w":0,"h":4,"w":3}"#),
        (
            "heads",
            r#"{"t":"file","xfer":1,"id":"A1","seq":2,"size":3,"sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","chunks":4,"heads":{"a":5,"a":"b"}}"#,
        ),
        (
            "sizes",
            r#"{"t":"tool","tool":"pen","pen":"fountain","sizes":{"fountain":"large","fountain":"huge"},"inks":{},"n":1}"#,
        ),
    ] {
        table.json(format!("dup.{name}"), body);
    }
}

fn character_limits(table: &mut Table) {
    let fields = [
        ("hello", "/device", 256),
        ("hello", "/token", 128),
        ("welcome", "/mac", 256),
        ("welcome", "/mac_id", 64),
        ("code", "/code", 16),
        ("paired", "/token", 128),
        ("bye", "/reason", 1024),
        ("notes", "/notes/0/title", 1024),
        ("notes", "/notes/0/id", 64),
        ("notes", "/trash/0", 64),
        ("want", "/ids/0", 64),
        ("want", "/base/A1/author", 64),
        ("file", "/heads/author", 64),
        ("file_error", "/reason", 1024),
        ("pointerstate", "/message", 1024),
        ("stroke_ack", "/why", 16),
        ("stroke_ack", "/id", 64),
    ];
    for (t, path, max) in fields {
        let mut cases = Vec::new();
        for unit in ["a", "é", "😀"] {
            for n in [max, max + 1] {
                let text = json!(unit.repeat(n)).to_string();
                cases.push((format!("{unit}x{n}"), with_text(&base(t), path, &text)));
            }
        }
        table.grouped(&format!("chars {t}{path}"), cases);
    }
    // An ink's limit counts its prefix.
    let mut cases = Vec::new();
    for unit in ["a", "é", "😀"] {
        for n in [80, 81] {
            let text = json!(format!("named:{}", unit.repeat(n - 6))).to_string();
            cases.push((
                format!("{unit}x{n}"),
                with_text(&base("tool"), "/inks/fountain", &text),
            ));
        }
    }
    table.grouped("chars tool/inks/fountain", cases);
    // The author of a heads map is a key.
    for (t, at) in [("file", "/heads"), ("want", "/base/A1")] {
        let mut cases = Vec::new();
        for unit in ["a", "é", "😀"] {
            for n in [64, 65] {
                let mut m = base(t);
                *m.pointer_mut(at).unwrap() = json!({ unit.repeat(n): "op" });
                cases.push((format!("{unit}x{n}"), m.to_string()));
            }
        }
        table.grouped(&format!("chars {t}{at} key"), cases);
    }
}

fn numeric_edges(table: &mut Table) {
    let cases: &[(&str, &str, &[&str])] = &[
        (
            "layout",
            "/scale",
            &[
                "0.25",
                "0.2499999999",
                "4",
                "4.000001",
                "1.0004999",
                "1.0005",
                "1.23456",
            ],
        ),
        (
            "layout",
            "/blocks/0/x",
            &[
                "10000000",
                "10000000.000000002",
                "-10000000",
                "-10000001",
                "0.05",
            ],
        ),
        (
            "layout",
            "/blocks/0/w",
            &["10000000", "10000000.000000002", "1e-9", "0", "-0.0"],
        ),
        (
            "layout",
            "/blocks/0/l/0",
            &["2097152", "2097153", "2097142", "2097143"],
        ),
        // The first line's top: tenths of a unit, bounded by the step check and then by the top bound.
        (
            "layout",
            "/blocks/0/l/1",
            &[
                "100000000",
                "100000001",
                "-100000000",
                "-100000001",
                "200000000",
                "200000001",
                "-200000000",
                "-200000001",
            ],
        ),
        (
            "layout",
            "/blocks/0/l/3",
            &["99997400", "99997401", "200000000", "200000001"],
        ),
        (
            "layout",
            "/cards/0/1",
            &["10000000", "10000001", "-10000001"],
        ),
        (
            "frame",
            "/x",
            &[
                "10000000",
                "10000000.000000002",
                "-10000000",
                "-10000001",
                "0.04",
                "-0.04",
            ],
        ),
        (
            "frame",
            "/w",
            &["1e-9", "0.04", "0.05", "10000000", "10000001", "-0.0"],
        ),
        ("target", "/frame/h", &["1e-9", "10000001"]),
        ("target", "/page/h", &["1234.56", "-5", "1e308"]),
        (
            "pointer",
            "/ax",
            &["0", "1", "1.0000000001", "-0.0", "-1e-9"],
        ),
        ("pointerstate", "/aspect", &["5e-324", "0", "-1"]),
        ("padmode", "/aspect", &["5e-324", "1e308", "1.77777"]),
        (
            "pointer",
            "/dx",
            &["2048", "2048.0000000000005", "-2048", "-2048.0000000000005"],
        ),
        ("udp", "/port", &["1", "65535", "65535.0", "65536"]),
        ("pointermode", "/v", &["100", "101", "100.0"]),
    ];
    for (t, path, values) in cases {
        let cases = values
            .iter()
            .map(|v| (s(v), with_text(&base(t), path, v)))
            .collect();
        table.grouped(&format!("edge {t}{path}"), cases);
    }
    // Whole floats at the edges of what is taken as an integer.
    let cases = [
        "9.19e18",
        "9199999999999999999.0",
        "9.2e18",
        "9223372036854774784.0",
        "9007199254740993.0",
        "9007199254740993",
        "-1.0",
        "1e-1",
        "1.0000000000000002",
    ]
    .iter()
    .map(|v| (s(v), with_text(&base("ping"), "/at", v)))
    .collect();
    table.grouped("edge ping/at whole_floats", cases);
}

/// Arrays in the order the wire writes an object's fields, and strings dressed as unit variants: what a derived reader
/// would take and this one does not.
fn shape_swaps(table: &mut Table) {
    for (name, body) in [
        (
            "frame_as_array",
            r#"{"t":"target","note":"N1","sheet":"S1","writable":true,"rev":1,"frame":[1,2,3,4],"view":[1,2,3,4]}"#,
        ),
        (
            "page_as_array",
            r#"{"t":"target","note":"N1","sheet":"S1","writable":true,"rev":1,"page":[4800,3000]}"#,
        ),
        (
            "entry_as_array",
            r#"{"t":"notes","notes":[["A1",1,"t"],{"id":"A2","seq":1}]}"#,
        ),
        (
            "block_as_array",
            r#"{"t":"layout","note":"N1","sheet":"S1","blocks":[["B1","0123456789abcdef",100,1400,[0,0]]]}"#,
        ),
        (
            "card_as_object",
            r#"{"t":"layout","note":"N1","sheet":"S1","blocks":[],"cards":[{"id":"C1","x":1,"y":2,"w":3,"h":4}]}"#,
        ),
        (
            "card_of_six",
            r#"{"t":"layout","note":"N1","sheet":"S1","blocks":[],"cards":[["C1",1,2,3,4,5]]}"#,
        ),
        (
            "tool_variant_object",
            r#"{"t":"tool","tool":{"pen":null},"pen":"fountain","sizes":{},"inks":{},"n":1}"#,
        ),
        (
            "pen_variant_object",
            r#"{"t":"tool","tool":"pen","pen":{"fountain":null},"sizes":{},"inks":{},"n":1}"#,
        ),
        (
            "size_variant_object",
            r#"{"t":"tool","tool":"pen","pen":"fountain","sizes":{"fountain":{"large":null}},"inks":{},"n":1}"#,
        ),
        (
            "path_variant_object",
            r#"{"t":"path","kind":{"erase":null},"id":"P1","note":"N1","sheet":"S1","pts":[],"phase":"move"}"#,
        ),
        ("type_as_variant_object", r#"{"t":{"pair":null}}"#),
        ("whole_message_as_array", r#"["ping",1,2]"#),
        ("message_keyed_by_type", r#"{"ping":{"id":1,"at":2}}"#),
    ] {
        table.json(format!("shape.{name}"), body);
    }
}

/// Lists and maps at and past their limits.
fn counts(table: &mut Table) {
    let list = |n: usize, item: &str| vec![item; n].join(",");
    for n in [5_000, 5_001] {
        table.json(
            format!("count.notes_{n}"),
            &format!(r#"{{"t":"notes","notes":[{}]}}"#, list(n, "1")),
        );
        table.json(
            format!("count.trash_{n}"),
            &format!(
                r#"{{"t":"notes","notes":[],"trash":[{}]}}"#,
                list(n, r#""T1""#)
            ),
        );
        table.json(
            format!("count.want_{n}"),
            &format!(r#"{{"t":"want","ids":[{}]}}"#, list(n, r#""A1""#)),
        );
    }
    for n in [64, 65] {
        let heads: Vec<String> = (0..n).map(|i| format!(r#""a{i:02}":"op""#)).collect();
        let heads = heads.join(",");
        table.json(
            format!("count.file_heads_{n}"),
            &format!(
                r#"{{"t":"file","xfer":1,"id":"A1","seq":2,"size":3,"sha256":"{HEX64}","chunks":4,"heads":{{{heads}}}}}"#
            ),
        );
        table.json(
            format!("count.want_heads_{n}"),
            &format!(r#"{{"t":"want","ids":[],"base":{{"A1":{{{heads}}}}}}}"#),
        );
    }
    // A base is read in key order and only its first 5,000 entries count, bad ones included.
    let junk = |n: usize| {
        let entries: Vec<String> = (0..n).map(|i| format!(r#""k{i:04}":0"#)).collect();
        entries.join(",")
    };
    let good = r#"{"a":"b"}"#;
    for (name, before, key) in [
        ("5000th_sorts_last", 4_999, "zz"),
        ("5001st_sorts_last", 5_000, "zz"),
        ("first_sorts_first", 5_000, "A0"),
    ] {
        table.json(
            format!("count.base_{name}"),
            &format!(
                r#"{{"t":"want","ids":[],"base":{{{},"{key}":{good}}}}}"#,
                junk(before)
            ),
        );
    }
    table.json(
        "count.heads_empty",
        r#"{"t":"want","ids":[],"base":{"A1":{}}}"#,
    );
    for n in [4_096, 4_097, 4_098] {
        table.json(
            format!("count.path_{n}"),
            &with_text(&base("path"), "/pts", &format!("[{}]", list(n, "1"))),
        );
    }
    for n in [24, 25] {
        let block = base("layout")["blocks"][0].to_string();
        table.json(
            format!("count.layout_blocks_{n}"),
            &with_text(
                &base("layout"),
                "/blocks",
                &format!("[{}]", list(n, &block)),
            ),
        );
    }
    for n in [1_500, 1_501] {
        let lines = format!("[0,0{}]", ",1,1".repeat(n - 1));
        table.json(
            format!("count.layout_lines_{n}"),
            &with_text(&base("layout"), "/blocks/0/l", &lines),
        );
    }
    for n in [200, 201] {
        table.json(
            format!("count.layout_cards_{n}"),
            &with_text(
                &base("layout"),
                "/cards",
                &format!("[{}]", list(n, r#"["C1",1,2,3,4]"#)),
            ),
        );
    }
}

fn envelope(table: &mut Table) {
    let ping = r#"{"t":"ping","id":1,"at":2}"#;
    let mut other_kind = control(ping);
    other_kind[0] = 0x4B;
    for (name, bytes) in [
        ("nothing", vec![]),
        ("kind_only", vec![KIND_CONTROL]),
        ("other_kind", other_kind),
        ("not_utf8", vec![KIND_CONTROL, b'{', 0xC3, 0x28, b'}']),
        (
            "bom",
            [&[KIND_CONTROL, 0xEF, 0xBB, 0xBF][..], ping.as_bytes()].concat(),
        ),
        ("space_around", control(&format!(" \n{ping} \t"))),
        ("trailing", control(&format!("{ping}x"))),
        ("two_values", control(&format!("{ping}{ping}"))),
    ] {
        table.add(format!("envelope.{name}"), read(bytes));
    }
    let padded = |len: usize| {
        let mut body = s(ping);
        body.push_str(&" ".repeat(len - 1 - ping.len()));
        body
    };
    table.json("envelope.65536_bytes", &padded(65_536));
    table.json("envelope.65537_bytes", &padded(65_537));
    // Too large and not a control message: which complaint wins.
    table.add("envelope.large_other_kind", read(vec![0x4B; 65_537]));
    for (name, body) in [
        ("number", "5"),
        ("array", "[]"),
        ("null", "null"),
        ("no_t", r#"{"x":1}"#),
        ("t_number", r#"{"t":1}"#),
        ("t_null", r#"{"t":null}"#),
        ("t_empty", r#"{"t":""}"#),
        ("t_unknown", r#"{"t":"future","x":[1]}"#),
        ("t_case", r#"{"t":"Ping","id":1,"at":2}"#),
        (
            "t_long",
            r#"{"t":"é é é é é é é é é é é é é é é é é é é é"}"#,
        ),
        ("lone_surrogate", r#"{"t":"bye","reason":"\ud800"}"#),
        ("escaped_pair", r#"{"t":"bye","reason":"😀"}"#),
        ("escaped_key", r#"{"t":"pad","on":true}"#),
    ] {
        table.json(format!("envelope.{name}"), body);
    }
    for deep in [7, 8, 100, 200] {
        let x = format!("{}1{}", "[".repeat(deep), "]".repeat(deep));
        table.json(
            format!("envelope.arrays_{deep}"),
            &format!(r#"{{"t":"pad","on":true,"x":{x}}}"#),
        );
        // A message that is also wrong: depth is checked first.
        table.json(
            format!("envelope.arrays_{deep}_and_bad_field"),
            &format!(r#"{{"t":"pad","on":null,"x":{x}}}"#),
        );
    }
    // The root, `t`, `on`, `x` and its elements are values: 20,000 is allowed.
    for elements in [19_996, 19_997] {
        let x = vec!["1"; elements].join(",");
        table.json(
            format!("envelope.elements_{elements}"),
            &format!(r#"{{"t":"pad","on":true,"x":[{x}]}}"#),
        );
    }
}

#[test]
fn wire_corpus_hostile_and_edge_input_reads_as_recorded() {
    let mut table = Table::default();
    envelope(&mut table);
    shape_swaps(&mut table);
    numeric_edges(&mut table);
    character_limits(&mut table);
    counts(&mut table);
    duplicate_keys(&mut table);
    several_bad(&mut table);
    table.check("decode_edges.txt");
}
