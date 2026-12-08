use super::{
    frames,
    geometry::{Rect, quad},
    glyphs,
    layout::{self, Element},
    reader::{CalloutKind, ReadEvent, Reader, Skeleton},
    *,
};
use crate::{test_support::*, *};

/// The ticket's example.
const TREE: &str = r#"{"frame":"graph",
 "skeleton":{"shape":"tree","nodes":["f(3)","f(2)","f(1)","f(1)","f(0)"],"edges":[[0,1],[0,2],[1,3],[1,4]]},
 "steps":[{"show":["n0"],"caption":"Start at f(3)."},
          {"show":["e0","n1","e1","n2"],"caption":"It asks for f(2) and f(1)."},
          {"show":["e2","n3","e3","n4"],"caption":"f(2) asks again."}],
 "callouts":[{"kind":"brace","of":["n3","n4"],"label":"base cases","step":3}]}"#;

fn request() -> SketchRequest {
    SketchRequest {
        seed: 7,
        anchor_id: id(1),
        column_x: 100.0,
        column_width: 1400.0,
        anchor_y: 600.0,
        obstacles: vec![],
        clusters: vec![],
    }
}
fn run(item: &str, chunk: usize) -> Vec<SketchEvent> {
    run_with(request(), item, chunk)
}
fn run_with(request: SketchRequest, item: &str, chunk: usize) -> Vec<SketchEvent> {
    let sketcher = InkSketcher::new(request).unwrap();
    let mut events: Vec<_> = item
        .as_bytes()
        .chunks(chunk)
        .flat_map(|c| sketcher.feed(c.to_vec()))
        .collect();
    events.extend(sketcher.finish());
    events
}
fn strokes(events: &[SketchEvent]) -> Vec<SketchStroke> {
    events
        .iter()
        .flat_map(|e| match e {
            SketchEvent::Step { strokes, .. }
            | SketchEvent::Callout { strokes, .. }
            | SketchEvent::Done { strokes, .. } => strokes.clone(),
            _ => vec![],
        })
        .collect()
}
fn record(events: &[SketchEvent]) -> CompanionBody {
    match events.last() {
        Some(SketchEvent::Done { record, .. }) => record.clone(),
        other => panic!("not done: {other:?}"),
    }
}
fn refusal(item: &str) -> String {
    match run(item, item.len().max(1)).pop() {
        Some(SketchEvent::Refused { reason }) => reason,
        other => panic!("accepted {item}: {other:?}"),
    }
}
/// Stroke bytes with the fresh IDs left out.
fn drawn(events: &[SketchEvent]) -> Vec<(Vec<u8>, Brush, u32, u32, u32)> {
    strokes(events)
        .into_iter()
        .map(|s| (s.samples, s.brush, s.step, s.part, s.delay_ms))
        .collect()
}

#[test]
fn one_item_gives_the_same_strokes_every_time_however_it_is_cut() {
    let whole = run(TREE, TREE.len());
    assert!(matches!(whole[0], SketchEvent::SkeletonReady { .. }));
    assert_eq!(whole.len(), 6, "skeleton, 3 steps, a callout, done");
    for chunk in [1, 2, 7, 64] {
        assert_eq!(drawn(&run(TREE, chunk)), drawn(&whole), "chunks of {chunk}");
    }
    let mut other = request();
    other.seed = 8;
    let sketcher = InkSketcher::new(other).unwrap();
    assert_ne!(drawn(&sketcher.feed(TREE.into())), drawn(&whole));
}

#[test]
fn the_pen_starts_when_the_skeleton_closes() {
    let sketcher = InkSketcher::new(request()).unwrap();
    let upto = TREE.find("\"steps\"").unwrap();
    let first = sketcher.feed(TREE.as_bytes()[..upto].to_vec());
    assert!(matches!(first[..], [SketchEvent::SkeletonReady { .. }]));
    let after_step = TREE.find("{\"show\":[\"e0\"").unwrap();
    let next = sketcher.feed(TREE.as_bytes()[upto..after_step].to_vec());
    assert!(matches!(&next[..], [SketchEvent::Step { step: 1, .. }]));
}

#[test]
fn every_stroke_is_stored_samples_and_every_part_is_in_a_step() {
    let events = run(TREE, 5);
    let all = strokes(&events);
    for stroke in &all {
        let samples = decode_samples(stroke.samples.clone()).unwrap();
        assert!(samples.x.len() >= 2 && samples.elapsed_ms[0] == 0);
        assert_eq!(encode_samples(samples).unwrap(), stroke.samples);
        crate::ink::brush::validate(&stroke.brush).unwrap();
    }
    let CompanionBody::Sketch { parts, steps, .. } = record(&events) else {
        panic!()
    };
    let named: Vec<&str> = parts.iter().map(|p| p.element.as_str()).collect();
    for element in ["n0", "n4", "e3", "k0"] {
        assert!(named.contains(&element), "{element}");
    }
    // A node and its label are two parts of one element; the brace carries the accent.
    assert_eq!(named.iter().filter(|n| **n == "n0").count(), 2);
    let listed: Vec<u32> = steps.iter().flat_map(|s| s.parts.clone()).collect();
    assert_eq!(listed.len(), parts.len());
    assert_eq!(
        parts.iter().map(|p| p.strokes.len()).sum::<usize>(),
        all.len()
    );
    assert!(all.iter().any(|s| s.brush.custom_ink.is_some()));
    assert!(all[1..].iter().all(|s| s.delay_ms > 0));
    assert_eq!(steps[1].caption, "It asks for f(2) and f(1).");
}

fn laid(item: &str, column: f64, obstacles: &[Rect]) -> layout::Layout {
    let events = Reader::default().feed(item.as_bytes());
    let mut layout = None;
    let mut callouts = 0;
    for event in events {
        match event {
            ReadEvent::SkeletonReady(skeleton) => {
                let request = SketchRequest {
                    column_width: column as f32,
                    obstacles: obstacles.iter().map(|o| sketch_rect(*o)).collect(),
                    clusters: maths(),
                    ..request()
                };
                layout = Some(lay_out(&skeleton, &request).unwrap());
            }
            ReadEvent::Callout(c) => {
                let l: &mut layout::Layout = layout.as_mut().unwrap();
                l.callout(callouts, c.kind, &c.of, &c.label).unwrap();
                callouts += 1;
            }
            ReadEvent::Refused(reason) => panic!("{reason}"),
            _ => {}
        }
    }
    layout.unwrap()
}

#[test]
fn the_prototypes_tree_lays_out_without_any_overlap() {
    let mut layout = laid(TREE.split("\"callouts\"").next().unwrap(), 1400.0, &[]);
    let brace = layout
        .callout(
            0,
            CalloutKind::Brace,
            &["n3".into(), "n4".into()],
            "base cases",
        )
        .unwrap();
    let nodes: Vec<Rect> = named(&layout, 'n').iter().map(|n| n.rect).collect();
    for (i, a) in nodes.iter().enumerate() {
        assert!(a.x0 >= 100.0 && a.x1 <= 1500.0, "{a:?} left the column");
        for b in &nodes[..i] {
            assert_eq!(a.overlap(b), 0.0);
        }
    }
    for (i, edge) in named(&layout, 'e').iter().enumerate() {
        let line = &edge.paths[0].points;
        for (n, node) in nodes.iter().enumerate() {
            let hits = line
                .iter()
                .filter(|p| node.grown(-8.0).contains(**p))
                .count();
            assert_eq!(hits, 0, "e{i} crosses n{n}");
        }
    }
    let label = brace.label.as_ref().unwrap().rect;
    let marks = Rect::around(&brace.paths[0].points);
    assert_eq!(label.overlap(&marks), 0.0);
    for node in &nodes {
        assert_eq!(label.overlap(node) + marks.overlap(node), 0.0);
    }
    for edge in named(&layout, 'e') {
        assert!(edge.paths[0].points.iter().all(|p| !label.contains(*p)));
    }
    // Under the leaves, as the prototype drew it.
    assert!(marks.y0 > nodes[3].y1 && label.y0 > marks.y0);
}

