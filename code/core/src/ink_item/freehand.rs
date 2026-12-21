//! The `freehand` frame: strokes of points on a 0 to 100 page square, smoothed and penned one at a time, so each one
//! draws as soon as its JSON closes. Live, the whole square sits in the column. A stored sketch is trimmed to what was
//! drawn, so it moves once, when the finished item replaces the playing one.
use super::{
    SketchEvent, SketchRect, SketchRequest, Synth, feel, frames,
    geometry::{P, Rect, distance, on_ellipse},
    layout::usable,
    place::Scene,
    reader::{FreeShape, FreeStroke, Freehand, Step},
    sketch_rect,
};
use crate::{Brush, BrushFamily, BrushSize, InkColour};

/// The page square at full size.
const SIDE: f64 = 900.0;
/// cos 65°: a point where the path turns further than this stays a corner.
const CORNER: f64 = 0.422_618_261_740_699_44;
/// How far, in page units, a stroke's end moves to meet an earlier stroke.
const JOIN: f64 = 2.5;
/// How much farther than the nearest line an earlier stroke's end may be and still be the one joined to.
const END_PULL: f64 = 0.5;
/// Ends nearer than this, in page units, look like a closed outline.
const LOOKS_CLOSED: f64 = 1.0;
/// Canvas units in one page unit for the lines ends are joined to: fixed, so that joins do not depend on the column.
const FULL: f64 = SIDE / 100.0;

/// Where the untrimmed square goes: its top left corner and the canvas units in one page unit.
fn page(request: &SketchRequest) -> (P, f64) {
    let width = usable(request.column_width.into());
    let side = width.min(SIDE);
    let left = f64::from(request.column_x) + (width - side) / 2.0;
    let top = f64::from(request.anchor_y) + super::BELOW_ANCHOR;
    ([left, top], side / 100.0)
}

fn sharp(a: P, b: P, c: P) -> bool {
    let (u, v) = ([b[0] - a[0], b[1] - a[1]], [c[0] - b[0], c[1] - b[1]]);
    u[0] * v[0] + u[1] * v[1] < CORNER * distance(a, b) * distance(b, c)
}

/// A centripetal Catmull-Rom curve through the points, as a polyline, broken at corners. A path that ends where it
/// starts stays smooth across the join unless that is a corner too.
fn curve(points: &[P]) -> Vec<P> {
    let mut p = points.to_vec();
    p.dedup();
    let n = p.len();
    if n < 3 {
        return p;
    }
    let closed = n > 3 && p[0] == p[n - 1];
    let smooth: Vec<bool> = (0..n)
        .map(|i| {
            if i > 0 && i + 1 < n {
                !sharp(p[i - 1], p[i], p[i + 1])
            } else {
                closed && !sharp(p[n - 2], p[0], p[1])
            }
        })
        .collect();
    let mut out = vec![p[0]];
    for i in 0..n - 1 {
        let (a, b) = (p[i], p[i + 1]);
        let chord = distance(a, b);
        let d = chord.sqrt();
        // The control point next to `end`, shaped by the neighbour `beyond` it.
        let control = |end: P, other: P, beyond: Option<P>| -> P {
            let Some(q) = beyond else {
                return [0, 1].map(|k| end[k] + (other[k] - end[k]) / 3.0);
            };
            let span = distance(q, end);
            let e = span.sqrt();
            [0, 1].map(|k| {
                (span * other[k] - chord * q[k] + (2.0 * span + 3.0 * e * d + chord) * end[k])
                    / (3.0 * e * (e + d))
            })
        };
        let c1 = control(
            a,
            b,
            smooth[i].then(|| p[if i > 0 { i - 1 } else { n - 2 }]),
        );
        let c2 = control(
            b,
            a,
            smooth[i + 1].then(|| p[if i + 2 < n { i + 2 } else { 1 }]),
        );
        // A straight segment needs no points between its ends.
        let steps = if smooth[i] || smooth[i + 1] {
            ((chord / 8.0) as u32).clamp(1, 48)
        } else {
            1
        };
        out.extend((1..=steps).map(|s| {
            let t = f64::from(s) / f64::from(steps);
            let m = 1.0 - t;
            [0, 1].map(|k| {
                m * m * m * a[k]
                    + 3.0 * m * m * t * c1[k]
                    + 3.0 * m * t * t * c2[k]
                    + t * t * t * b[k]
            })
        }));
    }
    out
}

