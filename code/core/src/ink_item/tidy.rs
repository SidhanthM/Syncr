//! The one placing rule, the same for every drawing: writing that something crosses moves to the nearest clear spot, or
//! is written a little smaller. The companion places everything itself; only the pen knows how wide its letters are.
use super::{
    geometry::{P, Rect, distance, on_ellipse},
    glyphs,
    lines::Element,
};

/// Half the height writing takes, in capitals, with what reaches above and below them, and the air at its ends. A tail
/// may touch a line, as it does when people write.
const HALF_HEIGHT: f64 = 0.62;
const AIR: f64 = 0.08;
/// How much of a line may run into writing before it moves, and how much of a line's own end does not count, in
/// capitals: a bond that ends a little inside its letter leaves the letter where it is.
const TOUCH: f64 = 0.2;
const POKE: f64 = 0.12;
/// How much more it counts to run into other writing than into a line: letters that touch read as one word.
const LETTERS: f64 = 3.0;
/// The search: rings of 16 places, each this much further out, in capitals, at each of a few smaller sizes.
const STEP: f64 = 0.22;
const RINGS: u32 = 24;
const SIZES: [f64; 4] = [1.0, 0.9, 0.8, 0.7];
/// What a ring further out costs, and what writing at no size at all would, beside the length of line crossed. In
/// capitals: a label belongs near where it was put.
const AWAY: f64 = 0.02;
const SMALLER: f64 = 0.6;

/// What writing keeps off.
pub(crate) struct Around<'a> {
    pub drawn: [&'a [Element]; 2],
    /// The person's own ink.
    pub ink: &'a [Rect],
    /// The furthest left and right it may reach.
    pub sides: (f64, f64),
    /// The highest it may reach, when there is such a bound.
    pub top: Option<f64>,
}

/// The box writing takes.
pub(crate) fn writing_box(at: P, size: f64, text: &str) -> Rect {
    scaled(letters(text), at, size)
}

/// How far `text` of size 1 reaches to the left and right of its middle.
fn letters(text: &str) -> (f64, f64) {
    let (width, strokes) = glyphs::write(text, 1.0);
    let ends = strokes.iter().flatten().map(|p| p[0] - width / 2.0);
    let (from, to) = ends.fold((0.0_f64, 0.0_f64), |(a, b), x| (a.min(x), b.max(x)));
    (from - AIR, to + AIR)
}

fn scaled((from, to): (f64, f64), at: P, size: f64) -> Rect {
    Rect {
        x0: at[0] + from * size,
        y0: at[1] - HALF_HEIGHT * size,
        x1: at[0] + to * size,
        y1: at[1] + HALF_HEIGHT * size,
    }
}

/// How much of the segment from `a` to `b` lies in `r`.
fn inside(r: &Rect, a: P, b: P) -> f64 {
    let (mut t0, mut t1) = (0.0_f64, 1.0_f64);
    for (k, lo, hi) in [(0, r.x0, r.x1), (1, r.y0, r.y1)] {
        let d = b[k] - a[k];
        if d.abs() < 1e-9 {
            if a[k] < lo || a[k] > hi {
                return 0.0;
            }
            continue;
        }
        let (near, far) = ((lo - a[k]) / d, (hi - a[k]) / d);
        (t0, t1) = (t0.max(near.min(far)), t1.min(near.max(far)));
    }
    (t1 - t0).max(0.0) * distance(a, b)
}

/// `line` with `by` taken off each end.
fn shortened(line: &[P], by: f64) -> Vec<P> {
    let cut = |line: Vec<P>| {
        let mut left = by;
        for (i, w) in line.windows(2).enumerate() {
            let length = distance(w[0], w[1]);
            if length > left {
                let start = [0, 1].map(|k| w[0][k] + (w[1][k] - w[0][k]) * left / length);
                return std::iter::once(start)
                    .chain(line[i + 1..].iter().copied())
                    .rev()
                    .collect();
            }
            left -= length;
        }
        vec![]
    };
    cut(cut(line.to_vec()))
}

/// Whether `line` is closed and goes round `p`.
fn surrounds(line: &[P], p: P) -> bool {
    let (Some(first), Some(last)) = (line.first(), line.last()) else {
        return false;
    };
    let length: f64 = line.windows(2).map(|w| distance(w[0], w[1])).sum();
    if distance(*first, *last) > length * 0.05 {
        return false;
    }
    let crossings = line.windows(2).filter(|w| {
        let (a, b) = (w[0], w[1]);
        (a[1] > p[1]) != (b[1] > p[1])
            && p[0] < a[0] + (p[1] - a[1]) * (b[0] - a[0]) / (b[1] - a[1])
    });
    !crossings.count().is_multiple_of(2)
}

