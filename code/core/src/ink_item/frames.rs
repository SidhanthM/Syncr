//! Layout of the `grid` frame, as a table or as a sequence, and of the `axes` frame, in canvas units (companion ink v1
//! K2). Each is first measured at full size, then shrunk to the column as one and centred in it. `canvas_anchor` has
//! nothing to lay out: its elements are where the owner's writing is.
use super::{
    SketchStyle, StrokeCluster,
    geometry::{P, Rect, on_ellipse},
    layout::{
        CAP, Element, Label, Layout, Path, Role, arrow_head, box_path, label_size, labelled,
        oval_path, path, usable,
    },
    place::{ABOVE, BELOW, Scene},
    reader::{Axes, Cells, Curve, CurveKind, Lanes},
    rect,
};

/// A head box or a table's row.
const ROW: f64 = 80.0;
/// A message's row: its label and its arrow.
const MESSAGE: f64 = 84.0;
/// How far a message to oneself reaches out and drops.
const LOOP: (f64, f64) = (60.0, 28.0);
/// The unit square of a plot, at full size.
const PLOT: (f64, f64) = (900.0, 560.0);
/// How far an axis runs past its square, and the room between a region's hatch lines.
const BEYOND: f64 = 0.04;
const HATCH: f64 = 32.0;

/// Where a drawing `width` units wide at full size lands: its scale and the point its top left corner takes.
struct Fit {
    scale: f64,
    left: f64,
    top: f64,
}
impl Fit {
    fn new(width: f64, column_left: f64, column_width: f64, top: f64) -> Self {
        let usable = usable(column_width);
        let scale = (usable / width).min(1.0);
        Self {
            scale,
            left: column_left + (usable - width * scale) / 2.0,
            top,
        }
    }
    fn at(&self, x: f64, y: f64) -> P {
        [self.left + x * self.scale, self.top + y * self.scale]
    }
    fn rect(&self, x0: f64, y0: f64, x1: f64, y1: f64) -> Rect {
        Rect::around(&[self.at(x0, y0), self.at(x1, y1)])
    }
}

fn scene(column_left: f64, column_width: f64, obstacles: &[Rect]) -> Scene {
    Scene {
        taken: obstacles.to_vec(),
        left: column_left,
        right: column_left + usable(column_width),
    }
}

/// A straight line that stays straight: the pen bows a path of two points.
fn ruled(a: P, b: P) -> Path {
    Path {
        points: vec![a, [(a[0] + b[0]) / 2.0, (a[1] + b[1]) / 2.0], b],
        smooth: 0,
    }
}

pub(super) fn finished(
    frame: Vec<Element>,
    elements: Vec<Element>,
    table: Option<Rect>,
    scale: f64,
    scene: Scene,
) -> Layout {
    let bounds = frame
        .iter()
        .chain(&elements)
        .flat_map(|e| {
            let lines = e.paths.iter().map(|p| Rect::around(&p.points));
            lines
                .chain([e.rect])
                .chain(e.label.as_ref().map(|l| l.rect))
        })
        .reduce(Rect::union)
        .unwrap_or(Rect::centred([scene.left, 0.0], 0.0, 0.0));
    Layout {
        frame,
        elements,
        table,
        scale,
        bounds,
        scene,
    }
}