/// The page position `turn` of the way round a circle or an ellipse, clockwise from its long axis.
fn on_shape([cx, cy, rx, ry, degrees]: [f64; 5], turn: f64) -> P {
    let [x, y] = on_ellipse([0.0, 0.0], rx, ry, turn);
    let [cos, sin] = on_ellipse([0.0, 0.0], 1.0, 1.0, degrees / 360.0);
    [cx + x * cos - y * sin, cy + x * sin + y * cos]
}

/// A round shape as one closed path: from near the top left, once round and a little past its own start, as a hand
/// draws it. Page units, kept on the page.
fn ring(shape: [f64; 5], seed: u32) -> Vec<P> {
    let share = |n: u32| f64::from(seed.wrapping_mul(n) >> 16) / 65_536.0;
    // 0.625 of a turn is up and to the left; the overlap is 7 to 14 degrees.
    let from = 0.6 + 0.05 * share(2_654_435_761) - shape[4] / 360.0;
    let turns = 1.02 + 0.02 * share(2_246_822_519);
    // About a point every 8 canvas units at full size.
    let steps = ((shape[2].max(shape[3]) * 7.0) as u32).clamp(24, 96);
    (0..=steps)
        .map(|i| {
            on_shape(shape, from + turns * f64::from(i) / f64::from(steps))
                .map(|v| v.clamp(0.0, 100.0))
        })
        .collect()
}

/// The nearest point to `p` on the segment from `a` to `b`.
pub(super) fn nearest(p: P, a: P, b: P) -> P {
    let d = [b[0] - a[0], b[1] - a[1]];
    let length = d[0] * d[0] + d[1] * d[1];
    let t = if length > 0.0 {
        (((p[0] - a[0]) * d[0] + (p[1] - a[1]) * d[1]) / length).clamp(0.0, 1.0)
    } else {
        0.0
    };
    [a[0] + d[0] * t, a[1] + d[1] * t]
}

/// Joins each open stroke's ends to the strokes before it. Only earlier strokes are targets, so a drawing comes out
/// the same as it arrives and when it is replayed.
#[derive(Default)]
struct Joins {
    /// The ends of the open strokes so far, and every stroke's fitted line, in page units.
    ends: Vec<P>,
    lines: Vec<Vec<P>>,
}

impl Joins {
    /// Where an end at `p` moves to: the nearest point within reach on an earlier line, or an earlier stroke's end
    /// that is hardly farther.
    fn target(&self, p: P) -> Option<P> {
        let closest = |points: &mut dyn Iterator<Item = P>| {
            points
                .filter(|q| distance(p, *q) <= JOIN)
                .min_by(|a, b| distance(p, *a).total_cmp(&distance(p, *b)))
        };
        let line = closest(&mut self.lines.iter().flat_map(|line| {
            // A dot is a line of one point.
            (0..line.len().saturating_sub(1).max(1))
                .map(|i| nearest(p, line[i], line[(i + 1).min(line.len() - 1)]))
        }));
        closest(&mut self.ends.iter().copied())
            .filter(|end| line.is_none_or(|l| distance(p, *end) <= distance(p, l) + END_PULL))
            .or(line)
    }

    /// The next stroke's points in page units, joined, and remembered for those after it. A round shape comes as its
    /// whole path, and is only ever a target.
    fn add(&mut self, shape: &FreeShape, seed: u32) -> Vec<P> {
        let points = match *shape {
            FreeShape::Circle([cx, cy, r]) => ring([cx, cy, r, r, 0.0], seed),
            FreeShape::Ellipse(e) => ring(e, seed),
            FreeShape::Pts(ref pts) => {
                let mut p: Vec<P> = pts
                    .chunks_exact(2)
                    .map(|p| [p[0].into(), p[1].into()])
                    .collect();
                let n = p.len();
                let length: f64 = p.windows(2).map(|w| distance(w[0], w[1])).sum();
                if p[0] != p[n - 1] {
                    // A short mark, such as a whisker, stays where it was put.
                    if length >= 4.0 * JOIN {
                        let (first, last) = (p[0], p[n - 1]);
                        let a = self.target(first).unwrap_or(first);
                        let b = self.target(last).unwrap_or(last);
                        // Never makes an open stroke look closed: one end then stays, the second for choice.
                        [p[0], p[n - 1]] = [[a, b], [a, last], [first, b]]
                            .into_iter()
                            .find(|[a, b]| distance(*a, *b) >= LOOKS_CLOSED)
                            .unwrap_or([first, last]);
                    }
                    self.ends.extend([p[0], p[n - 1]]);
                }
                p
            }
        };
        self.lines.push(match shape {
            FreeShape::Pts(_) => {
                let full: Vec<P> = points.iter().map(|p| p.map(|v| v * FULL)).collect();
                curve(&full).iter().map(|p| p.map(|v| v / FULL)).collect()
            }
            _ => points.clone(),
        });
        points
    }
}

