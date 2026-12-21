//! Layout of the `graph` frame and the callouts (companion ink v1 K2, K3), in canvas units; the other frames are in
//! `frames.rs`. Every element gets its final place when the skeleton is read; callouts are then placed round them.
use super::{
    geometry::{P, Rect, along, distance, on_ellipse, quad, quad_between, quad_points},
    glyphs,
    place::{ABOVE, BELOW, RIGHT, Scene, curve},
    reader::{CalloutKind, Graph, Shape},
};
use crate::{CANVAS_PHONE_COLUMN, SketchStyle};
use std::collections::VecDeque;

/// Capital height of a label at full size; the note's 48-unit body type has capitals about this tall and a bit.
pub(super) const CAP: f64 = 28.0;
/// The margins the apps give a note's text inside the phone's column.
const TEXT_MARGINS: f64 = 200.0;
/// The room between nodes: side by side, and from one rank to the next.
fn gaps(style: SketchStyle) -> (f64, f64) {
    match style {
        SketchStyle::Boxed => (48.0, 80.0),
        SketchStyle::Quiet => (120.0, 136.0),
    }
}

/// A line for the pen: `smooth` is how many neighbours each side are averaged (0 keeps corners sharp).
#[derive(Clone, Debug)]
pub(crate) struct Path {
    pub points: Vec<P>,
    pub smooth: usize,
}
pub(super) fn path(points: Vec<P>) -> Path {
    Path { points, smooth: 2 }
}
#[derive(Clone, Debug)]
pub(crate) struct Label {
    pub text: String,
    pub rect: Rect,
    pub cap: f64,
}
/// What a line is for. The quiet look gives each its own weight, so the eye finds the main way through first.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub(crate) enum Role {
    /// Structure, and what comes in from the side: thin and faint.
    #[default]
    Plain,
    /// Things that combine: finer still, and as faint.
    Whisper,
    /// The next step: thin, in the page's own ink.
    Spine,
    /// What is used again later: the page's ink, in a line with a hand's weight.
    Return,
}
/// One element as drawn: its lines, and its lettering if it has any.
#[derive(Clone, Debug)]
pub(crate) struct Element {
    pub name: String,
    /// Which of its lines the quiet look draws how.
    pub role: Role,
    pub paths: Vec<Path>,
    pub label: Option<Label>,
    /// The room it takes, which callouts aim at.
    pub rect: Rect,
}
pub(crate) struct Layout {
    /// A table's ruling, drawn with the first step. No step or callout names it.
    pub frame: Vec<Element>,
    /// In the order whatever no step named is drawn.
    pub elements: Vec<Element>,
    /// A table's outline: callout labels go beside it, not into other cells.
    pub table: Option<Rect>,
    /// How much the drawing was shrunk to fit the column.
    pub scale: f64,
    pub bounds: Rect,
    pub scene: Scene,
}

/// The width a drawing may take: the column, but never more than the phone's.
pub(super) fn usable(column_width: f64) -> f64 {
    column_width
        .min(f64::from(CANVAS_PHONE_COLUMN) - TEXT_MARGINS)
        .max(300.0)
}

/// The box a label's lettering takes: its width, and room for ascenders and descenders.
pub(super) fn label_size(text: &str, cap: f64) -> (f64, f64) {
    (glyphs::width(text, cap) + cap * 0.3, cap * 1.7)
}
pub(super) fn labelled(text: &str, centre: P, cap: f64) -> Option<Label> {
    (!text.is_empty()).then(|| {
        let (w, h) = label_size(text, cap);
        Label {
            text: text.into(),
            rect: Rect::centred(centre, w, h),
            cap,
        }
    })
}

fn oval_node(style: SketchStyle, shape: Shape, text: &str) -> bool {
    style.is_boxed() && matches!(shape, Shape::Tree | Shape::Ring) && text.chars().count() <= 6
}
fn node_size(style: SketchStyle, shape: Shape, text: &str) -> (f64, f64) {
    if style == SketchStyle::Quiet {
        return label_size(text, CAP);
    }
    let width = glyphs::width(text, CAP);
    if oval_node(style, shape, text) {
        ((width / 0.85 + 30.0).max(92.0), 92.0)
    } else {
        ((width + 44.0).max(92.0), 80.0)
    }
}