/// Even cells, ruled, or in the quiet look with only a line under the first row; cell `n` is the n-th in reading order.
pub(crate) fn cells(
    grid: &Cells,
    style: SketchStyle,
    column_left: f64,
    column_width: f64,
    top: f64,
    obstacles: &[Rect],
) -> Layout {
    let widest = grid.cells.iter().map(|c| label_size(c, CAP).0);
    let cell = widest.fold(112.0, f64::max) + 48.0;
    let (cols, rows) = (grid.cols, grid.rows);
    let (width, height) = (cell * cols as f64, ROW * rows as f64);
    let fit = Fit::new(width, column_left, column_width, top);
    let table = fit.rect(0.0, 0.0, width, height);
    let (rules, bars) = match style {
        SketchStyle::Boxed => (0..rows + 1, 0..cols + 1),
        SketchStyle::Quiet => (1..rows.min(2), 0..0),
    };
    let across = rules.map(|i| {
        let y = i as f64 * ROW;
        ruled(fit.at(0.0, y), fit.at(width, y))
    });
    let down = bars.map(|i| {
        let x = i as f64 * cell;
        ruled(fit.at(x, 0.0), fit.at(x, height))
    });
    let ruling = Element {
        role: Role::Plain,
        name: "f0".into(),
        paths: across.chain(down).collect(),
        label: None,
        rect: table,
    };
    let elements = (0..cols * rows)
        .map(|i| {
            let (x, y) = ((i % cols) as f64 * cell, (i / cols) as f64 * ROW);
            let rect = fit.rect(x, y, x + cell, y + ROW);
            let text = grid.cells.get(i).map_or("", String::as_str);
            Element {
                role: Role::Plain,
                name: format!("n{i}"),
                paths: vec![],
                label: labelled(text, rect.centre(), CAP * fit.scale),
                rect,
            }
        })
        .collect();
    let mut scene = scene(column_left, column_width, obstacles);
    scene.taken.push(table);
    finished(vec![ruling], elements, Some(table), fit.scale, scene)
}

/// Headed lifelines side by side, and the messages between them from top to bottom.
pub(crate) fn lanes(
    sequence: &Lanes,
    style: SketchStyle,
    column_left: f64,
    column_width: f64,
    top: f64,
    obstacles: &[Rect],
) -> Layout {
    let n = sequence.lanes.len();
    let small = CAP * 0.85;
    let words = |text: &str| label_size(text, small).0;
    let head = sequence
        .lanes
        .iter()
        .map(|l| label_size(l, CAP).0 + 36.0)
        .fold(112.0, f64::max);
    // A message's label sits between two lifelines, and so does a message to oneself.
    let pitch = sequence
        .messages
        .iter()
        .map(|m| {
            if m.from == m.to {
                LOOP.0 + words(&m.label) + 40.0
            } else {
                words(&m.label) + 32.0
            }
        })
        .fold(head + 48.0, f64::max);
    let overhang = sequence
        .messages
        .iter()
        .filter(|m| m.from == n - 1 && m.to == n - 1)
        .map(|m| LOOP.0 + 16.0 + words(&m.label) - head / 2.0)
        .fold(0.0, f64::max);
    let width = head + (n - 1) as f64 * pitch + overhang;
    let height = ROW + sequence.messages.len() as f64 * MESSAGE + 40.0;
    let fit = Fit::new(width, column_left, column_width, top);
    let lane = |i: usize| head / 2.0 + i as f64 * pitch;
    let mut elements: Vec<Element> = sequence
        .lanes
        .iter()
        .enumerate()
        .map(|(i, text)| {
            let rect = fit.rect(lane(i) - head / 2.0, 0.0, lane(i) + head / 2.0, ROW);
            Element {
                // A lifeline only holds its messages up.
                role: Role::Whisper,
                name: format!("n{i}"),
                paths: style
                    .is_boxed()
                    .then(|| path(box_path(rect)))
                    .into_iter()
                    .chain([ruled(fit.at(lane(i), ROW), fit.at(lane(i), height))])
                    .collect(),
                label: labelled(text, rect.centre(), CAP * fit.scale),
                rect,
            }
        })
        .collect();
    for (i, m) in sequence.messages.iter().enumerate() {
        let y = ROW + (i + 1) as f64 * MESSAGE - 16.0;
        let (from, to) = (lane(m.from), lane(m.to));
        let (w, h) = label_size(&m.label, small);
        let (line, centre) = if m.from == m.to {
            let (out, down) = LOOP;
            let points = vec![
                fit.at(from + 3.0, y - down),
                fit.at(from + out, y - down),
                fit.at(from + out, y),
                fit.at(from + 5.0, y),
            ];
            let line = Path { points, smooth: 1 };
            (line, [from + out + 12.0 + w / 2.0, y - down / 2.0])
        } else {
            let way = if to > from { 1.0 } else { -1.0 };
            let line = ruled(fit.at(from + way * 3.0, y), fit.at(to - way * 5.0, y));
            // The middle of a gap, never on a lifeline between the two.
            let gaps = (m.from.abs_diff(m.to) - 1) / 2;
            let centre = from + way * pitch * (gaps as f64 + 0.5);
            (line, [centre, y - h / 2.0 - 2.0])
        };
        let end = line.points[line.points.len() - 1];
        let before = line.points[line.points.len() - 2];
        let arrow = arrow_head(&[before, before, end], 20.0 * fit.scale);
        elements.push(Element {
            role: Role::Spine,
            name: format!("e{i}"),
            rect: Rect::around(&line.points),
            paths: vec![line, arrow],
            label: labelled(&m.label, fit.at(centre[0], centre[1]), small * fit.scale),
        });
    }
    let mut scene = scene(column_left, column_width, obstacles);
    for e in &elements {
        for p in &e.paths {
            scene.take_path(&p.points);
        }
        scene.taken.extend(e.label.as_ref().map(|l| l.rect));
        if e.name.starts_with('n') {
            scene.taken.push(e.rect);
        }
    }
    finished(vec![], elements, None, fit.scale, scene)
}

