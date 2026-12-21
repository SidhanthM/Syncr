//! Dev only, never linked into an app: draws ink items from trial folders onto one sheet, to compare by eye.
//!
//!     cargo run --example sketch_trial -- --out DIR ARM_DIR...
//!
//! Each arm folder holds `<case>.json` files, a bare ink item or `{"text": "<the item>"}`. A stroke may give an SVG
//! path as `d` in place of `pts`; only this tool reads it.
use serde_json::{Value, json};
use std::{collections::BTreeSet, fmt::Write as _, fs, path::Path, process::Command};
use syncr_core::{
    InkSketcher, MarkId, SketchBeat, SketchEvent, SketchPace, SketchRequest, SketchStroke,
    decode_samples, new_id, sketch_pens, sketch_starts,
};

type P = [f64; 2];
/// The point budget of a stroke in an ink item.
const MAX_POINTS: usize = 24;
const CELL: f64 = 420.0;
const LABEL: f64 = 190.0;

struct Numbers<'a> {
    text: &'a [u8],
    at: usize,
}
impl Numbers<'_> {
    fn peek(&mut self) -> Option<u8> {
        while self
            .text
            .get(self.at)
            .is_some_and(|b| b.is_ascii_whitespace() || *b == b',')
        {
            self.at += 1;
        }
        self.text.get(self.at).copied()
    }
    fn number(&mut self) -> Option<f64> {
        self.peek()?;
        let from = self.at;
        let (mut dot, mut exponent) = (false, false);
        while let Some(&b) = self.text.get(self.at) {
            let sign = matches!(b, b'+' | b'-')
                && (self.at == from || matches!(self.text[self.at - 1], b'e' | b'E'));
            if b == b'.' && !dot && !exponent {
                dot = true;
            } else if matches!(b, b'e' | b'E') && !exponent && self.at > from {
                exponent = true;
            } else if !(b.is_ascii_digit() || sign) {
                break;
            }
            self.at += 1;
        }
        std::str::from_utf8(&self.text[from..self.at])
            .ok()?
            .parse()
            .ok()
    }
    /// An arc flag, which may run into the number after it.
    fn flag(&mut self) -> Option<bool> {
        let flag = match self.peek()? {
            b'0' => false,
            b'1' => true,
            _ => return None,
        };
        self.at += 1;
        Some(flag)
    }
    fn point(&mut self, origin: P) -> Option<P> {
        Some([origin[0] + self.number()?, origin[1] + self.number()?])
    }
}

fn bezier(points: &[P], t: f64) -> P {
    let mut p = points.to_vec();
    for level in (1..p.len()).rev() {
        for i in 0..level {
            p[i] = [0, 1].map(|k| p[i][k] + (p[i + 1][k] - p[i][k]) * t);
        }
    }
    p[0]
}

/// Points along an SVG arc (the endpoint form, converted as the SVG specification does), after `from`.
fn arc(from: P, to: P, radii: P, degrees: f64, large: bool, sweep: bool) -> Vec<P> {
    let (mut rx, mut ry) = (radii[0].abs(), radii[1].abs());
    if rx == 0.0 || ry == 0.0 || from == to {
        return vec![to];
    }
    let (sin, cos) = degrees.to_radians().sin_cos();
    let half = [(from[0] - to[0]) / 2.0, (from[1] - to[1]) / 2.0];
    let p = [
        cos * half[0] + sin * half[1],
        -sin * half[0] + cos * half[1],
    ];
    let grow = (p[0] / rx).powi(2) + (p[1] / ry).powi(2);
    if grow > 1.0 {
        (rx, ry) = (rx * grow.sqrt(), ry * grow.sqrt());
    }
    let below = (rx * p[1]).powi(2) + (ry * p[0]).powi(2);
    let mut scale = (((rx * ry).powi(2) - below) / below).max(0.0).sqrt();
    if large == sweep {
        scale = -scale;
    }
    let c = [scale * rx * p[1] / ry, -scale * ry * p[0] / rx];
    let centre = [
        cos * c[0] - sin * c[1] + (from[0] + to[0]) / 2.0,
        sin * c[0] + cos * c[1] + (from[1] + to[1]) / 2.0,
    ];
    let angle = |sign: f64| ((sign * p[1] - c[1]) / ry).atan2((sign * p[0] - c[0]) / rx);
    let start = angle(1.0);
    let mut turn = angle(-1.0) - start;
    if sweep && turn < 0.0 {
        turn += std::f64::consts::TAU;
    } else if !sweep && turn > 0.0 {
        turn -= std::f64::consts::TAU;
    }
    (1..=16)
        .map(|i| {
            let (s, k) = (start + turn * f64::from(i) / 16.0).sin_cos();
            [
                centre[0] + rx * k * cos - ry * s * sin,
                centre[1] + rx * k * sin + ry * s * cos,
            ]
        })
        .collect()
}