const LONG: &str = "abcdefghij klmnopq";

fn graph_item(shape: &str, nodes: &[&str], edges: &str, callouts: &str) -> String {
    let names: Vec<String> = (0..nodes.len()).map(|i| format!("\"n{i}\"")).collect();
    format!(
        r#"{{"frame":"graph","skeleton":{{"shape":"{shape}","nodes":{},"edges":{edges}}},"steps":[{{"show":[{}],"caption":""}}],"callouts":{callouts}}}"#,
        serde_json::to_string(nodes).unwrap(),
        names.join(",")
    )
}

fn named(l: &layout::Layout, kind: char) -> Vec<&Element> {
    let of_kind = |e: &&Element| e.name.starts_with(kind);
    l.elements.iter().filter(of_kind).collect()
}

#[test]
fn every_shape_at_its_widest_fits_the_column_without_nodes_touching() {
    let nodes = [LONG; 9];
    let star = "[[0,1],[0,2],[0,3],[0,4],[0,5],[0,6],[0,7],[0,8]]";
    let line = "[[0,1],[1,2],[2,3],[3,4],[4,5],[5,6],[6,7],[7,8],[8,0]]";
    let short = ["a", "b", "c", "d", "e", "f", "g", "h", "i"];
    for (shape, edges) in [
        ("tree", star),
        ("chain", line),
        ("ring", line),
        ("layers", star),
        // A cycle where the shape has no use for one still lays out.
        ("tree", line),
        ("layers", line),
    ] {
        for labels in [&nodes[..], &short[..]] {
            let layout = laid(&graph_item(shape, labels, edges, "[]"), 1400.0, &[]);
            let placed = named(&layout, 'n');
            for (i, a) in placed.iter().enumerate() {
                let r = a.rect;
                assert!(r.x0 >= 99.0 && r.x1 <= 1501.0, "{shape}: {r:?}");
                for b in &placed[..i] {
                    assert_eq!(r.overlap(&b.rect), 0.0, "{shape}");
                }
            }
            // Short labels are drawn at nearly full size.
            assert!(labels[0] != "a" || layout.scale > 0.9, "{shape}");
        }
    }
    // A wide Mac column still gives a drawing the phone can show.
    let wide = laid(&graph_item("chain", &[LONG; 4], "[]", "[]"), 4000.0, &[]);
    assert!(wide.elements.iter().all(|e| e.rect.x1 <= 1501.0));
}

#[test]
fn labels_and_curves_move_off_the_users_strokes() {
    let item = graph_item(
        "chain",
        &["a", "b"],
        r#"[{"from":0,"to":1,"curved":false,"label":"next"}]"#,
        "[]",
    );
    let free = laid(&item, 1400.0, &[]);
    let label = named(&free, 'e')[0].label.as_ref().unwrap().rect;
    let moved = laid(&item, 1400.0, &[label]);
    let after = named(&moved, 'e')[0].label.as_ref().unwrap().rect;
    assert_eq!(after.overlap(&label), 0.0);
    // A blot on the straight line between the two bends the arrow round it.
    let c = named(&free, 'e')[0].paths[0].points.clone();
    let middle = quad(&[c[0], c[c.len() / 2], c[c.len() - 1]], 0.5);
    let blot = Rect::centred(middle, 20.0, 20.0);
    let bent = laid(&item, 1400.0, &[blot]);
    assert!(
        named(&bent, 'e')[0].paths[0]
            .points
            .iter()
            .all(|p| !blot.contains(*p))
    );
}

#[test]
fn each_basic_callout_draws() {
    let callouts = r#"[{"kind":"circle","of":["n0"],"label":"here","step":1},
        {"kind":"underline","of":["n1"],"label":"","step":1},
        {"kind":"wash","of":["n2","e0"],"label":"","step":1},
        {"kind":"sweep","of":["n2","n0"],"label":"back","step":1}]"#;
    let item = graph_item("chain", &["a", "b", "c"], "[[0,1],[1,2]]", callouts);
    let events = run(&item, 3);
    let all = strokes(&events);
    assert!(
        all.iter()
            .any(|s| s.brush.family == BrushFamily::Highlighter && s.brush.custom_ink.is_some())
    );
    record(&events);
    let note = graph_item(
        "chain",
        &["a"],
        "[]",
        r#"[{"kind":"note","of":["n0"],"label":"start","step":1}]"#,
    );
    assert!(strokes(&run(&note, 9)).len() > 5);
}