/// A stroke's page points as the pen's path in canvas units.
fn path(shape: &FreeShape, points: &[P], origin: P, unit: f64) -> Vec<P> {
    let placed: Vec<P> = points
        .iter()
        .map(|p| [0, 1].map(|k| origin[k] + p[k] * unit))
        .collect();
    match shape {
        FreeShape::Pts(_) => curve(&placed),
        // Already round.
        _ => placed,
    }
}

/// The pen part way through a freehand item.
pub(super) struct Drawer {
    synth: Synth,
    brush: Brush,
    origin: P,
    unit: f64,
    steps: Vec<Step>,
    said: Vec<bool>,
    joins: Joins,
}

impl Drawer {
    fn new(request: &SketchRequest, origin: P, unit: f64, mut steps: Vec<Step>) -> Self {
        if steps.is_empty() {
            steps.push(Step {
                show: vec![],
                caption: String::new(),
            });
        }
        let scale = unit * 100.0 / SIDE;
        let size = if scale < 0.7 {
            BrushSize::Small
        } else {
            BrushSize::Medium
        };
        let mut brush = Brush::plain(BrushFamily::Pen, size, InkColour::Ink);
        brush.feel = feel(false);
        let scene = Scene {
            taken: vec![],
            left: origin[0],
            right: origin[0],
        };
        let layout = frames::finished(vec![], vec![], None, scale, scene);
        Self {
            synth: Synth::new(request.seed, layout, steps.len()),
            brush,
            origin,
            unit,
            said: vec![false; steps.len()],
            steps,
            joins: Joins::default(),
        }
    }

    /// The pen for an item as it arrives, and the room it takes: the whole square.
    pub fn live(request: &SketchRequest, steps: Vec<Step>) -> (Self, SketchEvent) {
        let (origin, unit) = page(request);
        let side = unit * 100.0;
        let bounds = SketchRect {
            x: origin[0] as f32,
            y: origin[1] as f32,
            width: side as f32,
            height: side as f32,
        };
        let drawer = Self::new(request, origin, unit, steps);
        (drawer, SketchEvent::SkeletonReady { bounds })
    }

    /// The pen for a whole item, trimmed to what it draws and centred in the column.
    pub fn trimmed(
        request: &SketchRequest,
        item: &Freehand,
        steps: Vec<Step>,
    ) -> Result<(Self, SketchEvent), String> {
        let (square, unit) = page(request);
        let mut joins = Joins::default();
        let extent = item
            .strokes
            .iter()
            .map(|s| {
                let points = joins.add(&s.shape, 0);
                Rect::around(&path(&s.shape, &points, [0.0, 0.0], unit))
            })
            .reduce(Rect::union)
            .ok_or("Nothing to draw: answer in words")?;
        let width = usable(request.column_width.into());
        let left = f64::from(request.column_x) + (width - extent.width()) / 2.0;
        let origin = [left - extent.x0, square[1] - extent.y0];
        let bounds = sketch_rect(Rect {
            x0: left,
            y0: square[1],
            x1: left + extent.width(),
            y1: square[1] + extent.height(),
        });
        let drawer = Self::new(request, origin, unit, steps);
        Ok((drawer, SketchEvent::SkeletonReady { bounds }))
    }

    pub fn drawn(&self) -> usize {
        self.synth.stroke_count as usize
    }

