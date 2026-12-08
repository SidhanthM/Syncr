use super::{
    geometry::{Rect, quad},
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
    }
}
fn run(item: &str, chunk: usize) -> Vec<SketchEvent> {
    let sketcher = InkSketcher::new(request()).unwrap();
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
            ReadEvent::SkeletonReady(Skeleton::Graph(g)) => {
                layout = Some(layout::graph(&g, 100.0, column, 600.0, obstacles));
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
    let nodes: Vec<Rect> = layout.nodes.iter().map(|n| n.rect).collect();
    for (i, a) in nodes.iter().enumerate() {
        assert!(a.x0 >= 100.0 && a.x1 <= 1500.0, "{a:?} left the column");
        for b in &nodes[..i] {
            assert_eq!(a.overlap(b), 0.0);
        }
    }
    for (i, edge) in layout.edges.iter().enumerate() {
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
    for edge in &layout.edges {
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

fn all_elements(l: &layout::Layout) -> impl Iterator<Item = &Element> {
    l.nodes.iter().chain(&l.edges)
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
            for (i, a) in layout.nodes.iter().enumerate() {
                let r = a.rect;
                assert!(r.x0 >= 99.0 && r.x1 <= 1501.0, "{shape}: {r:?}");
                for b in &layout.nodes[..i] {
                    assert_eq!(r.overlap(&b.rect), 0.0, "{shape}");
                }
            }
            // Short labels are drawn at nearly full size.
            assert!(labels[0] != "a" || layout.scale > 0.9, "{shape}");
        }
    }
    // A wide Mac column still gives a drawing the phone can show.
    let wide = laid(&graph_item("chain", &[LONG; 4], "[]", "[]"), 4000.0, &[]);
    assert!(all_elements(&wide).all(|e| e.rect.x1 <= 1501.0));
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
    let label = free.edges[0].label.as_ref().unwrap().rect;
    let moved = laid(&item, 1400.0, &[label]);
    let after = moved.edges[0].label.as_ref().unwrap().rect;
    assert_eq!(after.overlap(&label), 0.0);
    // A blot on the straight line between the two bends the arrow round it.
    let c = free.edges[0].paths[0].points.clone();
    let middle = quad(&[c[0], c[c.len() / 2], c[c.len() - 1]], 0.5);
    let blot = Rect::centred(middle, 20.0, 20.0);
    let bent = laid(&item, 1400.0, &[blot]);
    assert!(
        bent.edges[0].paths[0]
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
        (callout(r#"{"kind":"strike","of":["n0"],"label":"","step":1}"#), "not built"),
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
fn the_other_frames_are_read_and_budgeted_but_not_laid_out() {
    let item = |frame: &str, skeleton: &str, target: &str| {
        format!(
            r#"{{"frame":"{frame}","skeleton":{skeleton},"steps":[{{"show":["{target}"],"caption":""}}],"callouts":[]}}"#
        )
    };
    for (frame, skeleton, target) in [
        ("grid", r#"{"cols":3,"rows":2,"cells":["a"]}"#, "n0"),
        (
            "grid",
            r#"{"lanes":["a","b"],"messages":[{"from":0,"to":1,"label":"hi"}]}"#,
            "e0",
        ),
        (
            "axes",
            r#"{"x":"n","y":"calls","curves":[{"kind":"exponential","params":[0.5]}]}"#,
            "c0",
        ),
        ("canvas_anchor", r#"{"marks":[3]}"#, "m3"),
    ] {
        let item = item(frame, skeleton, target);
        let events = Reader::default().feed(item.as_bytes());
        assert_eq!(events.last(), Some(&ReadEvent::Done), "{frame}: {events:?}");
        assert!(refusal(&item).contains("not built yet"), "{frame}");
    }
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
        let events = Reader::default().feed(item(frame, skeleton, "n0").as_bytes());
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
            1,
            "a0d7a0f6d5bce8346f771115d0b8de9f38e510d393eeaa5df66e9d0f5720fc7d".into()
        )
    );
    assert_eq!(
        hash(ink_schema()),
        (
            1,
            "63aeb3c6b37a6ebac17aa238d9645d4f101a2fee4380ed7b4dbe8a4b70f996ee".into()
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
    assert_eq!(examples.len(), 5);
    for example in &examples[..4] {
        record(&run(example, 17));
    }
    assert!(refusal(examples[4]).contains("answer in words"));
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

#[test]
#[cfg_attr(debug_assertions, ignore = "timed: cargo test --release")]
fn placing_a_full_item_takes_under_a_millisecond() {
    let item = full_item();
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
    let placing = median(&|| {
        std::hint::black_box(laid(&item, 1400.0, &[]));
    });
    let whole = median(&|| {
        std::hint::black_box(super::tests::run(&item, item.len()));
    });
    println!("read + layout + placement {placing:?}; with the pen {whole:?}");
    assert!(placing.as_micros() < 1000, "{placing:?}");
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