#[test]
fn budgets_are_kept_to_the_last_one_and_refused_past_it() {
    let nodes9 = ["x"; 9];
    let nodes10 = ["x"; 10];
    let edges = |n: usize| {
        let all: Vec<String> = (0..n)
            .map(|i| format!("[{},{}]", i % 8, i % 8 + 1))
            .collect();
        format!("[{}]", all.join(","))
    };
    record(&run(&graph_item("layers", &nodes9, &edges(12), "[]"), 50));
    assert!(refusal(&graph_item("layers", &nodes10, "[]", "[]")).contains("9 nodes"));
    assert!(refusal(&graph_item("layers", &nodes9, &edges(13), "[]")).contains("12 edges"));
    record(&run(&graph_item("chain", &[LONG], "[]", "[]"), 50));
    let long = "abcdefghij klmnopqr";
    assert!(refusal(&graph_item("chain", &[long], "[]", "[]")).contains("18 characters"));
    let edge = format!(r#"[{{"from":0,"to":1,"curved":true,"label":"{long}"}}]"#);
    assert!(refusal(&graph_item("chain", &["a", "b"], &edge, "[]")).contains("18 characters"));
    let steps = |n: usize, caption: &str| {
        let all = vec![format!(r#"{{"show":["n0"],"caption":"{caption}"}}"#); n];
        format!(
            r#"{{"frame":"graph","skeleton":{{"shape":"chain","nodes":["a"],"edges":[]}},"steps":[{}],"callouts":[]}}"#,
            all.join(",")
        )
    };
    record(&run(&steps(5, &"é".repeat(90)), 11));
    assert!(refusal(&steps(6, "")).contains("5 steps"));
    assert!(refusal(&steps(1, &"é".repeat(91))).contains("90 characters"));
    let callouts = |n: usize| {
        let one = r#"{"kind":"circle","of":["n0"],"label":"","step":1}"#;
        graph_item(
            "chain",
            &["a"],
            "[]",
            &format!("[{}]", vec![one; n].join(",")),
        )
    };
    record(&run(&callouts(4), 13));
    assert!(refusal(&callouts(5)).contains("4 callouts"));
}

#[test]
fn what_is_not_the_item_is_refused_whole() {
    let callout = |c: &str| graph_item("chain", &["a", "b"], "[[0,1]]", &format!("[{c}]"));
    for (item, why) in [
        (callout(r#"{"kind":"circle","of":["n2"],"label":"","step":1}"#), "does not exist"),
        (callout(r#"{"kind":"circle","of":["m0"],"label":"","step":1}"#), "does not exist"),
        (callout(r#"{"kind":"circle","of":["n+1"],"label":"","step":1}"#), "does not exist"),
        (callout(r#"{"kind":"circle","of":["n0"],"label":"","step":2}"#), "step that does not"),
        (callout(r#"{"kind":"circle","of":[],"label":"","step":1}"#), "wrong number"),
        (callout(r#"{"kind":"sweep","of":["n0"],"label":"","step":1}"#), "wrong number"),
        (callout(r#"{"kind":"note","of":["n0"],"label":"","step":1}"#), "wrong number"),
        (callout(r#"{"kind":"circle","of":["n0"],"label":"","step":1,"colour":"red"}"#), "shape"),
        (graph_item("chain", &["a", "b"], "[[0,2]]", "[]"), "does not join"),
        (graph_item("chain", &["a"], "[[0,0]]", "[]"), "does not join"),
        (graph_item("star", &["a"], "[]", "[]"), "shape"),
        (graph_item("chain", &["né"], "[]", "[]"), "cannot write"),
        (graph_item("chain", &[], "[]", "[]"), "answer in words"),
        (TREE.replace("\"frame\":\"graph\"", "\"frame\":\"flow\""), "Unknown frame"),
        (TREE.replacen('{', "{\"title\":\"x\",", 1), "in that order"),
        (r#"{"skeleton":{},"frame":"graph"}"#.into(), "in that order"),
        (TREE.replace("\"step\":3}]}", "\"step\":3}],\"extra\":1}"), "in that order"),
        (r#"{"frame":"graph","skeleton":{"shape":"chain","nodes":["a"],"edges":[]},"steps":[]}"#.into(), "shape"),
        (r#"{"frame":"graph","skeleton":{"shape":"chain","nodes":["a"],"edges":[]},"steps":[1],"callouts":[]}"#.into(), "must be an object"),
        (TREE.replace("\"steps\":[", "\"steps\":[,"), "shape"),
        (format!("```json\n{TREE}"), "not a JSON object"),
        (TREE[..TREE.len() - 1].into(), "cut off"),
        (String::new(), "cut off"),
        (format!("{}{TREE}", " ".repeat(9000)), "8 KiB"),
    ] {
        assert!(refusal(&item).contains(why), "{why}: {item} -> {}", refusal(&item));
    }
    // Nothing follows a refusal.
    let sketcher = InkSketcher::new(request()).unwrap();
    assert_eq!(sketcher.feed(b"nope".to_vec()).len(), 1);
    assert!(sketcher.feed(TREE.into()).is_empty() && sketcher.finish().is_empty());
}

#[test]
fn the_other_frames_keep_their_budgets() {
    for (frame, skeleton) in [
        ("grid", r#"{"cols":10,"rows":2}"#),
        (
            "grid",
            r#"{"lanes":["a"],"messages":[{"from":0,"to":1,"label":""}]}"#,
        ),
        (
            "axes",
            r#"{"x":"n","y":"a label that is too long","curves":[]}"#,
        ),
        ("axes", r#"{"x":"n","y":"y","curves":[{"kind":"spiral"}]}"#),
        ("canvas_anchor", r#"{"marks":[1,2,3,4,5,6,7,8,9,10]}"#),
    ] {
        let events = Reader::default().feed(item(frame, skeleton, &["n0"], "[]").as_bytes());
        assert!(matches!(events[0], ReadEvent::Refused(_)), "{skeleton}");
    }
}

#[test]
fn the_prompt_and_schema_are_frozen_and_the_prompts_examples_draw() {
    let hash = |f: FrozenInk| (f.version, hex_of(&crate::library::sync::sha256(&f.bytes)));
    // A change to either file changes its hash: raise its version with it.
    assert_eq!(
        hash(ink_prompt()),
        (
            2,
            "f7a51636708b1e0da10d9b074e2305b3cdc64b76461a72fff57a92689b4b8db3".into()
        )
    );
    assert_eq!(
        hash(ink_schema()),
        (
            2,
            "56bd1ecc379cb6cfafbfe595ecf9bd4c93d76d4ec1818b3a351f80884a7dbfd1".into()
        )
    );
    let schema: serde_json::Value = serde_json::from_slice(&ink_schema().bytes).unwrap();
    assert_eq!(schema["required"].as_array().unwrap().len(), 4);
    let text = String::from_utf8(ink_schema().bytes).unwrap();
    let at = |key: &str| text.find(&format!("\"{key}\":{{")).unwrap();
    assert!(at("frame") < at("skeleton") && at("skeleton") < at("steps"));
    assert!(at("steps") < at("callouts"));
    let prompt = String::from_utf8(ink_prompt().bytes).unwrap();
    let examples: Vec<&str> = prompt
        .lines()
        .filter(|l| l.starts_with("{\"frame\""))
        .collect();
    assert_eq!(examples.len(), 6);
    let marked = SketchRequest {
        clusters: maths(),
        ..request()
    };
    for example in &examples[..5] {
        record(&run_with(marked.clone(), example, 17));
    }
    assert!(refusal(examples[5]).contains("answer in words"));
    strict(&schema);
}
/// OpenAI's strict mode: every object closed, with every property required.
fn strict(schema: &serde_json::Value) {
    if let Some(properties) = schema.get("properties") {
        assert_eq!(schema["additionalProperties"], false, "{schema}");
        let required = schema["required"].as_array().unwrap();
        let properties = properties.as_object().unwrap();
        assert_eq!(required.len(), properties.len(), "{schema}");
        assert!(
            required
                .iter()
                .all(|r| properties.contains_key(r.as_str().unwrap()))
        );
    }
    match schema {
        serde_json::Value::Object(map) => map.values().for_each(strict),
        serde_json::Value::Array(list) => list.iter().for_each(strict),
        _ => {}
    }
}
fn hex_of(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn full_item() -> String {
    let nodes = [
        "request", "router", "cache", "worker", "queue", "store", "index", "log", "reply",
    ];
    let edges: Vec<String> = [
        (0, 1),
        (1, 2),
        (1, 3),
        (2, 8),
        (3, 4),
        (4, 5),
        (5, 6),
        (3, 7),
        (6, 8),
        (7, 8),
        (2, 5),
        (0, 4),
    ]
    .iter()
    .map(|(a, b)| format!(r#"{{"from":{a},"to":{b},"curved":false,"label":"step {a}"}}"#))
    .collect();
    let callouts = r#"[{"kind":"brace","of":["n5","n6","n7"],"label":"slow path","step":1},
        {"kind":"circle","of":["n2"],"label":"hit rate","step":1},
        {"kind":"sweep","of":["n8","n0"],"label":"answer","step":1},
        {"kind":"note","of":["n4"],"label":"bounded","step":1}]"#;
    graph_item(
        "layers",
        &nodes,
        &format!("[{}]", edges.join(",")),
        callouts,
    )
}

/// A full item of each frame, with four callouts.
fn full_items() -> [(&'static str, String); 5] {
    let callouts = |a: &str, b: &str| {
        format!(
            r#"[{{"kind":"brace","of":["{a}","{b}"],"label":"slow path","step":1}},
            {{"kind":"circle","of":["{a}"],"label":"hit rate","step":1}},
            {{"kind":"sweep","of":["{b}","{a}"],"label":"answer","step":1}},
            {{"kind":"note","of":["{b}"],"label":"bounded","step":1}}]"#
        )
    };
    let words = serde_json::to_string(&["request"; 9]).unwrap();
    let table = format!(r#"{{"cols":3,"rows":3,"cells":{words}}}"#);
    let messages: Vec<String> = (0..12)
        .map(|i| {
            format!(
                r#"{{"from":{},"to":{},"label":"step {i}"}}"#,
                i % 9,
                (i * 4) % 9
            )
        })
        .collect();
    let sequence = format!(r#"{{"lanes":{words},"messages":[{}]}}"#, messages.join(","));
    let curves = ["exponential", "parabola", "log", "sine", "bell"]
        .map(|k| format!(r#"{{"kind":"{k}","params":[],"points":[]}}"#));
    let points: Vec<String> = (1..10)
        .map(|i| format!(r#"{{"x":0.{i},"y":0.{i},"label":"point {i}"}}"#))
        .collect();
    let region = r#"{"x0":0,"x1":1,"under":-1,"label":"all of it"}"#;
    let plot = format!(
        r#"{{"x":"size","y":"time","curves":[{}],"points":[{}],"regions":[{}]}}"#,
        curves.join(","),
        points.join(","),
        [region; 4].join(",")
    );
    [
        ("graph", full_item()),
        (
            "table",
            item("grid", &table, &["n0"], &callouts("n4", "n8")),
        ),
        (
            "sequence",
            item("grid", &sequence, &["n0"], &callouts("n1", "e3")),
        ),
        ("axes", item("axes", &plot, &["c0"], &callouts("c0", "n4"))),
        (
            "marks",
            item(
                "canvas_anchor",
                r#"{"marks":[1,2,3,4,5,6,7,8,9]}"#,
                &["m1"],
                &callouts("m8", "m2"),
            ),
        ),
    ]
}
/// The made-up handwriting's clusters.
fn maths() -> Vec<StrokeCluster> {
    clustered(handwriting(&MATHS).into_iter().map(|s| s.0).collect())
}

#[test]
#[cfg_attr(debug_assertions, ignore = "timed: cargo test --release")]
fn placing_a_full_item_takes_under_a_millisecond() {
    let median = |run: &dyn Fn()| {
        let mut times: Vec<_> = (0..101)
            .map(|_| {
                let start = std::time::Instant::now();
                run();
                start.elapsed()
            })
            .collect();
        times.sort();
        times[50]
    };
    for (frame, item) in full_items() {
        let placing = median(&|| {
            std::hint::black_box(laid(&item, 1400.0, &[]));
        });
        let marked = SketchRequest {
            clusters: maths(),
            ..request()
        };
        let whole = median(&|| {
            std::hint::black_box(run_with(marked.clone(), &item, item.len()));
        });
        println!("{frame}: read + layout + placement {placing:?}; with the pen {whole:?}");
        assert!(placing.as_micros() < 1000, "{frame}: {placing:?}");
    }
}

/// The command a host builds when a sketch is done: the anchor, the strokes and the record, as one step.
fn keep(note: &Note, request: &CreateNoteRequest, events: &[SketchEvent]) -> (Command, MarkId) {
    let anchor: MarkId = new_id().into();
    let sketch: MarkId = new_id().into();
    let item = |id: &MarkId, body| MarkMutation::SetCompanionItem {
        mutation: CompanionMutation {
            id: id.clone(),
            base: Base::Absent,
            tombstone: false,
            body,
        },
    };
    let mut record = record(events);
    let CompanionBody::Sketch { anchor_id, .. } = &mut record else {
        panic!()
    };
    *anchor_id = anchor.clone();
    let mut mutations = vec![item(
        &anchor,
        CompanionBody::Anchor {
            target: AnchorTarget::Canvas {
                sheet_id: request.first_sheet_id.clone(),
                x: 100.0,
                y: 500.0,
                width: 1400.0,
                height: 100.0,
            },
        },
    )];
    mutations.extend(
        strokes(events)
            .into_iter()
            .map(|s| MarkMutation::AddStroke {
                mark_id: s.mark_id,
                sheet_id: request.first_sheet_id.clone(),
                samples: s.samples,
                brush: s.brush,
            }),
    );
    mutations.push(item(&sketch, record));
    let command = marks(mutations, vec![request.operation_id.clone()]);
    note.submit_agent(command.clone()).unwrap();
    (command, sketch)
}
fn history(note: &Note, redo: bool) -> CoreResult<Receipt> {
    let s = note.agent_snapshot().unwrap();
    let (body, dependencies) = if redo {
        let target_operation_id = s.redo_target.unwrap();
        (
            CommandBody::Redo {
                target_operation_id,
            },
            s.redo_dependencies,
        )
    } else {
        let target_operation_id = s.undo_target.unwrap();
        (
            CommandBody::Undo {
                target_operation_id,
            },
            s.undo_dependencies,
        )
    };
    note.submit_agent(command(body, dependencies))
}
fn live(note: &Note) -> (usize, usize) {
    let s = note.snapshot().unwrap();
    (
        s.strokes.iter().filter(|s| !s.tombstone).count(),
        s.companion_items.iter().filter(|s| !s.tombstone).count(),
    )
}
fn mine(note: &Note, request: &CreateNoteRequest) -> StrokeView {
    let mark: MarkId = new_id().into();
    let samples = encode_samples(super::pen::stroke(&[[0.0, 0.0], [50.0, 0.0]], 0, false, 1));
    note.submit(marks(
        vec![MarkMutation::AddStroke {
            mark_id: mark.clone(),
            sheet_id: request.first_sheet_id.clone(),
            samples: samples.unwrap(),
            brush: Brush::plain(BrushFamily::Pen, BrushSize::Medium, InkColour::Ink),
        }],
        vec![request.operation_id.clone()],
    ))
    .unwrap();
    note.snapshot()
        .unwrap()
        .strokes
        .into_iter()
        .find(|s| s.id == mark)
        .unwrap()
}
fn moved(stroke: &StrokeView) -> MarkMutation {
    MarkMutation::TransformStroke {
        mark_id: stroke.id.clone(),
        base: base(&stroke.head.operation_id),
        transform: Affine {
            a: 1.0,
            b: 0.0,
            c: 0.0,
            d: 1.0,
            tx: 30.0,
            ty: 0.0,
        },
    }
}

#[test]
fn a_sketch_is_one_step_to_undo_redo_reopen_and_sync() {
    let (root, lib, request, note) = new_note("Sketch", NoteKind::Note);
    let user = mine(&note, &request);
    let events = run(&full_item(), 40);
    let count = strokes(&events).len();
    let (command, sketch) = keep(&note, &request, &events);
    assert!(note.submit_agent(command).unwrap().duplicate);
    assert_eq!(live(&note), (count + 1, 2));
    let agent = note.agent_author_id();
    let theirs = note.snapshot().unwrap().strokes;
    assert!(
        theirs
            .iter()
            .all(|s| s.id == user.id || s.author_id == agent)
    );
    // The user's undo takes back the user's stroke alone, and leaves the sketch.
    note.submit(history_command(&note, false)).unwrap();
    assert_eq!(live(&note), (count, 2));
    note.submit(history_command(&note, true)).unwrap();
    history(&note, false).unwrap();
    assert_eq!(live(&note), (1, 0));
    history(&note, true).unwrap();
    assert_eq!(live(&note), (count + 1, 2));

    // A copy taken before and one taken after both hold it, through the file and the merge.
    let (_other_root, other_lib, ..) = new_note("Other", NoteKind::Note);
    // Outside the library's folder: a copy inside it would be a second file of the same note.
    let outbox = tempfile::tempdir().unwrap();
    let copy = outbox.path().join("copy.snote");
    note.export_copy(path(&copy)).unwrap();
    other_lib.install_copy(path(&copy)).unwrap();
    let there = other_lib.open_note(request.note_id.clone()).unwrap();
    assert_eq!(live(&there), (count + 1, 2));
    let second = run(TREE, 40);
    keep(&note, &request, &second);
    let report = merge_copy(&note, &there);
    assert!(report.rejected.is_empty(), "{:?}", report.rejected);
    assert_eq!(
        shared_snapshot(&there).companion_items,
        shared_snapshot(&note).companion_items
    );
    assert_eq!(live(&there), live(&note));

    let before = note.snapshot().unwrap().companion_items;
    note.close_note().unwrap();
    drop((note, lib));
    let reopened = open_library(path(root.path()))
        .unwrap()
        .open_note(request.note_id)
        .unwrap();
    let after = reopened.snapshot().unwrap().companion_items;
    assert_eq!(after, before);
    assert!(after.iter().any(|v| v.id == sketch));
}

#[test]
fn a_part_moves_together_and_the_sketch_is_removed_as_one() {
    let (_root, _lib, request, note) = new_note("Sketch", NoteKind::Note);
    let (_, sketch) = keep(&note, &request, &run(TREE, 40));
    let snapshot = note.snapshot().unwrap();
    let item = snapshot
        .companion_items
        .iter()
        .find(|v| v.id == sketch)
        .unwrap();
    let CompanionBody::Sketch { parts, .. } = &item.body else {
        panic!()
    };
    let node: Vec<&StrokeView> = parts
        .iter()
        .filter(|p| p.element == "n2")
        .flat_map(|p| &p.strokes)
        .map(|id| snapshot.strokes.iter().find(|s| s.id == *id).unwrap())
        .collect();
    assert!(node.len() > 3, "the outline and its letters");
    let heads: Vec<OperationId> = vec![item.head.operation_id.clone()];
    note.submit_agent(marks(
        node.iter().map(|s| moved(s)).collect(),
        heads.clone(),
    ))
    .unwrap();
    let snapshot = note.agent_snapshot().unwrap();
    assert_eq!(
        snapshot
            .strokes
            .iter()
            .filter(|s| s.transform.tx == 30.0)
            .count(),
        node.len()
    );

    let mut removal: Vec<MarkMutation> = snapshot
        .strokes
        .iter()
        .map(|s| MarkMutation::DeleteStroke {
            mark_id: s.id.clone(),
            base: base(&s.head.operation_id),
        })
        .collect();
    removal.push(MarkMutation::SetCompanionItem {
        mutation: CompanionMutation {
            id: sketch.clone(),
            base: base(&heads[0]),
            tombstone: true,
            body: item.body.clone(),
        },
    });
    let mut deps: Vec<OperationId> = snapshot
        .strokes
        .iter()
        .map(|s| s.head.operation_id.clone())
        .collect();
    deps.extend(heads);
    note.submit_agent(marks(removal, deps)).unwrap();
    assert_eq!(live(&note), (0, 1), "the anchor stays");
    history(&note, false).unwrap();
    assert_eq!(live(&note).1, 2);
    assert!(live(&note).0 > 20);
}

#[test]
fn the_companion_cannot_touch_the_users_strokes_text_or_settings() {
    let (_root, _lib, request, note) = new_note("Sketch", NoteKind::Note);
    let user = mine(&note, &request);
    keep(&note, &request, &run(TREE, 40));
    let before = shared_snapshot(&note);
    let own = before.strokes.iter().find(|s| s.id != user.id).unwrap();
    let deps = vec![
        request.operation_id.clone(),
        user.head.operation_id.clone(),
        own.head.operation_id.clone(),
    ];
    let at = base(&user.head.operation_id);
    let delete = MarkMutation::DeleteStroke {
        mark_id: user.id.clone(),
        base: at.clone(),
    };
    let restyle = |s: &StrokeView| MarkMutation::RestyleStroke {
        mark_id: s.id.clone(),
        base: base(&s.head.operation_id),
        brush: s.brush.clone(),
    };
    let add = |mark_id: MarkId| MarkMutation::AddStroke {
        mark_id,
        sheet_id: request.first_sheet_id.clone(),
        samples: strokes(&run(TREE, 40))[0].samples.clone(),
        brush: user.brush.clone(),
    };
    let text = MarkMutation::AddText {
        mark_id: new_id().into(),
        sheet_id: request.first_sheet_id.clone(),
        role: TextRole::Free,
        origin_x: 0.0,
        origin_y: 0.0,
        width: 400.0,
        text: "x".into(),
        style: TextStyle {
            size: BrushSize::Medium,
            colour: InkColour::Ink,
        },
    };
    // A sketch naming the user's stroke as its own would move it with the rest.
    let anchor = before
        .companion_items
        .iter()
        .find(|v| matches!(v.body, CompanionBody::Anchor { .. }))
        .unwrap();
    let claim = MarkMutation::SetCompanionItem {
        mutation: CompanionMutation {
            id: new_id().into(),
            base: Base::Absent,
            tombstone: false,
            body: CompanionBody::Sketch {
                anchor_id: anchor.id.clone(),
                origin_x: 0.0,
                origin_y: 0.0,
                offset_x: 0.0,
                offset_y: 0.0,
                parts: vec![SketchPart {
                    kind: SketchPartKind::Node,
                    element: "n0".into(),
                    strokes: vec![user.id.clone()],
                }],
                steps: vec![],
            },
        },
    };
    let mut deps = deps;
    deps.push(anchor.head.operation_id.clone());
    for mutations in [
        vec![delete.clone()],
        vec![moved(&user)],
        vec![restyle(&user)],
        vec![restyle(own)],
        vec![MarkMutation::RestoreStroke {
            mark_id: user.id.clone(),
            base: at,
        }],
        vec![add(user.id.clone())],
        vec![add(new_id().into()), delete.clone()],
        vec![moved(own), moved(&user)],
        vec![text.clone()],
        vec![add(new_id().into()), text],
        vec![claim],
    ] {
        let refused = note.submit_agent(marks(mutations.clone(), deps.clone()));
        assert!(refused.is_err(), "{mutations:?}");
    }
    let settings = command(
        CommandBody::SetCompanionSettings {
            settings: CompanionSettings {
                tell: String::new(),
                mode: CompanionMode::Off,
                web: false,
                active_reader: String::new(),
                colour: InkColour::Ink,
            },
            base: base(&request.operation_id),
        },
        deps.clone(),
    );
    assert!(note.submit_agent(settings).is_err());
    assert_eq!(shared_snapshot(&note), before);
    // The user may still do as they like with the companion's strokes.
    note.submit(marks(vec![moved(own)], vec![own.head.operation_id.clone()]))
        .unwrap();
}

#[test]
fn the_fullest_item_the_budgets_allow_is_stored_or_refused_before_it_is() {
    let nodes = [LONG; 9];
    let edges: Vec<String> = (0..12)
        .map(|i| {
            format!(
                r#"{{"from":{},"to":{},"curved":false,"label":"{LONG}"}}"#,
                i % 8,
                i % 8 + 1
            )
        })
        .collect();
    let events = run(
        &graph_item("layers", &nodes, &format!("[{}]", edges.join(",")), "[]"),
        500,
    );
    let (_root, _lib, request, note) = new_note("Sketch", NoteKind::Note);
    keep(&note, &request, &events);
    assert!(strokes(&events).len() > 400);
    // Lettering of the most strokes a character has is refused by the pen, never by the store.
    let heavy = ["##################"; 9];
    let edges = edges.join(",").replace(LONG, "##################");
    assert!(
        refusal(&graph_item("layers", &heavy, &format!("[{edges}]"), "[]"))
            .contains("more strokes")
    );
}

#[test]
fn a_sketch_is_drawn_shifted_by_where_its_anchor_now_sits() {
    let sketch = |n: u32, anchor: u32, strokes: &[u32], tombstone: bool| CompanionItemView {
        id: id(n),
        author_id: id(90),
        head: EntityHead {
            operation_id: id(91),
            confirmed_revision: None,
        },
        tombstone,
        body: CompanionBody::Sketch {
            anchor_id: id(anchor),
            origin_x: 100.0,
            origin_y: 640.0,
            offset_x: 0.0,
            offset_y: 40.0,
            parts: vec![SketchPart {
                kind: SketchPartKind::Node,
                element: "n0".into(),
                strokes: strokes.iter().map(|s| id(*s)).collect(),
            }],
            steps: vec![],
        },
    };
    let items = vec![
        sketch(1, 10, &[20, 21], false),
        sketch(2, 11, &[22], false),
        sketch(3, 10, &[23], true),
    ];
    let place = |anchor: u32, x: f32, y: f32| AnchorPlace {
        anchor_id: id(anchor),
        x,
        y,
    };
    // Where it was laid out: no shift. Text above grew by 120: the strokes come down with it.
    let shifts = sketch_shifts(items.clone(), vec![place(10, 100.0, 600.0)]);
    assert_eq!(
        shifts.len(),
        2,
        "a removed sketch and an unplaced anchor give none"
    );
    assert!(shifts.iter().all(|s| s.dx == 0.0 && s.dy == 0.0));
    let shifts = sketch_shifts(items, vec![place(10, 130.0, 720.0), place(11, 100.0, 0.0)]);
    let of = |n: u32| {
        shifts
            .iter()
            .find(|s| s.mark_id == id(n))
            .map(|s| (s.dx, s.dy))
    };
    assert_eq!(of(20), Some((30.0, 120.0)));
    assert_eq!(of(21), Some((30.0, 120.0)));
    assert_eq!(of(22), Some((0.0, -600.0)));
    assert_eq!(of(23), None);
}

#[test]
fn graphs_are_drawn_byte_for_byte_as_before() {
    let callouts = r#"[{"kind":"circle","of":["n0"],"label":"here","step":1},
        {"kind":"underline","of":["n1"],"label":"","step":1},
        {"kind":"wash","of":["n2","e0"],"label":"","step":1},
        {"kind":"sweep","of":["n2","n0"],"label":"back","step":1}]"#;
    let items = [
        TREE.to_string(),
        full_item(),
        graph_item("chain", &["a", "b", "c"], "[[0,1],[1,2]]", callouts),
    ];
    let hashes = items.map(|item| {
        let bytes = format!("{:?}", drawn(&run(&item, 64)));
        hex_of(&crate::library::sync::sha256(bytes.as_bytes()))[..16].to_string()
    });
    assert_eq!(
        hashes,
        ["6f943ab5bb54c61d", "2782bf4018b01e41", "45698c481e694c75"]
    );
}

fn item(frame: &str, skeleton: &str, show: &[&str], callouts: &str) -> String {
    format!(
        r#"{{"frame":"{frame}","skeleton":{skeleton},"steps":[{{"show":{},"caption":""}}],"callouts":{callouts}}}"#,
        serde_json::to_string(show).unwrap()
    )
}
/// The elements a finished sketch has parts for, in drawing order, a part's lines and lettering together.
fn parts_of(events: &[SketchEvent]) -> Vec<String> {
    let CompanionBody::Sketch { parts, .. } = record(events) else {
        panic!()
    };
    let mut names: Vec<String> = parts.into_iter().map(|p| p.element).collect();
    names.dedup();
    names
}
fn ready(events: &[SketchEvent]) -> Rect {
    match &events[0] {
        SketchEvent::SkeletonReady { bounds } => rect(bounds),
        other => panic!("{other:?}"),
    }
}
/// Every stroke's box.
fn inked(events: &[SketchEvent]) -> Vec<Rect> {
    strokes(events)
        .into_iter()
        .map(|s| {
            let c = decode_samples(s.samples).unwrap();
            let points: Vec<_> =
                c.x.iter()
                    .zip(&c.y)
                    .map(|(x, y)| [f64::from(*x), f64::from(*y)])
                    .collect();
            Rect::around(&points)
        })
        .collect()
}
fn in_column(events: &[SketchEvent]) {
    for r in inked(events) {
        assert!(r.x0 >= 98.0 && r.x1 <= 1502.0, "{r:?} left the column");
    }
}

const TABLE: &str = r#"{"cols":3,"rows":2,"cells":["n","calls","time","10","177","fast"]}"#;
const SEQUENCE: &str = r#"{"lanes":["app","server","store"],"messages":[{"from":0,"to":1,"label":"save"},{"from":1,"to":2,"label":"write"},{"from":2,"to":2,"label":"flush"},{"from":2,"to":0,"label":"done"}]}"#;

#[test]
fn a_table_is_ruled_with_the_first_step_and_a_cell_written_when_shown() {
    let events = run(&item("grid", TABLE, &["n0", "n1"], "[]"), 9);
    assert_eq!(
        parts_of(&events),
        ["f0", "n0", "n1", "n2", "n3", "n4", "n5"]
    );
    let SketchEvent::Step { strokes: first, .. } = &events[1] else {
        panic!()
    };
    // Three rows' and four columns' rules, then the two labels shown and no other.
    assert!(first.len() > 7 && first.len() < strokes(&events).len());
    in_column(&events);
    // An empty cell draws nothing but can be named.
    let sparse = item(
        "grid",
        r#"{"cols":2,"rows":2,"cells":["a"]}"#,
        &["n3"],
        "[]",
    );
    assert_eq!(parts_of(&run(&sparse, 9)), ["f0", "n0"]);
    // The widest table shrinks to the column.
    let wide = format!(
        r#"{{"cols":9,"rows":1,"cells":{}}}"#,
        serde_json::to_string(&[LONG; 9]).unwrap()
    );
    let events = run(&item("grid", &wide, &["n8"], "[]"), 64);
    assert!(ready(&events).width() <= 1401.0);
    in_column(&events);
    for (skeleton, why) in [
        (r#"{"cols":0,"rows":2,"cells":[]}"#, "answer in words"),
        (r#"{"cols":1,"rows":1,"cells":["a","b"]}"#, "more labels"),
        (r#"{"lanes":[],"messages":[]}"#, "answer in words"),
    ] {
        assert!(refusal(&item("grid", skeleton, &[], "[]")).contains(why));
    }
}

#[test]
fn a_sequence_has_headed_lifelines_and_messages_top_to_bottom() {
    let events = run(&item("grid", SEQUENCE, &["n0", "n1", "e0"], "[]"), 9);
    assert_eq!(
        parts_of(&events),
        ["n0", "n1", "e0", "n2", "e1", "e2", "e3"]
    );
    in_column(&events);
    let Skeleton::Lanes(l) = skeleton_of(&item("grid", SEQUENCE, &[], "[]")) else {
        panic!()
    };
    let layout = frames::lanes(&l, 100.0, 1400.0, 600.0, &[]);
    let messages = named(&layout, 'e');
    for pair in messages.windows(2) {
        assert!(pair[0].rect.y1 < pair[1].rect.y0);
    }
    // No label lies on a lifeline or another label.
    let lifelines: Vec<f64> = named(&layout, 'n')
        .iter()
        .map(|n| n.rect.centre()[0])
        .collect();
    for (i, m) in messages.iter().enumerate() {
        let label = m.label.as_ref().unwrap().rect;
        assert!(lifelines.iter().all(|x| *x <= label.x0 || *x >= label.x1));
        for other in &messages[..i] {
            assert_eq!(label.overlap(&other.label.as_ref().unwrap().rect), 0.0);
        }
    }
}
fn skeleton_of(item: &str) -> Skeleton {
    match Reader::default().feed(item.as_bytes()).swap_remove(0) {
        ReadEvent::SkeletonReady(s) => s,
        other => panic!("{other:?}"),
    }
}

const PLOTTED: &str = r#"{"x":"n","y":"calls","curves":[{"kind":"exponential","params":[0.02,0.95],"points":[]},{"kind":"line","params":[0.02,0.4],"points":[]}],"points":[{"x":0.5,"y":0.15,"label":"n = 20"}],"regions":[{"x0":0.6,"x1":0.9,"under":0,"label":"too slow"}]}"#;

#[test]
fn axes_are_drawn_with_the_first_step_and_a_region_is_hatched_under_its_curve() {
    let whole = item("axes", PLOTTED, &["c0"], "[]");
    let events = run(&whole, 7);
    assert_eq!(parts_of(&events), ["f0", "f1", "c0", "r0", "c1", "n0"]);
    in_column(&events);
    // Only the region is hatched in the accent.
    let accented = strokes(&events)
        .iter()
        .filter(|s| s.brush.custom_ink.is_some())
        .count();
    assert!(
        accented > 10 && accented < strokes(&events).len(),
        "{accented}"
    );
    let hatched = strokes(&events).len() - accented;
    assert!(hatched > 10, "{hatched}");
    let Skeleton::Axes(a) = skeleton_of(&whole) else {
        panic!()
    };
    let layout = frames::axes(&a, 100.0, 1400.0, 600.0, &[]);
    let plot = named(&layout, 'c')[0].rect;
    // Up is up, and the hatching stays between its ends and under its curve.
    let curve = &named(&layout, 'c')[0].paths[0].points;
    assert!(curve[0][1] > curve[curve.len() - 1][1]);
    for hatch in &named(&layout, 'r')[0].paths {
        for p in &hatch.points {
            let u = (p[0] - plot.x0) / plot.width();
            assert!((0.599..=0.901).contains(&u), "{u}");
            let under = curve
                .iter()
                .min_by(|a, b| (a[0] - p[0]).abs().total_cmp(&(b[0] - p[0]).abs()))
                .unwrap();
            assert!(p[1] >= under[1] - 14.0, "{p:?} is over the curve");
        }
    }
}

#[test]
fn every_curve_draws_at_every_parameter_and_a_wrong_one_is_refused() {
    let one = |curve: &str| {
        let skeleton = format!(
            r#"{{"x":"x","y":"y","curves":[{curve}],"points":[],"regions":[{{"x0":0,"x1":1,"under":0,"label":""}}]}}"#
        );
        item("axes", &skeleton, &["c0"], "[]")
    };
    for (kind, count) in [
        ("line", 2),
        ("exponential", 2),
        ("parabola", 3),
        ("log", 2),
        ("sine", 3),
        ("step", 3),
        ("bell", 3),
    ] {
        for params in [&[][..], &[1, 1, 0][..count], &[0, 0, 1][..count]] {
            let curve = format!(r#"{{"kind":"{kind}","params":{params:?},"points":[]}}"#);
            let events = run(&one(&curve), 99);
            in_column(&events);
            record(&events);
        }
    }
    record(&run(
        &one(r#"{"kind":"points","points":[[0,0],[1,1]]}"#),
        99,
    ));
    for curve in [
        r#"{"kind":"points","points":[[0,0]]}"#,
        r#"{"kind":"line","params":[0,1,1]}"#,
        r#"{"kind":"line","params":[2]}"#,
    ] {
        assert!(refusal(&one(curve)).contains("not one"), "{curve}");
    }
    for region in [
        r#"{"x0":0.5,"x1":0.5,"under":-1,"label":""}"#,
        r#"{"x0":0,"x1":1,"under":0,"label":""}"#,
    ] {
        let skeleton = format!(r#"{{"x":"x","y":"y","curves":[],"regions":[{region}]}}"#);
        assert!(refusal(&item("axes", &skeleton, &[], "[]")).contains("stretch"));
    }
}

/// Made-up handwriting in the core's own lettering, as if the owner wrote it: each stroke's ID, box and the word it
/// belongs to. A stroke a quarter second, a line every two capitals.
fn handwriting(lines: &[&str]) -> Vec<(ClusterStroke, String)> {
    let cap = 60.0;
    let mut out: Vec<(ClusterStroke, String)> = vec![];
    for (row, line) in lines.iter().enumerate() {
        let mut from = 0;
        for word in line.split(' ') {
            let before = &line[..from];
            let x = if before.is_empty() {
                200.0
            } else {
                200.0 + glyphs::width(before, cap) + cap / 21.0
            };
            let y = 700.0 + row as f64 * 2.0 * cap;
            for stroke in glyphs::write(word, cap).1 {
                let points: Vec<_> = stroke.iter().map(|p| [x + p[0], y + p[1]]).collect();
                let n = out.len() as u64;
                out.push((
                    written(1_000 + 250 * n, n, Rect::around(&points)),
                    word.to_string(),
                ));
            }
            from += word.len() + 1;
        }
    }
    out
}
fn written(ms: u64, n: u64, bounds: Rect) -> ClusterStroke {
    ClusterStroke {
        mark_id: MarkId::from(ulid::Ulid::from_parts(ms, n.into()).to_string()),
        author_id: AuthorId::from("owner".to_string()),
        highlighter: false,
        bounds: sketch_rect(bounds),
    }
}
const MATHS: [&str; 3] = ["2x + 3 = 7", "2x = 10", "x = 5"];
fn everywhere() -> SketchRect {
    sketch_rect(Rect {
        x0: 0.0,
        y0: 0.0,
        x1: 1600.0,
        y1: 4000.0,
    })
}
fn clustered(strokes: Vec<ClusterStroke>) -> Vec<StrokeCluster> {
    stroke_clusters(
        strokes,
        AuthorId::from("companion".to_string()),
        everywhere(),
    )
}

#[test]
fn handwriting_clusters_by_word_in_reading_order_with_a_clear_tag() {
    let hand = handwriting(&MATHS);
    let strokes: Vec<ClusterStroke> = hand.iter().map(|s| s.0.clone()).collect();
    let clusters = clustered(strokes.clone());
    let words: Vec<String> = clusters
        .iter()
        .map(|c| {
            let mut of: Vec<&str> = c
                .strokes
                .iter()
                .map(|id| hand.iter().find(|s| s.0.mark_id == *id).unwrap().1.as_str())
                .collect();
            of.dedup();
            of.join("|")
        })
        .collect();
    assert_eq!(
        words,
        ["2x", "+", "3", "=", "7", "2x", "=", "10", "x", "=", "5"]
    );
    assert!(
        clusters
            .iter()
            .enumerate()
            .all(|(i, c)| c.number == i as u32 + 1)
    );
    for (i, a) in clusters.iter().enumerate() {
        let tag = rect(&a.tag);
        for b in &clusters {
            assert_eq!(tag.overlap(&rect(&b.bounds)), 0.0, "tag {i}");
        }
        for b in &clusters[..i] {
            assert_eq!(tag.overlap(&rect(&b.tag)), 0.0, "tag {i}");
        }
    }
    let mut reversed = strokes.clone();
    reversed.reverse();
    assert_eq!(clustered(reversed), clusters);

    // The companion's ink, highlighting and what is outside the rectangle are not the owner's writing.
    let mut more = strokes.clone();
    let blot = Rect::centred([500.0, 700.0], 300.0, 60.0);
    more.push(ClusterStroke {
        author_id: AuthorId::from("companion".to_string()),
        ..written(2_000, 900, blot)
    });
    more.push(ClusterStroke {
        highlighter: true,
        ..written(2_000, 901, blot)
    });
    more.push(written(
        2_000,
        902,
        Rect::centred([500.0, 9000.0], 9.0, 9.0),
    ));
    assert_eq!(clustered(more), clusters);
    assert!(clustered(vec![]).is_empty());
}

#[test]
fn strokes_written_much_later_stay_apart_unless_they_nearly_touch() {
    let bar = |x: f64| Rect::centred([x, 500.0], 20.0, 60.0);
    let two = |later: u64, gap: f64| {
        clustered(vec![
            written(1_000, 1, bar(300.0)),
            written(1_000 + later, 2, bar(320.0 + gap)),
        ])
        .len()
    };
    assert_eq!(
        (two(500, 30.0), two(60_000, 30.0), two(60_000, 10.0)),
        (1, 2, 1)
    );
    // An underline does not tie the words above it together.
    let line = Rect::centred([500.0, 540.0], 500.0, 4.0);
    let underlined = vec![
        written(1_000, 1, bar(300.0)),
        written(1_100, 2, bar(700.0)),
        written(1_200, 3, line),
    ];
    assert_eq!(clustered(underlined).len(), 3);
}

fn scattered(count: u64) -> Vec<ClusterStroke> {
    (0..count)
        .map(|i| {
            let at = [
                100.0 + (i % 20) as f64 * 70.0,
                100.0 + (i / 20) as f64 * 140.0,
            ];
            written(1_000 + i, i, Rect::centred(at, 20.0, 40.0))
        })
        .collect()
}

#[test]
fn past_twenty_four_the_nearest_are_merged_and_no_stroke_is_lost() {
    let clusters = clustered(scattered(100));
    assert_eq!(clusters.len(), 24);
    let mut ids: Vec<&MarkId> = clusters.iter().flat_map(|c| &c.strokes).collect();
    ids.sort();
    ids.dedup();
    assert_eq!(ids.len(), 100);
}

#[test]
#[cfg_attr(debug_assertions, ignore = "timed: cargo test --release")]
fn five_hundred_strokes_cluster_in_under_five_milliseconds() {
    let strokes = scattered(500);
    let mut times: Vec<_> = (0..21)
        .map(|_| {
            let input = strokes.clone();
            let start = std::time::Instant::now();
            std::hint::black_box(clustered(input));
            start.elapsed()
        })
        .collect();
    times.sort();
    println!("500 strokes into clusters: {:?}", times[10]);
    assert!(times[10].as_micros() < 5000, "{:?}", times[10]);
}

#[test]
fn every_frames_fullest_item_draws() {
    let marked = SketchRequest {
        clusters: maths(),
        ..request()
    };
    for (frame, item) in full_items() {
        let events = run_with(marked.clone(), &item, 64);
        record(&events);
        let count = strokes(&events).len();
        assert!(count <= MAX_SKETCH_STROKES, "{frame}: {count}");
    }
}

#[test]
fn every_callout_works_on_every_kind_of_target() {
    let graph = r#"{"shape":"chain","nodes":["a","b"],"edges":[[0,1]]}"#;
    let marked = SketchRequest {
        clusters: maths(),
        ..request()
    };
    for (frame, skeleton, targets) in [
        ("graph", graph, &["n0", "e0"][..]),
        // A cell with a label and one without.
        (
            "grid",
            r#"{"cols":3,"rows":3,"cells":["a","b"]}"#,
            &["n1", "n4"],
        ),
        // Lanes, a message and a message to oneself.
        ("grid", SEQUENCE, &["n1", "e0", "e2"]),
        // Curves, a point and a region.
        ("axes", PLOTTED, &["c0", "c1", "n0", "r0"]),
        ("canvas_anchor", r#"{"marks":[1,8]}"#, &["m1", "m8"]),
    ] {
        for target in targets {
            for kind in [
                "circle",
                "underline",
                "strike",
                "brace",
                "wash",
                "sweep",
                "note",
            ] {
                let other = targets.iter().find(|t| *t != target).unwrap();
                let of = if kind == "sweep" {
                    format!(r#"["{target}","{other}"]"#)
                } else {
                    format!(r#"["{target}"]"#)
                };
                let callout = format!(r#"[{{"kind":"{kind}","of":{of},"label":"here","step":1}}]"#);
                let events = run_with(marked.clone(), &item(frame, skeleton, &[], &callout), 64);
                let CompanionBody::Sketch { parts, .. } = record(&events) else {
                    panic!()
                };
                assert!(
                    parts.iter().any(|p| p.element == "k0"),
                    "{frame} {kind} {target}"
                );
                assert_eq!(sketch_pinned(record(&events)), frame == "canvas_anchor");
            }
        }
    }
}

#[test]
fn a_strike_covers_the_ten_and_a_note_beside_it_overlaps_nothing() {
    let hand = handwriting(&MATHS);
    let clusters = maths();
    let ten: Vec<&ClusterStroke> = hand.iter().filter(|s| s.1 == "10").map(|s| &s.0).collect();
    let cluster = clusters
        .iter()
        .find(|c| c.strokes.contains(&ten[0].mark_id))
        .unwrap();
    assert_eq!(
        cluster.strokes,
        ten.iter().map(|s| s.mark_id.clone()).collect::<Vec<_>>()
    );
    let m = cluster.number;
    let marks = format!(r#"{{"marks":[{m}]}}"#);
    let callouts = format!(
        r#"[{{"kind":"strike","of":["m{m}"],"label":"","step":1}},{{"kind":"note","of":["m{m}"],"label":"7 - 3 = 4","step":1}}]"#
    );
    let request = SketchRequest {
        clusters: clusters.clone(),
        ..request()
    };
    let events = run_with(request, &item("canvas_anchor", &marks, &[], &callouts), 5);
    let boxes = inked(&events);
    let (strike, note) = (boxes[0], &boxes[1..]);
    let ten = rect(&cluster.bounds);
    assert!(
        strike.x0 <= ten.x0 && strike.x1 >= ten.x1,
        "{strike:?} {ten:?}"
    );
    assert!(
        strike.y0 > ten.y0 && strike.y1 < ten.y1,
        "{strike:?} {ten:?}"
    );
    assert!(note.len() > 5);
    for (stroke, word) in &hand {
        let written = rect(&stroke.bounds).grown(1.0);
        if word != "10" {
            assert_eq!(strike.grown(1.0).overlap(&written), 0.0, "struck {word}");
        }
        for n in note {
            assert_eq!(n.grown(1.0).overlap(&written), 0.0, "note over {word}");
        }
    }
    // Handwriting does not move with the text.
    let sketch = CompanionItemView {
        id: id(2),
        author_id: id(90),
        head: EntityHead {
            operation_id: id(91),
            confirmed_revision: None,
        },
        tombstone: false,
        body: record(&events),
    };
    let place = AnchorPlace {
        anchor_id: id(1),
        x: 500.0,
        y: 2000.0,
    };
    assert!(sketch_shifts(vec![sketch], vec![place]).is_empty());
}

#[test]
fn marks_the_request_does_not_carry_are_refused() {
    let marked = SketchRequest {
        clusters: maths(),
        ..request()
    };
    let refused = |request: SketchRequest, marks: &str| {
        let skeleton = format!(r#"{{"marks":{marks}}}"#);
        let events = run_with(request, &item("canvas_anchor", &skeleton, &[], "[]"), 64);
        match events.last() {
            Some(SketchEvent::Refused { reason }) => reason.clone(),
            other => panic!("{other:?}"),
        }
    };
    assert!(refused(request(), "[1]").contains("no handwriting"));
    assert!(refused(marked.clone(), "[12]").contains("does not carry"));
    assert!(refused(marked.clone(), "[0]").contains("does not carry"));
    assert!(refused(marked.clone(), "[]").contains("answer in words"));
    // Naming a cluster and marking nothing draws nothing.
    assert!(refused(marked, "[1]").contains("answer in words"));
}