/// e to the `x`, from `+ - * /` alone so every device gets the same bytes.
fn exp(x: f64) -> f64 {
    let y = x.abs() / 8.0;
    let (mut sum, mut term) = (1.0, 1.0);
    for n in 1..30 {
        term *= y / f64::from(n);
        sum += term;
    }
    let square = sum * sum;
    let fourth = square * square;
    let power = fourth * fourth;
    if x < 0.0 { 1.0 / power } else { power }
}
/// The natural logarithm of `x` from 1 up, likewise.
fn ln(x: f64) -> f64 {
    let root = x.sqrt().sqrt();
    let t = (root - 1.0) / (root + 1.0);
    let (mut sum, mut power) = (0.0, t);
    for n in 0..20 {
        sum += power / f64::from(2 * n + 1);
        power *= t * t;
    }
    8.0 * sum
}

fn param(curve: &Curve, i: usize) -> f64 {
    let given = curve.params.get(i).copied();
    given.unwrap_or_else(|| curve.kind.defaults()[i])
}

/// The curve's height at `u` across, both in the unit square.
fn height(curve: &Curve, u: f64) -> f64 {
    let p = |i| param(curve, i);
    let v = match curve.kind {
        CurveKind::Line => p(0) + (p(1) - p(0)) * u,
        CurveKind::Exponential => {
            // Growth takes off late; decay falls at once and levels out.
            let share = if p(1) >= p(0) {
                (exp(4.0 * u) - 1.0) / (exp(4.0) - 1.0)
            } else {
                (1.0 - exp(-4.0 * u)) / (1.0 - exp(-4.0))
            };
            p(0) + (p(1) - p(0)) * share
        }
        CurveKind::Log => p(0) + (p(1) - p(0)) * ln(1.0 + 20.0 * u) / ln(21.0),
        CurveKind::Parabola => {
            let d = (u - p(0)) / p(0).max(1.0 - p(0));
            p(1) + (p(2) - p(1)) * d * d
        }
        CurveKind::Sine => p(0) + p(1) * on_ellipse([0.0, 0.0], 1.0, 1.0, u / p(2).max(0.1))[1],
        CurveKind::Step if u < p(0) => p(1),
        CurveKind::Step => p(2),
        CurveKind::Bell => {
            let d = (u - p(0)) / (p(2).max(0.05) / 4.0);
            let z = d * d / 2.0;
            if z > 30.0 { 0.0 } else { p(1) * exp(-z) }
        }
        CurveKind::Points => curve
            .points
            .windows(2)
            .find(|w| (w[0][0] - u) * (w[1][0] - u) <= 0.0 && w[0][0] != w[1][0])
            .map_or(0.0, |w| {
                w[0][1] + (w[1][1] - w[0][1]) * (u - w[0][0]) / (w[1][0] - w[0][0])
            }),
    };
    v.clamp(0.0, 1.0)
}

