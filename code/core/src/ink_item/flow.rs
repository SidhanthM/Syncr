//! How the quiet look places a `layers` graph: read from top to bottom, each line's shape says what it joins. Things
//! that combine curve together, the next step is a straight arrow, what is used again later goes round the outside,
//! and something new that comes in partway starts a section of its own, on the left, with a right-angled line.
//! Each kind of line also has its own weight (`Role`), and the one that goes round is a hand's sweep, not a ruled one.
//!
//! A graph too tangled for these rules gives none, and is laid out as before.
use super::{
    frames::finished,
    geometry::{P, Rect, along, distance, on_ellipse, quad_points},
    layout::{
        CAP, Element, Label, Layout, Path, Role, arrow_head, edge_label, label_size, labelled,
        longest_paths, path, trimmed, usable,
    },
    pen::Random,
    place::{Scene, curve},
    reader::Graph,
};
use crate::ink::mesh::sin_cos;

/// Room beside a node, and beside things that combine, whose lines curve in between them.
const BESIDE: (f64, f64) = (120.0, 170.0);
/// Room above a row, and above a row that starts a section.
const ABOVE_ROW: (f64, f64) = (112.0, 164.0);
/// How far right of a section's first words the line down from them needs what it leads to.
const TURN: f64 = 150.0;
/// The first line round the outside, and each one after it.
const OUTSIDE: (f64, f64) = (84.0, 40.0);
/// How far apart a line round the outside reaches a word that another one leaves: clear of the arriving head.
const APART: f64 = 14.0;
const MOST_SECTIONS: usize = 3;
const MOST_OUTSIDE: usize = 3;
const SMALLEST: f64 = 0.6;

struct Row {
    nodes: Vec<usize>,
    starts_section: bool,
}

/// The graph's rows from top to bottom, and each node's row. A thing nothing points at sits just above what uses it.
fn rows(graph: &Graph) -> Option<(Vec<Row>, Vec<usize>)> {
    let level = longest_paths(graph);
    if graph.edges.is_empty() || graph.edges.iter().any(|e| level[e.to] <= level[e.from]) {
        return None;
    }
    let used_at = |i: usize| {
        let uses = graph.edges.iter().filter(|e| e.from == i);
        uses.map(|e| level[e.to]).min()
    };
    let starts = |i: usize| graph.edges.iter().all(|e| e.to != i);
    // The level it is first used at, for a thing that comes in after the start.
    let late: Vec<Option<usize>> = (0..level.len())
        .map(|i| used_at(i).filter(|at| starts(i) && *at > 1))
        .collect();
    let mut rows = vec![];
    for at in 0..=level.iter().copied().max()? {
        let of = |keep: &dyn Fn(usize) -> bool| -> Vec<usize> {
            (0..level.len()).filter(|i| keep(*i)).collect()
        };
        let new = of(&|i| late[i] == Some(at));
        if !new.is_empty() {
            rows.push(Row {
                nodes: new,
                starts_section: true,
            });
        }
        rows.push(Row {
            nodes: of(&|i| late[i].is_none() && level[i] == at),
            starts_section: false,
        });
    }
    if rows.iter().filter(|r| r.starts_section).count() > MOST_SECTIONS {
        return None;
    }
    let mut row_of = vec![0; level.len()];
    for (r, row) in rows.iter().enumerate() {
        for i in &row.nodes {
            row_of[*i] = r;
        }
    }
    Some((rows, row_of))
}

/// A quarter turn from `a`, leaving it up or down, to `b`, reaching it sideways.
fn bend(a: P, b: P) -> Vec<P> {
    let (dx, dy) = (b[0] - a[0], b[1] - a[1]);
    let from = if dx > 0.0 { 0.5 } else { 0.0 };
    let quarter = if (dx > 0.0) == (dy > 0.0) {
        -0.25
    } else {
        0.25
    };
    (0..=16)
        .map(|i| {
            let turn = from + quarter * f64::from(i) / 16.0;
            on_ellipse([b[0], a[1]], dx.abs(), dy.abs(), turn)
        })
        .collect()
}