/// Where `text` goes, and its size: where it was put unless something there crosses it. A closed shape round it is its
/// box or ring, so it stays inside.
pub(crate) fn clear(at: P, size: f64, text: &str, around: &Around) -> (P, f64) {
    let letters = letters(text);
    let reach = scaled(letters, at, size).grown(f64::from(RINGS) * STEP * size + 2.0);
    let near = |r: &Rect| r.x0 < reach.x1 && r.x1 > reach.x0 && r.y0 < reach.y1 && r.y1 > reach.y0;
    let (mut lines, mut boxes, mut rings, mut held) = (vec![], vec![], vec![], vec![]);
    for element in around.drawn.into_iter().flatten() {
        if let Element::Writing { at, size, text } = element {
            boxes.push(writing_box(*at, *size, text));
            continue;
        }
        let line = element.outline(0);
        if !near(&Rect::around(&line)) {
            continue;
        }
        let round = surrounds(&line, at);
        if let (true, Element::Oval { at, radii }) = (round, element) {
            rings.push((*at, *radii));
        } else {
            let shown = if round {
                line.clone()
            } else {
                shortened(&line, POKE * size)
            };
            let pieces = shown.windows(2).filter(|w| near(&Rect::around(w)));
            lines.extend(pieces.map(|w| (w[0], w[1])));
        }
        if round {
            held.push(line);
        }
    }
    boxes.extend(around.ink);
    boxes.retain(|b| near(b));

    // How bad a place is; it is enough to know that it is no better than `limit`.
    let cost = |at: P, size: f64, limit: f64| {
        let r = scaled(letters, at, size);
        let covered: f64 = boxes.iter().map(|b| r.overlap(b)).sum();
        let above = around.top.map_or(0.0, |top| (top - r.y0).max(0.0));
        let out = (around.sides.0 - r.x0).max(0.0) + (r.x1 - around.sides.1).max(0.0) + above;
        // How far the capitals reach out of the ring round them.
        let burst = |(centre, radii): &(P, P)| {
            let half = [r.width() / 2.0, 0.5 * size];
            let far = [0, 1].map(|k| ((at[k] - centre[k]).abs() + half[k]) / radii[k]);
            (far[0].hypot(far[1]) - 1.0).max(0.0) * (radii[0] + radii[1])
        };
        let mut bad = LETTERS * covered / size + rings.iter().map(burst).sum::<f64>() + 5.0 * out;
        for (a, b) in &lines {
            if bad >= limit {
                break;
            }
            bad += inside(&r, *a, *b);
        }
        bad
    };
    let start = cost(at, size, f64::MAX);
    if start <= TOUCH * size {
        return (at, size);
    }
    // The best so far: how bad it is, with what the change costs.
    let mut best = (start, at, size);
    for smaller in SIZES {
        for ring in 0..=RINGS {
            let change = ((1.0 - smaller) * SMALLER + f64::from(ring) * AWAY) * size;
            if change >= best.0 {
                break;
            }
            let far = f64::from(ring) * STEP * size;
            for i in 0..16 {
                let to = on_ellipse(at, far, far, f64::from(i) / 16.0);
                if held.iter().all(|line| surrounds(line, to)) {
                    let bad = cost(to, size * smaller, best.0 - change) + change;
                    if bad < best.0 {
                        best = (bad, to, size * smaller);
                    }
                }
                if ring == 0 {
                    break;
                }
            }
        }
    }
    (
        best.1.map(|v| (v * 10.0).round() / 10.0),
        (best.2 * 10.0).round() / 10.0,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ink_item::lines::{Line, read};

    fn drawn(lines: &[&str]) -> Vec<Element> {
        lines
            .iter()
            .flat_map(|l| match read(l, [0.0, 0.0], &mut None) {
                Some(Line::Draw(all)) => all,
                other => panic!("{l}: {other:?}"),
            })
            .collect()
    }
    /// Where `text` of size 28 at (500, 300) goes among `lines`.
    fn placed(text: &str, lines: &[&str], ink: &[Rect]) -> (P, f64) {
        let around = Around {
            drawn: [&drawn(lines), &[]],
            ink,
            sides: (0.0, 1000.0),
            top: None,
        };
        clear([500.0, 300.0], 28.0, text, &around)
    }
    const HERE: (P, f64) = ([500.0, 300.0], 28.0);

    #[test]
    fn writing_nothing_crosses_stays_where_it_was_put() {
        assert_eq!(placed("label", &[], &[]), HERE);
        assert_eq!(placed("label", &["L 0 340 1000 340"], &[]), HERE);
        // Bonds that end a little inside their letter, from both sides, and a ring round it.
        let bonds = [
            "L 400 300 488 300",
            "L 512 300 600 300",
            "L 510 287 560 240",
        ];
        assert_eq!(placed("N", &bonds, &[]), HERE);
        assert_eq!(placed("10", &["O 500 300 26 26"], &[]), HERE);
    }

    #[test]
    fn writing_wider_than_its_ring_is_written_smaller_in_it() {
        let ring = "O 500 300 90 30";
        assert_eq!(placed("9 tests", &[ring], &[]), HERE);
        let (at, size) = placed("19 tests +", &[ring], &[]);
        assert!(at == HERE.0 && size < 25.5, "{at:?} {size}");
    }

    #[test]
    fn writing_moves_off_a_line_other_writing_and_the_persons_ink() {
        let clear_of = |lines: &[&str], ink: &[Rect]| {
            let (at, size) = placed("SYN, seq=x", lines, ink);
            assert!(
                size == 28.0 && at != HERE.0 && distance(at, HERE.0) < 90.0,
                "{at:?}"
            );
            writing_box(at, size, "SYN, seq=x")
        };
        let above = clear_of(&["L 300 290 700 310"], &[]);
        assert!(above.y1 <= 300.0 || above.y0 >= 300.0);
        let other = writing_box([500.0, 310.0], 28.0, "ACK");
        assert!(clear_of(&["T 500 310 28 ACK"], &[]).overlap(&other) < 28.0);
        let ink = Rect::centred([500.0, 330.0], 200.0, 60.0);
        assert!(clear_of(&[], &[ink]).overlap(&ink) < 28.0);
    }

    #[test]
    fn a_sign_and_what_follows_it_do_not_touch() {
        // Placed for narrower letters than the pen's.
        let sign = drawn(&["T 60 380 30 ="]);
        let around = Around {
            drawn: [&sign, &[]],
            ink: &[],
            sides: (0.0, 1000.0),
            top: None,
        };
        let (at, size) = clear([170.0, 380.0], 34.0, "e^3 - e^0", &around);
        let gap = writing_box(at, size, "e^3 - e^0").x0 - writing_box([60.0, 380.0], 30.0, "=").x1;
        assert!(size == 34.0 && (-1.5..12.0).contains(&gap), "{at:?} {gap}");
    }

    #[test]
    fn writing_wider_than_its_box_is_written_smaller_and_never_leaves_it() {
        let wide = glyphs::width("front end", 28.0);
        let (l, r) = (500.0 - wide * 0.47, 500.0 + wide * 0.47);
        let outline = format!("L {l} 270 {r} 270 {r} 330 {l} 330 {l} 270");
        let (at, size) = placed("front end", &[&outline], &[]);
        assert!((19.0..28.0).contains(&size), "{size}");
        let r = writing_box(at, size, "front end");
        assert!(r.x0 >= l - 1.0 && (at[1] - 300.0).abs() < 20.0, "{at:?}");
    }

    #[test]
    fn writing_stays_below_the_top_when_there_is_one() {
        // Ink just under the writing, which is near the top: free room is above it, off the page.
        let ink = [Rect::centred([500.0, 48.0], 900.0, 36.0)];
        let top_of = |top| {
            let around = Around {
                drawn: [&[], &[]],
                ink: &ink,
                sides: (0.0, 1000.0),
                top,
            };
            let (at, size) = clear([500.0, 20.0], 28.0, "label", &around);
            writing_box(at, size, "label").y0
        };
        assert!(top_of(None) < -5.0, "{}", top_of(None));
        assert!(top_of(Some(0.0)) >= -2.0, "{}", top_of(Some(0.0)));
    }

    #[test]
    fn writing_stays_between_the_sides() {
        let around = Around {
            drawn: [&[], &[]],
            ink: &[],
            sides: (0.0, 1000.0),
            top: None,
        };
        let (at, size) = clear([990.0, 100.0], 28.0, "= e^3 - 1", &around);
        assert!(writing_box(at, size, "= e^3 - 1").x1 <= 1002.0, "{at:?}");
    }
}
