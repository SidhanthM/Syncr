//! The link codec against the shared vectors (`code/shared/link-v0/`): `vectors.json` and `vectors-v1.json` (good messages,
//! byte for byte as the phone's writer made them) and `vectors-bad.json` (one case per row of the bad-input rules).
use crate::link::wire::*;
use crate::{BrushSize, PenLook};
use serde_json::Value;
use std::{collections::HashMap, path::PathBuf};

fn shared(name: &str) -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../shared/link-v0")
        .join(name);
    serde_json::from_slice(
        &std::fs::read(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display())),
    )
    .unwrap()
}

fn from_hex(s: &str) -> Vec<u8> {
    assert!(s.len().is_multiple_of(2), "odd hex");
    (0..s.len() / 2)
        .map(|i| u8::from_str_radix(&s[i * 2..i * 2 + 2], 16).unwrap())
        .collect()
}

fn control(json: &str) -> Vec<u8> {
    let mut v = vec![0x4A];
    v.extend_from_slice(json.as_bytes());
    v
}

fn decoded(json: &str) -> DecodedMessage {
    decode_link_message(control(json)).unwrap_or_else(|e| panic!("{json}: {e}"))
}

fn body(bytes: &[u8]) -> &str {
    std::str::from_utf8(&bytes[1..]).unwrap()
}

fn hello() -> LinkMessage {
    LinkMessage::Hello {
        device: "Galaxy".into(),
        phone_id: "0123456789abcdef0123456789abcdef".into(),
        token: None,
        v: 1,
        delta: false,
        push: false,
        keep: false,
        ptime: false,
        tools: false,
    }
}

// ---- the good vectors ----

fn run_good(file: &str) -> usize {
    let root = shared(file);
    let mut count = 0;
    for v in root["vectors"].as_array().unwrap() {
        let name = v["name"].as_str().unwrap();
        let Some(json) = v.get("json").filter(|j| !j.is_null()) else {
            continue;
        };
        let framed = from_hex(v["framed_hex"].as_str().unwrap());
        let n = u32::from_be_bytes(framed[..4].try_into().unwrap()) as usize;
        assert_eq!(n, framed.len() - 4, "{name}: length prefix");
        let message = &framed[4..];
        let got = decode_link_message(message.to_vec()).unwrap_or_else(|e| panic!("{name}: {e}"));
        assert_eq!((got.ignored.as_deref(), got.skipped), (None, 0), "{name}");
        let parsed = got.message.unwrap_or_else(|| panic!("{name}: ignored"));
        // Byte for byte what the phone's writer made, with and without the length prefix.
        assert_eq!(
            encode_link_message_framed(parsed.clone()).unwrap(),
            framed,
            "{name}: framed bytes"
        );
        assert_eq!(
            encode_link_message(parsed.clone()).unwrap(),
            message,
            "{name}: bytes"
        );
        // The vector's own JSON says the same thing.
        let written: Value =
            serde_json::from_slice(&encode_link_message(parsed.clone()).unwrap()[1..]).unwrap();
        assert_eq!(&written, json, "{name}: json");
        assert_eq!(
            decode_link_message(encode_link_message(parsed.clone()).unwrap())
                .unwrap()
                .message,
            Some(parsed),
            "{name}: round trip"
        );
        count += 1;
    }
    count
}

#[test]
fn v0_vectors_decode_and_reproduce_their_bytes() {
    assert!(run_good("vectors.json") >= 20);
}

#[test]
fn v1_vectors_decode_and_reproduce_their_bytes() {
    assert!(run_good("vectors-v1.json") >= 30);
}

#[test]
fn every_message_type_has_a_vector() {
    let mut seen = std::collections::HashSet::new();
    for file in ["vectors.json", "vectors-v1.json"] {
        for v in shared(file)["vectors"].as_array().unwrap() {
            if let Some(t) = v["json"]["t"].as_str() {
                seen.insert(t.to_string());
            }
        }
    }
    for t in [
        "hello",
        "welcome",
        "pair",
        "code",
        "paired",
        "denied",
        "bye",
        "ping",
        "pong",
        "notes",
        "want",
        "file",
        "file_end",
        "have",
        "file_error",
        "viewing",
        "pad",
        "target",
        "padmode",
        "layout",
        "scroll",
        "frame",
        "udp",
        "bluetooth",
        "pointermode",
        "pointerstate",
        "pointer",
        "stroke_ack",
        "stroke_rev",
        "tool",
        "path",
        "history",
    ] {
        assert!(seen.contains(t), "no vector for {t}");
    }
}