/// Node centres for a layered drawing. `level` is each node's rank along the main axis and `across` its centre on
/// the other one; `flat` runs the main axis left to right instead of downward.
fn ranked(sizes: &[(f64, f64)], level: &[usize], across: &[f64], flat: bool, gap: f64) -> Vec<P> {
    let along = |s: &(f64, f64)| if flat { s.0 } else { s.1 };
    let deepest = level.iter().copied().max().unwrap_or(0);
    let mut start = 0.0;
    let mut middle = vec![0.0; deepest + 1];
    for (rank, middle) in middle.iter_mut().enumerate() {
        let extent = (0..sizes.len())
            .filter(|i| level[*i] == rank)
            .map(|i| along(&sizes[i]))
            .fold(0.0, f64::max);
        if extent > 0.0 {
            *middle = start + extent / 2.0;
            start += extent + gap;
        }
    }
    (0..sizes.len())
        .map(|i| {
            let (a, b) = (across[i], middle[level[i]]);
            if flat { [b, a] } else { [a, b] }
        })
        .collect()
}

/// Each rank's nodes side by side in index order, every rank centred on the same line.
fn centred_ranks(sizes: &[(f64, f64)], level: &[usize], flat: bool, beside: f64) -> Vec<f64> {
    let breadth = |i: usize| if flat { sizes[i].1 } else { sizes[i].0 };
    let mut across = vec![0.0; sizes.len()];
    for rank in 0..sizes.len() {
        let members: Vec<usize> = (0..sizes.len()).filter(|i| level[*i] == rank).collect();
        let total: f64 = members.iter().map(|i| breadth(*i) + beside).sum::<f64>() - beside;
        let mut at = -total / 2.0;
        for i in members {
            across[i] = at + breadth(i) / 2.0;
            at += breadth(i) + beside;
        }
    }
    across
}

/// A spanning forest from the nodes nothing points at: each node's depth, and its place across so that a parent
/// sits over its children and no two subtrees touch.
fn forest(graph: &Graph, sizes: &[(f64, f64)], flat: bool, beside: f64) -> (Vec<usize>, Vec<f64>) {
    let n = graph.nodes.len();
    let mut children = vec![vec![]; n];
    let mut level = vec![0; n];
    let mut seen = vec![false; n];
    let mut order = vec![];
    let mut roots: Vec<usize> = (0..n)
        .filter(|i| graph.edges.iter().all(|e| e.to != *i))
        .collect();
    let mut next_root = 0;
    for r in &roots {
        seen[*r] = true;
    }
    loop {
        while next_root < roots.len() {
            let mut queue = VecDeque::from([roots[next_root]]);
            while let Some(parent) = queue.pop_front() {
                order.push(parent);
                for edge in graph.edges.iter().filter(|e| e.from == parent) {
                    if !std::mem::replace(&mut seen[edge.to], true) {
                        level[edge.to] = level[parent] + 1;
                        children[parent].push(edge.to);
                        queue.push_back(edge.to);
                    }
                }
            }
            next_root += 1;
        }
        // A cycle nothing points into.
        let Some(left) = (0..n).find(|i| !seen[*i]) else {
            break;
        };
        seen[left] = true;
        roots.push(left);
    }
    let breadth = |i: usize| if flat { sizes[i].1 } else { sizes[i].0 };
    let spread =
        |kids: &[usize], room: &[f64]| kids.iter().map(|k| room[*k] + beside).sum::<f64>() - beside;
    let mut room = vec![0.0; n];
    for &i in order.iter().rev() {
        room[i] = breadth(i).max(spread(&children[i], &room));
    }
    let mut across = vec![0.0; n];
    let mut start = vec![0.0; n];
    let mut at = 0.0;
    for &r in &roots {
        start[r] = at;
        at += room[r] + beside;
    }
    for &i in &order {
        across[i] = start[i] + room[i] / 2.0;
        let mut at = start[i] + (room[i] - spread(&children[i], &room)) / 2.0;
        for &k in &children[i] {
            start[k] = at;
            at += room[k] + beside;
        }
    }
    (level, across)
}

