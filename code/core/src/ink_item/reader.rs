//! Whole-JSON parser and sanitizer for the companion's ink item.
//!
//! Replaces the streaming byte scanner: items arrive in one ~200 ms burst and are parsed once with
//! `serde_json` in any key order. Minor formatting slips (overlong labels, diacritics, out-of-range
//! coordinates, stray callout refs) are normalized/clamped instead of discarding a valid diagram.
use super::{
    freehand::nearest,
    geometry::{distance, on_ellipse},
    glyphs,
};
use serde::{Deserialize, Serialize};

pub(crate) const MAX_NODES: usize = 9;
pub(crate) const MAX_EDGES: usize = 12;
pub(crate) const MAX_LABEL_CHARS: usize = 18;
pub(crate) const MAX_STEPS: usize = 5;
pub(crate) const MAX_CALLOUTS: usize = 4;
pub(crate) const MAX_CAPTION_CHARS: usize = 90;
/// The `freehand` frame's budgets: over any of them the item is refused whole.
pub(crate) const MAX_PARTS: usize = 10;
pub(crate) const MAX_STROKES: usize = 40;
pub(crate) const MAX_POINTS: usize = 24;
/// A diagram is under 2 KiB and a freehand drawing under 4; allow ample headroom for model whitespace.
pub(crate) const MAX_ITEM_BYTES: usize = 16 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Shape {
    Tree,
    Chain,
    Ring,
    Layers,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct Edge {
    pub from: usize,
    pub to: usize,
    #[serde(default)]
    pub curved: bool,
    #[serde(default)]
    pub label: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct Graph {
    pub shape: Shape,
    pub nodes: Vec<String>,
    pub edges: Vec<Edge>,
}

/// A table: `cells` are the labels in reading order; cells past the last one are empty.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct Cells {
    pub cols: usize,
    pub rows: usize,
    #[serde(default)]
    pub cells: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct Message {
    pub from: usize,
    pub to: usize,
    #[serde(default)]
    pub label: String,
}

/// A sequence: who takes part, and what passes between them, first to last.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct Lanes {
    pub lanes: Vec<String>,
    pub messages: Vec<Message>,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum CurveKind {
    Line,
    Exponential,
    Parabola,
    Log,
    Sine,
    Step,
    Bell,
    /// Straight lines through the item's own points.
    Points,
}
impl CurveKind {
    /// The parameters, all in the unit square, and what each is when the item leaves it out.
    pub fn defaults(self) -> &'static [f64] {
        match self {
            Self::Line => &[0.1, 0.9],
            Self::Exponential => &[0.05, 0.95],
            Self::Log => &[0.05, 0.9],
            Self::Parabola => &[0.5, 0.1, 0.9],
            Self::Sine => &[0.5, 0.4, 0.5],
            Self::Step => &[0.5, 0.2, 0.8],
            Self::Bell => &[0.5, 0.9, 0.6],
            Self::Points => &[],
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct Curve {
    pub kind: CurveKind,
    #[serde(default)]
    pub params: Vec<f64>,
    #[serde(default)]
    pub points: Vec<[f64; 2]>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct Point {
    pub x: f64,
    pub y: f64,
    #[serde(default)]
    pub label: String,
}

/// A stretch of the x axis, hatched up to curve `under`, or the whole height when that is -1.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct Region {
    pub x0: f64,
    pub x1: f64,
    pub under: i64,
    #[serde(default)]
    pub label: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct Axes {
    #[serde(default)]
    pub x: String,
    #[serde(default)]
    pub y: String,
    #[serde(default)]
    pub curves: Vec<Curve>,
    #[serde(default)]
    pub points: Vec<Point>,
    #[serde(default)]
    pub regions: Vec<Region>,
}

/// One pen stroke: the part it belongs to, and its shape on the 0 to 100 page square.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub(crate) struct FreeStroke {
    pub part: usize,
    #[serde(flatten)]
    pub shape: FreeShape,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum FreeShape {
    /// `x, y` pairs.
    Pts(Vec<u8>),
    /// Centre and radius.
    Circle([f64; 3]),
    /// Centre, radii, and the degrees the first radius's axis is turned clockwise.
    Ellipse([f64; 5]),
}

/// A drawing of a thing: its parts' names, and the strokes that draw them.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Freehand {
    pub parts: Vec<String>,
    pub strokes: Vec<FreeStroke>,
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) enum Skeleton {
    Graph(Graph),
    Cells(Cells),
    Lanes(Lanes),
    Axes(Axes),
    /// The numbers of the clusters of handwriting it will mark.
    Marks(Vec<usize>),
    Freehand(Freehand),
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct Step {
    #[serde(default)]
    pub show: Vec<String>,
    #[serde(default)]
    pub caption: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum CalloutKind {
    Circle,
    Underline,
    Strike,
    Brace,
    Wash,
    Sweep,
    Note,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) struct Callout {
    pub kind: CalloutKind,
    #[serde(default)]
    pub of: Vec<String>,
    #[serde(default)]
    pub label: String,
    #[serde(default = "default_step")]
    pub step: usize,
}
fn default_step() -> usize {
    1
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct ParsedItem {
    pub skeleton: Skeleton,
    pub steps: Vec<Step>,
    pub callouts: Vec<Callout>,
    /// Compact normalized JSON representing this exact item, safe to store in `CompanionBody::Sketch`.
    pub normalized_json: String,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum RawEdge {
    Pair([usize; 2]),
    Long(Edge),
}

#[derive(Deserialize)]
struct RawGraph {
    shape: Shape,
    #[serde(default)]
    nodes: Vec<String>,
    #[serde(default)]
    edges: Vec<RawEdge>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum RawGrid {
    Cells(Cells),
    Lanes(Lanes),
}

#[derive(Deserialize)]
struct RawMarks {
    #[serde(default)]
    marks: Vec<usize>,
}

#[derive(Deserialize)]
struct RawStroke {
    part: usize,
    pts: Option<Vec<f64>>,
    circle: Option<[f64; 3]>,
    ellipse: Option<[f64; 5]>,
}

#[derive(Deserialize)]
struct RawParts {
    #[serde(default)]
    parts: Vec<String>,
}

#[derive(Deserialize)]
struct RawItem {
    #[serde(default)]
    refuse: Option<bool>,
    #[serde(default)]
    frame: Option<String>,
    #[serde(default)]
    skeleton: Option<serde_json::Value>,
    /// None when the key is absent: a drawing with `"steps":[]` still draws as it arrives.
    #[serde(default)]
    steps: Option<Vec<Step>>,
    #[serde(default)]
    callouts: Vec<Callout>,
    /// Kept as values: every frame but `freehand` ignores them.
    #[serde(default)]
    strokes: Vec<serde_json::Value>,
}

#[derive(Serialize)]
struct CanonicalItem<'a> {
    frame: &'a str,
    skeleton: serde_json::Value,
    steps: &'a [Step],
    callouts: &'a [Callout],
    #[serde(skip_serializing_if = "<[_]>::is_empty")]
    strokes: &'a [FreeStroke],
}

#[derive(Default)]
struct Targets {
    n: usize,
    e: usize,
    c: usize,
    r: usize,
    p: usize,
    marks: Vec<usize>,
}
impl Targets {
    fn contains(&self, name: &str) -> bool {
        let (kind, number) = name.split_at_checked(1).unwrap_or(("", ""));
        !number.is_empty()
            && number.bytes().all(|b| b.is_ascii_digit())
            && number.parse::<usize>().is_ok_and(|i| match kind {
                "n" => i < self.n,
                "e" => i < self.e,
                "c" => i < self.c,
                "r" => i < self.r,
                "p" => i < self.p,
                "m" => self.marks.contains(&i),
                _ => false,
            })
    }
}

fn clamp_unit(v: f64) -> Option<f64> {
    v.is_finite().then(|| v.clamp(0.0, 1.0))
}

pub(super) fn clean_label(text: &str) -> String {
    glyphs::sanitize_label(text, MAX_LABEL_CHARS)
}

/// Strips surrounding whitespace and optional markdown code fences (```` ```json ... ``` ````).
fn strip_fences(raw: &[u8]) -> &[u8] {
    let mut s = raw.trim_ascii();
    if let Some(rest) = s.strip_prefix(b"```") {
        // Drop the optional language tag line (`json`, etc.).
        if let Some(nl) = rest.iter().position(|&b| b == b'\n') {
            s = rest[nl + 1..].trim_ascii();
            if let Some(body) = s.strip_suffix(b"```") {
                s = body.trim_ascii();
            }
        }
    }
    s
}

fn clean_steps(steps: Vec<Step>, targets: &Targets) -> Vec<Step> {
    steps
        .into_iter()
        .take(MAX_STEPS)
        .map(|s| Step {
            show: s
                .show
                .into_iter()
                .filter(|name| targets.contains(name))
                .collect(),
            caption: glyphs::sanitize_caption(&s.caption, MAX_CAPTION_CHARS),
        })
        .collect()
}

fn part_names(skeleton: serde_json::Value) -> Result<Vec<String>, String> {
    let raw: RawParts =
        serde_json::from_value(skeleton).map_err(|_| "The item is not in the ink item's shape")?;
    if raw.parts.is_empty() {
        return Err("Nothing to draw: answer in words".into());
    }
    if raw.parts.len() > MAX_PARTS {
        return Err("The drawing has too many parts".into());
    }
    Ok(raw.parts.iter().map(|p| clean_label(p)).collect())
}

/// Whether an ellipse, turned by `cos` and `sin`, reaches the page. Where it is the unit circle the page is a
/// parallelogram, which must hold its centre or come within 1 of it.
fn reaches_page([cx, cy, rx, ry]: [f64; 4], [cos, sin]: [f64; 2]) -> bool {
    let corners =
        [[0.0, 0.0], [100.0, 0.0], [100.0, 100.0], [0.0, 100.0]].map(|[x, y]: [f64; 2]| {
            let (dx, dy) = (x - cx, y - cy);
            [(dx * cos + dy * sin) / rx, (dy * cos - dx * sin) / ry]
        });
    let centre = [0.0, 0.0];
    (0.0..=100.0).contains(&cx) && (0.0..=100.0).contains(&cy)
        || (0..4)
            .any(|i| distance(centre, nearest(centre, corners[i], corners[(i + 1) % 4])) <= 1.0)
}

/// A round shape on the page. None for no radius, or for one wholly off the page; the rest is kept near it.
fn round_shape([cx, cy, rx, ry, degrees]: [f64; 5]) -> Option<[f64; 5]> {
    if rx <= 0.0 || ry <= 0.0 {
        return None;
    }
    let turn = on_ellipse([0.0, 0.0], 1.0, 1.0, degrees / 360.0);
    if !reaches_page([cx, cy, rx, ry], turn) {
        return None;
    }
    Some([
        cx.clamp(0.0, 100.0),
        cy.clamp(0.0, 100.0),
        rx.min(50.0),
        ry.min(50.0),
        degrees % 360.0,
    ])
}

fn free_stroke(value: serde_json::Value, parts: usize) -> Result<FreeStroke, String> {
    const SHAPE: &str = "The item is not in the ink item's shape";
    let raw: RawStroke = serde_json::from_value(value).map_err(|_| SHAPE)?;
    if raw.part >= parts {
        return Err("A stroke names a part that does not exist".into());
    }
    let off = "A shape has no size or is off the page";
    let shape = match (raw.pts, raw.circle, raw.ellipse) {
        (Some(pts), None, None) => {
            if pts.is_empty() || !pts.len().is_multiple_of(2) {
                return Err("A stroke's points do not pair up".into());
            }
            if pts.len() > 2 * MAX_POINTS {
                return Err("A stroke has too many points".into());
            }
            FreeShape::Pts(
                pts.iter()
                    .map(|v| v.clamp(0.0, 100.0).round() as u8)
                    .collect(),
            )
        }
        (None, Some([cx, cy, r]), None) => {
            let [cx, cy, r, ..] = round_shape([cx, cy, r, r, 0.0]).ok_or(off)?;
            FreeShape::Circle([cx, cy, r])
        }
        (None, None, Some(e)) => FreeShape::Ellipse(round_shape(e).ok_or(off)?),
        _ => return Err(SHAPE.into()),
    };
    Ok(FreeStroke {
        part: raw.part,
        shape,
    })
}

/// One stroke of an arriving drawing of `parts` parts.
pub(crate) fn parse_stroke(bytes: &[u8], parts: usize) -> Result<FreeStroke, String> {
    let value =
        serde_json::from_slice(bytes).map_err(|_| "The item is not in the ink item's shape")?;
    free_stroke(value, parts)
}

/// The number of parts and the steps of an arriving item, from its bytes up to the `[` of `strokes`. None when it is
/// not a freehand drawing that can be drawn as it arrives; it is then read once it is whole.
pub(crate) fn freehand_header(prefix: &[u8]) -> Result<Option<(usize, Vec<Step>)>, String> {
    let Ok(raw) = serde_json::from_slice::<RawItem>(&[prefix, b"]}"].concat()) else {
        return Ok(None);
    };
    let (Some("freehand"), Some(skeleton), Some(steps)) =
        (raw.frame.as_deref(), raw.skeleton, raw.steps)
    else {
        return Ok(None);
    };
    let targets = Targets {
        p: part_names(skeleton)?.len(),
        ..Targets::default()
    };
    Ok(Some((targets.p, clean_steps(steps, &targets))))
}

/// Parses and normalizes a complete ink item JSON payload. Any key order is accepted.
pub(crate) fn parse_item(raw_bytes: &[u8]) -> Result<ParsedItem, String> {
    if raw_bytes.len() > MAX_ITEM_BYTES {
        return Err("The item is longer than an ink item may be".into());
    }
    let slice = strip_fences(raw_bytes);
    if slice.is_empty() {
        return Err("The item is unfinished".into());
    }
    let raw: RawItem =
        serde_json::from_slice(slice).map_err(|_| "The item is not in the ink item's shape")?;
    if raw.refuse == Some(true) {
        return Err("Nothing to draw: answer in words".into());
    }
    let frame = raw
        .frame
        .as_deref()
        .ok_or("The item is not in the ink item's shape")?;
    if frame == "none" {
        return Err("Nothing to draw: answer in words".into());
    }
    let skel_val = raw
        .skeleton
        .filter(|v| !v.is_null())
        .ok_or("Nothing to draw: answer in words")?;

    let mut targets = Targets::default();
    let (skeleton, canonical_skel) = match frame {
        "graph" => {
            let g: RawGraph = serde_json::from_value(skel_val)
                .map_err(|_| "The item is not in the ink item's shape")?;
            if g.nodes.is_empty() {
                return Err("Nothing to draw: answer in words".into());
            }
            let nodes: Vec<String> = g
                .nodes
                .into_iter()
                .take(MAX_NODES)
                .map(|n| clean_label(&n))
                .collect();
            let node_count = nodes.len();
            let edges: Vec<Edge> = g
                .edges
                .into_iter()
                .map(|e| match e {
                    RawEdge::Pair([from, to]) => Edge {
                        from,
                        to,
                        curved: false,
                        label: String::new(),
                    },
                    RawEdge::Long(mut e) => {
                        e.label = clean_label(&e.label);
                        e
                    }
                })
                .filter(|e| e.from < node_count && e.to < node_count && e.from != e.to)
                .take(MAX_EDGES)
                .collect();
            targets.n = node_count;
            targets.e = edges.len();
            let graph = Graph {
                shape: g.shape,
                nodes,
                edges,
            };
            let v = serde_json::to_value(&graph).map_err(|_| "Could not store ink item")?;
            (Skeleton::Graph(graph), v)
        }
        "grid" => match serde_json::from_value::<RawGrid>(skel_val)
            .map_err(|_| "The item is not in the ink item's shape")?
        {
            RawGrid::Cells(mut g) => {
                g.cols = g.cols.min(MAX_NODES);
                g.rows = g.rows.min(MAX_NODES);
                if g.cols * g.rows == 0 {
                    return Err("Nothing to draw: answer in words".into());
                }
                let max_cells = (g.cols * g.rows).min(MAX_NODES * MAX_NODES);
                g.cells = g
                    .cells
                    .into_iter()
                    .take(max_cells)
                    .map(|c| clean_label(&c))
                    .collect();
                targets.n = g.cols * g.rows;
                let v = serde_json::to_value(&g).map_err(|_| "Could not store ink item")?;
                (Skeleton::Cells(g), v)
            }
            RawGrid::Lanes(mut g) => {
                if g.lanes.is_empty() {
                    return Err("Nothing to draw: answer in words".into());
                }
                g.lanes = g
                    .lanes
                    .into_iter()
                    .take(MAX_NODES)
                    .map(|l| clean_label(&l))
                    .collect();
                let lane_count = g.lanes.len();
                g.messages = g
                    .messages
                    .into_iter()
                    .filter(|m| m.from < lane_count && m.to < lane_count)
                    .take(MAX_EDGES)
                    .map(|mut m| {
                        m.label = clean_label(&m.label);
                        m
                    })
                    .collect();
                targets.n = lane_count;
                targets.e = g.messages.len();
                let v = serde_json::to_value(&g).map_err(|_| "Could not store ink item")?;
                (Skeleton::Lanes(g), v)
            }
        },
        "axes" => {
            let mut axes: Axes = serde_json::from_value(skel_val)
                .map_err(|_| "The item is not in the ink item's shape")?;
            axes.x = clean_label(&axes.x);
            axes.y = clean_label(&axes.y);
            axes.curves = axes
                .curves
                .into_iter()
                .take(MAX_STEPS)
                .filter_map(|mut c| {
                    let max_p = c.kind.defaults().len();
                    c.params = c
                        .params
                        .into_iter()
                        .take(max_p)
                        .filter_map(clamp_unit)
                        .collect();
                    c.points = c
                        .points
                        .into_iter()
                        .take(12)
                        .filter_map(|[x, y]| Some([clamp_unit(x)?, clamp_unit(y)?]))
                        .collect();
                    if c.kind == CurveKind::Points && c.points.len() < 2 {
                        return None;
                    }
                    Some(c)
                })
                .collect();
            axes.points = axes
                .points
                .into_iter()
                .take(MAX_NODES)
                .filter_map(|mut p| {
                    p.x = clamp_unit(p.x)?;
                    p.y = clamp_unit(p.y)?;
                    p.label = clean_label(&p.label);
                    Some(p)
                })
                .collect();
            let curve_count = axes.curves.len();
            axes.regions = axes
                .regions
                .into_iter()
                .take(MAX_CALLOUTS)
                .filter_map(|mut r| {
                    let a = clamp_unit(r.x0)?;
                    let b = clamp_unit(r.x1)?;
                    if (b - a).abs() < 1e-4 {
                        return None;
                    }
                    r.x0 = a.min(b);
                    r.x1 = a.max(b);
                    let valid_under =
                        r.under == -1 || usize::try_from(r.under).is_ok_and(|c| c < curve_count);
                    if !valid_under {
                        r.under = -1;
                    }
                    r.label = clean_label(&r.label);
                    Some(r)
                })
                .collect();
            if axes.curves.is_empty() && axes.points.is_empty() && axes.regions.is_empty() {
                return Err("Nothing to draw: answer in words".into());
            }
            targets.c = axes.curves.len();
            targets.n = axes.points.len();
            targets.r = axes.regions.len();
            let v = serde_json::to_value(&axes).map_err(|_| "Could not store ink item")?;
            (Skeleton::Axes(axes), v)
        }
        "canvas_anchor" => {
            let m: RawMarks = serde_json::from_value(skel_val)
                .map_err(|_| "The item is not in the ink item's shape")?;
            let mut marks = vec![];
            for num in m.marks {
                if num > 0 && !marks.contains(&num) && marks.len() < MAX_NODES {
                    marks.push(num);
                }
            }
            if marks.is_empty() {
                return Err("Nothing to draw: answer in words".into());
            }
            targets.marks = marks.clone();
            let v = serde_json::json!({ "marks": marks });
            (Skeleton::Marks(marks), v)
        }
        "freehand" => {
            let parts = part_names(skel_val)?;
            if raw.strokes.is_empty() {
                return Err("Nothing to draw: answer in words".into());
            }
            if raw.strokes.len() > MAX_STROKES {
                return Err("The drawing has too many strokes".into());
            }
            let strokes = raw
                .strokes
                .into_iter()
                .map(|s| free_stroke(s, parts.len()))
                .collect::<Result<_, _>>()?;
            targets.p = parts.len();
            let v = serde_json::json!({ "parts": parts });
            (Skeleton::Freehand(Freehand { parts, strokes }), v)
        }
        _ => return Err("The item is not in the ink item's shape".into()),
    };

    let steps = clean_steps(raw.steps.unwrap_or_default(), &targets);
    let max_step = steps.len().max(1);

    let callouts: Vec<Callout> = raw
        .callouts
        .into_iter()
        .take(MAX_CALLOUTS)
        .filter_map(|mut c| {
            c.of.retain(|name| targets.contains(name));
            c.label = clean_label(&c.label);
            c.step = c.step.clamp(1, max_step);
            if c.of.is_empty() {
                return None;
            }
            if c.kind == CalloutKind::Sweep && c.of.len() != 2 {
                return None;
            }
            if c.kind == CalloutKind::Note && c.label.is_empty() {
                return None;
            }
            Some(c)
        })
        .collect();

    let canonical = CanonicalItem {
        frame,
        skeleton: canonical_skel,
        steps: &steps,
        callouts: &callouts,
        strokes: match &skeleton {
            Skeleton::Freehand(f) => &f.strokes,
            _ => &[],
        },
    };
    let normalized_json =
        serde_json::to_string(&canonical).map_err(|_| "Could not store ink item")?;

    Ok(ParsedItem {
        skeleton,
        steps,
        callouts,
        normalized_json,
    })
}
