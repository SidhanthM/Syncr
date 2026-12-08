//! The ink item's incremental reader (companion ink v1 K1): bytes in any chunking, events out.
//!
//! A small scanner watches strings and brackets to find where the skeleton, each step and each callout close, and
//! hands those slices to serde. The whole object is parsed once more when it closes, which catches any syntax the
//! scanner did not look at. So every event is provisional until `Done`: a refusal refuses the whole item.
use super::glyphs;
use serde::Deserialize;

pub(crate) const MAX_NODES: usize = 9;
pub(crate) const MAX_EDGES: usize = 12;
pub(crate) const MAX_LABEL_CHARS: usize = 18;
pub(crate) const MAX_STEPS: usize = 5;
pub(crate) const MAX_CALLOUTS: usize = 4;
pub(crate) const MAX_CAPTION_CHARS: usize = 90;
/// A full item is under 2 KiB; the rest is room for a model's whitespace.
const MAX_ITEM_BYTES: usize = 8 * 1024;
const KEYS: [&str; 4] = ["frame", "skeleton", "steps", "callouts"];

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum Frame {
    Graph,
    Grid,
    Axes,
    CanvasAnchor,
}
#[derive(Clone, Copy, Debug, PartialEq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Shape {
    Tree,
    Chain,
    Ring,
    Layers,
}
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Edge {
    pub from: usize,
    pub to: usize,
    pub curved: bool,
    pub label: String,
}
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Graph {
    pub shape: Shape,
    pub nodes: Vec<String>,
    pub edges: Vec<Edge>,
}
#[derive(Clone, Debug, PartialEq)]
pub(crate) enum Skeleton {
    Graph(Graph),
    Cells(Cells),
    Lanes(Lanes),
    Axes(Axes),
    /// The numbers of the clusters of handwriting it will mark.
    Marks(Vec<usize>),
}
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Step {
    pub show: Vec<String>,
    pub caption: String,
}
#[derive(Clone, Copy, Debug, PartialEq, Deserialize)]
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
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Callout {
    pub kind: CalloutKind,
    pub of: Vec<String>,
    pub label: String,
    pub step: usize,
}
#[derive(Debug, PartialEq)]
pub(crate) enum ReadEvent {
    SkeletonReady(Skeleton),
    Step(Step),
    Callout(Callout),
    Done,
    Refused(String),
}

type Check<T = ()> = Result<T, String>;

/// How many of each element a skeleton has, for checking targets: `n`odes, `e`dges, `c`urves, `r`egions and the
/// cluster numbers (`m`) it names.
#[derive(Default)]
struct Targets {
    n: usize,
    e: usize,
    c: usize,
    r: usize,
    marks: Vec<usize>,
}
impl Targets {
    fn check(&self, name: &str) -> Check {
        let (kind, number) = name.split_at_checked(1).unwrap_or(("", ""));
        let exists = !number.is_empty()
            && number.bytes().all(|b| b.is_ascii_digit())
            && number.parse::<usize>().is_ok_and(|i| match kind {
                "n" => i < self.n,
                "e" => i < self.e,
                "c" => i < self.c,
                "r" => i < self.r,
                "m" => self.marks.contains(&i),
                _ => false,
            });
        if exists {
            Ok(())
        } else {
            Err("A step or callout names a target that does not exist".into())
        }
    }
}

