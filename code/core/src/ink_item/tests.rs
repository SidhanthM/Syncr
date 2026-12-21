use super::{
    frames,
    geometry::{Rect, distance, quad},
    glyphs,
    layout::{self, Element},
    reader::{CalloutKind, Skeleton, parse_item},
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
        style: SketchStyle::Boxed,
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
        .flat_map(|c| unnamed(sketcher.feed(c.to_vec())))
        .collect();
    events.extend(sketcher.finish());
    events
}
/// What draws: `Header`s only name the item, and have tests of their own.
fn unnamed(mut events: Vec<SketchEvent>) -> Vec<SketchEvent> {
    events.retain(|e| !matches!(e, SketchEvent::Header { .. }));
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
fn drawn(events: &[SketchEvent]) -> Vec<(Vec<u8>, Brush, u32, u32, u32, u32)> {
    strokes(events)
        .into_iter()
        .map(|s| (s.samples, s.brush, s.step, s.part, s.delay_ms, s.lane))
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
    assert_ne!(drawn(&run_with(other, TREE, TREE.len())), drawn(&whole));
}

#[test]
fn any_key_order_and_code_fences_parse_cleanly() {
    let reordered = r#"```json
{"callouts":[{"step":1,"label":"root","of":["n0"],"kind":"circle"}],
 "steps":[{"caption":"Start.","show":["n0"]}],
 "skeleton":{"nodes":["a","b"],"edges":[[0,1]],"shape":"chain"},
 "frame":"graph"}
```"#;
    let events = run(reordered, 13);
    assert!(matches!(
        events.first(),
        Some(SketchEvent::SkeletonReady { .. })
    ));
    let CompanionBody::Sketch {
        item_json,
        captions,
        ..
    } = record(&events)
    else {
        panic!()
    };
    assert_eq!(captions, vec!["Start."]);
    assert!(item_json.contains("\"graph\""));
}

#[test]
fn every_stroke_is_valid_samples_and_parametric_synthesis_matches_playback() {
    let events = run(TREE, 5);
    let all = strokes(&events);
    for stroke in &all {
        let samples = decode_samples(stroke.samples.clone()).unwrap();
        assert!(samples.x.len() >= 2 && samples.elapsed_ms[0] == 0);
        assert_eq!(encode_samples(samples).unwrap(), stroke.samples);
        crate::ink::brush::validate(&stroke.brush).unwrap();
    }
    let rec = record(&events);
    let CompanionBody::Sketch {
        captions, clusters, ..
    } = &rec
    else {
        panic!()
    };
    assert!(clusters.is_empty());
    assert!(!sketch_pinned(rec.clone()));
    assert_eq!(captions[1], "It asks for f(2) and f(1).");
    assert!(all.iter().any(|s| s.brush.custom_ink.is_some()));
    // Only the very first stroke starts at once.
    assert!(all[1..].iter().all(|s| s.delay_ms > 0));

    // Synthesizing the stored parametric record at the same anchor gives identical strokes.
    let synth = synthesize_sketch(rec.clone(), 100.0, 600.0).unwrap();
    assert!(!synth.pinned);
    assert_eq!(synth.captions, *captions);
    assert_eq!(synth.strokes.len(), all.len());
    for (a, b) in synth.strokes.iter().zip(&all) {
        assert_eq!(a.samples, b.samples);
        assert_eq!(a.brush, b.brush);
        assert_eq!((a.delay_ms, a.lane), (b.delay_ms, b.lane));
    }

    // Synthesizing at (0, 0) produces anchor-relative coordinates shifted cleanly by (-100, -600).
    let rel = synthesize_sketch(rec, 0.0, 0.0).unwrap();
    assert!((rel.bounds.x - (synth.bounds.x - 100.0)).abs() < 1e-2);
    assert!((rel.bounds.y - (synth.bounds.y - 600.0)).abs() < 1e-2);
}

fn laid(item: &str, column: f64, obstacles: &[Rect]) -> layout::Layout {
    let parsed = parse_item(item.as_bytes()).unwrap();
    let request = SketchRequest {
        column_width: column as f32,
        obstacles: obstacles.iter().map(|o| sketch_rect(*o)).collect(),
        clusters: maths(),
        ..request()
    };
    let mut layout = lay_out(&parsed.skeleton, &request, &request.obstacles).unwrap();
    for (i, c) in parsed.callouts.iter().enumerate() {
        layout.callout(i, c.kind, &c.of, &c.label).unwrap();
    }
    layout
}

#[test]
fn the_prototypes_tree_lays_out_without_any_overlap() {
    let no_callouts = TREE.replace(
        r#"[{"kind":"brace","of":["n3","n4"],"label":"base cases","step":3}]"#,
        "[]",
    );
    let mut layout = laid(&no_callouts, 1400.0, &[]);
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
fn circle_on_non_adjacent_tree_nodes_draws_individual_rings() {
    // fib(4) tree where n2 (right rank 1) and n3 (left rank 2) are the two fib(2) calls:
    // circling both must draw two separate ovals instead of one huge ellipse engulfing the tree.
    let fib4 = r#"{"frame":"graph","skeleton":{"shape":"tree","nodes":["fib(4)","fib(3)","fib(2)","fib(2)","fib(1)","fib(1)","fib(0)"],"edges":[[0,1],[0,2],[1,3],[1,4],[2,5],[2,6]]},"steps":[{"show":["n0","e0","n1","e1","n2","e2","n3","e3","n4","e4","n5","e5","n6"],"caption":"Repeated work."}],"callouts":[]}"#;
    let mut layout = laid(fib4, 1400.0, &[]);
    let callout = layout
        .callout(
            0,
            CalloutKind::Circle,
            &["n2".into(), "n3".into()],
            "repeated",
        )
        .unwrap();
    assert_eq!(callout.paths.len(), 2, "two individual circles");
    let fib0 = named(&layout, 'n')[6].rect;
    for ring in &callout.paths {
        let box_r = Rect::around(&ring.points);
        assert_eq!(box_r.overlap(&fib0), 0.0, "must not slice through fib(0)");
    }
}

#[test]
fn ring_with_edge_labels_expands_for_clearance() {
    let plain = graph_item(
        "ring",
        &["middle item", "drop half", "one left?"],
        "[[0,1],[1,2],[2,0]]",
        "[]",
    );
    let labelled = graph_item(
        "ring",
        &["middle item", "drop half", "one left?"],
        r#"[[0,1],[1,2],{"from":2,"to":0,"curved":false,"label":"not yet"}]"#,
        "[]",
    );
    let plain_l = laid(&plain, 1400.0, &[]);
    let label_l = laid(&labelled, 1400.0, &[]);
    assert!(label_l.bounds.width() > plain_l.bounds.width());
}

#[test]
fn budgets_and_minor_slips_are_sanitized_instead_of_discarding_valid_diagrams() {
    // 10 nodes, >18 char label, diacritics/degree/superscript, >90 char caption, bad callout ref:
    // all clamp/normalize cleanly instead of throwing away the whole drawing.
    let nodes10 = ["x"; 10];
    record(&run(&graph_item("layers", &nodes10, "[]", "[]"), 50));
    let long = "abcdefghij klmnopqr extra";
    let events = run(
        &graph_item("chain", &[long, "85°C café x²"], "[[0,1]]", "[]"),
        50,
    );
    let CompanionBody::Sketch { item_json, .. } = record(&events) else {
        panic!()
    };
    assert!(item_json.contains("85°C cafe x^2"), "{item_json}");
    assert!(!item_json.contains("extra"), "{item_json}");

    // Bad callout target is dropped while keeping the valid diagram.
    let bad_callout = graph_item(
        "chain",
        &["a", "b"],
        "[[0,1]]",
        r#"[{"kind":"circle","of":["n9"],"label":"nope","step":1}]"#,
    );
    let events = run(&bad_callout, 50);
    assert!(matches!(events.last(), Some(SketchEvent::Done { .. })));

    // Out-of-range plot coords clamp into [0, 1] instead of refusing.
    let clamped_plot = item(
        "axes",
        r#"{"x":"years","y":"value","curves":[{"kind":"line","params":[-0.2,1.5],"points":[]}],"points":[{"x":1.2,"y":0.5,"label":"high"}],"regions":[]}"#,
        &["c0", "n0"],
        "[]",
    );
    record(&run(&clamped_plot, 50));

    // Overlong caption truncates cleanly.
    let long_cap = "é".repeat(120);
    let cap_item = format!(
        r#"{{"frame":"graph","skeleton":{{"shape":"chain","nodes":["a"],"edges":[]}},"steps":[{{"show":["n0"],"caption":"{long_cap}"}}],"callouts":[]}}"#
    );
    let CompanionBody::Sketch { captions, .. } = record(&run(&cap_item, 32)) else {
        panic!()
    };
    assert!(captions[0].chars().count() <= 90);
}

#[test]
fn explicit_refusals_and_broken_json_are_refused() {
    for (item, why) in [
        (r#"{"refuse":true}"#.to_string(), "answer in words"),
        (
            r#"{"frame":"none","skeleton":null,"steps":[],"callouts":[]}"#.to_string(),
            "answer in words",
        ),
        (graph_item("chain", &[], "[]", "[]"), "answer in words"),
        (
            TREE.replace("\"frame\":\"graph\"", "\"frame\":\"flow\""),
            "shape",
        ),
        (graph_item("star", &["a"], "[]", "[]"), "shape"),
        (TREE.replace("\"steps\":[", "\"steps\":[,"), "shape"),
        (TREE[..TREE.len() - 1].into(), "shape"),
        (String::new(), "unfinished"),
        (format!("{}{TREE}", " ".repeat(17_000)), "longer"),
    ] {
        assert!(
            refusal(&item).contains(why),
            "{why}: {item} -> {}",
            refusal(&item)
        );
    }
    // Oversize feed refuses immediately and nothing follows a refusal.
    let sketcher = InkSketcher::new(request()).unwrap();
    assert_eq!(sketcher.feed(vec![b' '; 17_000]).len(), 1);
    assert!(sketcher.feed(TREE.into()).is_empty() && sketcher.finish().is_empty());
}

#[test]
fn the_prompts_and_schemas_are_strict_and_every_example_draws() {
    assert_eq!(ink_prompt().version, 5);
    assert_eq!(ink_schema().version, 5);
    assert_eq!(ink_marks_prompt().version, 3);
    assert_eq!(ink_marks_schema().version, 3);
    // Lean prompts: sketch prompt under 6.2 KB, marks prompt well under 2 KiB.
    assert!(
        ink_prompt().bytes.len() < 6200,
        "{}",
        ink_prompt().bytes.len()
    );
    assert!(
        ink_marks_prompt().bytes.len() < 2000,
        "{}",
        ink_marks_prompt().bytes.len()
    );

    let diag_schema: serde_json::Value = serde_json::from_slice(&ink_schema().bytes).unwrap();
    let marks_schema: serde_json::Value =
        serde_json::from_slice(&ink_marks_schema().bytes).unwrap();
    strict(&diag_schema);
    strict(&marks_schema);

    let diag_prompt = String::from_utf8(ink_prompt().bytes).unwrap();
    let diag_examples: Vec<&str> = diag_prompt
        .lines()
        .filter(|l| l.starts_with("{\"frame\""))
        .collect();
    assert_eq!(diag_examples.len(), 6);
    for example in diag_examples {
        record(&run(example, 17));
    }

    let marks_prompt = String::from_utf8(ink_marks_prompt().bytes).unwrap();
    let marks_examples: Vec<&str> = marks_prompt
        .split("EXAMPLE")
        .nth(1)
        .unwrap()
        .lines()
        .filter(|l| l.starts_with("{\"frame\""))
        .collect();
    assert_eq!(marks_examples.len(), 1);
    let marked = SketchRequest {
        clusters: maths(),
        ..request()
    };
    let rec = record(&run_with(marked, marks_examples[0], 17));
    assert!(sketch_pinned(rec));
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

/// The command a host builds when a sketch is done: the anchor and the parametric record, zero `AddStroke` rows.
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
    let mutations = vec![
        item(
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
        ),
        item(&sketch, record),
    ];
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
    let _user = mine(&note, &request);
    let events = run(&full_item(), 40);
    let (command, sketch) = keep(&note, &request, &events);
    assert!(note.submit_agent(command).unwrap().duplicate);
    // Parametric sketch adds zero strokes to s.strokes — only the owner's 1 stroke and 2 companion items.
    assert_eq!(live(&note), (1, 2));
    // The user's undo takes back the user's stroke alone, and leaves the sketch.
    note.submit(history_command(&note, false)).unwrap();
    assert_eq!(live(&note), (0, 2));
    note.submit(history_command(&note, true)).unwrap();
    history(&note, false).unwrap();
    assert_eq!(live(&note), (1, 0));
    history(&note, true).unwrap();
    assert_eq!(live(&note), (1, 2));

    // A copy taken before and one taken after both hold it, through the file and the merge.
    let (_other_root, other_lib, ..) = new_note("Other", NoteKind::Note);
    let outbox = tempfile::tempdir().unwrap();
    let copy = outbox.path().join("copy.snote");
    note.export_copy(path(&copy)).unwrap();
    other_lib.install_copy(path(&copy)).unwrap();
    let there = other_lib.open_note(request.note_id.clone()).unwrap();
    assert_eq!(live(&there), (1, 2));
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
    let kept = after.iter().find(|v| v.id == sketch).unwrap();
    let synth = synthesize_sketch(kept.body.clone(), 100.0, 600.0).unwrap();
    assert_eq!(synth.strokes.len(), strokes(&events).len());
}

#[test]
fn a_parametric_sketch_is_removed_in_one_mutation_and_can_explode_to_ink() {
    let (_root, _lib, request, note) = new_note("Sketch", NoteKind::Note);
    let (_, sketch) = keep(&note, &request, &run(TREE, 40));
    let snapshot = note.snapshot().unwrap();
    let item = snapshot
        .companion_items
        .iter()
        .find(|v| v.id == sketch)
        .unwrap();
    let anchor_head = snapshot
        .companion_items
        .iter()
        .find(|v| matches!(v.body, CompanionBody::Anchor { .. }))
        .unwrap()
        .head
        .operation_id
        .clone();
    // Single-mutation removal.
    note.submit_agent(marks(
        vec![MarkMutation::SetCompanionItem {
            mutation: CompanionMutation {
                id: sketch.clone(),
                base: base(&item.head.operation_id),
                tombstone: true,
                body: item.body.clone(),
            },
        }],
        vec![item.head.operation_id.clone(), anchor_head.clone()],
    ))
    .unwrap();
    assert_eq!(live(&note), (0, 1), "the anchor stays");
    history(&note, false).unwrap();
    assert_eq!(live(&note), (0, 2));

    // Explode to editable strokes as the owner in one undoable command.
    let snapshot = note.snapshot().unwrap();
    let item = snapshot
        .companion_items
        .iter()
        .find(|v| v.id == sketch)
        .unwrap();
    let synth = synthesize_sketch(item.body.clone(), 100.0, 600.0).unwrap();
    let mut explode: Vec<MarkMutation> = synth
        .strokes
        .iter()
        .map(|s| MarkMutation::AddStroke {
            mark_id: s.mark_id.clone(),
            sheet_id: request.first_sheet_id.clone(),
            samples: s.samples.clone(),
            brush: s.brush.clone(),
        })
        .collect();
    explode.push(MarkMutation::SetCompanionItem {
        mutation: CompanionMutation {
            id: sketch.clone(),
            base: base(&item.head.operation_id),
            tombstone: true,
            body: item.body.clone(),
        },
    });
    note.submit(marks(
        explode,
        vec![
            request.operation_id.clone(),
            item.head.operation_id.clone(),
            anchor_head,
        ],
    ))
    .unwrap();
    assert_eq!(live(&note), (synth.strokes.len(), 1));
    note.submit(history_command(&note, false)).unwrap();
    assert_eq!(live(&note), (0, 2));
}

#[test]
fn the_companion_cannot_touch_the_users_strokes_text_or_settings() {
    let (_root, _lib, request, note) = new_note("Sketch", NoteKind::Note);
    let user = mine(&note, &request);
    keep(&note, &request, &run(TREE, 40));
    let before = shared_snapshot(&note);
    let deps = vec![request.operation_id.clone(), user.head.operation_id.clone()];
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
    for mutations in [
        vec![delete.clone()],
        vec![moved(&user)],
        vec![restyle(&user)],
        vec![MarkMutation::RestoreStroke {
            mark_id: user.id.clone(),
            base: at,
        }],
        vec![add(user.id.clone())],
        vec![add(new_id().into()), delete.clone()],
        vec![text.clone()],
        vec![add(new_id().into()), text],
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
        deps,
    );
    assert!(note.submit_agent(settings).is_err());
    assert_eq!(shared_snapshot(&note), before);
}

#[test]
fn heavy_diagrams_store_compactly_without_hitting_a_stroke_cap() {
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
    // Stored as one small parametric record, not 400+ strokes in s.strokes.
    assert_eq!(live(&note), (0, 2));
    // Even dense labels no longer hit an artificial 750-stroke refusal cliff.
    let heavy = ["##################"; 9];
    let edges = edges.join(",").replace(LONG, "##################");
    let dense = run(
        &graph_item("layers", &heavy, &format!("[{edges}]"), "[]"),
        500,
    );
    assert!(strokes(&dense).len() > 750);
    record(&dense);
}

fn item(frame: &str, skeleton: &str, show: &[&str], callouts: &str) -> String {
    format!(
        r#"{{"frame":"{frame}","skeleton":{skeleton},"steps":[{{"show":{},"caption":""}}],"callouts":{callouts}}}"#,
        serde_json::to_string(show).unwrap()
    )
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
    assert!(!strokes(&run(&sparse, 9)).is_empty());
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
        (r#"{"lanes":[],"messages":[]}"#, "answer in words"),
    ] {
        assert!(refusal(&item("grid", skeleton, &[], "[]")).contains(why));
    }
}

#[test]
fn a_sequence_has_headed_lifelines_and_messages_top_to_bottom() {
    let events = run(&item("grid", SEQUENCE, &["n0", "n1", "e0"], "[]"), 9);
    assert!(!strokes(&events).is_empty());
    in_column(&events);
    let Skeleton::Lanes(l) = skeleton_of(&item("grid", SEQUENCE, &[], "[]")) else {
        panic!()
    };
    let layout = frames::lanes(&l, SketchStyle::Boxed, 100.0, 1400.0, 600.0, &[]);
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
    parse_item(item.as_bytes()).unwrap().skeleton
}

const PLOTTED: &str = r#"{"x":"n","y":"calls","curves":[{"kind":"exponential","params":[0.02,0.95],"points":[]},{"kind":"line","params":[0.02,0.4],"points":[]}],"points":[{"x":0.5,"y":0.15,"label":"n = 20"}],"regions":[{"x0":0.6,"x1":0.9,"under":0,"label":"too slow"}]}"#;

#[test]
fn axes_are_drawn_with_the_first_step_and_a_region_is_hatched_under_its_curve() {
    let whole = item("axes", PLOTTED, &["c0"], "[]");
    let events = run(&whole, 7);
    assert!(!strokes(&events).is_empty());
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
fn every_curve_draws_at_every_parameter_and_empty_axes_refuse() {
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
    // A zero-width region alone leaves nothing to draw and is refused.
    let empty_region =
        r#"{"x":"x","y":"y","curves":[],"regions":[{"x0":0.5,"x1":0.5,"under":-1,"label":""}]}"#;
    assert!(refusal(&item("axes", empty_region, &[], "[]")).contains("answer in words"));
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
        let rec = record(&events);
        assert!(!strokes(&events).is_empty(), "{frame}");
        let synth = synthesize_sketch(rec, 100.0, 600.0).unwrap();
        assert_eq!(synth.strokes.len(), strokes(&events).len(), "{frame}");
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
        (
            "grid",
            r#"{"cols":3,"rows":3,"cells":["a","b"]}"#,
            &["n1", "n4"],
        ),
        ("grid", SEQUENCE, &["n1", "e0", "e2"]),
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
                let rec = record(&events);
                assert!(
                    events
                        .iter()
                        .any(|e| matches!(e, SketchEvent::Callout { .. })),
                    "{frame} {kind} {target}"
                );
                assert_eq!(sketch_pinned(rec), frame == "canvas_anchor");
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
    // Handwriting is pinned and synthesizes at its stored cluster coordinates regardless of text anchor.
    let rec = record(&events);
    assert!(sketch_pinned(rec.clone()));
    let a = synthesize_sketch(rec.clone(), 0.0, 0.0).unwrap();
    let b = synthesize_sketch(rec, 500.0, 2000.0).unwrap();
    assert!(a.pinned && b.pinned);
    assert_eq!(a.bounds, b.bounds);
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
    assert!(refused(marked.clone(), "[0]").contains("answer in words"));
    assert!(refused(marked.clone(), "[]").contains("answer in words"));
    // Naming a cluster and marking nothing draws nothing.
    assert!(refused(marked, "[1]").contains("answer in words"));
}

// The owner's edits to a stored sketch (companion pen v1 slice 0b).

fn synth_at(record: &CompanionBody, x: f32, y: f32) -> SynthesizedSketch {
    synthesize_sketch(record.clone(), x, y).unwrap()
}
fn points(stroke: &SketchStroke) -> Vec<[f32; 2]> {
    let s = decode_samples(stroke.samples.clone()).unwrap();
    s.x.iter().zip(&s.y).map(|(x, y)| [*x, *y]).collect()
}
fn shifted(a: &SketchStroke, b: &SketchStroke, dx: f32, dy: f32) {
    let (a, b) = (points(a), points(b));
    assert_eq!(a.len(), b.len());
    for (a, b) in a.iter().zip(&b) {
        let off = (b[0] - a[0] - dx).abs().max((b[1] - a[1] - dy).abs());
        assert!(off < 0.05, "{a:?} {b:?}");
    }
}
fn by(tx: f64, ty: f64) -> Affine {
    Affine {
        a: 1.0,
        b: 0.0,
        c: 0.0,
        d: 1.0,
        tx,
        ty,
    }
}
/// The first and second halves of a stroke's samples, as an eraser through the middle leaves them.
fn halves(stroke: &SketchStroke) -> Vec<Vec<u8>> {
    let s = decode_samples(stroke.samples.clone()).unwrap();
    let mid = s.x.len() / 2;
    [0..mid, mid..s.x.len()]
        .into_iter()
        .map(|r| {
            encode_samples(SampleChannels {
                x: s.x[r.clone()].to_vec(),
                y: s.y[r.clone()].to_vec(),
                pressure: s.pressure[r.clone()].to_vec(),
                elapsed_ms: s.elapsed_ms[r].to_vec(),
                tilt: None,
                orientation: None,
            })
            .unwrap()
        })
        .collect()
}

/// Edits name a stroke by its index, so the same record must always draw the same strokes in the same order.
#[test]
fn a_record_draws_the_same_strokes_in_the_same_order_wherever_it_is() {
    for item in [
        TREE.to_string(),
        item("grid", TABLE, &["n0", "n1"], "[]"),
        item("grid", SEQUENCE, &["e0"], "[]"),
        item("axes", PLOTTED, &["c0"], "[]"),
        KITE.to_string(),
    ] {
        let rec = record(&run(&item, 64));
        let (a, b) = (synth_at(&rec, 0.0, 0.0), synth_at(&rec, 160.0, 2400.0));
        assert_eq!(a.strokes.len(), b.strokes.len());
        for (n, (a, b)) in a.strokes.iter().zip(&b.strokes).enumerate() {
            assert_eq!((a.index, a.piece), (n as u32, None));
            shifted(a, b, 160.0, 2400.0);
        }
        // Every stroke cut in two still fits the record's limit, with room to spare.
        let changes: Vec<SketchChange> = a
            .strokes
            .iter()
            .map(|s| SketchChange::Replace {
                index: s.index,
                piece: None,
                pieces: halves(s),
            })
            .collect();
        let cut = edit_sketch(rec, 0.0, 0.0, changes).unwrap();
        let stored = serde_json::to_vec(&cut).unwrap().len();
        assert!(stored < 256 * 1024, "{stored} bytes stored");
        crate::companion::validate(&cut).unwrap();
    }
    // A pinned sketch stays on the handwriting whatever place it is asked at.
    let marked = SketchRequest {
        clusters: maths(),
        ..request()
    };
    let marks = item(
        "canvas_anchor",
        r#"{"marks":[1]}"#,
        &["m1"],
        r#"[{"kind":"note","of":["m1"],"label":"carried","step":1}]"#,
    );
    let rec = record(&run_with(marked, &marks, 64));
    let (a, b) = (synth_at(&rec, 0.0, 0.0), synth_at(&rec, 3000.0, 2000.0));
    assert!(a.pinned);
    for (a, b) in a.strokes.iter().zip(&b.strokes) {
        assert_eq!(a.samples, b.samples);
    }
}

#[test]
fn the_owners_edits_stay_in_the_one_record_and_the_companion_cannot_change_them() {
    let (root, lib, request, note) = new_note("Sketch", NoteKind::Note);
    let (_, sketch) = keep(&note, &request, &run(TREE, 40));
    let held = |note: &Note| {
        let s = note.snapshot().unwrap();
        s.companion_items
            .into_iter()
            .find(|v| v.id == sketch)
            .unwrap()
    };
    let set = |note: &Note, body: CompanionBody, tombstone: bool| {
        let s = note.snapshot().unwrap();
        let anchor = s
            .companion_items
            .iter()
            .find(|v| matches!(v.body, CompanionBody::Anchor { .. }))
            .unwrap();
        let head = held(note).head.operation_id;
        marks(
            vec![MarkMutation::SetCompanionItem {
                mutation: CompanionMutation {
                    id: sketch.clone(),
                    base: base(&head),
                    tombstone,
                    body,
                },
            }],
            vec![head, anchor.head.operation_id.clone()],
        )
    };
    let original = held(&note).body;
    let before = synth_at(&original, 100.0, 600.0);

    // One gesture at the live place: erase, cut in two, move far down and recolour.
    let red = Brush::plain(BrushFamily::Pen, BrushSize::Large, InkColour::Red);
    let edited = edit_sketch(
        original.clone(),
        100.0,
        600.0,
        vec![
            SketchChange::Replace {
                index: 0,
                piece: None,
                pieces: vec![],
            },
            SketchChange::Replace {
                index: 1,
                piece: None,
                pieces: halves(&before.strokes[1]),
            },
            SketchChange::Transform {
                index: 2,
                piece: None,
                transform: by(0.0, 2000.0),
            },
            SketchChange::Restyle {
                index: 2,
                piece: None,
                brush: red.clone(),
            },
        ],
    )
    .unwrap();
    // The same command may change ordinary ink.
    let stroke = mine(&note, &request);
    let mut gesture = set(&note, edited.clone(), false);
    let CommandBody::Marks { mutations } = &mut gesture.body else {
        panic!()
    };
    mutations.push(moved(&stroke));
    gesture.dependencies.push(stroke.head.operation_id.clone());
    note.submit(gesture).unwrap();
    assert_eq!(live(&note), (1, 2), "one record, and no stroke rows added");

    let after = synth_at(&held(&note).body, 100.0, 600.0);
    let ids: Vec<_> = after.strokes.iter().map(|s| (s.index, s.piece)).collect();
    assert_eq!(ids[..4], [(1, Some(0)), (1, Some(1)), (2, None), (3, None)]);
    assert_eq!(after.strokes.len(), before.strokes.len());
    shifted(&before.strokes[2], &after.strokes[2], 0.0, 2000.0);
    assert_eq!(after.strokes[2].brush, red);
    shifted(&before.strokes[3], &after.strokes[3], 0.0, 0.0);
    let joined = [points(&after.strokes[0]), points(&after.strokes[1])].concat();
    for (a, b) in points(&before.strokes[1]).iter().zip(&joined) {
        assert!((a[0] - b[0]).abs() + (a[1] - b[1]).abs() < 0.05);
    }
    // The room covers what was moved down, and follows the text with everything else.
    let lowest = points(&after.strokes[2])
        .iter()
        .fold(0.0f32, |m, p| m.max(p[1]));
    let foot = |s: &SynthesizedSketch| s.bounds.y + s.bounds.height;
    assert!(foot(&after) >= lowest - 0.05 && foot(&after) > foot(&before) + 500.0);
    let lower = synth_at(&held(&note).body, 100.0, 1000.0);
    for (a, b) in after.strokes.iter().zip(&lower.strokes) {
        shifted(a, b, 0.0, 400.0);
    }

    // A second gesture names the pieces as drawn: one piece goes, the other moves.
    let again = edit_sketch(
        held(&note).body,
        100.0,
        600.0,
        vec![
            SketchChange::Replace {
                index: 1,
                piece: Some(0),
                pieces: vec![],
            },
            SketchChange::Transform {
                index: 1,
                piece: Some(1),
                transform: by(50.0, 0.0),
            },
            SketchChange::Transform {
                index: 2,
                piece: None,
                transform: by(0.0, -2000.0),
            },
        ],
    )
    .unwrap();
    let twice = synth_at(&again, 100.0, 600.0);
    let first = &twice.strokes[0];
    assert_eq!((first.index, first.piece), (1, Some(0)));
    shifted(&after.strokes[1], first, 50.0, 0.0);
    shifted(&before.strokes[2], &twice.strokes[1], 0.0, 0.0);
    assert_eq!(twice.strokes[1].brush, red);
    assert!((foot(&twice) - foot(&before)).abs() < 5.0);

    // Only strokes the sketch draws, and only changes that can be stored.
    let refused = |change| edit_sketch(held(&note).body, 100.0, 600.0, vec![change]).is_err();
    assert!(refused(SketchChange::Replace {
        index: 0,
        piece: None,
        pieces: vec![],
    }));
    assert!(refused(SketchChange::Replace {
        index: 3,
        piece: None,
        pieces: vec![vec![1, 2, 3]],
    }));
    assert!(refused(SketchChange::Transform {
        index: 3,
        piece: None,
        transform: by(f64::NAN, 0.0),
    }));
    // A stored edit past the end is ignored.
    let mut stray = held(&note).body;
    let CompanionBody::Sketch { edits, .. } = &mut stray else {
        panic!()
    };
    edits.push(SketchEdit {
        index: 4000,
        parts: vec![],
    });
    crate::companion::validate(&stray).unwrap();
    let shape = |body: &CompanionBody| -> Vec<_> {
        let strokes = synth_at(body, 100.0, 600.0).strokes;
        strokes
            .into_iter()
            .map(|s| (s.index, s.piece, s.samples))
            .collect()
    };
    assert_eq!(shape(&stray), shape(&edited));

    // The companion may neither drop the edits, remove a record that holds them, nor undo past them.
    for (body, tombstone) in [(original.clone(), false), (edited.clone(), true)] {
        assert!(note.submit_agent(set(&note, body, tombstone)).is_err());
    }
    assert!(history(&note, false).is_err());
    assert_eq!(held(&note).body, edited);

    // The record with its edits survives reopening, and one undo takes the whole gesture back.
    note.close_note().unwrap();
    drop((note, lib));
    let note = open_library(path(root.path()))
        .unwrap()
        .open_note(request.note_id)
        .unwrap();
    assert_eq!(held(&note).body, edited);
    let s = note.snapshot().unwrap();
    note.submit(command(
        CommandBody::Undo {
            target_operation_id: s.undo_target.unwrap(),
        },
        s.undo_dependencies,
    ))
    .unwrap();
    assert_eq!(held(&note).body, original);
    // Nor add edits of its own.
    assert!(note.submit_agent(set(&note, edited, false)).is_err());
}

#[test]
fn a_gesture_over_more_than_1024_sketch_strokes_is_stored() {
    let label = "#".repeat(18);
    let heavy = [label.as_str(); 9];
    let edges: Vec<String> = (0..12)
        .map(|i| {
            format!(
                r#"{{"from":{},"to":{},"curved":false,"label":"{label}"}}"#,
                i % 8,
                i % 8 + 1
            )
        })
        .collect();
    let item = graph_item("layers", &heavy, &format!("[{}]", edges.join(",")), "[]");
    let (_root, _lib, request, note) = new_note("Sketch", NoteKind::Note);
    let (_, sketch) = keep(&note, &request, &run(&item, 500));
    let held = |id: &MarkId| {
        let s = note.snapshot().unwrap();
        s.companion_items.into_iter().find(|v| &v.id == id).unwrap()
    };
    let drawn = synth_at(&held(&sketch).body, 100.0, 600.0).strokes;
    assert_eq!(drawn.len(), 1545);
    let original = held(&sketch).body;
    let store = |changes: Vec<SketchChange>| {
        let item = held(&sketch);
        let CompanionBody::Sketch { anchor_id, .. } = &item.body else {
            panic!()
        };
        let anchor = held(anchor_id).head.operation_id;
        let body = edit_sketch(item.body.clone(), 100.0, 600.0, changes).unwrap();
        let head = item.head.operation_id;
        note.submit(marks(
            vec![MarkMutation::SetCompanionItem {
                mutation: CompanionMutation {
                    id: sketch.clone(),
                    base: base(&head),
                    tombstone: false,
                    body,
                },
            }],
            vec![head, anchor],
        ))
        .unwrap();
    };
    let all = |transform: Affine| -> Vec<SketchChange> {
        drawn
            .iter()
            .map(|s| SketchChange::Transform {
                index: s.index,
                piece: None,
                transform: transform.clone(),
            })
            .collect()
    };
    store(all(by(0.0, 10.0)));
    // The worst a lasso writes: every stroke turned, resized and restyled, after an earlier gesture.
    let (sin, cos) = (0.3f64.sin() * 1.1, 0.3f64.cos() * 1.1);
    let mut turned = all(Affine {
        a: cos,
        b: sin,
        c: -sin,
        d: cos,
        tx: 12.3,
        ty: -45.6,
    });
    turned.extend(drawn.iter().map(|s| SketchChange::Restyle {
        index: s.index,
        piece: None,
        brush: Brush::plain(BrushFamily::Pen, BrushSize::Large, InkColour::Red),
    }));
    store(turned);
    assert_eq!(
        synth_at(&held(&sketch).body, 100.0, 600.0).strokes.len(),
        1545
    );
    // And an eraser that cuts every one of them, from the drawing as made.
    let cuts = drawn
        .iter()
        .map(|s| SketchChange::Replace {
            index: s.index,
            piece: None,
            pieces: halves(s),
        })
        .collect();
    let cut = edit_sketch(original, 100.0, 600.0, cuts).unwrap();
    let item = held(&sketch);
    let CompanionBody::Sketch { anchor_id, .. } = &item.body else {
        panic!()
    };
    let head = item.head.operation_id;
    note.submit(marks(
        vec![MarkMutation::SetCompanionItem {
            mutation: CompanionMutation {
                id: sketch.clone(),
                base: base(&head),
                tombstone: false,
                body: cut,
            },
        }],
        vec![head, held(anchor_id).head.operation_id],
    ))
    .unwrap();
    assert_eq!(
        synth_at(&held(&sketch).body, 100.0, 600.0).strokes.len(),
        2 * 1545
    );
}

#[test]
fn the_companion_cannot_undo_the_owners_removal_or_move_an_edited_sketchs_anchor() {
    let (_root, _lib, request, note) = new_note("Sketch", NoteKind::Note);
    let (_, sketch) = keep(&note, &request, &run(TREE, 40));
    let anchor = note
        .snapshot()
        .unwrap()
        .companion_items
        .into_iter()
        .find(|v| matches!(v.body, CompanionBody::Anchor { .. }))
        .unwrap()
        .id;
    let held = |id: &MarkId| {
        let s = note.snapshot().unwrap();
        s.companion_items.into_iter().find(|v| &v.id == id).unwrap()
    };
    let set = |id: &MarkId, body: CompanionBody, tombstone: bool| {
        let head = held(id).head.operation_id;
        let mut deps = vec![head.clone()];
        deps.push(match id == &anchor {
            true => request.operation_id.clone(),
            false => held(&anchor).head.operation_id,
        });
        marks(
            vec![MarkMutation::SetCompanionItem {
                mutation: CompanionMutation {
                    id: id.clone(),
                    base: base(&head),
                    tombstone,
                    body,
                },
            }],
            deps,
        )
    };
    let retargeted = |mut body: CompanionBody| {
        let CompanionBody::Anchor {
            target: AnchorTarget::Canvas { x, .. },
        } = &mut body
        else {
            panic!()
        };
        *x += 1.0;
        body
    };
    // Its own removal is its own to take back.
    let body = held(&sketch).body;
    note.submit_agent(set(&sketch, body.clone(), true)).unwrap();
    note.submit_agent(set(&sketch, body.clone(), false))
        .unwrap();
    // The owner's is not, neither directly nor by removing the item again first.
    note.submit(set(&sketch, body.clone(), true)).unwrap();
    for tombstone in [false, true] {
        assert!(
            note.submit_agent(set(&sketch, body.clone(), tombstone))
                .is_err()
        );
    }
    note.submit(set(&sketch, body.clone(), false)).unwrap();

    let edited = edit_sketch(
        body,
        100.0,
        600.0,
        vec![SketchChange::Replace {
            index: 0,
            piece: None,
            pieces: vec![],
        }],
    )
    .unwrap();
    note.submit(set(&sketch, edited.clone(), false)).unwrap();
    let target = held(&anchor).body;
    for (body, tombstone) in [(target.clone(), true), (retargeted(target.clone()), false)] {
        assert!(note.submit_agent(set(&anchor, body, tombstone)).is_err());
    }
    // Once the owner removes the sketch, the anchor holds nothing of theirs.
    note.submit(set(&sketch, edited, true)).unwrap();
    note.submit_agent(set(&anchor, target, true)).unwrap();
}

/// A freehand drawing with blank page above and below it.
const KITE: &str = r#"{"frame":"freehand","skeleton":{"parts":["sail","string"]},"steps":[{"show":["p0"],"caption":"The sail."},{"show":["p1"],"caption":"The string."}],"strokes":[{"part":0,"pts":[50,30,70,45,50,60,30,45,50,30]},{"part":0,"pts":[50,30,50,60]},{"part":1,"pts":[50,60,56,66,48,70,54,74]}]}"#;

#[test]
fn a_freehand_drawing_draws_each_stroke_as_it_closes_and_is_stored_trimmed() {
    // Cut anywhere, the plan arrives first and each stroke as soon as its object closes.
    let sketcher = InkSketcher::new(request()).unwrap();
    let mut events = vec![];
    let mut after = vec![];
    for (i, byte) in KITE.bytes().enumerate() {
        for event in unnamed(sketcher.feed(vec![byte])) {
            after.push(KITE[..=i].matches(r#"{"part""#).count());
            events.push(event);
        }
    }
    assert!(matches!(events[0], SketchEvent::SkeletonReady { .. }));
    assert_eq!(after, [0, 1, 2, 3]);
    assert!(
        matches!(&events[1], SketchEvent::Step { step: 1, caption, .. } if caption == "The sail.")
    );
    assert!(matches!(events[2], SketchEvent::Callout { step: 1, .. }));
    assert!(matches!(events[3], SketchEvent::Step { step: 2, .. }));
    events.extend(sketcher.finish());
    let live = strokes(&events);
    assert_eq!(live.iter().map(|s| s.part).collect::<Vec<_>>(), [0, 0, 1]);
    assert_eq!(drawn(&run(KITE, KITE.len())), drawn(&events));
    let SketchEvent::SkeletonReady { bounds: square } = events[0].clone() else {
        panic!()
    };
    assert_eq!((square.width, square.height), (900.0, 900.0));

    // The record draws the same strokes, moved up and centred, in a box no taller than they are.
    let rec = record(&events);
    let synth = synth_at(&rec, 100.0, 600.0);
    assert_eq!(synth.captions, ["The sail.", "The string."]);
    assert_eq!(synth.strokes.len(), live.len());
    let (from, to) = (points(&live[0])[0], points(&synth.strokes[0])[0]);
    let (dx, dy) = (to[0] - from[0], to[1] - from[1]);
    assert!((dy + 270.0).abs() < 0.1, "{dy}");
    for (a, b) in live.iter().zip(&synth.strokes) {
        let (a, b) = (points(a), points(b));
        assert_eq!(a.len(), b.len());
        for (a, b) in a.iter().zip(&b) {
            assert!((a[0] + dx - b[0]).abs() < 0.05 && (a[1] + dy - b[1]).abs() < 0.05);
        }
    }
    let b = synth.bounds;
    assert!((b.y - (600.0 + BELOW_ANCHOR as f32)).abs() < 0.1);
    assert!((b.height - 396.0).abs() < 1.0, "{}", b.height);
    assert!((b.x + b.width / 2.0 - 800.0).abs() < 0.1, "{b:?}");
    for p in synth.strokes.iter().flat_map(points) {
        assert!(p[1] > b.y - 3.0 && p[1] < b.y + b.height + 3.0, "{p:?}");
    }

    // The owner's edits are kept in the record as for any other sketch.
    let moved = edit_sketch(
        rec.clone(),
        100.0,
        600.0,
        vec![SketchChange::Transform {
            index: 2,
            piece: None,
            transform: by(0.0, 200.0),
        }],
    )
    .unwrap();
    let after = synth_at(&moved, 100.0, 600.0);
    shifted(&synth.strokes[2], &after.strokes[2], 0.0, 200.0);
    assert!(after.bounds.height > b.height);
}

#[test]
fn a_freehand_drawing_over_budget_is_refused_whole() {
    let kite = |from: &str, to: &str| KITE.replace(from, to);
    let many = |one: &str, n: usize| vec![one; n].join(",");
    let stroke = r#"{"part":1,"pts":[1,1,2,2]}"#;
    let long = format!(r#"{{"part":1,"pts":[{}]}}"#, many("1,1", 25));
    let first = r#"{"part":0,"pts":[50,30,50,60]}"#;
    for (item, why) in [
        (kite(first, r#"{"part":2,"pts":[1,1]}"#), "does not exist"),
        (kite(first, r#"{"part":0,"pts":[1,1,2]}"#), "pair up"),
        (kite(first, &long), "too many points"),
        (kite(first, &many(stroke, 41)), "too many strokes"),
        (
            kite(r#""sail","string""#, &many(r#""a""#, 11)),
            "too many parts",
        ),
    ] {
        // Whole or as it arrives, the refusal ends it.
        for chunk in [7, item.len()] {
            let events = run(&item, chunk);
            assert!(
                matches!(events.last(), Some(SketchEvent::Refused { reason }) if reason.contains(why)),
                "{why}: {:?}",
                events.last()
            );
        }
    }
    let full = kite(first, &many(stroke, 38));
    assert_eq!(strokes(&run(&full, 64)).len(), 40);
    // Cut off, it is refused too, whatever it had drawn.
    assert!(refusal(&KITE[..KITE.len() - 2]).contains("shape"));

    // With the strokes ahead of the steps nothing draws early, and nothing is lost.
    let early = r#"{"frame":"freehand","strokes":[{"part":0,"pts":[0,0,100,100]}],"skeleton":{"parts":["a"]}}"#;
    let sketcher = InkSketcher::new(request()).unwrap();
    assert!(unnamed(sketcher.feed(early.into())).is_empty());
    assert_eq!(strokes(&sketcher.finish()).len(), 1);
}

#[test]
fn stored_obstacles_and_synth_version_reproduce_initial_layout() {
    // First draw with no obstacles to find where the callout lands, then place an obstacle directly on it.
    let item = r#"{"frame":"graph","skeleton":{"shape":"chain","nodes":["alpha","beta"],"edges":[[0,1]]},"steps":[{"show":["n0","e0","n1"],"caption":"Flow."}],"callouts":[{"kind":"note","of":["n0"],"label":"entry","step":1}]}"#;
    let clear = run(item, item.len());
    let clear_strokes = strokes(&clear);
    let callout_samples = decode_samples(clear_strokes.last().unwrap().samples.clone()).unwrap();
    let min_x = callout_samples
        .x
        .iter()
        .copied()
        .fold(f32::INFINITY, f32::min);
    let max_x = callout_samples
        .x
        .iter()
        .copied()
        .fold(f32::NEG_INFINITY, f32::max);
    let min_y = callout_samples
        .y
        .iter()
        .copied()
        .fold(f32::INFINITY, f32::min);
    let max_y = callout_samples
        .y
        .iter()
        .copied()
        .fold(f32::NEG_INFINITY, f32::max);

    let mut req = request();
    let wall = SketchRect {
        x: min_x - 10.0,
        y: min_y - 10.0,
        width: (max_x - min_x) + 20.0,
        height: (max_y - min_y) + 20.0,
    };
    let far = SketchRect {
        x: 50_000.0,
        y: 50_000.0,
        width: 20.0,
        height: 20.0,
    };
    req.obstacles = vec![wall.clone(), far];
    let sketcher = InkSketcher::new(req.clone()).unwrap();
    let mut events = sketcher.feed(item.as_bytes().to_vec());
    events.extend(sketcher.finish());
    let drawn = strokes(&events);
    let rec = record(&events);

    let CompanionBody::Sketch {
        synth_version,
        obstacles,
        ..
    } = &rec
    else {
        panic!()
    };
    assert_eq!(*synth_version, SKETCH_SYNTH_VERSION);
    // Distant obstacles are filtered out; the nearby obstacle is stored anchor-relative.
    assert_eq!(obstacles.len(), 1);
    assert!((obstacles[0].x - (wall.x - req.column_x)).abs() < 1e-3);
    assert!((obstacles[0].y - (wall.y - req.anchor_y)).abs() < 1e-3);

    // Re-synthesizing at the original anchor reproduces every stroke identically (and differs from obstacle-free draw).
    let synth = synthesize_sketch(rec.clone(), req.column_x, req.anchor_y).unwrap();
    assert_eq!(synth.strokes.len(), drawn.len());
    for (a, b) in synth.strokes.iter().zip(&drawn) {
        assert_eq!(a.samples, b.samples);
    }
    assert_ne!(
        synth.strokes.last().unwrap().samples,
        clear_strokes.last().unwrap().samples
    );

    // Anchor-relative synthesis at (0, 0) shifts by (-column_x, -anchor_y) while keeping the exact same avoidance.
    let rel = synthesize_sketch(rec, 0.0, 0.0).unwrap();
    shifted(
        rel.strokes.last().unwrap(),
        drawn.last().unwrap(),
        req.column_x,
        req.anchor_y,
    );
}

#[test]
fn unversioned_sketch_json_deserializes_with_defaults() {
    let legacy = serde_json::json!({
        "Sketch": {
            "anchor_id": "a1",
            "item_json": r#"{"frame":"graph","skeleton":{"shape":"chain","nodes":["a"],"edges":[]},"steps":[{"show":["n0"],"caption":"One."}],"callouts":[]}"#,
            "seed": 7,
            "column_width": 1200.0,
            "offset_x": 0.0,
            "offset_y": 0.0,
            "clusters": [],
            "captions": ["One."]
        }
    });
    let body: CompanionBody = serde_json::from_value(legacy).unwrap();
    let CompanionBody::Sketch {
        synth_version,
        obstacles,
        ..
    } = &body
    else {
        panic!()
    };
    assert_eq!(*synth_version, 0);
    assert!(obstacles.is_empty());
    assert_eq!(style_of(&body), SketchStyle::Boxed);
    let synth = synthesize_sketch(body, 100.0, 600.0).unwrap();
    assert!(!synth.strokes.is_empty());
}

/// How long a sketch takes to play with `pens`, in ms.
fn playback_ms(strokes: &[SketchStroke], pens: u32) -> u32 {
    let beats: Vec<SketchBeat> = strokes
        .iter()
        .map(|s| SketchBeat {
            lane: s.lane,
            step: s.step,
            delay_ms: s.delay_ms,
            duration_ms: *decode_samples(s.samples.clone())
                .unwrap()
                .elapsed_ms
                .last()
                .unwrap(),
            arrived_ms: 0,
        })
        .collect();
    let pace = SketchPace {
        pens,
        by_step: true,
    };
    sketch_starts(beats.clone(), pace)
        .iter()
        .zip(&beats)
        .map(|(start, b)| start + b.delay_ms + b.duration_ms)
        .max()
        .unwrap_or(0)
}

#[test]
fn the_prompts_diagrams_play_within_their_budgets() {
    let prompt = String::from_utf8(ink_prompt().bytes).unwrap();
    let examples: Vec<&str> = prompt
        .lines()
        .filter(|l| l.starts_with("{\"frame\"") && !l.contains("freehand"))
        .collect();
    // (one pen before the pauses were shortened, the most three pens may take)
    let budgets = [
        ("graph", 4047, 2200),
        ("table", 5729, 2600),
        ("sequence", 5834, 2800),
        ("axes", 8341, 3800),
    ];
    assert_eq!(examples.len(), budgets.len());
    for (example, (name, before, most)) in examples.into_iter().zip(budgets) {
        let all = strokes(&run(example, 17));
        let (one, three) = (playback_ms(&all, 1), playback_ms(&all, sketch_pens()));
        println!("{name}: 1 pen {one} ms, 3 pens {three} ms (was {before})");
        assert!(one * 100 <= before * 85, "{name}: {one}");
        assert!(three <= most, "{name}: {three}");
    }
}

#[test]
fn elements_and_freehand_parts_keep_to_one_lane_and_marks_to_the_first() {
    let lanes =
        |events: &[SketchEvent]| -> Vec<u32> { strokes(events).iter().map(|s| s.lane).collect() };
    let events = run(TREE, 64);
    // One element (a node with its label) is one `part` pair, so lanes change only between parts.
    for pair in strokes(&events).windows(2) {
        assert!(pair[0].lane < 3);
        if pair[0].part == pair[1].part {
            assert_eq!(pair[0].lane, pair[1].lane);
        }
    }
    let mut used = lanes(&events);
    used.sort();
    used.dedup();
    assert_eq!(used, [0, 1, 2]);
    assert_eq!(lanes(&run(KITE, 64)), [0, 0, 1]);
    // A table's ruling and a plot's hatching are many separate lines: the hands take them in turn.
    let ruled = lanes(&run(&item("grid", TABLE, &["n0"], "[]"), 64));
    assert_eq!(ruled[..7], [0, 1, 2, 0, 1, 2, 0]);
    let hatched: Vec<u32> = strokes(&run(&item("axes", PLOTTED, &["r0"], "[]"), 64))
        .iter()
        .filter(|s| s.brush.custom_ink.is_some() && s.part > 0)
        .take(6)
        .map(|s| s.lane)
        .collect();
    assert!(
        hatched.windows(2).all(|pair| pair[1] == (pair[0] + 1) % 3),
        "{hatched:?}"
    );
    let marked = SketchRequest {
        clusters: maths(),
        ..request()
    };
    let note = item(
        "canvas_anchor",
        r#"{"marks":[1]}"#,
        &["m1"],
        r#"[{"kind":"strike","of":["m1"],"label":"","step":1},{"kind":"note","of":["m1"],"label":"no","step":1}]"#,
    );
    assert!(lanes(&run_with(marked, &note, 64)).iter().all(|l| *l == 0));
    // What the eraser leaves stays with its hand.
    let rec = record(&run(TREE, 64));
    let before = synth_at(&rec, 0.0, 0.0).strokes;
    let n = before.iter().position(|s| s.lane == 2).unwrap();
    let cut = edit_sketch(
        rec,
        0.0,
        0.0,
        vec![SketchChange::Replace {
            index: n as u32,
            piece: None,
            pieces: halves(&before[n]),
        }],
    )
    .unwrap();
    let after = synth_at(&cut, 0.0, 0.0).strokes;
    assert_eq!((after[n].lane, after[n + 1].lane), (2, 2));
}

#[test]
fn circles_and_ellipses_are_one_stroke_each_and_stream_like_any_other() {
    let item = r#"{"frame":"freehand","skeleton":{"parts":["wheel","rim","spoke"]},"steps":[],"strokes":[{"part":0,"circle":[30,60,20]},{"part":1,"ellipse":[70,60,20,10,30]},{"part":2,"pts":[30,39,70,20]}]}"#;
    // No steps at all still draws each stroke as its object closes, and as one step.
    let sketcher = InkSketcher::new(request()).unwrap();
    let mut events = vec![];
    let mut after = vec![];
    for (i, byte) in item.bytes().enumerate() {
        for event in unnamed(sketcher.feed(vec![byte])) {
            after.push(item[..=i].matches(r#"{"part""#).count());
            events.push(event);
        }
    }
    assert_eq!(after, [0, 1, 2, 3]);
    events.extend(sketcher.finish());
    let live = strokes(&events);
    assert_eq!(live.len(), 3);
    assert!(live.iter().all(|s| s.step == 1));
    assert_eq!(live.iter().map(|s| s.lane).collect::<Vec<_>>(), [0, 1, 2]);
    assert_eq!(drawn(&run(item, item.len())), drawn(&events));
    // The wheel is 20 page units, 9 canvas units each, round its centre.
    let wheel = Rect::around(
        &points(&live[0])
            .iter()
            .map(|p| [p[0].into(), p[1].into()])
            .collect::<Vec<_>>(),
    );
    assert!((wheel.width() - 360.0).abs() < 8.0 && (wheel.height() - 360.0).abs() < 8.0);
    // The spoke starts a page unit off the wheel, and is drawn from the wheel itself.
    let start = points(&live[2])[0];
    let c = wheel.centre();
    let from_rim = distance(c, [start[0].into(), start[1].into()]) - 180.0;
    assert!(from_rim.abs() < 4.0, "{from_rim}");
    // The record keeps the shapes and draws the same strokes.
    let rec = record(&events);
    let CompanionBody::Sketch {
        item_json,
        synth_version,
        ..
    } = &rec
    else {
        panic!()
    };
    assert_eq!(*synth_version, 2);
    assert!(item_json.contains(r#"{"part":0,"circle":[30.0,60.0,20.0]}"#));
    assert!(item_json.contains(r#"{"part":1,"ellipse":[70.0,60.0,20.0,10.0,30.0]}"#));
    let synth = synth_at(&rec, 100.0, 600.0);
    assert_eq!(synth.strokes.len(), 3);
    for (a, b) in live.iter().zip(&synth.strokes) {
        assert_eq!(points(a).len(), points(b).len());
    }
}

#[test]
fn a_shape_with_no_size_or_off_the_page_refuses_the_drawing_and_the_rest_is_clamped() {
    let with = |stroke: &str| {
        format!(
            r#"{{"frame":"freehand","skeleton":{{"parts":["a"]}},"steps":[],"strokes":[{stroke}]}}"#
        )
    };
    for (stroke, why) in [
        (r#"{"part":0,"circle":[50,50,0]}"#, "no size"),
        (r#"{"part":0,"circle":[50,50,-4]}"#, "no size"),
        (r#"{"part":0,"circle":[130,50,20]}"#, "off the page"),
        // Only their boxes reach the corner.
        (r#"{"part":0,"circle":[-7,-7,8]}"#, "off the page"),
        (r#"{"part":0,"ellipse":[-10,-10,20,2,135]}"#, "off the page"),
        (r#"{"part":0,"ellipse":[50,-30,40,10,0]}"#, "off the page"),
        (r#"{"part":0,"ellipse":[50,50,10,0,0]}"#, "no size"),
        (r#"{"part":0,"circle":[50,50]}"#, "shape"),
        (r#"{"part":0}"#, "shape"),
        (r#"{"part":0,"pts":[1,1],"circle":[50,50,4]}"#, "shape"),
    ] {
        assert!(refusal(&with(stroke)).contains(why), "{stroke}");
    }
    // Pointed at the corner, or nearer to it, they reach the page.
    for on in [
        r#"{"part":0,"ellipse":[-10,-10,20,2,45]}"#,
        r#"{"part":0,"circle":[-7,-7,10]}"#,
    ] {
        record(&run(&with(on), 9));
    }
    // Stood on end, the same ellipse reaches the page.
    record(&run(&with(r#"{"part":0,"ellipse":[50,-30,40,10,90]}"#), 9));
    let big = run(&with(r#"{"part":0,"circle":[104,50,900]}"#), 9);
    let CompanionBody::Sketch { item_json, .. } = record(&big) else {
        panic!()
    };
    assert!(item_json.contains("[100.0,50.0,50.0]"), "{item_json}");
    // Shapes count towards the stroke budget.
    let many = vec![r#"{"part":0,"circle":[50,50,5]}"#; 41].join(",");
    assert!(refusal(&with(&many)).contains("too many strokes"));
}

/// The headers sent for `item` fed `chunk` bytes at a time, none after `SkeletonReady` or `Refused`.
fn headers(item: &[u8], chunk: usize) -> Vec<(String, String, Vec<String>)> {
    let sketcher = InkSketcher::new(request()).unwrap();
    let mut events: Vec<_> = item
        .chunks(chunk)
        .flat_map(|c| sketcher.feed(c.to_vec()))
        .collect();
    let fed = events.len();
    events.extend(sketcher.finish());
    let mut out = vec![];
    let mut over = false;
    for (i, event) in events.into_iter().enumerate() {
        match event {
            SketchEvent::Header {
                frame,
                label,
                parts,
            } => {
                assert!(!over && i < fed, "a late header: {label} {parts:?}");
                out.push((frame, label, parts));
            }
            SketchEvent::SkeletonReady { .. } | SketchEvent::Refused { .. } => over = true,
            _ => {}
        }
    }
    assert!(out.windows(2).all(|w| w[0] != w[1]), "repeated: {out:?}");
    out
}

fn header(frame: &str, label: &str, parts: &[&str]) -> (String, String, Vec<String>) {
    let parts = parts.iter().map(|p| p.to_string()).collect();
    (frame.into(), label.into(), parts)
}

/// The last header of an item, the same however the item is cut.
fn named_as(item: &str) -> Option<(String, String, Vec<String>)> {
    let last = headers(item.as_bytes(), 1).pop();
    for chunk in [2, 3, 7, 64, item.len()] {
        assert_eq!(
            headers(item.as_bytes(), chunk).pop(),
            last,
            "{chunk}: {item}"
        );
    }
    last
}

#[test]
fn every_prompt_example_is_named_before_it_is_drawn() {
    let prompt = String::from_utf8(ink_prompt().bytes).unwrap();
    let examples: Vec<&str> = prompt
        .lines()
        .filter(|l| l.starts_with("{\"frame\""))
        .collect();
    let want = [
        header("graph", "Tree", &["f(3)", "f(2)", "f(1)", "f(1)", "f(0)"]),
        header("grid", "Table", &["stack", "queue"]),
        header("grid", "Sequence", &["browser", "server", "db"]),
        header("axes", "Plot", &["items n", "work"]),
        header("freehand", "Freehand sketch", &["canopy", "handle"]),
        header("freehand", "Freehand sketch", &["body", "tail", "eye"]),
    ];
    assert_eq!(examples.len(), want.len());
    for (example, want) in examples.iter().zip(want) {
        assert_eq!(named_as(example), Some(want), "{example}");
    }
    // The names come one at a time, each once it is whole.
    let grown: Vec<usize> = headers(examples[0].as_bytes(), 1)
        .iter()
        .map(|h| h.2.len())
        .collect();
    assert_eq!(grown, [0, 0, 1, 2, 3, 4, 5]);
    for (frame, item) in full_items() {
        let last = named_as(&item).unwrap_or_else(|| panic!("{frame} is not named"));
        let count = match frame {
            "graph" | "sequence" => 9,
            "table" => 3,
            "axes" => 2,
            _ => 0,
        };
        assert_eq!(last.2.len(), count, "{frame}: {last:?}");
    }
}

#[test]
fn each_frame_and_shape_has_its_words() {
    for (frame, skeleton, label) in [
        ("graph", r#"{"nodes":[]}"#, "Diagram"),
        ("graph", r#"{"shape":"layers"}"#, "Flow diagram"),
        ("graph", r#"{"shape":"chain"}"#, "Flow diagram"),
        ("graph", r#"{"shape":"tree"}"#, "Tree"),
        ("graph", r#"{"shape":"ring"}"#, "Cycle"),
        ("grid", r#"{"cols":2,"rows":2}"#, "Diagram"),
        ("grid", r#"{"lanes":[],"messages":[]}"#, "Sequence"),
        ("grid", r#"{"cols":2,"rows":2,"cells":[]}"#, "Table"),
        ("axes", "{}", "Plot"),
        ("freehand", r#"{"parts":[]}"#, "Freehand sketch"),
        ("canvas_anchor", r#"{"marks":[1]}"#, "Marks on your writing"),
    ] {
        let item = format!(r#"{{"frame":"{frame}","skeleton":{skeleton}}}"#);
        assert_eq!(named_as(&item), Some(header(frame, label, &[])), "{item}");
    }
}

#[test]
fn a_header_survives_any_cut_and_never_shows_half_a_name() {
    let item = r#"{"frame":"graph","skeleton":{"shape":"chain","nodes":["a \"b\" π","","c\u00e9, ]}"],"edges":[[0,1]]}}"#;
    let want = header("graph", "Flow diagram", &["a \"b\" π", "ce, ]}"]);
    assert_eq!(named_as(item), Some(want.clone()));
    for cut in 0..=item.len() {
        let sketcher = InkSketcher::new(request()).unwrap();
        for part in [&item.as_bytes()[..cut], &item.as_bytes()[cut..]] {
            for event in sketcher.feed(part.to_vec()) {
                let SketchEvent::Header { parts, .. } = event else {
                    panic!("{cut}: {event:?}");
                };
                assert!(parts.iter().all(|p| want.2.contains(p)), "{cut}: {parts:?}");
            }
        }
    }
    // The frame may come last, after the skeleton has closed.
    let late = r#"```json
{"skeleton":{"cells":["","x","y","1"],"rows":2,"cols":3},"frame":"grid"}
```"#;
    assert_eq!(named_as(late), Some(header("grid", "Table", &["x", "y"])));
    assert_eq!(headers(late.as_bytes(), 1).len(), 1);
    // `cols` after `cells`: no names until it is whole.
    let item = r#"{"frame":"grid","skeleton":{"cells":["","x","y","1"],"cols":3 ,"rows":2}}"#;
    let sent = headers(item.as_bytes(), 1);
    let parts: Vec<usize> = sent.iter().map(|h| h.2.len()).collect();
    assert_eq!((sent[0].1.as_str(), parts), ("Diagram", vec![0, 0, 2]));
    // Nothing follows the skeleton, not even a second one.
    let item = r#"{"frame":"graph","skeleton":{"nodes":["a"]},"steps":[],"skeleton":{"shape":"tree","nodes":["b"]}}"#;
    assert_eq!(named_as(item), Some(header("graph", "Diagram", &["a"])));
}

#[test]
fn nothing_is_named_for_no_frame_junk_or_a_refused_item() {
    for item in [
        r#"{"frame":"none","skeleton":null,"steps":[],"callouts":[]}"#,
        r#"{"skeleton":{"nodes":["a"]},"frame":"pie"}"#,
        r#"{"refuse":true}"#,
        r#"["frame","graph",{"frame":"graph"}]"#,
        "sorry, I cannot \"draw\" that",
        "}}]]\"\\",
        "{\"frame\":",
    ] {
        assert_eq!(named_as(item), None, "{item}");
    }
    let junk: Vec<u8> = (0..=255).cycle().take(2000).collect();
    for start in [
        &b""[..],
        b"{\"frame\":\"graph\",\"skeleton\":{\"nodes\":[\"",
    ] {
        let item = [start, &junk[..]].concat();
        for chunk in [1, 7, item.len()] {
            headers(&item, chunk);
        }
    }
    let long = format!(r#"{{"frame":"graph"}}{}"#, " ".repeat(20_000));
    assert_eq!(headers(long.as_bytes(), long.len()), []);
    // Refused while still arriving: nothing more.
    let parts = serde_json::to_string(&["p"; 11]).unwrap();
    let item = format!(
        r#"{{"frame":"freehand","skeleton":{{"parts":{parts}}},"steps":[],"strokes":[{{}}]}}"#
    );
    assert!(headers(item.as_bytes(), 1).iter().all(|h| h.2.len() <= 9));
}

#[test]
fn a_sketch_asked_again_is_named_again() {
    let first = headers(TREE.as_bytes(), 5);
    assert!(first.len() > 2);
    assert_eq!(headers(TREE.as_bytes(), 5), first);
}

/// FNV-1a over everything a stroke is drawn by, so the pinned number is the same on every device.
fn fingerprint(events: &[SketchEvent]) -> u64 {
    let mut hash = 0xcbf2_9ce4_8422_2325_u64;
    for (samples, brush, step, part, delay, lane) in drawn(events) {
        let rest = format!("{brush:?} {step} {part} {delay} {lane}");
        for b in samples.iter().chain(rest.as_bytes()) {
            hash = (hash ^ u64::from(*b)).wrapping_mul(0x0100_0000_01b3);
        }
    }
    hash
}

/// The owner's edits name strokes by number, so the look stored sketches were made in may never change.
#[test]
fn boxed_diagrams_draw_exactly_the_strokes_they_always_did() {
    let mut seen = vec![("tree", fingerprint(&run(TREE, 64)))];
    for (name, item) in full_items() {
        let mut request = request();
        if name == "marks" {
            request.clusters = maths();
        }
        seen.push((name, fingerprint(&run_with(request, &item, 64))));
    }
    assert_eq!(
        seen,
        [
            ("tree", 5_146_843_027_369_040_382),
            ("graph", 17_058_028_293_666_988_843),
            ("table", 2_367_751_630_078_286_930),
            ("sequence", 12_141_504_515_164_772_411),
            ("axes", 18_015_493_443_288_593_044),
            ("marks", 11_244_504_371_440_097_035),
        ]
    );
}

fn quiet() -> SketchRequest {
    SketchRequest {
        clusters: maths(),
        style: SketchStyle::Quiet,
        ..request()
    }
}
fn style_of(record: &CompanionBody) -> SketchStyle {
    match record {
        CompanionBody::Sketch { style, .. } => *style,
        other => panic!("not a sketch: {other:?}"),
    }
}

#[test]
fn a_quiet_diagram_has_no_outlines_and_its_lines_keep_clear_of_its_words() {
    let shapes = ["tree", "chain", "ring", "layers"];
    let items = shapes.map(|s| {
        graph_item(
            s,
            &["Password", "Fresh salt", "Argon2id", "Stored hash", "ok"],
            "[[0,2],[1,2],[2,3],[3,4]]",
            "[]",
        )
    });
    for (shape, item) in shapes.iter().zip(items) {
        let parsed = parse_item(item.as_bytes()).unwrap();
        let l = lay_out(&parsed.skeleton, &quiet(), &[]).unwrap();
        let nodes = named(&l, 'n');
        for (i, a) in nodes.iter().enumerate() {
            assert!(a.paths.is_empty(), "{shape}: {} has an outline", a.name);
            let words = a.label.as_ref().unwrap().rect;
            for b in &nodes[..i] {
                assert_eq!(words.overlap(&b.rect), 0.0, "{shape}: nodes touch");
            }
            for e in named(&l, 'e') {
                for p in e.paths.iter().flat_map(|p| &p.points) {
                    assert!(!words.contains(*p), "{shape}: {} crosses a word", e.name);
                }
            }
        }
    }
}

#[test]
fn quiet_lines_are_thin_and_faint_and_words_and_callouts_are_not() {
    let events = run_with(quiet(), TREE, 64);
    let all = strokes(&events);
    let faint: Vec<_> = all
        .iter()
        .filter(|s| s.brush.custom_ink == Some(FAINT))
        .collect();
    assert_eq!(faint.len(), 4, "one line for each edge");
    for s in &faint {
        assert_eq!(s.brush.size, BrushSize::Small);
        assert_eq!(s.brush.look, Some(PenLook::Fineliner));
        assert!(!oklch_uses_theme_ink(FAINT), "it would draw as plain ink");
    }
    assert!(all.iter().any(|s| s.brush.custom_ink.is_none()));
    assert!(all.iter().any(|s| s.brush.custom_ink == Some(ACCENT)));
}

#[test]
fn a_sketch_keeps_the_look_it_was_made_in_through_storage_and_edits() {
    for (name, item) in full_items() {
        let events = run_with(quiet(), &item, 64);
        let rec = record(&events);
        let json = serde_json::to_string(&rec).unwrap();
        // Marks have one look, so nothing says they were asked for in another.
        let kept = if name == "marks" {
            SketchStyle::Boxed
        } else {
            SketchStyle::Quiet
        };
        assert_eq!(style_of(&rec), kept, "{name}");
        assert_eq!(json.contains("\"style\""), name != "marks", "{name}");
        assert_eq!(serde_json::from_str::<CompanionBody>(&json).unwrap(), rec);
        let again = synth_at(&rec, 100.0, 600.0);
        let first = strokes(&events);
        assert_eq!(again.strokes.len(), first.len(), "{name}");
        for (a, b) in again.strokes.iter().zip(&first) {
            assert_eq!((&a.samples, &a.brush), (&b.samples, &b.brush), "{name}");
        }
        let erase = vec![SketchChange::Replace {
            index: 0,
            piece: None,
            pieces: vec![],
        }];
        let edited = edit_sketch(rec, 100.0, 600.0, erase).unwrap();
        assert_eq!(style_of(&edited), kept, "{name}");
        assert_eq!(
            synth_at(&edited, 100.0, 600.0).strokes.len(),
            first.len() - 1
        );
    }
    // A boxed record is stored as it always was, so its operation keeps its bytes.
    let boxed = serde_json::to_string(&record(&run(TREE, 64))).unwrap();
    assert!(!boxed.contains("style"));
}

fn flowed(nodes: &[&str], edges: &str) -> layout::Layout {
    let item = graph_item("layers", nodes, edges, "[]");
    let parsed = parse_item(item.as_bytes()).unwrap();
    lay_out(&parsed.skeleton, &quiet(), &[]).unwrap()
}

#[test]
fn a_quiet_flow_says_what_each_line_is_by_its_shape() {
    let l = flowed(
        &[
            "Password",
            "Fresh salt",
            "Argon2id",
            "Stored hash",
            "Typed password",
            "Verify",
        ],
        "[[0,2],[1,2],[2,3],[3,5],[4,5]]",
    );
    let rect = |name: &str| l.element(name).unwrap().rect;
    let paths = |name: &str| &l.element(name).unwrap().paths;
    // What comes in partway sits under what came before, on the left, just above what uses it.
    assert!(rect("n4").y0 > rect("n3").y1 && rect("n4").y1 < rect("n5").y0);
    assert!((rect("n4").x0 - rect("n0").x0).abs() < 1.0);
    // Two things that combine curve in with no head; the rest are arrows.
    assert_eq!(
        [0, 1, 2, 3, 4].map(|e| paths(&format!("e{e}")).len()),
        [1, 1, 2, 2, 2]
    );
    // The next step goes straight down; the late one turns once, squarely.
    assert!(rect("e2").width() < 1.0);
    let turn = &paths("e4")[0].points;
    assert_eq!(turn.len(), 3);
    assert!(turn[0][0] == turn[1][0] && turn[1][1] == turn[2][1]);
    // What is used again later goes round everything it passes.
    assert!(rect("e3").x1 > rect("n4").x1.max(rect("n3").x1));
}

#[test]
fn a_quiet_flow_gives_each_kind_of_line_its_own_weight_and_sweeps_round_by_hand() {
    use layout::Role::{Plain, Return, Spine, Whisper};
    let item = graph_item(
        "layers",
        &[
            "Password",
            "Fresh salt",
            "Argon2id",
            "Stored hash",
            "Typed password",
            "Verify",
        ],
        "[[0,2],[1,2],[2,3],[3,5],[4,5]]",
        "[]",
    );
    let parsed = parse_item(item.as_bytes()).unwrap();
    let laid = |seed| lay_out(&parsed.skeleton, &SketchRequest { seed, ..quiet() }, &[]).unwrap();
    let l = laid(7);
    let roles: Vec<_> = named(&l, 'e').iter().map(|e| e.role).collect();
    assert_eq!(roles, [Whisper, Whisper, Spine, Return, Plain]);

    // Two fine faint curves; a faint turn, a step in the page's ink and a sweep in the pen's line, each with a head.
    let all = strokes(&run_with(quiet(), &item, 64));
    let drawn = |look, ink| {
        let same = |s: &&SketchStroke| s.brush.look == look && s.brush.custom_ink == ink;
        all.iter().filter(same).count()
    };
    assert_eq!(drawn(None, Some(FAINT)), 2);
    assert_eq!(drawn(Some(PenLook::Fineliner), Some(FAINT)), 2);
    assert_eq!(drawn(Some(PenLook::Fineliner), None), 2);
    assert_eq!(drawn(Some(PenLook::Ballpoint), None), 2);

    // The sweep never turns back up once it is over its shoulder, is nowhere ruled upright, and is the same only
    // for the same seed.
    let sweep = |l: &layout::Layout| l.element("e3").unwrap().paths.clone();
    let line = &sweep(&l)[0].points;
    assert!(line[4..].windows(2).all(|w| w[1][1] > w[0][1]), "{line:?}");
    assert!(line.windows(2).all(|w| w[1][0] != w[0][0]), "{line:?}");
    assert_eq!(line, &sweep(&laid(7))[0].points);
    assert_ne!(line, &sweep(&laid(8))[0].points);
    // Its head is open, and one side is longer than the other.
    let head = &sweep(&l)[1].points;
    assert!(distance(head[0], head[1]) > distance(head[2], head[1]) + 1.0);
}

#[test]
fn a_quiet_arrow_that_ends_a_bend_still_has_its_head() {
    let l = flowed(
        &["Seed", "Sprout", "Plant", "Fruit", "Water", "Pollen"],
        "[[0,1],[1,2],[2,3],[4,2],[5,3]]",
    );
    for e in named(&l, 'e') {
        let head = &e.paths[1].points;
        assert!(distance(head[0], head[2]) > 10.0, "{}: {head:?}", e.name);
    }
    // A line that reaches a word does not run on into the one that leaves it.
    let (into, out) = (l.element("e1").unwrap(), l.element("e2").unwrap());
    let end = into.paths[0].points.last().unwrap();
    assert!(out.paths[0].points[0][1] - end[1] > 10.0);
}

/// Every small graph a model might send: words never touch, and all of it fits the column.
#[test]
fn quiet_flows_of_any_shape_keep_their_words_apart_and_fit_the_column() {
    let names = [
        "Password",
        "ok",
        "Fresh salt",
        "Argon2id",
        "Typed password",
        "Verify",
        "log",
    ];
    let (mut state, mut flows, mut touches) = (1_u32, 0, 0);
    let mut next = |below: u32| {
        state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        (state >> 16) % below
    };
    for _ in 0..400 {
        let n = 3 + next(5) as usize;
        let mut edges = vec![];
        for to in 1..n {
            for from in 0..to {
                if next(n as u32) < 2 {
                    edges.push(format!("[{from},{to}]"));
                }
            }
        }
        let edges = format!("[{}]", edges.join(","));
        let parsed =
            parse_item(graph_item("layers", &names[..n], &edges, "[]").as_bytes()).unwrap();
        let Skeleton::Graph(graph) = &parsed.skeleton else {
            panic!()
        };
        let Some(l) = flow::flow(graph, 7, 100.0, 1400.0, 600.0, &[]) else {
            continue;
        };
        flows += 1;
        assert!(
            l.bounds.x0 > 99.0 && l.bounds.x1 < 1501.0,
            "{edges}: {:?}",
            l.bounds
        );
        let nodes = named(&l, 'n');
        for (i, a) in nodes.iter().enumerate() {
            for b in &nodes[..i] {
                assert_eq!(a.rect.overlap(&b.rect), 0.0, "{edges}: words touch");
            }
        }
        // A line may only meet the words it joins.
        let lines = named(&l, 'e');
        let touched = lines.iter().zip(&graph.edges).any(|(line, edge)| {
            let fine = line
                .paths
                .iter()
                .flat_map(|p| (0..=64).map(|k| geometry::along(&p.points, f64::from(k) / 64.0)));
            let others = (0..n).filter(|i| *i != edge.from && *i != edge.to);
            fine.into_iter()
                .any(|at| others.clone().any(|i| nodes[i].rect.contains(at)))
        });
        touches += usize::from(touched);
    }
    assert!(
        touches <= 11,
        "a line touched a word in {touches} of {flows}"
    );
    assert!(flows > 200, "only {flows} were laid out as flows");
}