// ---- the bad-input vectors ----

fn bad_body(v: &Value) -> Vec<u8> {
    if let Some(h) = v.get("body_hex").and_then(Value::as_str) {
        return from_hex(h);
    }
    if let Some(r) = v.get("body_repeat") {
        let part = |k: &str| r[k].as_str().unwrap().to_string();
        let mut s = part("prefix");
        for _ in 0..r["count"].as_u64().unwrap() {
            s += &part("unit");
        }
        s += &part("suffix");
        return control(&s);
    }
    control(v["body"].as_str().unwrap())
}

fn has_key(v: &Value, key: &str) -> bool {
    match v {
        Value::Object(m) => m.contains_key(key) || m.values().any(|c| has_key(c, key)),
        Value::Array(a) => a.iter().any(|c| has_key(c, key)),
        _ => false,
    }
}

#[test]
fn bad_input_vectors_have_the_stated_outcome() {
    let root = shared("vectors-bad.json");
    let list = root["vectors"].as_array().unwrap();
    assert!(list.len() >= 60, "one case per rule");
    for v in list {
        let name = v["name"].as_str().unwrap();
        let outcome = v["outcome"].as_str().unwrap();
        let bytes = bad_body(v);
        let result = decode_link_message(bytes);
        if outcome == "error" {
            assert!(result.is_err(), "{name}: accepted");
            continue;
        }
        let got = result.unwrap_or_else(|e| panic!("{name}: refused: {e}"));
        if outcome == "ignored" {
            assert!(
                got.message.is_none() && got.ignored.is_some(),
                "{name}: not ignored"
            );
            continue;
        }
        let message = got
            .message
            .clone()
            .unwrap_or_else(|| panic!("{name}: ignored"));
        let written = encode_link_message(message).unwrap();
        if let Some(field) = outcome.strip_prefix("absent:") {
            let json: Value = serde_json::from_slice(&written[1..]).unwrap();
            assert!(
                !has_key(&json, field),
                "{name}: {field} was kept: {}",
                body(&written)
            );
        } else if let Some(n) = outcome.strip_prefix("skipped:") {
            assert_eq!(got.skipped, n.parse::<u32>().unwrap(), "{name}: skipped");
        } else if let Some(text) = outcome.strip_prefix("json:") {
            assert_eq!(body(&written), text, "{name}: written");
        } else {
            panic!("{name}: unknown outcome {outcome}");
        }
    }
}

// ---- the rules, one by one ----