/// The curve as a line for the pen, in the unit square, and how much to smooth it.
fn trace(curve: &Curve) -> (Vec<P>, usize) {
    let p = |i| param(curve, i);
    match curve.kind {
        CurveKind::Line => (vec![[0.0, p(0)], [0.5, height(curve, 0.5)], [1.0, p(1)]], 0),
        CurveKind::Step => {
            let (at, before, after) = (p(0), p(1), p(2));
            let corners = vec![[0.0, before], [at, before], [at, after], [1.0, after]];
            (corners, 0)
        }
        CurveKind::Points => {
            let mut points = curve.points.clone();
            // The pen bows a path of two points.
            if let [a, b] = points[..] {
                points.insert(1, [(a[0] + b[0]) / 2.0, (a[1] + b[1]) / 2.0]);
            }
            (points, 0)
        }
        _ => {
            let at = |i: u32| f64::from(i) / 60.0;
            ((0..=60).map(|i| [at(i), height(curve, at(i))]).collect(), 2)
        }
    }
}

/// Slanted lines across the stretch from `x0` to `x1` and under `top`, as pairs of ends, in units right of and up
/// from the plot's origin.
fn hatch(x0: f64, x1: f64, top: impl Fn(f64) -> f64) -> Vec<[P; 2]> {
    let mut out = vec![];
    let mut from = x0 - PLOT.1 + HATCH / 2.0;
    while from < x1 {
        // Along this line the height is `x - from`.
        let mut x = x0.max(from);
        let mut run: Option<(f64, f64)> = None;
        loop {
            let inside = x - from <= top(x);
            if inside {
                run = Some((run.map_or(x, |r| r.0), x));
            }
            let last = x >= x1;
            if (!inside || last)
                && let Some((a, b)) = run.take()
                && b - a >= 10.0
            {
                out.push([[a, a - from], [b, b - from]]);
            }
            if last {
                break;
            }
            x = (x + 4.0).min(x1);
        }
        from += HATCH;
    }
    out
}