/// A hand's sweep round the outside, from `a` to `b` by way of the upright at `x`: out over a wide shoulder, down a
/// line that leans and bows a little, and back in through a tighter hook that dips to its end. No two are alike,
/// and the same `random` always gives the same one. `r` is the room a turn may take.
fn sweep(a: P, b: P, x: f64, r: f64, random: &mut Random) -> Vec<P> {
    let mut some = |least: f64, most: f64| least + (most - least) * random.next();
    let fall = b[1] - a[1];
    let shoulder = (r * some(1.05, 1.4)).min(fall * 0.5);
    let hook = (r * some(0.55, 0.8)).min(fall * 0.3);
    let dip = (r * some(0.1, 0.24)).min(fall * 0.08);
    let (lean, bow, lift) = (
        r * some(-0.07, 0.07),
        r * some(-0.1, 0.1),
        r * some(-0.08, 0.05),
    );
    let (top, bottom) = ([x - lean, a[1] + shoulder], [x + lean, b[1] - dip - hook]);
    let third = [(bottom[0] - top[0]) / 3.0, (bottom[1] - top[1]) / 3.0];
    // The upright's two handles, pushed the same way so it bows.
    let (down, up) = (
        [top[0] + third[0] + bow, top[1] + third[1]],
        [bottom[0] - third[0] + bow, bottom[1] - third[1]],
    );
    let toward = |from: P, to: P, far: f64| {
        let len = distance(from, to).max(1e-6);
        [
            from[0] + (to[0] - from[0]) * far / len,
            from[1] + (to[1] - from[1]) * far / len,
        ]
    };
    let parts = [
        [
            a,
            [a[0] + (top[0] - a[0]) * 0.62, a[1] + lift],
            toward(top, down, -shoulder * 0.56),
            top,
        ],
        [top, down, up, bottom],
        [
            bottom,
            toward(bottom, up, -hook * 0.62),
            [b[0] + (bottom[0] - b[0]) * 0.5, b[1] - dip * 0.55],
            b,
        ],
    ];
    let mut points = vec![a];
    for c in parts {
        points.extend((1..=12).map(|i| {
            let (t, m) = (f64::from(i) / 12.0, 1.0 - f64::from(i) / 12.0);
            [0, 1].map(|k| {
                m * m * m * c[0][k]
                    + 3.0 * m * m * t * c[1][k]
                    + 3.0 * m * t * t * c[2][k]
                    + t * t * t * c[3][k]
            })
        }));
    }
    points
}

/// The head a hand flicks onto the end of a sweep: open, one side a little longer and wider than the other.
fn loose_head(points: &[P], size: f64, random: &mut Random) -> Path {
    let end = points[points.len() - 1];
    let mut back = points.iter().rev();
    let before = back.find(|p| distance(**p, end) > size * 0.6).copied();
    let before = before.unwrap_or(points[0]);
    let len = distance(before, end).max(1e-6);
    let (ux, uy) = ((end[0] - before[0]) / len, (end[1] - before[1]) / len);
    let mut side = |turn: f64, least: f64, most: f64| {
        let long = size * (least + (most - least) * random.next());
        let (sin, cos) = sin_cos(turn * (0.46 + 0.16 * random.next()));
        [
            end[0] - long * (ux * cos - uy * sin),
            end[1] - long * (uy * cos + ux * sin),
        ]
    };
    Path {
        points: vec![side(1.0, 1.0, 1.25), end, side(-1.0, 0.75, 0.95)],
        smooth: 0,
    }
}

/// The head of an arrow that ends the way its last stretch runs.
fn head(points: &[P], scale: f64) -> Path {
    let end = points[points.len() - 1];
    let mut back = points.iter().rev();
    let before = back.find(|p| distance(**p, end) > 1.0).copied();
    let before = before.unwrap_or(points[0]);
    arrow_head(&[before, before, end], 18.0 * scale)
}

