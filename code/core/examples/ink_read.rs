//! The core's ink reader as a process, for the companion's runner (`SyncrCompanionReplay --asks --reader`), which does not link the core.
//!
//! `ink_read --prompt` and `ink_read --schema` print the frozen bytes. Otherwise it reads one ink item as JSON lines on stdin,
//! `{"bytes":[…]}` for each chunk and `{"end":true}` last, and answers every line with one line: `{"events":[…]}`.
use serde_json::{Value, json};
use std::io::{BufRead, Write};
use syncr_core::{
    InkSketcher, MarkId, SketchEvent, SketchRequest, SketchStroke, ink_prompt, ink_schema, new_id,
};

fn event(event: SketchEvent) -> Value {
    let drawn =
        |kind: &str, strokes: &[SketchStroke]| json!({"kind": kind, "strokes": strokes.len()});
    match event {
        SketchEvent::Header {
            frame,
            label,
            parts,
        } => json!({"kind": "header", "frame": frame, "label": label, "parts": parts}),
        SketchEvent::SkeletonReady { .. } => json!({"kind": "skeletonReady"}),
        SketchEvent::Step { strokes, .. } => drawn("step", &strokes),
        SketchEvent::Callout { strokes, .. } => drawn("callout", &strokes),
        SketchEvent::Done { strokes, .. } => drawn("done", &strokes),
        SketchEvent::Refused { reason } => json!({"kind": "refused", "reason": reason}),
    }
}

fn main() {
    let mut out = std::io::stdout().lock();
    match std::env::args().nth(1).as_deref() {
        Some("--prompt") => return out.write_all(&ink_prompt().bytes).expect("stdout"),
        Some("--schema") => return out.write_all(&ink_schema().bytes).expect("stdout"),
        _ => {}
    }
    // The apps' column on an empty page: nothing to keep off.
    let sketcher = InkSketcher::new(SketchRequest {
        seed: 1,
        anchor_id: MarkId::from(new_id()),
        column_x: 100.0,
        column_width: 1400.0,
        anchor_y: 0.0,
        obstacles: vec![],
        clusters: vec![],
        style: syncr_core::SketchStyle::Boxed,
    })
    .expect("a finite column");
    for line in std::io::stdin().lock().lines() {
        let input: Value = serde_json::from_str(&line.expect("stdin")).expect("a JSON line");
        let events = match input.get("bytes") {
            Some(bytes) => sketcher.feed(serde_json::from_value(bytes.clone()).expect("bytes")),
            None => sketcher.finish(),
        };
        let events: Vec<Value> = events.into_iter().map(event).collect();
        writeln!(out, "{}", json!({ "events": events })).expect("stdout");
        out.flush().expect("stdout");
    }
}