/// Each node one rank past the furthest of those pointing at it.
pub(super) fn longest_paths(graph: &Graph) -> Vec<usize> {
    let n = graph.nodes.len();
    let mut level = vec![0; n];
    for _ in 0..n {
        for e in &graph.edges {
            if level[e.to] <= level[e.from] && level[e.from] + 1 < n {
                level[e.to] = level[e.from] + 1;
            }
        }
    }
    level
}

fn ring(sizes: &[(f64, f64)], label_pad: f64) -> Vec<P> {
    let n = sizes.len();
    let pad = 24.0 + label_pad * 0.45;
    let mut radius = (110.0_f64).max(80.0 + label_pad * 0.65);
    loop {
        let centres: Vec<P> = (0..n)
            .map(|i| {
                let turn = i as f64 / n as f64 - 0.25;
                on_ellipse([0.0, 0.0], radius * 1.35, radius, turn)
            })
            .collect();
        let boxes: Vec<Rect> = (0..n)
            .map(|i| Rect::centred(centres[i], sizes[i].0, sizes[i].1).grown(pad))
            .collect();
        let clear = (0..n).all(|a| (0..a).all(|b| boxes[a].overlap(&boxes[b]) == 0.0));
        if clear || radius > 4000.0 {
            return centres;
        }
        radius *= 1.08;
    }
}

fn centres(graph: &Graph, style: SketchStyle, sizes: &[(f64, f64)], flat: bool) -> Vec<P> {
    let (beside, along) = gaps(style);
    // An edge's label needs room along the edge.
    let labels = graph.edges.iter().filter(|e| !e.label.is_empty());
    let widest = labels
        .clone()
        .map(|e| label_size(&e.label, CAP))
        .map(|(w, h)| if flat { w } else { h })
        .fold(0.0, f64::max);
    let max_label_w = labels
        .map(|e| label_size(&e.label, CAP).0)
        .fold(0.0, f64::max);
    let gap = along.max(widest + 48.0);
    match graph.shape {
        Shape::Ring => ring(sizes, max_label_w),
        Shape::Tree => {
            let (level, across) = forest(graph, sizes, flat, beside);
            ranked(sizes, &level, &across, flat, gap)
        }
        Shape::Chain | Shape::Layers => {
            let level = if graph.shape == Shape::Chain {
                (0..sizes.len()).collect()
            } else {
                longest_paths(graph)
            };
            ranked(
                sizes,
                &level,
                &centred_ranks(sizes, &level, flat, beside),
                flat,
                gap,
            )
        }
    }
}

fn bounds_of(sizes: &[(f64, f64)], centres: &[P]) -> Rect {
    let boxes = centres
        .iter()
        .zip(sizes)
        .map(|(c, s)| Rect::centred(*c, s.0, s.1));
    boxes
        .reduce(Rect::union)
        .unwrap_or(Rect::centred([0.0, 0.0], 0.0, 0.0))
}

