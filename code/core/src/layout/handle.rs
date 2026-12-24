//! The handle of a dragged answer: a shelf under it, a line slanting up from the shelf's corner, and a loop, which
//! the hand holds. Drawn from the answer's own box; nothing about it is stored. `answer_handle` says where the loop
//! stands, `handle_shape` what is then drawn.
use super::PT;
use crate::SketchRect;

/// From the shelf's near corner to the loop's middle, out and up.
const OUT: f32 = 52.0 * PT;
const UP: f32 = 38.0 * PT;
/// The highest the loop goes above that corner: higher, the line runs down the answer's side.
const HIGHEST: f32 = 78.0 * PT;
/// The shelf, under the answer, and how far past it it runs.
const BELOW: f32 = 9.0 * PT;
const PAST: f32 = 8.0 * PT;
/// The loop is 12 by 18 pt.
const LOOP_X: f32 = 6.0 * PT;
const LOOP_Y: f32 = 9.0 * PT;
/// The loop keeps this far from writing on its own height: right after "17 mod 5 =" it would read as a 0.
const CLEAR: f32 = 40.0 * PT;

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct HandlePoint {
    pub x: f32,
    pub y: f32,
}
/// The visible part of the page, across.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct HandleView {
    pub left: f32,
    pub right: f32,
}
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct HandleInput {
    /// The whole answer's box.
    pub answer: SketchRect,
    pub column_left: f32,
    pub column_right: f32,
    /// Words (a box a line), ink, and other things aside, but not the answer itself.
    pub writing: Vec<SketchRect>,
    /// The phone's visible page, at home. None: no edge to mind, and where the handle stands once its answer is in view.
    pub view: Option<HandleView>,
}
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct HandlePlace {
    /// The loop stands right of the answer.
    pub right: bool,
    /// The loop's middle.
    pub x: f32,
    pub y: f32,
    /// The answer is out of view and the loop stands at the end of a short line: the line runs level to here, the
    /// screen's edge, before it goes to the shelf.
    pub level: Option<f32>,
}
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct HandleShape {
    /// The loop, one turn.
    pub ring: Vec<HandlePoint>,
    /// One stroke from the loop to the shelf's near corner and on under the answer.
    pub line: Vec<HandlePoint>,
}

fn point(x: f32, y: f32) -> HandlePoint {
    HandlePoint { x, y }
}

/// The loop, then the line: drawn with the pen of the loading line, in the accent colour.
#[uniffi::export]
pub fn handle_shape(
    answer: SketchRect,
    right: bool,
    x: f32,
    y: f32,
    level: Option<f32>,
) -> HandleShape {
    let (near, far) = if right {
        (answer.x + answer.width + 6.0 * PT, answer.x - PAST)
    } else {
        (answer.x - 6.0 * PT, answer.x + answer.width + PAST)
    };
    let shelf = answer.y + answer.height + BELOW;
    // The loop leans a little to the right, on either side.
    let ring = (0..=44)
        .map(|i| {
            let a = -1.2 + std::f32::consts::TAU * 1.04 * i as f32 / 44.0;
            let s = a.sin() * LOOP_Y;
            point(x + a.cos() * LOOP_X - s * 0.28, y + s)
        })
        .collect();
    let corner = point(near, shelf);
    let target = level.map_or(corner, |edge| point(edge, y));
    let (dx, dy) = (target.x - x, target.y - y);
    let k = 1.0 / (dx / LOOP_X).hypot(dy / LOOP_Y).max(0.01);
    let out = point(x + dx * k, y + dy * k);
    let mut line = match level {
        Some(_) => vec![out, target, corner],
        None => {
            let mid = point(
                out.x + (near - out.x) * 0.55,
                out.y + (shelf - out.y) * 0.46,
            );
            smooth([out, mid, corner])
        }
    };
    line.extend(
        smooth([
            corner,
            point(near + (far - near) * 0.5, shelf - 3.5 * PT),
            point(far, shelf - 3.0 * PT),
        ])
        .into_iter()
        .skip(1),
    );
    HandleShape { ring, line }
}

/// A round curve through three points.
fn smooth(p: [HandlePoint; 3]) -> Vec<HandlePoint> {
    let at = [p[0], p[0], p[1], p[2], p[2]];
    let mut out = Vec::with_capacity(17);
    for w in at.windows(4) {
        for k in 0..8 {
            let t = k as f32 / 8.0;
            let f = |a: f32, b: f32, c: f32, d: f32| {
                0.5 * (2.0 * b
                    + (c - a) * t
                    + (2.0 * a - 5.0 * b + 4.0 * c - d) * t * t
                    + (3.0 * b - a - 3.0 * c + d) * t * t * t)
            };
            out.push(point(
                f(w[0].x, w[1].x, w[2].x, w[3].x),
                f(w[0].y, w[1].y, w[2].y, w[3].y),
            ));
        }
    }
    out.push(p[2]);
    out
}

