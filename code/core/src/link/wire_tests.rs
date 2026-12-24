//! The link codec against the shared vectors (`code/shared/link-v0/`): `vectors.json` and `vectors-v1.json` (good messages,
//! byte for byte as the phone's writer made them) and `vectors-bad.json` (one case per row of the bad-input rules). Then
//! what the field-by-field tables of `wire_corpus_tests.rs` do not say: the codec's published limits and wire names, the
//! few rules no table row reaches, and what the Mac's text layout costs in bytes.
use crate::link::wire::*;
use crate::test_support::unhex;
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
        let framed = unhex(v["framed_hex"].as_str().unwrap());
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
        "frame",
        "udp",
        "bluetooth",
        "paper",
        "pointermode",
        "pointerstate",
        "pointer",
        "stroke_ack",
        "strokes_gone",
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
        return unhex(h);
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

const TOOL_JSON: &str =
    r#"{"t":"tool","tool":"TOOL","pen":"PEN","sizes":{},"inks":{},"lassoBox":false,"n":1}"#;
const PATH_JSON: &str =
    r#"{"t":"path","kind":"KIND","id":"a","note":"n","sheet":"s","pts":[1,2],"phase":"PHASE"}"#;

fn tool_json(tool: &str, pen: &str) -> String {
    TOOL_JSON.replace("TOOL", tool).replace("PEN", pen)
}