fn inside(shape_is_oval: bool, rect: &Rect, p: P) -> bool {
    if shape_is_oval {
        let c = rect.centre();
        let (x, y) = (
            (p[0] - c[0]) / (rect.width() / 2.0),
            (p[1] - c[1]) / (rect.height() / 2.0),
        );
        x * x + y * y <= 1.0
    } else {
        rect.contains(p)
    }
}
/// The part of `c` outside both ends' shapes.
pub(super) fn trimmed(c: [P; 3], from: (bool, Rect), to: (bool, Rect)) -> [P; 3] {
    let t = |i: u32| f64::from(i) / 100.0;
    let start = (0..=100).find(|i| !inside(from.0, &from.1, quad(&c, t(*i))));
    let end = (0..=100)
        .rev()
        .find(|i| !inside(to.0, &to.1, quad(&c, t(*i))));
    match (start, end) {
        (Some(a), Some(b)) if a < b => quad_between(&c, t(a), t(b)),
        _ => c,
    }
}
pub(super) fn arrow_head(c: &[P; 3], size: f64) -> Path {
    let (end, before) = (c[2], quad(c, 0.9));
    let len = distance(before, end).max(1e-6);
    let (ux, uy) = ((end[0] - before[0]) / len, (end[1] - before[1]) / len);
    // 0.5 radians either side of the way it came.
    let (cos, sin) = (0.877_582_561_890_372_8, 0.479_425_538_604_203);
    let barb = |s: f64| {
        [
            end[0] - size * (ux * cos - uy * s),
            end[1] - size * (uy * cos + ux * s),
        ]
    };
    Path {
        points: vec![barb(sin), end, barb(-sin)],
        smooth: 0,
    }
}
/// A box drawn in one stroke, a little past its start.
pub(super) fn box_path(r: Rect) -> Vec<P> {
    let Rect { x0, y0, x1, y1 } = r;
    vec![[x0, y0], [x1, y0], [x1, y1], [x0, y1], [x0, y0 - 3.0]]
}
pub(super) fn oval_path(rect: Rect) -> Vec<P> {
    // A little more than once round, as a hand closes a circle.
    (0..=48)
        .map(|i| {
            let turn = -0.32 + 1.05 * f64::from(i) / 48.0;
            on_ellipse(rect.centre(), rect.width() / 2.0, rect.height() / 2.0, turn)
        })
        .collect()
}

/// What an edge says, beside `middle` of its line, whose box is `rect`.
pub(super) fn edge_label(
    scene: &mut Scene,
    text: &str,
    cap: f64,
    middle: P,
    rect: Rect,
) -> Option<Label> {
    (!text.is_empty()).then(|| {
        let (w, h) = label_size(text, cap * 0.85);
        let prefer = if rect.width() > rect.height() {
            ABOVE
        } else {
            RIGHT
        };
        let spot = scene.slot(w, h, Rect::centred(middle, 0.0, 0.0), prefer);
        scene.taken.push(spot);
        Label {
            text: text.into(),
            rect: spot,
            cap: cap * 0.85,
        }
    })
}