/// Whether the segment from `a` to `b` passes through the box.
fn crosses(a: HandlePoint, b: HandlePoint, left: f32, top: f32, right: f32, bottom: f32) -> bool {
    let (mut from, mut to) = (0.0f32, 1.0f32);
    for (start, delta, low, high) in [(a.x, b.x - a.x, left, right), (a.y, b.y - a.y, top, bottom)]
    {
        if delta == 0.0 {
            if start <= low || start >= high {
                return false;
            }
            continue;
        }
        let (one, two) = ((low - start) / delta, (high - start) / delta);
        from = from.max(one.min(two));
        to = to.min(one.max(two));
    }
    from < to
}

/// Whether the loop may stand at (x, y): no writing near it on its height, and neither it nor its line on any.
fn free(input: &HandleInput, right: bool, x: f32, y: f32, level: Option<f32>) -> bool {
    let near = CLEAR + LOOP_X;
    if input.writing.iter().any(|b| {
        b.y < y + 10.0 * PT
            && b.y + b.height > y - 10.0 * PT
            && b.x < x + near
            && b.x + b.width > x - near
    }) {
        return false;
    }
    let mut line = handle_shape(input.answer.clone(), right, x, y, level).line;
    // Past the screen's edge nothing is seen, so only the level run is judged.
    if level.is_some() {
        line.truncate(2);
    }
    !line.windows(2).any(|s| {
        input.writing.iter().any(|b| {
            crosses(
                s[0],
                s[1],
                b.x - 3.0 * PT,
                b.y - PT,
                b.x + b.width + 3.0 * PT,
                b.y + b.height + PT,
            )
        })
    })
}

/// Where the loop stands: its own place, another height along the answer, the other side, and last under the shelf.
/// For an answer out of the phone's view it reaches back into the page: shorter and shorter, then the free end of the
/// nearest short line, and last the margin beside the text.
#[uniffi::export]
pub fn answer_handle(input: HandleInput) -> HandlePlace {
    let a = &input.answer;
    // Towards the middle of the column.
    let right = a.x + a.width / 2.0 <= (input.column_left + input.column_right) / 2.0;
    let shelf = a.y + a.height + BELOW;
    let mut ups = vec![UP];
    let mut step = 8.0 * PT;
    while step <= a.height {
        ups.extend(
            [UP + step, UP - step]
                .into_iter()
                .filter(|v| (14.0 * PT..=a.height.min(HIGHEST)).contains(v)),
        );
        step += 8.0 * PT;
    }
    let place = |right, x, y, level| HandlePlace { right, x, y, level };
    let out = input.view.and_then(|v| {
        if a.x >= v.right {
            Some((v.right, 1.0f32))
        } else if a.x + a.width <= v.left {
            Some((v.left, -1.0))
        } else {
            None
        }
    });
    let Some((edge, way)) = out else {
        for right in [right, !right] {
            let x = if right {
                a.x + a.width + 6.0 * PT + OUT
            } else {
                a.x - 6.0 * PT - OUT
            };
            if input
                .view
                .is_some_and(|v| x < v.left + 14.0 * PT || x > v.right - 14.0 * PT)
            {
                continue;
            }
            for up in &ups {
                if free(&input, right, x, shelf - up, None) {
                    return place(right, x, shelf - up, None);
                }
            }
        }
        // Right under the shelf.
        let x = if right {
            a.x + a.width - 6.0 * PT
        } else {
            a.x + 6.0 * PT
        };
        return place(right, x, shelf + 15.0 * PT, None);
    };
    // The text's edge on that side, and how far into the text from it.
    let text = if way > 0.0 {
        input.column_right
    } else {
        input.column_left
    };
    let inward = |i: f32| text - way * i * PT;
    for i in (4..=11).rev().map(|i| i as f32 * 10.0) {
        for up in &ups {
            if free(&input, right, inward(i), shelf - up, None) {
                return place(right, inward(i), shelf - up, None);
            }
        }
    }
    let own = shelf - UP;
    let mut lines: Vec<&SketchRect> = input.writing.iter().collect();
    lines.sort_by(|p, q| {
        let far = |b: &SketchRect| (b.y + b.height / 2.0 - own).abs();
        far(p).total_cmp(&far(q))
    });
    for line in lines {
        let end = if way > 0.0 {
            line.x + line.width
        } else {
            line.x
        };
        let after = end + way * (CLEAR + LOOP_X);
        // Short: the loop still stands 40 pt inside the text's edge.
        if (inward(40.0) - after) * way < 0.0 {
            continue;
        }
        let x = if (after - inward(110.0)) * way > 0.0 {
            after
        } else {
            inward(110.0)
        };
        let y = line.y + line.height / 2.0;
        if free(&input, right, x, y, Some(edge)) {
            return place(right, x, y, Some(edge));
        }
    }
    place(right, text + way * 11.0 * PT, own, None)
}