fn path_json(kind: &str, phase: &str) -> String {
    PATH_JSON.replace("KIND", kind).replace("PHASE", phase)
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
            (PadPathPhase::Begin, "begin"),
            (PadPathPhase::Move, "move"),
            (PadPathPhase::End, "end"),
            (PadPathPhase::Cancel, "cancel"),
        ],
        |t| t.name(),
        PadPathPhase::from_name,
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
        for phase in ["begin", "move", "end", "cancel"] {
            let json = path_json(kind, phase).replace(r#""pts":[1,2]"#, r#""pts":[1.0,2.0]"#);
            let message = decoded(&json).message.unwrap();
            assert_eq!(body(&encode_link_message(message).unwrap()), json);
        }
    }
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
fn skipped_entries_are_counted_across_both_lists() {
    let d = decoded(
        r#"{"t":"notes","notes":[{"id":"A1","seq":42},5,{"id":"bad id!","seq":1}],"trash":["B2",7]}"#,
    );
    assert_eq!(d.skipped, 3);
    let Some(LinkMessage::Notes { notes, trash }) = d.message else {
        panic!()
    };
    assert_eq!(notes.len(), 1);
    assert_eq!(trash, Some(vec!["B2".to_string()]));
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
        (l.version, l.pointer_bound, l.reference_width),
        (3, 2048.0, 4800.0)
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

// ---- the Mac's text layout (native pad v1 N.3) ----

fn block(id: &str, starts: &[u32], tops: &[f64]) -> LayoutBlock {
    LayoutBlock {
        id: id.into(),
        stamp: layout_text_stamp(id.into()),
        x: 100.0,
        w: 1400.0,
        starts: starts.to_vec(),
        tops: tops.to_vec(),
        text: None,
        free: false,
    }
}

fn layout(blocks: Vec<LayoutBlock>, cards: Vec<LayoutCard>) -> LinkMessage {
    LinkMessage::Layout {
        shifts: vec![],
        note: "01JCN0TE000000000000000009".into(),
        sheet: "01JCN0TE000000000000000003".into(),
        scale: 1.0,
        blocks,
        cards,
        title: None,
    }
}

#[test]
fn a_layout_with_a_title_brings_every_blocks_words() {
    let said = |text: Option<&str>, free| LayoutBlock {
        text: text.map(Into::into),
        free,
        ..block("01JCN0TE000000000000000011", &[0], &[260.0])
    };
    let titled = |blocks| {
        let mut m = layout(blocks, vec![]);
        if let LinkMessage::Layout { title, .. } = &mut m {
            *title = Some("Shopping \"list\"".into());
        }
        m
    };
    let whole = titled(vec![
        said(Some("eggs\n\u{1f95a}"), false),
        said(Some(""), true),
    ]);
    let back = decode_link_message(encode_link_message(whole.clone()).unwrap()).unwrap();
    assert_eq!(back.message, Some(whole));
    // A page with no typed text is a message of its own: what the phone still shows there is gone.
    let empty = titled(vec![]);
    let back = decode_link_message(encode_link_message(empty.clone()).unwrap()).unwrap();
    assert_eq!(back.message, Some(empty));
    // A block without its words would be shown as one that has none.
    assert!(encode_link_message(titled(vec![said(Some("a"), false), said(None, true)])).is_err());
    let one = r#"{"t":"layout","note":"N","sheet":"S","title":"T","blocks":[{"id":"B","stamp":"0123456789abcdef","x":1,"w":2,"l":[0,0]}]}"#;
    let mut bytes = vec![KIND_CONTROL];
    bytes.extend(one.bytes());
    assert_eq!(decode_link_message(bytes).unwrap().message, None);
    // Words that do not fit one message are refused whole; the Mac then sends the places alone.
    let long = "a".repeat(wire_limits().max_message as usize);
    assert!(encode_link_message(titled(vec![said(Some(&long), false)])).is_err());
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

#[test]
fn a_selection_reads_back_and_one_without_its_list_is_ignored() {
    for ids in [vec![], vec!["A1".to_string(), "A2".to_string()]] {
        let sent = LinkMessage::Selection {
            note: "A0".to_string(),
            ids,
        };
        let bytes = encode_link_message(sent.clone()).unwrap();
        assert_eq!(decode_link_message(bytes).unwrap().message, Some(sent));
    }
}

// ---- deletes ----

const ID: &str = "01ARZ3NDEKTSV4RRFFQ69G5FAV";

fn gone(entries: &str) -> (Vec<crate::GoneNote>, u32) {
    let got = decoded(&format!(r#"{{"t":"gone","notes":[{entries}]}}"#));
    let Some(LinkMessage::Gone { notes }) = got.message else {
        panic!("{got:?}");
    };
    (notes, got.skipped)
}

#[test]
fn a_delete_reads_back_as_written() {
    let note = crate::GoneNote {
        id: ID.into(),
        heads: vec![crate::GoneHead {
            author_id: ID.into(),
            newest_id: ID.into(),
            count: 3,
        }],
    };
    let bytes = encode_link_message(LinkMessage::Gone {
        notes: vec![note.clone()],
    })
    .unwrap();
    assert_eq!(
        body(&bytes),
        format!(r#"{{"t":"gone","notes":[{{"id":"{ID}","heads":{{"{ID}":["{ID}",3]}}}}]}}"#)
    );
    assert_eq!(
        decode_link_message(bytes).unwrap().message,
        Some(LinkMessage::Gone { notes: vec![note] })
    );
}

#[test]
fn a_delete_that_does_not_read_whole_is_left_out() {
    let good = format!(r#"{{"id":"{ID}","heads":{{"a":["b",1]}}}}"#);
    let bad = [
        "1".to_string(),
        r#"{"heads":{"a":["b",1]}}"#.into(),
        r#"{"id":"../x","heads":{"a":["b",1]}}"#.into(),
        format!(r#"{{"id":"{ID}"}}"#),
        format!(r#"{{"id":"{ID}","heads":{{}}}}"#),
        format!(r#"{{"id":"{ID}","heads":{{"a":"b"}}}}"#),
        format!(r#"{{"id":"{ID}","heads":{{"a":["b"]}}}}"#),
        format!(r#"{{"id":"{ID}","heads":{{"a":["b",0]}}}}"#),
        format!(r#"{{"id":"{ID}","heads":{{"a":["b",4294967296]}}}}"#),
        format!(r#"{{"id":"{ID}","heads":{{"a":["b",1],"c":["",1]}}}}"#),
    ];
    for entry in &bad {
        let (notes, skipped) = gone(&format!("{entry},{good}"));
        assert_eq!((notes.len(), skipped), (1, 1), "{entry}");
    }
    let authors: Vec<String> = (0..65).map(|i| format!(r#""a{i}":["b",1]"#)).collect();
    let (notes, skipped) = gone(&format!(
        r#"{{"id":"{ID}","heads":{{{}}}}}"#,
        authors.join(",")
    ));
    assert_eq!((notes.len(), skipped), (0, 1));
}

#[test]
fn a_delete_or_answer_with_too_much_in_it_is_refused() {
    let ids = vec![format!(r#""{ID}""#); 5_001].join(",");
    for json in [
        r#"{"t":"gone"}"#.to_string(),
        r#"{"t":"gone","notes":{}}"#.into(),
        r#"{"t":"kept"}"#.into(),
        format!(r#"{{"t":"gone","notes":[{ids}]}}"#),
        format!(r#"{{"t":"kept","ids":[{ids}]}}"#),
    ] {
        assert!(
            decode_link_message(control(&json)).is_err(),
            "{}",
            &json[..20]
        );
    }
    let got = decoded(&format!(r#"{{"t":"kept","ids":["{ID}",1,"a b"]}}"#));
    assert_eq!(got.skipped, 2);
    assert_eq!(
        got.message,
        Some(LinkMessage::Kept {
            ids: vec![ID.into()]
        })
    );
}