/// Lays `graph` out centred in the column, its top at `top`, keeping curves and labels off `obstacles`.
pub(crate) fn graph(
    graph: &Graph,
    style: SketchStyle,
    column_left: f64,
    column_width: f64,
    top: f64,
    obstacles: &[Rect],
) -> Layout {
    let usable = usable(column_width);
    let sizes: Vec<(f64, f64)> = graph
        .nodes
        .iter()
        .map(|t| node_size(style, graph.shape, t))
        .collect();
    // A chain reads across and everything else down; the other way round when that has to shrink much less.
    let usual = graph.shape == Shape::Chain;
    let fit = |c: &[P]| (usable / bounds_of(&sizes, c).width()).min(1.0);
    let mut at = centres(graph, style, &sizes, usual);
    let mut scale = fit(&at);
    if scale < 0.75 && graph.shape != Shape::Ring {
        let other = centres(graph, style, &sizes, !usual);
        if fit(&other) > scale {
            (scale, at) = (fit(&other), other);
        }
    }
    let natural = bounds_of(&sizes, &at);
    let left = column_left + (usable - natural.width() * scale) / 2.0;
    let cap = CAP * scale;
    let nodes: Vec<Element> = graph
        .nodes
        .iter()
        .enumerate()
        .map(|(i, text)| {
            let centre = [
                left + (at[i][0] - natural.x0) * scale,
                top + (at[i][1] - natural.y0) * scale,
            ];
            let rect = Rect::centred(centre, sizes[i].0 * scale, sizes[i].1 * scale);
            let outline = match style {
                SketchStyle::Quiet => None,
                _ if oval_node(style, graph.shape, text) => Some(oval_path(rect)),
                SketchStyle::Boxed => Some(box_path(rect)),
            };
            Element {
                role: Role::Plain,
                name: format!("n{i}"),
                paths: outline.map(path).into_iter().collect(),
                label: labelled(text, centre, cap),
                rect,
            }
        })
        .collect();
    let mut scene = Scene {
        taken: nodes
            .iter()
            .map(|n| n.rect)
            .chain(obstacles.iter().copied())
            .collect(),
        left: column_left,
        right: column_left + usable,
    };
    let walls = scene.taken.clone();
    let shape_of = |i: usize| {
        (
            oval_node(style, graph.shape, &graph.nodes[i]),
            nodes[i].rect.grown(7.0 * scale),
        )
    };
    let curves: Vec<[P; 3]> = graph
        .edges
        .iter()
        .map(|e| {
            // Two edges between the same pair bend apart.
            let curved = e.curved || graph.edges.iter().any(|o| o.from == e.to && o.to == e.from);
            let bulges: &[f64] = if curved {
                &[0.18, -0.18, 0.32, -0.32]
            } else {
                &[0.0, 0.16, -0.16, 0.3, -0.3, 0.45, -0.45]
            };
            let c = curve(
                nodes[e.from].rect.centre(),
                nodes[e.to].rect.centre(),
                bulges,
                &walls,
            );
            trimmed(c, shape_of(e.from), shape_of(e.to))
        })
        .collect();
    for c in &curves {
        scene.take_path(&quad_points(c, 16));
    }
    let level = longest_paths(graph);
    let edges: Vec<Element> = graph
        .edges
        .iter()
        .zip(&curves)
        .enumerate()
        .map(|(i, (edge, c))| {
            // A tree's lines are its structure; elsewhere the next step stands out from what reaches further.
            let next = match graph.shape {
                Shape::Tree => false,
                Shape::Layers => !edge.curved && level[edge.to] == level[edge.from] + 1,
                _ => true,
            };
            let points = quad_points(c, 24);
            let rect = Rect::around(&points);
            let mut paths = vec![path(points)];
            if graph.shape != Shape::Tree {
                paths.push(arrow_head(c, 20.0 * scale));
            }
            let label = edge_label(&mut scene, &edge.label, cap, quad(c, 0.5), rect);
            Element {
                role: if next { Role::Spine } else { Role::Plain },
                name: format!("e{i}"),
                paths,
                label,
                rect,
            }
        })
        .collect();
    let bounds = nodes
        .iter()
        .chain(&edges)
        .flat_map(|e| [Some(e.rect), e.label.as_ref().map(|l| l.rect)])
        .flatten()
        .reduce(Rect::union)
        .unwrap_or(Rect::centred([left, top], 0.0, 0.0));
    Layout {
        frame: vec![],
        elements: nodes.into_iter().chain(edges).collect(),
        table: None,
        scale,
        bounds,
        scene,
    }
}

impl Layout {
    pub fn element(&self, name: &str) -> Option<&Element> {
        self.frame
            .iter()
            .chain(&self.elements)
            .find(|e| e.name == name)
    }