pub(super) fn flow(
    graph: &Graph,
    seed: u32,
    column_left: f64,
    column_width: f64,
    top: f64,
    obstacles: &[Rect],
) -> Option<Layout> {
    let (rows, row_of) = rows(graph)?;
    let n = graph.nodes.len();
    let into = |i: usize| graph.edges.iter().filter(move |e| e.to == i);
    let out_of = |i: usize| graph.edges.iter().filter(move |e| e.from == i);
    // Whether `i` is one of several things that only go into `to`, right under them.
    let feeds = |i: usize, to: usize| {
        into(i).next().is_none() && out_of(i).count() == 1 && row_of[i] + 1 == row_of[to]
    };
    let combines = |to: usize| {
        let mut of = into(to).filter(|e| feeds(e.from, to) && !e.curved);
        of.next().is_some() && of.next().is_some()
    };
    // A section's only new thing, and what it goes into.
    let opening = |row: &Row| match row.nodes[..] {
        [i] if row.starts_section && out_of(i).count() == 1 => out_of(i).next().map(|e| (i, e.to)),
        _ => None,
    };

    // Everything at full size first, round a middle line at 0.
    let size = |i: usize| label_size(&graph.nodes[i], CAP);
    let mut at = vec![[0.0, 0.0]; n];
    let (mut middle, mut y, mut leftmost) = (0.0, 0.0, f64::MAX);
    for (r, row) in rows.iter().enumerate() {
        if r > 0 {
            y += if row.starts_section {
                ABOVE_ROW.1
            } else {
                ABOVE_ROW.0
            };
        }
        let height = row.nodes.iter().map(|i| size(*i).1).fold(0.0, f64::max);
        let joined = row
            .nodes
            .iter()
            .any(|i| out_of(*i).any(|e| combines(e.to) && feeds(*i, e.to)));
        let room = if joined { BESIDE.1 } else { BESIDE.0 };
        let wide = row.nodes.iter().map(|i| size(*i).0 + room).sum::<f64>() - room;
        let mut x = middle - wide / 2.0;
        if let Some((new, to)) = opening(row) {
            // On the left with the first section, and what it goes into far enough right for the line to turn.
            x = leftmost;
            let next: &[usize] = &rows[r + 1].nodes;
            let before = next.iter().take_while(|i| **i != to);
            let span = next.iter().map(|i| size(*i).0 + BESIDE.0).sum::<f64>() - BESIDE.0;
            let lead = before.map(|i| size(*i).0 + BESIDE.0).sum::<f64>();
            let reaches = middle - span / 2.0 + lead;
            middle += (x + size(new).0 / 2.0 + TURN - reaches).max(0.0);
        }
        leftmost = f64::min(leftmost, x);
        for i in &row.nodes {
            let w = size(*i).0;
            at[*i] = [x + w / 2.0, y + height / 2.0];
            x += w + room;
        }
        y += height;
    }
    // The lines that pass a row by, the shortest inside the longer ones.
    let mut outside: Vec<(usize, f64)> = (0..graph.edges.len())
        .filter(|i| row_of[graph.edges[*i].to] > row_of[graph.edges[*i].from] + 1)
        .map(|i| (i, 0.0))
        .collect();
    if outside.len() > MOST_OUTSIDE {
        return None;
    }
    outside.sort_by_key(|(i, _)| row_of[graph.edges[*i].to] - row_of[graph.edges[*i].from]);
    let right_of = |i: usize| at[i][0] + size(i).0 / 2.0;
    let mut last = f64::MIN;
    for (e, x) in &mut outside {
        let passed = row_of[graph.edges[*e].from]..=row_of[graph.edges[*e].to];
        let clear = (0..n).filter(|i| passed.contains(&row_of[*i]));
        *x = (clear.map(right_of).fold(f64::MIN, f64::max) + OUTSIDE.0).max(last + OUTSIDE.1);
        last = *x;
    }
    let right = (0..n).map(right_of).fold(last, f64::max);
    let usable = usable(column_width);
    let scale = (usable / (right - leftmost)).min(1.0);
    if scale < SMALLEST {
        return None;
    }
    let left = column_left + (usable - (right - leftmost) * scale) / 2.0;
    let place = |p: P| [left + (p[0] - leftmost) * scale, top + p[1] * scale];
    let cap = CAP * scale;

    let nodes: Vec<Element> = (0..n)
        .map(|i| {
            let ((w, h), centre) = (size(i), place(at[i]));
            Element {
                role: Role::Plain,
                name: format!("n{i}"),
                paths: vec![],
                label: labelled(&graph.nodes[i], centre, cap),
                rect: Rect::centred(centre, w * scale, h * scale),
            }
        })
        .collect();
    let mut scene = Scene {
        taken: nodes
            .iter()
            .map(|e| e.rect)
            .chain(obstacles.iter().copied())
            .collect(),
        left: column_left,
        right: column_left + usable,
    };
    let walls = scene.taken.clone();
    let gap = 12.0 * scale;
    // Each line's own run of chances, far from its neighbours'.
    let chances = |i: usize| {
        let mut random = Random(
            seed.wrapping_add(i as u32 + 1)
                .wrapping_mul(2_654_435_761)
                .max(1),
        );
        random.next();
        random
    };
    let drawn: Vec<(Vec<P>, usize, bool, Role)> = graph
        .edges
        .iter()
        .enumerate()
        .map(|(i, e)| {
            let (a, b) = (nodes[e.from].rect, nodes[e.to].rect);
            let (from, to) = (a.centre(), b.centre());
            // From here and into there; the room a word takes is its own, not its descenders'.
            let (below, beside) = (
                a.y1 + gap * 0.5,
                if from[0] < to[0] {
                    b.x0 - gap
                } else {
                    b.x1 + gap
                },
            );
            let round = outside
                .iter()
                .find(|(o, _)| *o == i)
                .map(|(_, x)| place([*x, 0.0])[0]);
            let joins = combines(e.to) && feeds(e.from, e.to);
            let opens = opening(&rows[row_of[e.from]]).is_some_and(|o| o == (e.from, e.to));
            let special = if e.curved {
                None
            } else if let Some(x) = round {
                let passes = |node: usize, leaving: bool| {
                    outside.iter().any(|(o, _)| {
                        let e = &graph.edges[*o];
                        node == if leaving { e.from } else { e.to }
                    })
                };
                let apart = |met: bool| if met { APART * scale } else { 0.0 };
                let leaves = from[1] + apart(passes(e.from, false));
                let reaches = to[1] - apart(passes(e.to, true));
                let r = f64::min(80.0 * scale, (reaches - leaves) / 2.0);
                let (out, back) = ([a.x1 + gap, leaves], [b.x1 + gap, reaches]);
                Some((
                    sweep(out, back, x, r, &mut chances(i)),
                    2,
                    true,
                    Role::Return,
                ))
            } else if joins
                && (beside - from[0]).abs() > 24.0 * scale
                && (beside < to[0]) == (from[0] < beside)
            {
                Some((
                    bend([from[0], below], [beside, to[1]]),
                    1,
                    false,
                    Role::Whisper,
                ))
            } else if opens {
                Some((
                    vec![[from[0], below], [from[0], to[1]], [beside, to[1]]],
                    0,
                    true,
                    Role::Plain,
                ))
            } else {
                None
            };
            let others = walls.iter().filter(|w| **w != a && **w != b);
            let clear = |points: &[P]| {
                let fine = (0..=64).map(|k| along(points, f64::from(k) / 64.0));
                fine.into_iter()
                    .all(|p| others.clone().all(|w| !w.contains(p)))
            };
            special
                .filter(|(points, ..)| clear(points))
                .unwrap_or_else(|| {
                    let bulges: &[f64] = if e.curved {
                        &[0.18, -0.18, 0.32, -0.32]
                    } else {
                        &[0.0, 0.16, -0.16, 0.3, -0.3, 0.45, -0.45]
                    };
                    let c = curve(from, to, bulges, &walls);
                    let c = trimmed(c, (false, a.grown(gap * 0.7)), (false, b.grown(gap * 0.7)));
                    // What could not take its own shape is quiet; the plain next step is the way through.
                    let role = match (joins, e.curved || round.is_some() || opens) {
                        (true, _) => Role::Whisper,
                        (false, true) => Role::Plain,
                        (false, false) => Role::Spine,
                    };
                    (quad_points(&c, 24), 2, !joins, role)
                })
        })
        .collect();
    for (points, ..) in &drawn {
        scene.take_path(points);
    }
    let edges = graph.edges.iter().zip(drawn).enumerate();
    let edges: Vec<Element> = edges
        .map(|(i, (edge, (points, smooth, arrow, role)))| {
            let rect = Rect::around(&points);
            let label: Option<Label> =
                edge_label(&mut scene, &edge.label, cap, along(&points, 0.5), rect);
            let tip = arrow.then(|| match role {
                Role::Return => {
                    loose_head(&points, 19.0 * scale, &mut chances(i + graph.edges.len()))
                }
                _ => head(&points, scale),
            });
            let line = if smooth == 2 {
                path(points)
            } else {
                Path { points, smooth }
            };
            Element {
                role,
                name: format!("e{i}"),
                paths: [line].into_iter().chain(tip).collect(),
                label,
                rect,
            }
        })
        .collect();
    let elements = nodes.into_iter().chain(edges).collect();
    Some(finished(vec![], elements, None, scale, scene))
}