    /// The next stroke: the first of a step carries its caption, as a `Step`; the rest of it come as `Callout`s.
    pub fn draw(&mut self, stroke: &FreeStroke) -> Result<SketchEvent, String> {
        let name = format!("p{}", stroke.part);
        let index = self
            .steps
            .iter()
            .position(|s| s.show.contains(&name))
            .unwrap_or(self.steps.len() - 1);
        let step = index + 1;
        // One group per part, numbered as the item's `parts` names them.
        self.synth.part_count = stroke.part as u32;
        let mut strokes = vec![];
        let points = self.joins.add(&stroke.shape, self.synth.next_seed());
        let path = vec![(path(&stroke.shape, &points, self.origin, self.unit), 0)];
        let lane = stroke.part as u32 % self.synth.lanes;
        self.synth
            .part(step, lane, path, false, &self.brush, &mut strokes)?;
        let step = step as u32;
        Ok(if std::mem::replace(&mut self.said[index], true) {
            SketchEvent::Callout { step, strokes }
        } else {
            SketchEvent::Step {
                step,
                caption: self.steps[index].caption.clone(),
                strokes,
            }
        })
    }

    /// The captions of steps that drew nothing.
    pub fn rest(&mut self) -> Vec<SketchEvent> {
        (0..self.steps.len())
            .filter(|i| !std::mem::replace(&mut self.said[*i], true))
            .map(|i| SketchEvent::Step {
                step: i as u32 + 1,
                caption: self.steps[i].caption.clone(),
                strokes: vec![],
            })
            .collect()
    }
}

/// Finds the parts of an arriving item that are already whole: the start of its top-level `strokes` array and each
/// stroke in it.
#[derive(Default)]
pub(super) struct Scan {
    at: usize,
    depth: u32,
    start: usize,
    string: Option<usize>,
    escaped: bool,
    key: (usize, usize),
    in_strokes: bool,
    element: usize,
}

pub(super) enum Found {
    /// The item up to and including the `[` of `strokes`.
    Header(std::ops::Range<usize>),
    Stroke(std::ops::Range<usize>),
}