    /// Callout `index`, round the elements it names.
    pub fn callout(
        &mut self,
        index: usize,
        kind: CalloutKind,
        of: &[String],
        text: &str,
    ) -> Result<Element, String> {
        let targets: Vec<Element> = of.iter().filter_map(|n| self.element(n).cloned()).collect();
        if targets.len() != of.len() || targets.is_empty() {
            return Err("A callout names a target that does not exist".into());
        }
        let s = self.scale;
        // A curve's box is mostly empty paper: aim at a spot on the line itself, its end for a name. In a table, aim
        // at what is written in the cell.
        let share = if kind == CalloutKind::Note { 1.0 } else { 0.75 };
        let in_table = self.table.is_some();
        let aim = |t: &Element| match &t.label {
            _ if t.name.starts_with('c') => {
                Rect::centred(along(&t.paths[0].points, share), 24.0 * s, 24.0 * s)
            }
            Some(label) if in_table => label.rect,
            _ => t.rect,
        };
        let u = targets
            .iter()
            .map(aim)
            .reduce(Rect::union)
            .unwrap_or(self.bounds);
        let cap = CAP * s;
        let size = label_size(text, cap);
        let mut paths = vec![];
        let mut spot = None;
        let mut prefer = RIGHT;
        // A note written close against handwriting reads as part of it.
        let marked = targets[0].name.starts_with('m');
        let mut anchor = u.grown(if marked && kind == CalloutKind::Note {
            24.0
        } else {
            0.0
        });
        match kind {
            CalloutKind::Strike => {
                for t in &targets {
                    if t.name.starts_with(['c', 'e']) {
                        // A line is crossed out where it is, short of its middle where a lifeline may cross.
                        let [x, y] = along(&t.paths[0].points, 0.4);
                        let r = 16.0 * s;
                        paths.push(path(vec![[x - r, y - r], [x + r, y + r]]));
                        paths.push(path(vec![[x - r, y + r], [x + r, y - r]]));
                        anchor = Rect::centred([x, y], 2.0 * r, 2.0 * r);
                    } else {
                        // Through what is written there, which in a cell is less than the cell.
                        let r = t.label.as_ref().map_or(t.rect, |l| l.rect);
                        let y = r.centre()[1];
                        let (from, to) =
                            ([r.x0 - 4.0 * s, y + 3.0 * s], [r.x1 + 4.0 * s, y - 3.0 * s]);
                        paths.push(path(vec![from, to]));
                    }
                }
            }
            CalloutKind::Note => {}
            CalloutKind::Circle => {
                // If circling multiple non-adjacent targets would engulf unrelated elements (e.g. two duplicate
                // calls on different ranks of a tree), circle each target individually instead of one huge union.
                let engulfs_other = targets.len() > 1
                    && self.elements.iter().any(|e| {
                        !targets.iter().any(|t| t.name == e.name)
                            && !e.name.starts_with('e')
                            && e.rect.overlap(&u) > 0.0
                    });
                if engulfs_other {
                    let mut rings = vec![];
                    for t in &targets {
                        let r = aim(t);
                        let ring = Rect::centred(
                            r.centre(),
                            r.width() * 1.2 + 28.0 * s,
                            r.height() * 1.25 + 24.0 * s,
                        );
                        paths.push(path(oval_path(ring)));
                        rings.push(ring);
                    }
                    // Anchor the shared label beside the target closest to the diagram's outer edge.
                    anchor = rings
                        .into_iter()
                        .max_by(|a, b| a.x1.total_cmp(&b.x1))
                        .unwrap_or(u);
                } else {
                    let ring = Rect::centred(
                        u.centre(),
                        u.width() * 1.2 + 28.0 * s,
                        u.height() * 1.25 + 24.0 * s,
                    );
                    paths.push(path(oval_path(ring)));
                    anchor = ring;
                }
            }
            CalloutKind::Underline => {
                let y = u.y1 + 12.0 * s;
                paths.push(path(vec![[u.x0 - 4.0, y + 3.0 * s], [u.x1 + 4.0, y]]));
                anchor.y1 = y + 3.0 * s;
                prefer = BELOW;
            }
            CalloutKind::Wash => {
                for t in &targets {
                    let points = if t.name.starts_with(['c', 'e']) {
                        t.paths[0].points.clone()
                    } else {
                        let y = t.rect.centre()[1];
                        // A highlighter goes over the whole of a written word, and inside a box.
                        let inset = if marked { -4.0 } else { 12.0 * s };
                        vec![[t.rect.x0 + inset, y + 2.0 * s], [t.rect.x1 - inset, y]]
                    };
                    paths.push(path(points));
                }
            }
            CalloutKind::Brace => {
                let (brace, label) = self.brace(u, size, !text.is_empty());
                anchor = Rect::around(&brace);
                paths.push(Path {
                    points: brace,
                    smooth: 3,
                });
                spot = label;
            }
            CalloutKind::Sweep => {
                let (a, b) = (aim(&targets[0]), aim(&targets[targets.len() - 1]));
                let c = curve(
                    a.centre(),
                    b.centre(),
                    &[0.28, -0.28, 0.45, -0.45, 0.12],
                    &self.scene.taken,
                );
                let c = trimmed(c, (false, a.grown(10.0 * s)), (false, b.grown(10.0 * s)));
                paths.push(path(quad_points(&c, 24)));
                paths.push(arrow_head(&c, 20.0 * s));
                anchor = Rect::centred(quad(&c, 0.5), 0.0, 0.0);
            }
        }
        for p in &paths {
            if kind != CalloutKind::Wash {
                self.scene.take_path(&p.points);
            }
        }
        let label = (!text.is_empty()).then(|| {
            let rect = spot.unwrap_or_else(|| self.beside(size, anchor, prefer));
            self.scene.taken.push(rect);
            Label {
                text: text.into(),
                rect,
                cap,
            }
        });
        let rect = paths
            .iter()
            .map(|p| Rect::around(&p.points))
            .chain(label.as_ref().map(|l| l.rect))
            .reduce(Rect::union)
            .unwrap_or(u);
        Ok(Element {
            role: Role::Plain,
            name: format!("k{index}"),
            paths,
            label,
            rect,
        })
    }