#[test]
fn unknown_type_is_ignored_with_its_name() {
    let d = decoded(r#"{"t":"future","x":[1,2,{"y":null}]}"#);
    assert_eq!((d.message, d.ignored.as_deref()), (None, Some("future")));
    assert_eq!(decoded(r#"{"t":""}"#).ignored.as_deref(), Some(""));
}

#[test]
fn a_tool_path_or_history_that_does_not_read_is_ignored_not_fatal() {
    for json in [
        r#"{"t":"tool","tool":"paintbrush","pen":"fountain","sizes":{},"inks":{},"n":1}"#,
        r#"{"t":"path","kind":"erase","id":"a","note":"n","sheet":"s","space":"canvas","pts":[1],"phase":"move"}"#,
        r#"{"t":"history","redo":"yes"}"#,
    ] {
        assert!(decoded(json).message.is_none(), "{json}");
    }
}

#[test]
fn tool_keeps_known_entries_and_drops_unknown_ones() {
    let d = decoded(
        r#"{"t":"tool","tool":"pen","pen":"ballpoint","sizes":{"fountain":"large","quill":"small","fineliner":"huge"},"inks":{"fountain":"named:BOGUS","fineliner":"named:RED","ballpoint":"red"},"n":2}"#,
    );
    let Some(LinkMessage::Tool { tool }) = d.message else {
        panic!("not a tool")
    };
    assert_eq!(
        tool.sizes,
        HashMap::from([(InkTool::Fountain, BrushSize::Large)])
    );
    assert_eq!(
        tool.inks,
        HashMap::from([
            (InkTool::Fineliner, "named:RED".to_string()),
            (InkTool::Fountain, "named:BOGUS".to_string()),
        ])
    );
    assert_eq!((tool.tool, tool.pen), (PadTool::Pen, PenLook::Ballpoint));
    assert_eq!((tool.n, tool.ack, tool.lasso_box), (2, None, false));
}

const TOOL_JSON: &str =
    r#"{"t":"tool","tool":"TOOL","pen":"PEN","sizes":{},"inks":{},"lassoBox":false,"n":1}"#;
const PATH_JSON: &str = r#"{"t":"path","kind":"KIND","id":"a","note":"n","sheet":"s","space":"SPACE","pts":[1,2],"phase":"PHASE"}"#;

fn tool_json(tool: &str, pen: &str) -> String {
    TOOL_JSON.replace("TOOL", tool).replace("PEN", pen)
}

fn path_json(kind: &str, space: &str, phase: &str) -> String {
    PATH_JSON
        .replace("KIND", kind)
        .replace("SPACE", space)
        .replace("PHASE", phase)
}

/// The wire name of each enum is the one in the contract, and a name reads back as the same case.
#[test]
fn every_wire_name_reads_back_as_its_case() {
    fn check<T: PartialEq + std::fmt::Debug>(
        all: &[(T, &str)],
        name: fn(&T) -> &'static str,
        from: fn(&str) -> Option<T>,
    ) {
        for (case, wire) in all {
            assert_eq!(name(case), *wire);
            assert_eq!(from(wire).as_ref(), Some(case));
        }
        assert_eq!(from(""), None);
        assert_eq!(from("Pen"), None, "names are case-sensitive");
    }
    use PadTool::*;
    check(
        &[
            (Pen, "pen"),
            (Highlighter, "highlighter"),
            (Eraser, "eraser"),
            (Lasso, "lasso"),
            (Typing, "typing"),
        ],
        |t| t.name(),
        PadTool::from_name,
    );
    check(
        &[
            (InkTool::Fountain, "fountain"),
            (InkTool::Ballpoint, "ballpoint"),
            (InkTool::Fineliner, "fineliner"),
            (InkTool::Highlighter, "highlighter"),
        ],
        |t| t.name(),
        InkTool::from_name,
    );
    check(
        &[
            (PenLook::Fountain, "fountain"),
            (PenLook::Ballpoint, "ballpoint"),
            (PenLook::Fineliner, "fineliner"),
        ],
        |t| t.name(),
        PenLook::from_name,
    );
    check(
        &[
            (BrushSize::Small, "small"),
            (BrushSize::Medium, "medium"),
            (BrushSize::Large, "large"),
        ],
        |t| t.name(),
        BrushSize::from_name,
    );
    check(
        &[
            (PadPathKind::Erase, "erase"),
            (PadPathKind::Select, "select"),
            (PadPathKind::Tap, "tap"),
        ],
        |t| t.name(),
        PadPathKind::from_name,
    );
    check(
        &[
            (PadPathSpace::Canvas, "canvas"),
            (PadPathSpace::View, "view"),
        ],
        |t| t.name(),
        PadPathSpace::from_name,
    );
    check(
        &[
            (PadPathPhase::Begin, "begin"),
            (PadPathPhase::Move, "move"),
            (PadPathPhase::End, "end"),
            (PadPathPhase::Cancel, "cancel"),
        ],
        |t| t.name(),
        PadPathPhase::from_name,
    );
}

/// An unknown `tool`, `pen`, `kind`, `space` or `phase` leaves the message unreadable: ignored by name, never an error.
#[test]
fn an_unknown_tool_pen_kind_space_or_phase_is_ignored_by_name() {
    for json in [
        tool_json("brush", "fountain"),
        tool_json("pen", "quill"),
        tool_json("Pen", "fountain"),
    ] {
        let d = decoded(&json);
        assert!(
            d.message.is_none() && d.ignored.as_deref() == Some("tool"),
            "{json}"
        );
    }
    for json in [
        path_json("zoom", "canvas", "begin"),
        path_json("erase", "page", "begin"),
        path_json("erase", "canvas", "later"),
    ] {
        let d = decoded(&json);
        assert!(
            d.message.is_none() && d.ignored.as_deref() == Some("path"),
            "{json}"
        );
    }
    // The same messages with known names read.
    assert!(decoded(&tool_json("typing", "fineliner")).message.is_some());
    assert!(
        decoded(&path_json("tap", "view", "cancel"))
            .message
            .is_some()
    );
}

#[test]
fn every_tool_and_path_name_decodes_and_re_encodes_to_the_same_bytes() {
    for tool in ["pen", "highlighter", "eraser", "lasso", "typing"] {
        for pen in ["fountain", "ballpoint", "fineliner"] {
            let json = tool_json(tool, pen);
            let message = decoded(&json).message.unwrap();
            assert_eq!(body(&encode_link_message(message).unwrap()), json);
        }
    }
    for kind in ["erase", "select", "tap"] {
        for space in ["canvas", "view"] {
            for phase in ["begin", "move", "end", "cancel"] {
                let json =
                    path_json(kind, space, phase).replace(r#""pts":[1,2]"#, r#""pts":[1.0,2.0]"#);
                let message = decoded(&json).message.unwrap();
                assert_eq!(body(&encode_link_message(message).unwrap()), json);
            }
        }
    }
}

#[test]
fn sizes_and_inks_are_written_in_the_fixed_tool_order_whatever_the_map_order() {
    let tool = PadToolMessage {
        tool: PadTool::Lasso,
        pen: PenLook::Ballpoint,
        sizes: HashMap::from([
            (InkTool::Highlighter, BrushSize::Small),
            (InkTool::Ballpoint, BrushSize::Large),
        ]),
        inks: HashMap::from([
            (InkTool::Highlighter, "named:RED".to_string()),
            (InkTool::Fineliner, "oklch:0.5,0.1,20".to_string()),
            (InkTool::Fountain, "named:INK".to_string()),
        ]),
        lasso_box: false,
        n: 9,
        ack: None,
    };
    assert_eq!(
        body(&encode_link_message(LinkMessage::Tool { tool }).unwrap()),
        r#"{"t":"tool","tool":"lasso","pen":"ballpoint","sizes":{"ballpoint":"large","highlighter":"small"},"inks":{"fountain":"named:INK","fineliner":"oklch:0.5,0.1,20","highlighter":"named:RED"},"lassoBox":false,"n":9}"#
    );
}

#[test]
fn capabilities_are_written_only_when_true() {
    let plain = String::from_utf8(encode_link_message(hello()).unwrap()[1..].to_vec()).unwrap();
    assert_eq!(
        plain,
        r#"{"t":"hello","v":1,"device":"Galaxy","phone_id":"0123456789abcdef0123456789abcdef","token":null}"#
    );
    let LinkMessage::Hello {
        device,
        phone_id,
        token,
        v,
        ..
    } = hello()
    else {
        unreachable!()
    };
    let all = LinkMessage::Hello {
        device,
        phone_id,
        token,
        v,
        delta: true,
        push: true,
        keep: true,
        ptime: true,
        tools: true,
    };
    assert!(
        body(&encode_link_message(all).unwrap())
            .ends_with(r#","delta":true,"push":true,"keep":true,"ptime":true,"tools":true}"#)
    );
}

#[test]
fn rects_scroll_and_page_height_round_to_a_tenth_and_zoom_aspect_and_pointer_values_do_not() {
    let rect = WireRect {
        x: 10.04,
        y: 20.06,
        w: 300.0,
        h: 150.25,
    };
    let target = LinkMessage::Target {
        info: Some(TargetInfo {
            note: "n".into(),
            sheet: "s".into(),
            writable: true,
            rev: 1,
            frame: Some(rect),
            view: None,
            page_height: Some(1234.56),
            vp: None,
        }),
    };
    let written = String::from_utf8(encode_link_message(target).unwrap()[1..].to_vec()).unwrap();
    assert!(
        written.contains(r#""frame":{"x":10.0,"y":20.1,"w":300.0,"h":150.3}"#),
        "{written}"
    );
    assert!(
        written.contains(r#""page":{"w":4800,"h":1234.6}"#),
        "{written}"
    );
    let scroll = encode_link_message(LinkMessage::Scroll {
        dx: -12.54,
        dy: 400.0,
        zoom: 1.2345,
    })
    .unwrap();
    assert_eq!(
        body(&scroll),
        r#"{"t":"scroll","dx":-12.5,"dy":400.0,"zoom":1.2345}"#
    );
    let mode = encode_link_message(LinkMessage::PadMode {
        local: true,
        aspect: 1.77777,
        read: true,
    })
    .unwrap();
    assert_eq!(
        body(&mode),
        r#"{"t":"padmode","local":true,"pics":false,"aspect":1.77777,"mode":"read"}"#
    );
    let pointer = encode_link_message(LinkMessage::Pointer {
        seq: 7,
        dx: 0.123456,
        dy: -3.0,
        sx: 0.0,
        sy: 2.5,
        buttons: 1,
        click: 0,
        scroll_end: true,
        ts: Some(99),
    })
    .unwrap();
    assert_eq!(
        body(&pointer),
        r#"{"t":"pointer","v":1,"seq":7,"dx":0.123456,"dy":-3.0,"sx":0.0,"sy":2.5,"buttons":1,"click":0,"se":true,"ts":99}"#
    );
}

#[test]
fn maps_are_written_in_a_fixed_order() {
    let tool = PadToolMessage {
        tool: PadTool::Pen,
        pen: PenLook::Fountain,
        sizes: HashMap::from([
            (InkTool::Highlighter, BrushSize::Large),
            (InkTool::Fountain, BrushSize::Medium),
            (InkTool::Fineliner, BrushSize::Small),
        ]),
        inks: HashMap::new(),
        lasso_box: true,
        n: 3,
        ack: Some(2),
    };
    let written = encode_link_message(LinkMessage::Tool { tool }).unwrap();
    assert_eq!(
        body(&written),
        r#"{"t":"tool","tool":"pen","pen":"fountain","sizes":{"fountain":"medium","fineliner":"small","highlighter":"large"},"inks":{},"lassoBox":true,"n":3,"ack":2}"#
    );
    let offer = FileOffer {
        xfer: 1,
        id: "a".into(),
        seq: 2,
        size: 3,
        sha256: "0".repeat(64),
        chunks: 1,
        delta: true,
        heads: Some(HashMap::from([
            ("zed".into(), "1".into()),
            ("abe".into(), "2".into()),
        ])),
    };
    assert!(
        body(&encode_link_message(LinkMessage::File { offer }).unwrap())
            .ends_with(r#""delta":true,"heads":{"abe":"2","zed":"1"}}"#)
    );
}

#[test]
fn framed_and_unframed_agree() {
    let m = LinkMessage::Ping { id: 1, at: 2 };
    let plain = encode_link_message(m.clone()).unwrap();
    let framed = encode_link_message_framed(m).unwrap();
    assert_eq!(&framed[4..], &plain[..]);
    assert_eq!(
        u32::from_be_bytes(framed[..4].try_into().unwrap()) as usize,
        plain.len()
    );
    assert_eq!(plain[0], 0x4A);
}

#[test]
fn a_message_over_the_limit_or_with_a_non_finite_number_does_not_encode() {
    let big = LinkMessage::Bye {
        reason: "x".repeat(70_000),
    };
    assert!(encode_link_message(big.clone()).is_err() && encode_link_message_framed(big).is_err());
    assert!(
        encode_link_message(LinkMessage::Scroll {
            dx: f64::NAN,
            dy: 0.0,
            zoom: 1.0
        })
        .is_err()
    );
    assert!(
        encode_link_message(LinkMessage::PadMode {
            local: true,
            aspect: f64::INFINITY,
            read: false
        })
        .is_err()
    );
    let at_limit = LinkMessage::Bye {
        reason: "x".repeat(65_536 - 1 - r#"{"t":"bye","reason":""}"#.len()),
    };
    assert_eq!(encode_link_message(at_limit).unwrap().len(), 65_536);
}

#[test]
fn strings_round_trip_with_every_escape() {
    let reason = "Ünïcode “title” \"quoted\" \\ \n tab\t \u{8} \u{c} \u{1f} \u{7f} 😀";
    let bytes = encode_link_message(LinkMessage::Bye {
        reason: reason.into(),
    })
    .unwrap();
    assert_eq!(
        decode_link_message(bytes).unwrap().message,
        Some(LinkMessage::Bye {
            reason: reason.into()
        })
    );
}

#[test]
fn nested_too_deep_or_too_many_values_is_an_error() {
    assert!(decode_link_message(control(r#"{"t":"pad","on":true,"x":[[[[[[[1]]]]]]]}"#)).is_ok());
    assert!(
        decode_link_message(control(r#"{"t":"pad","on":true,"x":[[[[[[[[1]]]]]]]]}"#)).is_err()
    );
    let many = format!(r#"{{"t":"pad","on":true,"x":[{}1]}}"#, "1,".repeat(20_000));
    assert!(decode_link_message(control(&many)).is_err());
    let fine = format!(r#"{{"t":"pad","on":true,"x":[{}1]}}"#, "1,".repeat(10_000));
    assert!(decode_link_message(control(&fine)).is_ok());
}

#[test]
fn not_a_control_message_is_an_error() {
    assert!(decode_link_message(vec![]).is_err());
    assert!(decode_link_message(vec![0x50, 1]).is_err());
    assert!(decode_link_message(vec![0x4A]).is_err());
    assert!(decode_link_message(vec![0x4A, b'{', 0xC3, 0x28, b'}']).is_err());
    assert!(decode_link_message(vec![0x4A; 65_537]).is_err());
}

#[test]
fn lists_and_entries() {
    let d = decoded(
        r#"{"t":"notes","notes":[{"id":"A1","seq":42,"title":"x","digest":"AB","ops":"n"},5,{"id":"bad id!","seq":1}],"trash":["B2",7]}"#,
    );
    assert_eq!(d.skipped, 3);
    let Some(LinkMessage::Notes { notes, trash }) = d.message else {
        panic!()
    };
    assert_eq!(
        notes,
        vec![NoteEntry {
            id: "A1".into(),
            seq: 42,
            title: "x".into(),
            digest: None,
            ops: None
        }]
    );
    assert_eq!(trash, Some(vec!["B2".to_string()]));
    let entries = format!(r#"{{"t":"notes","notes":[{}1]}}"#, "1,".repeat(5_000));
    assert!(
        decode_link_message(control(&entries)).is_err(),
        "5,001 entries"
    );
    let at_limit = format!(r#"{{"t":"notes","notes":[{}1]}}"#, "1,".repeat(4_999));
    assert_eq!(
        decode_link_message(control(&at_limit)).unwrap().skipped,
        5_000
    );
}

#[test]
fn want_base_keeps_good_notes_and_authors() {
    let d = decoded(
        r#"{"t":"want","ids":["A1"],"base":{"A1":{"x":"5"},"bad id":{"x":"y"},"A2":"nope","A3":{"x":5}}}"#,
    );
    let Some(LinkMessage::Want { ids, base }) = d.message else {
        panic!()
    };
    assert_eq!(ids, vec!["A1".to_string()]);
    assert_eq!(
        base,
        Some(HashMap::from([(
            "A1".to_string(),
            HashMap::from([("x".to_string(), "5".to_string())])
        )]))
    );
}

#[test]
fn random_bytes_never_panic_the_reader() {
    let mut x = 0x9E37_79B9_7F4A_7C15u64;
    let mut next = move || {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        x
    };
    for _ in 0..3000 {
        let len = (next() % 200 + 1) as usize;
        let mut bytes: Vec<u8> = (0..len).map(|_| next() as u8).collect();
        bytes[0] = 0x4A;
        let _ = decode_link_message(bytes);
    }
    // Mutations of good messages too: truncated, and a byte flipped.
    let good = encode_link_message(hello()).unwrap();
    for cut in 0..good.len() {
        let _ = decode_link_message(good[..cut].to_vec());
        let mut flipped = good.clone();
        flipped[cut.max(1).min(good.len() - 1)] ^= (next() as u8) | 1;
        let _ = decode_link_message(flipped);
    }
}

#[test]
fn limits_agree_with_what_the_codec_enforces() {
    let l = wire_limits();
    assert_eq!(
        (l.max_message, l.file_chunk_data, l.file_header),
        (65_536, 65_000, 9)
    );
    assert!(l.file_header + l.file_chunk_data <= l.max_message);
    assert_eq!(
        (
            l.max_json_depth,
            l.max_json_nodes,
            l.max_list_entries,
            l.max_authors,
            l.max_path_numbers
        ),
        (8, 20_000, 5_000, 64, 4_096)
    );
    assert_eq!(
        (l.pointer_bound, l.reference_width, l.reference_height),
        (2048.0, 4800.0, 3000.0)
    );
    assert!(l.notes_batch_bytes < l.max_message && l.max_datagram < 1500);
    // The pointer bound is the one the codec enforces.
    assert!(
        decode_link_message(control(
            r#"{"t":"pointer","v":1,"seq":1,"dx":2048,"dy":0,"sx":0,"sy":0,"buttons":0,"click":0}"#
        ))
        .is_ok()
    );
    assert!(decode_link_message(control(r#"{"t":"pointer","v":1,"seq":1,"dx":2048.5,"dy":0,"sx":0,"sy":0,"buttons":0,"click":0}"#)).is_err());
}

// ---- every message has a place in each app's one dispatch (deepen-link-v2 R.3) ----

/// The text of the function that starts at `signature` in `file` (relative to the repository), up to its closing brace at the same indent.
fn function_body(file: &str, signature: &str) -> String {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .join(file);
    let text = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    let start = text
        .find(signature)
        .unwrap_or_else(|| panic!("{file}: no `{signature}`"));
    let end = text[start..]
        .find("\n    }\n")
        .unwrap_or_else(|| panic!("{file}: `{signature}` does not end"))
        + start;
    text[start..end].to_string()
}

/// True when `name` occurs in `text` as a whole word (not as the start of a longer name, as `Pad` is of `PadMode`).
fn has_word(text: &str, name: &str) -> bool {
    text.match_indices(name).any(|(at, _)| {
        let before = text[..at].chars().next_back();
        let after = text[at + name.len()..].chars().next();
        let part = |c: Option<char>| c.is_some_and(|c| c.is_alphanumeric() || c == '_');
        !part(before) && !part(after)
    })
}

/// The variants of `LinkMessage`, read from this file's own source.
fn link_message_variants() -> Vec<String> {
    let source = include_str!("wire.rs");
    let start =
        source.find("pub enum LinkMessage {").expect("the enum") + "pub enum LinkMessage {".len();
    let end = source[start..].find("\n}\n").expect("its end") + start;
    source[start..end]
        .lines()
        .filter(|l| {
            l.starts_with("    ")
                && !l.starts_with("     ")
                && !l.trim_start().starts_with("//")
                && !l.trim_start().starts_with('#')
        })
        .map(|l| l.trim().trim_end_matches(['{', ',']).trim().to_string())
        .filter(|name| name.chars().next().is_some_and(|c| c.is_uppercase()))
        .collect()
}

#[test]
fn every_link_message_has_a_place_in_each_apps_dispatch_and_nothing_catches_the_rest() {
    let variants = link_message_variants();
    assert!(
        variants.len() >= 30,
        "read the variants of LinkMessage: {variants:?}"
    );
    let swift = function_body(
        "code/mac/Sources/SyncrMac/LinkSession.swift",
        "private func handle(_ control: LinkControl",
    );
    let kotlin = function_body(
        "code/android/app/src/main/java/dev/syncr/prototype/link/LinkSession.kt",
        "fun onControl(c: LinkMessage",
    );
    for name in &variants {
        let camel = format!("{}{}", name[..1].to_lowercase(), &name[1..]);
        assert!(
            has_word(&swift, &format!(".{camel}")),
            "the Mac's dispatch (LinkSession.handle) has no case for `{name}`: put it under handled, handed up or not expected"
        );
        assert!(
            has_word(&kotlin, &format!("LinkMessage.{name}")),
            "the phone's dispatch (LinkSession.onControl) has no branch for `{name}`: put it under handled, handed up or not expected"
        );
    }
    // A catch-all would let the next variant in without anyone deciding what it does.
    assert!(
        !has_word(&swift, "default"),
        "the Mac's dispatch must list every message: no `default`"
    );
    assert!(
        !kotlin.contains("else ->"),
        "the phone's dispatch must list every message: no `else`"
    );
}

// ---- the Mac's text layout (native pad v1 N.3) ----

fn block(id: &str, starts: &[u32], tops: &[f64]) -> LayoutBlock {
    LayoutBlock {
        id: id.into(),
        stamp: layout_text_stamp(id.into()),
        x: 100.0,
        w: 1400.0,
        starts: starts.to_vec(),
        tops: tops.to_vec(),
    }
}

fn layout(blocks: Vec<LayoutBlock>, cards: Vec<LayoutCard>) -> LinkMessage {
    LinkMessage::Layout {
        note: "01JCN0TE000000000000000009".into(),
        sheet: "01JCN0TE000000000000000003".into(),
        scale: 1.0,
        blocks,
        cards,
    }
}

#[test]
fn a_layout_reads_back_as_written_with_absolute_starts_and_tops() {
    let m = layout(
        vec![block(
            "D1",
            &[0, 71, 135, 136],
            &[260.0, 333.0, 406.0, 436.5],
        )],
        vec![LayoutCard {
            id: "A1".into(),
            x: 100.0,
            y: 1290.5,
            w: 1400.0,
            h: 189.0,
        }],
    );
    let bytes = encode_link_message(m.clone()).unwrap();
    assert_eq!(decode_link_message(bytes.clone()).unwrap().message, Some(m));
    // Differences, tops in tenths: the first line from zero, each later one from the line before.
    assert!(
        body(&bytes).contains(r#""l":[0,2600,71,730,64,730,1,305]"#),
        "{}",
        body(&bytes)
    );
}

#[test]
fn a_typical_layout_is_a_few_hundred_bytes() {
    // 15 lines of a page and one answer card, as the Mac's note IDs look.
    let starts: Vec<u32> = (0..15).map(|i| i * 68 + (i % 3) * 5).collect();
    let tops: Vec<f64> = (0..15).map(|i| 260.0 + i as f64 * 73.0).collect();
    let id = "01JCN0TE000000000000000011";
    let m = layout(
        vec![block(id, &starts, &tops)],
        vec![LayoutCard {
            id: id.into(),
            x: 100.0,
            y: 1290.5,
            w: 1400.0,
            h: 189.0,
        }],
    );
    let n = encode_link_message(m).unwrap().len();
    assert!(n < 500, "a 15 line sheet with one card is {n} bytes");
}

#[test]
fn the_largest_layout_fits_the_message_limit() {
    let id = "a".repeat(64);
    // 1,500 lines in one block spread over the largest block (every difference as long as the limits let it be), the most blocks the
    // limit allows, and the most cards with the longest IDs and the longest numbers.
    let lines = 1_500usize;
    let starts: Vec<u32> = (0..lines as u32).map(|i| i * 1_398).collect();
    let tops: Vec<f64> = (0..lines)
        .map(|i| -9_000_000.0 + i as f64 * 11_999.9)
        .collect();
    let mut blocks = vec![block(&id, &starts, &tops)];
    blocks.extend((1..MAX_LAYOUT_BLOCKS).map(|_| block(&id, &[], &[])));
    let cards: Vec<LayoutCard> = (0..MAX_LAYOUT_CARDS)
        .map(|_| LayoutCard {
            id: id.clone(),
            x: -9_999_999.9,
            y: -9_999_999.9,
            w: 9_999_999.9,
            h: 9_999_999.9,
        })
        .collect();
    let bytes = encode_link_message_framed(layout(blocks, cards)).unwrap();
    println!("largest layout: {} bytes", bytes.len());
    assert!(bytes.len() < 46_000, "{} bytes", bytes.len());
    // And it reads: the largest message the codec writes is one it takes.
    assert!(
        decode_link_message(bytes[4..].to_vec())
            .unwrap()
            .message
            .is_some()
    );
}

#[test]
fn a_layout_over_its_limits_or_out_of_order_is_not_written() {
    let too_many = (0..MAX_LAYOUT_LINES as u32 + 1).collect::<Vec<_>>();
    let tops = vec![0.0; too_many.len()];
    for bad in [
        layout(vec![block("D1", &too_many, &tops)], vec![]),
        layout(vec![block("D1", &[5, 5], &[0.0, 1.0])], vec![]),
        layout(vec![block("D1", &[0, 5], &[10.0, 9.0])], vec![]),
        layout(vec![block("D1", &[0, 5], &[10.0])], vec![]),
        layout(vec![block("D1", &[0], &[f64::NAN])], vec![]),
        layout(vec![block("bad id", &[0], &[1.0])], vec![]),
        layout(
            (0..=MAX_LAYOUT_BLOCKS)
                .map(|_| block("D1", &[], &[]))
                .collect(),
            vec![],
        ),
        layout(
            vec![],
            vec![LayoutCard {
                id: "A1".into(),
                x: 0.0,
                y: 0.0,
                w: 0.0,
                h: 1.0,
            }],
        ),
    ] {
        assert!(encode_link_message(bad).is_err());
    }
}

/// The first line's top step is the one number the reader bounds by size alone, so it can be any `i64`: `i64::MIN`
/// has no absolute value, and taking one overflowed.
#[test]
fn a_layout_line_step_of_any_size_is_ignored_not_a_panic() {
    for step in [i64::MIN, i64::MIN + 1, -200_000_001, 200_000_001, i64::MAX] {
        let json = format!(
            r#"{{"t":"layout","note":"N1","sheet":"S1","blocks":[{{"id":"B1","stamp":"0123456789abcdef","x":100.0,"w":1400.0,"l":[0,{step}]}}]}}"#
        );
        let d = decoded(&json);
        assert_eq!(
            (d.message, d.ignored.as_deref()),
            (None, Some("layout")),
            "{step}"
        );
    }
}

#[test]
fn a_layout_without_a_scale_is_at_one_hundred_percent() {
    let d = decoded(r#"{"t":"layout","note":"N1","sheet":"S1","blocks":[]}"#);
    let Some(LinkMessage::Layout {
        scale,
        blocks,
        cards,
        ..
    }) = d.message
    else {
        panic!("not a layout")
    };
    assert_eq!((scale, blocks.len(), cards.len()), (1.0, 0, 0));
}

#[test]
fn the_text_stamp_follows_the_words_and_counts_utf16_units() {
    let a = layout_text_stamp("Hello\nworld".into());
    assert_eq!(a.len(), 16);
    assert!(
        a.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    );
    assert_eq!(a, layout_text_stamp("Hello\nworld".into()));
    assert_ne!(a, layout_text_stamp("Hello\nworlD".into()));
    assert_ne!(
        layout_text_stamp(String::new()),
        layout_text_stamp("\0".into())
    );
    // Fixed values both apps rely on (an emoji is two UTF-16 units).
    assert_eq!(layout_text_stamp(String::new()), "af63bd4c8601b7df");
}