/// A fixed frame: two axes with their names, then the regions, curves and points inside the unit square.
pub(crate) fn axes(
    axes: &Axes,
    column_left: f64,
    column_width: f64,
    top: f64,
    obstacles: &[Rect],
) -> Layout {
    let (wide, tall) = PLOT;
    let (y_name, x_name) = (label_size(&axes.y, CAP), label_size(&axes.x, CAP));
    // Room above the square for the end of the y axis and its name.
    let above = tall * BEYOND + y_name.1 + 6.0;
    let reach = wide * (1.0 + BEYOND);
    let fit = Fit::new(reach + 4.0, column_left, column_width, top);
    let at = |u: f64, v: f64| fit.at(u * wide, above + (1.0 - v) * tall);
    let cap = CAP * fit.scale;
    let mut scene = scene(column_left, column_width, obstacles);
    let ends = [
        (
            at(0.0, 1.0 + BEYOND),
            &axes.y,
            fit.at(y_name.0 / 2.0, y_name.1 / 2.0),
        ),
        (
            at(1.0 + BEYOND, 0.0),
            &axes.x,
            fit.at(reach - x_name.0 / 2.0, above + tall + x_name.1 / 2.0 + 6.0),
        ),
    ];
    let mut frame = vec![];
    for (i, (end, name, centre)) in ends.into_iter().enumerate() {
        let line = ruled(at(0.0, 0.0), end);
        let arrow = arrow_head(&[line.points[0], line.points[1], end], 20.0 * fit.scale);
        let label = labelled(name, centre, cap);
        scene.take_path(&line.points);
        scene.taken.extend(label.as_ref().map(|l| l.rect));
        frame.push(Element {
            role: Role::Plain,
            name: format!("f{i}"),
            rect: Rect::around(&line.points),
            paths: vec![line, arrow],
            label,
        });
    }
    let curves: Vec<Element> = axes
        .curves
        .iter()
        .enumerate()
        .map(|(i, curve)| {
            let (unit, smooth) = trace(curve);
            let points: Vec<P> = unit.iter().map(|p| at(p[0], p[1])).collect();
            scene.take_path(&points);
            Element {
                role: Role::Plain,
                name: format!("c{i}"),
                rect: Rect::around(&points),
                paths: vec![Path { points, smooth }],
                label: None,
            }
        })
        .collect();
    // The hatching is placed before the names, which keep off it.
    let regions: Vec<(Vec<Path>, Rect)> = axes
        .regions
        .iter()
        .map(|region| {
            let under = usize::try_from(region.under)
                .ok()
                .and_then(|c| axes.curves.get(c));
            let ceiling = |x: f64| under.map_or(1.0, |c| height(c, x / wide)) * tall;
            let lines = hatch(region.x0 * wide, region.x1 * wide, ceiling);
            let highest = lines.iter().map(|l| l[1][1]).fold(0.0, f64::max) / tall;
            let paths = lines
                .iter()
                .map(|l| {
                    let [a, b] = l.map(|p| at(p[0] / wide, p[1] / tall));
                    ruled(a, b)
                })
                .collect();
            let rect = Rect::around(&[at(region.x0, 0.0), at(region.x1, highest)]);
            (paths, rect)
        })
        .collect();
    for path in regions.iter().flat_map(|r| &r.0) {
        scene.take_path(&path.points);
    }
    let dot = 16.0 * fit.scale;
    let dots: Vec<Rect> = axes
        .points
        .iter()
        .map(|p| Rect::centred(at(p.x, p.y), dot, dot))
        .collect();
    scene.taken.extend(&dots);
    // A name written in the first clear slot beside its anchor.
    let mut written = |text: &str, anchor: Rect, prefer: usize| {
        (!text.is_empty()).then(|| {
            let (w, h) = label_size(text, cap);
            let rect = scene.slot(w, h, anchor, prefer);
            scene.taken.push(rect);
            Label {
                text: text.into(),
                rect,
                cap,
            }
        })
    };
    let points: Vec<Element> = axes
        .points
        .iter()
        .zip(&dots)
        .enumerate()
        .map(|(i, (point, dot))| Element {
            role: Role::Plain,
            name: format!("n{i}"),
            paths: vec![path(oval_path(*dot))],
            label: written(&point.label, *dot, ABOVE),
            rect: *dot,
        })
        .collect();
    let mut elements: Vec<Element> = axes
        .regions
        .iter()
        .zip(regions)
        .enumerate()
        .map(|(i, (region, (paths, rect)))| {
            // Its name goes under the axis, below the stretch it covers.
            let stretch = Rect::around(&[at(region.x0, 0.0), at(region.x1, 0.0)]);
            Element {
                role: Role::Plain,
                name: format!("r{i}"),
                paths,
                label: written(&region.label, stretch, BELOW),
                rect,
            }
        })
        .collect();
    elements.extend(curves);
    elements.extend(points);
    finished(frame, elements, None, fit.scale, scene)
}

/// The clusters the item marks, each element `m` and its number. Callout labels keep off every cluster the request
/// carries, marked or not.
pub(crate) fn marks(
    marks: &[usize],
    clusters: &[StrokeCluster],
    column_left: f64,
    column_width: f64,
    obstacles: &[Rect],
) -> Result<Layout, String> {
    if clusters.is_empty() {
        return Err("The request carries no handwriting to mark".into());
    }
    let elements = marks
        .iter()
        .map(|m| {
            let cluster = clusters.iter().find(|c| c.number as usize == *m);
            cluster.map(|c| Element {
                role: Role::Plain,
                name: format!("m{m}"),
                paths: vec![],
                label: None,
                rect: rect(&c.bounds),
            })
        })
        .collect::<Option<Vec<_>>>()
        .ok_or("A mark names a cluster the request does not carry")?;
    let written: Vec<Rect> = clusters.iter().map(|c| rect(&c.bounds)).collect();
    // Handwriting is not held to the text column.
    let all = written.iter().copied().reduce(Rect::union);
    let mut scene = Scene {
        taken: obstacles.to_vec(),
        left: all.map_or(column_left, |a| a.x0.min(column_left)),
        right: all.map_or(column_left + column_width, |a| {
            a.x1.max(column_left + column_width)
        }),
    };
    scene.taken.extend(written);
    Ok(finished(vec![], elements, None, 1.0, scene))
}