/// A path as polylines, one for each subpath. Reading stops at the first thing it cannot read.
fn flatten(d: &str) -> Vec<Vec<P>> {
    let mut n = Numbers {
        text: d.as_bytes(),
        at: 0,
    };
    let mut out: Vec<Vec<P>> = vec![];
    let (mut at, mut start, mut open) = ([0.0; 2], [0.0; 2], false);
    // The last control point, and whether it was a cubic's: what `S` and `T` mirror.
    let mut control: Option<(P, bool)> = None;
    let mut command = 0;
    while let Some(next) = n.peek() {
        if next.is_ascii_alphabetic() {
            command = next;
            n.at += 1;
        }
        let origin = if command.is_ascii_lowercase() {
            at
        } else {
            [0.0; 2]
        };
        let letter = command.to_ascii_uppercase();
        let mirrored = |cubic: bool| match control {
            Some((c, was)) if was == cubic => [2.0 * at[0] - c[0], 2.0 * at[1] - c[1]],
            _ => at,
        };
        let mut kept = None;
        let drawn = (|| -> Option<Vec<P>> {
            let curve = |points: &[P]| {
                (1..=8)
                    .map(|i| bezier(points, f64::from(i) / 8.0))
                    .collect()
            };
            Some(match letter {
                b'M' | b'L' => vec![n.point(origin)?],
                b'H' => vec![[origin[0] + n.number()?, at[1]]],
                b'V' => vec![[at[0], origin[1] + n.number()?]],
                b'C' | b'S' => {
                    let first = if letter == b'C' {
                        n.point(origin)?
                    } else {
                        mirrored(true)
                    };
                    let (second, end) = (n.point(origin)?, n.point(origin)?);
                    kept = Some((second, true));
                    curve(&[at, first, second, end])
                }
                b'Q' | b'T' => {
                    let mid = if letter == b'Q' {
                        n.point(origin)?
                    } else {
                        mirrored(false)
                    };
                    let end = n.point(origin)?;
                    kept = Some((mid, false));
                    curve(&[at, mid, end])
                }
                b'A' => {
                    let radii = n.point([0.0; 2])?;
                    let degrees = n.number()?;
                    let (large, sweep) = (n.flag()?, n.flag()?);
                    arc(at, n.point(origin)?, radii, degrees, large, sweep)
                }
                b'Z' => vec![start],
                _ => return None,
            })
        })();
        let Some(drawn) = drawn else { break };
        control = kept;
        let Some(&end) = drawn.last() else { break };
        if letter == b'M' {
            out.push(drawn);
            (start, open) = (end, true);
            // Further pairs after a move are lines.
            command = if command == b'm' { b'l' } else { b'L' };
        } else {
            if !open {
                out.push(vec![at]);
                open = true;
            }
            if let Some(line) = out.last_mut() {
                line.extend(drawn);
            }
            if letter == b'Z' {
                (open, command) = (false, 0);
            }
        }
        at = end;
    }
    out
}

/// At most `MAX_POINTS` of a polyline, evenly picked with both ends, on the page, as `pts`.
fn pts(line: &[P]) -> Vec<f64> {
    let n = line.len();
    let keep = n.min(MAX_POINTS);
    (0..keep)
        .map(|i| {
            if keep == n {
                i
            } else {
                (i * (n - 1) + (keep - 1) / 2) / (keep - 1)
            }
        })
        .flat_map(|i| line[i].map(|v| v.clamp(0.0, 100.0)))
        .collect()
}