fn label(text: &str) -> Check {
    if text.chars().count() > MAX_LABEL_CHARS {
        return Err("A label is over 18 characters".into());
    }
    if !text.chars().all(glyphs::can_write) {
        return Err("A label uses a character the pen cannot write".into());
    }
    Ok(())
}
fn within(count: usize, max: usize, what: &str) -> Check {
    if count > max {
        Err(format!("More than {max} {what}"))
    } else {
        Ok(())
    }
}
fn parse<'a, T: Deserialize<'a>>(bytes: &'a [u8]) -> Check<T> {
    serde_json::from_slice(bytes).map_err(|_| "The item is not in the ink item's shape".into())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LongEdge {
    from: usize,
    to: usize,
    curved: bool,
    label: String,
}
#[derive(Deserialize)]
#[serde(untagged)]
enum RawEdge {
    Pair([usize; 2]),
    Long(LongEdge),
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawGraph {
    shape: Shape,
    nodes: Vec<String>,
    edges: Vec<RawEdge>,
}
/// A table: `cells` are the labels in reading order; cells past the last one are empty.
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Cells {
    pub cols: usize,
    pub rows: usize,
    #[serde(default)]
    pub cells: Vec<String>,
}
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Message {
    pub from: usize,
    pub to: usize,
    pub label: String,
}
/// A sequence: who takes part, and what passes between them, first to last.
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Lanes {
    pub lanes: Vec<String>,
    pub messages: Vec<Message>,
}
#[derive(Deserialize)]
#[serde(untagged)]
enum RawGrid {
    Cells(Cells),
    Lanes(Lanes),
}
#[derive(Clone, Copy, Debug, PartialEq, Deserialize)]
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
            // From the height at the left to the height at the right.
            Self::Line => &[0.1, 0.9],
            Self::Exponential => &[0.05, 0.95],
            Self::Log => &[0.05, 0.9],
            // The turning point's x and y, and the height at the further end.
            Self::Parabola => &[0.5, 0.1, 0.9],
            // The middle height, the swing either side of it, and one cycle's share of the width.
            Self::Sine => &[0.5, 0.4, 0.5],
            // Where it jumps, and the heights before and after.
            Self::Step => &[0.5, 0.2, 0.8],
            // Where it peaks, how high, and the share of the width it covers.
            Self::Bell => &[0.5, 0.9, 0.6],
            Self::Points => &[],
        }
    }
}
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Curve {
    pub kind: CurveKind,
    #[serde(default)]
    pub params: Vec<f64>,
    #[serde(default)]
    pub points: Vec<[f64; 2]>,
}
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Point {
    pub x: f64,
    pub y: f64,
    pub label: String,
}
/// A stretch of the x axis, hatched up to curve `under`, or the whole height when that is -1.
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Region {
    pub x0: f64,
    pub x1: f64,
    pub under: i64,
    pub label: String,
}
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Axes {
    pub x: String,
    pub y: String,
    pub curves: Vec<Curve>,
    #[serde(default)]
    pub points: Vec<Point>,
    #[serde(default)]
    pub regions: Vec<Region>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawAnchor {
    marks: Vec<usize>,
}
fn skeleton(frame: Frame, bytes: &[u8]) -> Check<(Skeleton, Targets)> {
    let mut targets = Targets::default();
    let skeleton = match frame {
        Frame::Graph => {
            let raw: RawGraph = parse(bytes)?;
            if raw.nodes.is_empty() {
                return Err("Nothing to draw: answer in words".into());
            }
            within(raw.nodes.len(), MAX_NODES, "nodes")?;
            within(raw.edges.len(), MAX_EDGES, "edges")?;
            raw.nodes.iter().try_for_each(|n| label(n))?;
            let edges = raw
                .edges
                .into_iter()
                .map(|e| match e {
                    RawEdge::Pair([from, to]) => Edge {
                        from,
                        to,
                        curved: false,
                        label: String::new(),
                    },
                    RawEdge::Long(e) => Edge {
                        from: e.from,
                        to: e.to,
                        curved: e.curved,
                        label: e.label,
                    },
                })
                .collect::<Vec<_>>();
            for edge in &edges {
                label(&edge.label)?;
                if edge.from >= raw.nodes.len()
                    || edge.to >= raw.nodes.len()
                    || edge.from == edge.to
                {
                    return Err("An edge does not join two different nodes".into());
                }
            }
            (targets.n, targets.e) = (raw.nodes.len(), edges.len());
            Skeleton::Graph(Graph {
                shape: raw.shape,
                nodes: raw.nodes,
                edges,
            })
        }
        Frame::Grid => match parse::<RawGrid>(bytes)? {
            RawGrid::Cells(g) => {
                within(g.cols.max(g.rows), MAX_NODES, "columns or rows")?;
                within(g.cells.len(), MAX_NODES, "cell labels")?;
                g.cells.iter().try_for_each(|c| label(c))?;
                if g.cols * g.rows == 0 {
                    return Err("Nothing to draw: answer in words".into());
                }
                if g.cells.len() > g.cols * g.rows {
                    return Err("A grid has more labels than cells".into());
                }
                targets.n = g.cols * g.rows;
                Skeleton::Cells(g)
            }
            RawGrid::Lanes(g) => {
                within(g.lanes.len(), MAX_NODES, "lanes")?;
                within(g.messages.len(), MAX_EDGES, "messages")?;
                g.lanes.iter().try_for_each(|l| label(l))?;
                for m in &g.messages {
                    label(&m.label)?;
                    if m.from >= g.lanes.len() || m.to >= g.lanes.len() {
                        return Err("A message names a lane that does not exist".into());
                    }
                }
                if g.lanes.is_empty() {
                    return Err("Nothing to draw: answer in words".into());
                }
                (targets.n, targets.e) = (g.lanes.len(), g.messages.len());
                Skeleton::Lanes(g)
            }
        },
        Frame::Axes => {
            let axes: Axes = parse(bytes)?;
            label(&axes.x)?;
            label(&axes.y)?;
            within(axes.curves.len(), MAX_STEPS, "curves")?;
            within(axes.points.len(), MAX_NODES, "points")?;
            within(axes.regions.len(), MAX_CALLOUTS, "regions")?;
            let unit = |v: &f64| (0.0..=1.0).contains(v);
            for curve in &axes.curves {
                within(curve.points.len(), 12, "points on a curve")?;
                let inside =
                    curve.params.iter().all(unit) && curve.points.iter().flatten().all(unit);
                let enough = curve.kind != CurveKind::Points || curve.points.len() >= 2;
                if !inside || !enough || curve.params.len() > curve.kind.defaults().len() {
                    return Err("A curve is not one the axes know".into());
                }
            }
            for point in &axes.points {
                label(&point.label)?;
                if !unit(&point.x) || !unit(&point.y) {
                    return Err("A point lies outside the axes".into());
                }
            }
            for region in &axes.regions {
                label(&region.label)?;
                let under = usize::try_from(region.under);
                if !unit(&region.x0)
                    || !unit(&region.x1)
                    || region.x0 >= region.x1
                    || !(region.under == -1 || under.is_ok_and(|c| c < axes.curves.len()))
                {
                    return Err("A region is not a stretch of the axes".into());
                }
            }
            if axes.curves.is_empty() && axes.points.is_empty() && axes.regions.is_empty() {
                return Err("Nothing to draw: answer in words".into());
            }
            targets.c = axes.curves.len();
            targets.n = axes.points.len();
            targets.r = axes.regions.len();
            Skeleton::Axes(axes)
        }
        Frame::CanvasAnchor => {
            let anchor: RawAnchor = parse(bytes)?;
            within(anchor.marks.len(), MAX_NODES, "marks")?;
            if anchor.marks.is_empty() {
                return Err("Nothing to draw: answer in words".into());
            }
            targets.marks = anchor.marks.clone();
            Skeleton::Marks(anchor.marks)
        }
    };
    Ok((skeleton, targets))
}

#[derive(Default)]
pub(crate) struct Reader {
    bytes: Vec<u8>,
    at: usize,
    /// Open brackets, outermost first.
    open: Vec<u8>,
    in_string: bool,
    escaped: bool,
    string_start: usize,
    value_start: usize,
    item_start: usize,
    /// Top-level keys read so far, and whether the next string at that depth is a key.
    keys: usize,
    want_key: bool,
    frame: Option<Frame>,
    targets: Option<Targets>,
    steps: usize,
    callouts: usize,
    closed: bool,
}

impl Reader {
    pub fn feed(&mut self, chunk: &[u8]) -> Vec<ReadEvent> {
        let mut out = vec![];
        if self.closed {
            return out;
        }
        if chunk.len() > MAX_ITEM_BYTES - self.bytes.len() {
            self.closed = true;
            return vec![ReadEvent::Refused("The item is over 8 KiB".into())];
        }
        self.bytes.extend_from_slice(chunk);
        while self.at < self.bytes.len() && !self.closed {
            if let Err(reason) = self.step_byte(&mut out) {
                self.closed = true;
                out.push(ReadEvent::Refused(reason));
            }
            self.at += 1;
        }
        out
    }

    /// The stream ended: an item that has not closed is refused.
    pub fn finish(&mut self) -> Vec<ReadEvent> {
        if std::mem::replace(&mut self.closed, true) {
            vec![]
        } else {
            vec![ReadEvent::Refused("The item was cut off".into())]
        }
    }

    fn step_byte(&mut self, out: &mut Vec<ReadEvent>) -> Check {
        let (at, c) = (self.at, self.bytes[self.at]);
        if self.in_string {
            if self.escaped {
                self.escaped = false;
            } else if c == b'\\' {
                self.escaped = true;
            } else if c == b'"' {
                self.in_string = false;
                if self.open.len() == 1 {
                    self.top_string()?;
                }
            }
            return Ok(());
        }
        if self.open.is_empty() {
            if c == b'{' {
                self.open.push(c);
                self.item_start = at;
                self.want_key = true;
            } else if !c.is_ascii_whitespace() {
                return Err("The item is not a JSON object".into());
            }
            return Ok(());
        }
        let top_key = self.keys.checked_sub(1).map(|i| KEYS[i]);
        match c {
            b'"' => {
                self.in_string = true;
                self.string_start = at;
            }
            b',' if self.open.len() == 1 => self.want_key = true,
            b'{' | b'[' => {
                if self.open.len() == 1 || (self.open.len() == 2 && self.open[1] == b'[') {
                    self.value_start = at;
                }
                self.open.push(c);
            }
            b'}' | b']' => {
                if self.open.pop() != Some(if c == b'}' { b'{' } else { b'[' }) {
                    return Err("The item's brackets do not match".into());
                }
                let value = &self.bytes[self.value_start..=at];
                match (self.open.len(), top_key) {
                    (0, _) => {
                        self.whole()?;
                        self.closed = true;
                        out.push(ReadEvent::Done);
                    }
                    (1, Some("skeleton")) => {
                        let frame = self.frame.ok_or("The frame is missing")?;
                        let (skeleton, targets) = skeleton(frame, value)?;
                        self.targets = Some(targets);
                        out.push(ReadEvent::SkeletonReady(skeleton));
                    }
                    (2, Some("steps")) if c == b'}' => {
                        let step: Step = parse(value)?;
                        self.steps += 1;
                        within(self.steps, MAX_STEPS, "steps")?;
                        let targets = self.targets.as_ref().ok_or("The skeleton is missing")?;
                        within(step.show.len(), MAX_NODES + MAX_EDGES, "targets in a step")?;
                        step.show.iter().try_for_each(|t| targets.check(t))?;
                        if step.caption.chars().count() > MAX_CAPTION_CHARS
                            || step.caption.chars().any(char::is_control)
                        {
                            return Err("A caption is over 90 characters or not one line".into());
                        }
                        out.push(ReadEvent::Step(step));
                    }
                    (2, Some("callouts")) if c == b'}' => {
                        let callout: Callout = parse(value)?;
                        self.callouts += 1;
                        within(self.callouts, MAX_CALLOUTS, "callouts")?;
                        let targets = self.targets.as_ref().ok_or("The skeleton is missing")?;
                        within(callout.of.len(), MAX_NODES, "targets in a callout")?;
                        callout.of.iter().try_for_each(|t| targets.check(t))?;
                        label(&callout.label)?;
                        let wanted = match callout.kind {
                            CalloutKind::Sweep => callout.of.len() == 2,
                            CalloutKind::Note => {
                                !callout.of.is_empty() && !callout.label.is_empty()
                            }
                            _ => !callout.of.is_empty(),
                        };
                        if !wanted {
                            return Err(
                                "A callout has the wrong number of targets or no label".into()
                            );
                        }
                        if callout.step == 0 || callout.step > self.steps {
                            return Err("A callout names a step that does not exist".into());
                        }
                        out.push(ReadEvent::Callout(callout));
                    }
                    _ => {}
                }
            }
            _ => {}
        }
        Ok(())
    }

    /// A string directly inside the item: a key, or the frame's name.
    fn top_string(&mut self) -> Check {
        let text: String = parse(&self.bytes[self.string_start..=self.at])?;
        if self.want_key {
            if KEYS.get(self.keys) != Some(&text.as_str()) {
                return Err(
                    "Keys must be frame, skeleton, steps, callouts, in that order, and no others"
                        .into(),
                );
            }
            self.keys += 1;
            self.want_key = false;
        } else if self.keys == 1 {
            self.frame = Some(match text.as_str() {
                "graph" => Frame::Graph,
                "grid" => Frame::Grid,
                "axes" => Frame::Axes,
                "canvas_anchor" => Frame::CanvasAnchor,
                _ => return Err("Unknown frame".into()),
            });
        }
        Ok(())
    }

    /// The closed object as a whole: valid JSON with all four keys, and no step or callout the scanner missed.
    fn whole(&self) -> Check {
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Item {
            #[serde(rename = "frame")]
            _frame: String,
            #[serde(rename = "skeleton")]
            _skeleton: serde_json::Map<String, serde_json::Value>,
            steps: Vec<serde_json::Value>,
            callouts: Vec<serde_json::Value>,
        }
        let item: Item = parse(&self.bytes[self.item_start..=self.at])?;
        if item.steps.len() != self.steps || item.callouts.len() != self.callouts {
            return Err("Every step and callout must be an object".into());
        }
        Ok(())
    }
}