    /// Where a callout's label goes: a slot beside `anchor`. In a table the slot is beside the table at that
    /// height, or under the table when that is taken too, never in another cell.
    fn beside(&self, size: (f64, f64), mut anchor: Rect, prefer: usize) -> Rect {
        if let Some(t) = self.table {
            (anchor.x0, anchor.x1) = (anchor.x0.min(t.x0), anchor.x1.max(t.x1));
        }
        let spot = self.scene.slot(size.0, size.1, anchor, prefer);
        match self.table {
            Some(t) if self.scene.cost(&spot) > 0.0 => self.scene.slot(size.0, size.1, t, BELOW),
            _ => spot,
        }
    }

    /// A brace on whichever side of `u` is freest (below, right, above, left), and the spot for its label.
    fn brace(&self, u: Rect, size: (f64, f64), has_label: bool) -> (Vec<P>, Option<Rect>) {
        let s = self.scale;
        let mut best: Option<(f64, Vec<P>, Option<Rect>)> = None;
        for side in 0..4 {
            let level = side % 2 == 0;
            let sign = if side < 2 { 1.0 } else { -1.0 };
            let (a, b) = if level { (u.x0, u.x1) } else { (u.y0, u.y1) };
            let edge = match side {
                0 => u.y1,
                1 => u.x1,
                2 => u.y0,
                _ => u.x0,
            };
            let point = |along: f64, out: f64| {
                let across = edge + sign * (10.0 * s + out * s);
                if level {
                    [along, across]
                } else {
                    [across, along]
                }
            };
            let mid = (a + b) / 2.0;
            let points = vec![
                point(a, 0.0),
                point(a + 6.0 * s, 12.0),
                point(mid - 9.0 * s, 11.0),
                point(mid, 26.0),
                point(mid + 9.0 * s, 11.0),
                point(b - 6.0 * s, 12.0),
                point(b, 0.0),
            ];
            let tip = Rect::around(&[points[3]]);
            let label = has_label.then(|| {
                let reach = if level { size.1 } else { size.0 } / 2.0 + 6.0 * s;
                let mut centre = points[3];
                centre[usize::from(level)] += sign * reach;
                let straight = Rect::centred(centre, size.0, size.1);
                if self.scene.cost(&straight) == 0.0 {
                    straight
                } else {
                    self.scene.slot(size.0, size.1, tip, [1, 0, 3, 2][side])
                }
            });
            let cost = self.scene.cost(&Rect::around(&points))
                + label.map_or(0.0, |l| self.scene.cost(&l));
            if best.as_ref().is_none_or(|b| cost < b.0) {
                best = Some((cost, points, label));
            }
        }
        best.map_or((vec![u.centre()], None), |(_, p, l)| (p, l))
    }
}