/// An early trial arm named each part with its box, `[name, x, y, w, h]`, and gave points inside it: puts them on
/// the page. Says whether it did.
fn unboxed(item: &mut Value) -> bool {
    let Some(parts) = item["skeleton"]["parts"].as_array().cloned() else {
        return false;
    };
    if !parts.first().is_some_and(Value::is_array) {
        return false;
    }
    item["skeleton"]["parts"] = parts.iter().map(|p| p[0].clone()).collect();
    for stroke in item["strokes"].as_array_mut().into_iter().flatten() {
        let part = stroke["part"].as_u64().unwrap_or(0) as usize;
        let at = |k: usize| parts.get(part).and_then(|p| p[k].as_f64()).unwrap_or(0.0);
        for (i, v) in stroke["pts"]
            .as_array_mut()
            .into_iter()
            .flatten()
            .enumerate()
        {
            let axis = i % 2;
            *v = (at(1 + axis) + v.as_f64().unwrap_or(0.0) * at(3 + axis) / 100.0).into();
        }
    }
    true
}

/// The item in a case file, with any `d` strokes turned into `pts`, one stroke for each subpath.
fn item_of(file: &str) -> String {
    let wrapped = serde_json::from_str::<Value>(file)
        .ok()
        .filter(|v| v.get("frame").is_none())
        .and_then(|v| v["text"].as_str().map(str::to_string));
    let text = wrapped.unwrap_or_else(|| file.to_string());
    let body = match (text.find('{'), text.rfind('}')) {
        (Some(a), Some(b)) if a < b => &text[a..=b],
        _ => return text,
    };
    let Ok(mut item) = serde_json::from_str::<Value>(body) else {
        return text;
    };
    let moved = unboxed(&mut item);
    let Some(strokes) = item["strokes"].as_array_mut() else {
        return text;
    };
    if !moved && strokes.iter().all(|s| s.get("d").is_none()) {
        return text;
    }
    *strokes = std::mem::take(strokes)
        .into_iter()
        .flat_map(|stroke| match stroke["d"].as_str() {
            Some(d) => flatten(d)
                .iter()
                .map(|line| json!({"part": stroke["part"], "pts": pts(line)}))
                .collect(),
            None => vec![stroke],
        })
        .collect();
    item.to_string()
}

struct Drawn {
    lines: Vec<(Vec<P>, f64, bool)>,
    one_ms: u32,
    all_ms: u32,
}

fn draw(item: &str) -> Result<Drawn, String> {
    let sketcher = InkSketcher::new(SketchRequest {
        seed: 7,
        anchor_id: MarkId::from(new_id()),
        column_x: 0.0,
        column_width: 900.0,
        anchor_y: 0.0,
        obstacles: vec![],
        clusters: vec![],
        style: syncr_core::SketchStyle::Boxed,
    })
    .map_err(|e| e.to_string())?;
    let mut events: Vec<_> = item
        .as_bytes()
        .chunks(16)
        .flat_map(|chunk| sketcher.feed(chunk.to_vec()))
        .collect();
    events.extend(sketcher.finish());
    let mut strokes: Vec<SketchStroke> = vec![];
    for event in events {
        match event {
            SketchEvent::Step { strokes: s, .. }
            | SketchEvent::Callout { strokes: s, .. }
            | SketchEvent::Done { strokes: s, .. } => strokes.extend(s),
            SketchEvent::Refused { reason } => return Err(reason),
            SketchEvent::Header { .. } | SketchEvent::SkeletonReady { .. } => {}
        }
    }
    let (mut lines, mut beats) = (vec![], vec![]);
    for s in strokes {
        let samples = decode_samples(s.samples).map_err(|e| e.to_string())?;
        beats.push(SketchBeat {
            lane: s.lane,
            step: s.step,
            delay_ms: s.delay_ms,
            duration_ms: samples.elapsed_ms.last().copied().unwrap_or(0),
            arrived_ms: 0,
        });
        let pressure = samples.pressure.iter().map(|p| f64::from(*p)).sum::<f64>()
            / samples.pressure.len().max(1) as f64;
        let line = samples
            .x
            .iter()
            .zip(&samples.y)
            .map(|(x, y)| [f64::from(*x), f64::from(*y)])
            .collect();
        lines.push((line, pressure, s.brush.custom_ink.is_some()));
    }
    let total = |pens| {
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
    };
    Ok(Drawn {
        one_ms: total(1),
        all_ms: total(sketch_pens()),
        lines,
    })
}