impl Scan {
    pub fn next(&mut self, bytes: &[u8]) -> Option<Found> {
        while self.at < bytes.len() {
            let (i, b) = (self.at, bytes[self.at]);
            self.at += 1;
            if let Some(from) = self.string {
                if self.escaped {
                    self.escaped = false;
                } else if b == b'\\' {
                    self.escaped = true;
                } else if b == b'"' {
                    self.string = None;
                    if self.depth == 1 {
                        self.key = (from, i);
                    }
                }
                continue;
            }
            match b {
                b'"' if self.depth > 0 => self.string = Some(i + 1),
                b'{' | b'[' => {
                    if self.depth == 0 {
                        self.start = i;
                    }
                    self.depth += 1;
                    if b == b'[' && self.depth == 2 && &bytes[self.key.0..self.key.1] == b"strokes"
                    {
                        self.in_strokes = true;
                        return Some(Found::Header(self.start..i + 1));
                    }
                    if self.depth == 3 && self.in_strokes {
                        self.element = i;
                    }
                }
                b'}' | b']' => {
                    let depth = self.depth;
                    self.depth = depth.saturating_sub(1);
                    if depth == 2 {
                        self.in_strokes = false;
                    }
                    if depth == 3 && self.in_strokes {
                        return Some(Found::Stroke(self.element..i + 1));
                    }
                }
                _ => {}
            }
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_curve_keeps_corners_and_rounds_the_rest() {
        let square = [
            [0.0, 0.0],
            [80.0, 0.0],
            [80.0, 80.0],
            [0.0, 80.0],
            [0.0, 0.0],
        ];
        assert_eq!(curve(&square), square);
        // Eight points round a circle: every join, the closing one too, is smooth.
        let octagon: Vec<P> = (0..=8)
            .map(|i| {
                super::super::geometry::on_ellipse([0.0, 0.0], 100.0, 100.0, f64::from(i) / 8.0)
            })
            .collect();
        let round = curve(&octagon);
        assert!(round.len() > 40);
        for p in &round {
            let r = distance([0.0, 0.0], *p);
            assert!((97.0..103.0).contains(&r), "{r}");
        }
        // Uneven spacing: a centripetal curve does not loop past a short segment.
        let uneven = [[0.0, 0.0], [200.0, 100.0], [210.0, 100.0], [410.0, 0.0]];
        assert!(curve(&uneven).iter().all(|p| p[1] < 106.0));
    }

    /// The strokes' points as joined, one after another.
    fn joined(strokes: &[&[u8]]) -> Vec<Vec<P>> {
        let mut joins = Joins::default();
        strokes
            .iter()
            .map(|pts| joins.add(&FreeShape::Pts(pts.to_vec()), 7))
            .collect()
    }
    fn ends(points: &[P]) -> [P; 2] {
        [points[0], points[points.len() - 1]]
    }

    #[test]
    fn an_open_strokes_ends_join_the_strokes_before_it() {
        let roof: &[u8] = &[10, 50, 50, 20, 90, 50];
        // Onto an end first, else onto the line itself; never further than the reach.
        let got = joined(&[
            &[10, 50, 90, 50],
            &[11, 51, 40, 80],
            &[60, 52, 60, 80],
            &[30, 53, 30, 80],
        ]);
        assert_eq!(ends(&got[1]), [[10.0, 50.0], [40.0, 80.0]]);
        assert_eq!(ends(&got[2]), [[60.0, 50.0], [60.0, 80.0]]);
        assert_eq!(ends(&got[3]), [[30.0, 53.0], [30.0, 80.0]]);
        // Only earlier strokes: the first one stays where it was.
        assert_eq!(ends(&got[0]), [[10.0, 50.0], [90.0, 50.0]]);
        // A short mark, a closed outline and a middle point stay.
        let got = joined(&[
            roof,
            &[11, 51, 17, 51],
            &[11, 51, 40, 80, 70, 80, 11, 51],
            &[20, 80, 11, 51, 30, 90],
        ]);
        assert_eq!(ends(&got[1]), [[11.0, 51.0], [17.0, 51.0]]);
        assert_eq!(ends(&got[2]), [[11.0, 51.0], [11.0, 51.0]]);
        assert_eq!(got[3][1], [11.0, 51.0]);
        // Two ends within reach of one point: only one goes there.
        let got = joined(&[
            &[50, 50, 50, 90],
            &[49, 49, 20, 20, 80, 20, 51, 49],
            &[50, 52, 20, 70, 50, 50],
        ]);
        assert_eq!(ends(&got[1]), [[50.0, 50.0], [51.0, 49.0]]);
        let [a, b] = ends(&got[2]);
        assert!(distance(a, b) > 0.5, "{a:?} {b:?}");
    }

    #[test]
    fn whiskers_meet_the_head_where_they_reach_it_not_each_others_ends() {
        let got = joined(&[
            &[60, 30, 66, 50, 60, 70],
            &[20, 46, 65, 48],
            &[20, 50, 65, 50],
            &[20, 54, 65, 52],
        ]);
        let met: Vec<P> = got[1..].iter().map(|w| w[1]).collect();
        for p in &met {
            assert!((65.0..66.5).contains(&p[0]), "{p:?}");
        }
        assert!(
            met[1][1] - met[0][1] > 1.0 && met[2][1] - met[1][1] > 1.0,
            "{met:?}"
        );
    }

    #[test]
    fn joining_leaves_an_open_stroke_looking_open() {
        // Both ends would land on a slanted line, about 0.6 apart: the second stays.
        let got = joined(&[&[40, 54, 60, 47], &[50, 50, 60, 70, 40, 70, 51, 51]]);
        let [a, b] = ends(&got[1]);
        assert_eq!(b, [51.0, 51.0]);
        assert!(a != [50.0, 50.0] && distance(a, b) >= 1.0, "{a:?}");
    }

    #[test]
    fn a_round_shape_starts_top_left_and_runs_past_its_start() {
        for seed in [1, 7, 4_000_000_000] {
            let c = ring([50.0, 50.0, 20.0, 20.0, 0.0], seed);
            assert_eq!(c, ring([50.0, 50.0, 20.0, 20.0, 0.0], seed));
            let [from, to] = ends(&c);
            assert!(from[0] < 45.0 && from[1] < 40.0, "{from:?}");
            let gap = distance(from, to);
            assert!((1.0..6.0).contains(&gap), "{gap}");
            for p in &c {
                assert!((distance([50.0, 50.0], *p) - 20.0).abs() < 0.01);
            }
        }
        // A quarter turn stands an ellipse on end; turned any way, it starts top left.
        let tall = ring([50.0, 50.0, 30.0, 10.0, 90.0], 7);
        let b = Rect::around(&tall);
        assert!((b.width() - 20.0).abs() < 0.5 && (b.height() - 60.0).abs() < 0.5);
        assert!(tall[0][0] < 50.0 && tall[0][1] < 50.0, "{:?}", tall[0]);
    }
}