fn escaped(text: &str) -> String {
    text.replace('&', "&amp;").replace('<', "&lt;")
}

/// One cell's ink, fitted to the cell whose top left corner is `corner`.
fn cell(svg: &mut String, drawn: &Drawn, corner: P) {
    let (mut low, mut high) = ([f64::MAX; 2], [f64::MIN; 2]);
    for p in drawn.lines.iter().flat_map(|l| &l.0) {
        low = [0, 1].map(|k| low[k].min(p[k]));
        high = [0, 1].map(|k| high[k].max(p[k]));
    }
    let room = CELL - 40.0;
    let scale = room / (high[0] - low[0]).max(high[1] - low[1]).max(1.0);
    for (line, pressure, accent) in &drawn.lines {
        let points: Vec<String> = line
            .iter()
            .map(|p| {
                let [x, y] = [0, 1].map(|k| corner[k] + 20.0 + (p[k] - low[k]) * scale);
                format!("{x:.1},{y:.1}")
            })
            .collect();
        let colour = if *accent { "#b97777" } else { "#222" };
        let _ = writeln!(
            svg,
            r#"<polyline fill="none" stroke="{colour}" stroke-width="{:.1}" stroke-linecap="round" stroke-linejoin="round" points="{}"/>"#,
            0.6 + 2.4 * pressure,
            points.join(" ")
        );
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args().skip(1);
    let (mut out, mut arms) = (None, vec![]);
    while let Some(arg) = args.next() {
        if arg == "--out" {
            out = args.next();
        } else {
            arms.push(arg);
        }
    }
    let (Some(out), false) = (out, arms.is_empty()) else {
        return Err("usage: sketch_trial --out DIR ARM_DIR...".into());
    };
    let out = Path::new(&out);
    fs::create_dir_all(out)?;
    let mut cases = BTreeSet::new();
    for arm in &arms {
        for entry in fs::read_dir(arm)? {
            let path = entry?.path();
            if path.extension().is_some_and(|e| e == "json")
                && let Some(name) = path.file_stem()
            {
                cases.insert(name.to_string_lossy().into_owned());
            }
        }
    }

    // Square, because the thumbnail that makes the PNG is square and crops the rest.
    let side = (LABEL + CELL * cases.len() as f64).max(30.0 + (CELL + 30.0) * arms.len() as f64);
    let mut svg = format!(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"{side}\" height=\"{side}\" font-family=\"sans-serif\" font-size=\"16\">\n<rect width=\"100%\" height=\"100%\" fill=\"#fff\"/>\n"
    );
    for (column, case) in cases.iter().enumerate() {
        let x = LABEL + CELL * column as f64 + 20.0;
        let _ = writeln!(svg, r#"<text x="{x}" y="20">{}</text>"#, escaped(case));
    }
    let mut times = serde_json::Map::new();
    for (row, arm) in arms.iter().enumerate() {
        let name = Path::new(arm)
            .file_name()
            .map_or(arm.clone(), |n| n.to_string_lossy().into_owned());
        let top = 30.0 + (CELL + 30.0) * row as f64;
        let _ = writeln!(
            svg,
            r#"<text x="8" y="{}">{}</text>"#,
            top + CELL / 2.0,
            escaped(&name)
        );
        let mut of_arm = serde_json::Map::new();
        for (column, case) in cases.iter().enumerate() {
            let Ok(file) = fs::read_to_string(Path::new(arm).join(format!("{case}.json"))) else {
                continue;
            };
            let x = LABEL + CELL * column as f64;
            let _ = writeln!(
                svg,
                r##"<rect x="{x}" y="{top}" width="{CELL}" height="{}" fill="none" stroke="#ddd"/>"##,
                CELL + 30.0
            );
            let (caption, record) = match draw(&item_of(&file)) {
                Ok(drawn) => {
                    cell(&mut svg, &drawn, [x, top]);
                    let strokes = drawn.lines.len();
                    (
                        format!(
                            "{strokes} strokes, {:.2} s / {} pens {:.2} s",
                            f64::from(drawn.one_ms) / 1000.0,
                            sketch_pens(),
                            f64::from(drawn.all_ms) / 1000.0
                        ),
                        json!({"strokes": strokes, "pen_1_ms": drawn.one_ms, "pen_n_ms": drawn.all_ms, "refused": null}),
                    )
                }
                Err(reason) => (
                    format!("refused: {reason}"),
                    json!({"strokes": 0, "pen_1_ms": 0, "pen_n_ms": 0, "refused": reason}),
                ),
            };
            let _ = writeln!(
                svg,
                r#"<text x="{}" y="{}" font-size="14">{}</text>"#,
                x + 10.0,
                top + CELL + 18.0,
                escaped(&caption)
            );
            of_arm.insert(case.clone(), record);
        }
        times.insert(name, of_arm.into());
    }
    svg.push_str("</svg>\n");
    let sheet = out.join("sheet.svg");
    fs::write(&sheet, svg)?;
    fs::write(
        out.join("times.json"),
        serde_json::to_string_pretty(&times)?,
    )?;
    // A picture of the sheet where this machine can make one.
    let made = Command::new("qlmanage")
        .args(["-t", "-s", &side.to_string(), "-o"])
        .arg(out)
        .arg(&sheet)
        .output();
    if made.is_ok_and(|o| o.status.success()) {
        let _ = fs::rename(out.join("sheet.svg.png"), out.join("sheet.png"));
    }
    println!("{}", sheet.display());
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_path_is_flattened_by_subpath_and_thinned_to_the_point_budget() {
        let lines = flatten("M10 10 h20v20 H10 z m40 0 10,10");
        assert_eq!(
            lines,
            [
                vec![
                    [10.0, 10.0],
                    [30.0, 10.0],
                    [30.0, 30.0],
                    [10.0, 30.0],
                    [10.0, 10.0]
                ],
                vec![[50.0, 10.0], [60.0, 20.0]],
            ]
        );
        // Every curve command ends where it says, and flags may run together.
        for (d, end) in [
            ("M0 0C0 10 10 10 10 0S20-10 20 0", [20.0, 0.0]),
            ("M0 0Q5 10 10 0t10 0", [20.0, 0.0]),
            ("M0 0a5 5 0 0110 0", [10.0, 0.0]),
            ("M.5.5l1e1-.5", [10.5, 0.0]),
        ] {
            let line = &flatten(d)[0];
            let last = line[line.len() - 1];
            assert!(
                (last[0] - end[0]).abs() + (last[1] - end[1]).abs() < 1e-9,
                "{d}: {last:?}"
            );
        }
        // A half circle swept clockwise on screen goes over the top.
        let over = &flatten("M0 0A5 5 0 0 1 10 0")[0];
        assert!(over.iter().any(|p| (p[1] + 5.0).abs() < 1e-9));
        let long: Vec<P> = (0..=200).map(|i| [f64::from(i), 0.0]).collect();
        let kept = pts(&long);
        assert_eq!((kept.len(), kept[0], kept[46]), (48, 0.0, 100.0));
        let item = item_of(
            r#"{"text":"{\"frame\":\"freehand\",\"skeleton\":{\"parts\":[\"a\"]},\"steps\":[],\"strokes\":[{\"part\":0,\"d\":\"M10 50 C 20 10 80 10 90 50\"}]}"}"#,
        );
        assert_eq!(draw(&item).map(|d| d.lines.len()), Ok(1));
        let item = item_of(
            r#"{"frame":"freehand","skeleton":{"parts":[["a",20,40,50,10]]},"strokes":[{"part":0,"pts":[0,0,100,100]}]}"#,
        );
        assert!(item.contains(r#""pts":[20.0,40.0,70.0,50.0]"#), "{item}");
    }
}
