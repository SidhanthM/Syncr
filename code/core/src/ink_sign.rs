//! A handwritten `?` or `=`, told from the shape of the last two strokes, on the device and at no cost. In "when I
//! pause" either one asks. A wrong guess only costs one read, so what looks like something else is passed over.
use crate::decode_samples;

/// What was just written.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum WrittenSign {
    Question,
    Equals,
}

/// Anything smaller than this, in canvas units, is a tap or a jitter and not a sign.
const LEAST: f64 = 6.0;

type Point = [f64; 2];

/// One stroke's points and the box round them.
struct Stroke {
    points: Vec<Point>,
    low: Point,
    high: Point,
}

impl Stroke {
    fn read(blob: Vec<u8>) -> Option<Self> {
        let samples = decode_samples(blob).ok()?;
        let points: Vec<Point> = (samples.x.iter().zip(&samples.y))
            .map(|(x, y)| [f64::from(*x), f64::from(*y)])
            .collect();
        let first = *points.first()?;
        let (low, high) = points.iter().fold((first, first), |(low, high), p| {
            (
                [low[0].min(p[0]), low[1].min(p[1])],
                [high[0].max(p[0]), high[1].max(p[1])],
            )
        });
        Some(Self { points, low, high })
    }

    fn size(&self) -> Point {
        [self.high[0] - self.low[0], self.high[1] - self.low[1]]
    }

    /// A nearly straight, nearly level line.
    fn bar(&self) -> Option<Bar> {
        let (mut from, mut to) = (self.points[0], self.points[self.points.len() - 1]);
        if from[0] > to[0] {
            (from, to) = (to, from);
        }
        let (dx, dy) = (to[0] - from[0], to[1] - from[1]);
        let length = dx.hypot(dy);
        let travel: f64 = self.points.windows(2).map(|w| apart(w[0], w[1])).sum();
        // About 27 degrees from level at most.
        (length >= LEAST && travel <= length * 1.18 && dy.abs() <= dx * 0.5).then(|| Bar {
            middle: [(from[0] + to[0]) / 2.0, (from[1] + to[1]) / 2.0],
            way: [dx / length, dy / length],
            length,
        })
    }
}

struct Bar {
    middle: Point,
    /// The unit vector along it, left to right.
    way: Point,
    length: f64,
}

impl Bar {
    /// How far `other`'s middle is along this one and beside it, both without sign.
    fn offset(&self, other: &Bar) -> (f64, f64) {
        let d = [
            other.middle[0] - self.middle[0],
            other.middle[1] - self.middle[1],
        ];
        (
            (d[0] * self.way[0] + d[1] * self.way[1]).abs(),
            (d[1] * self.way[0] - d[0] * self.way[1]).abs(),
        )
    }

    /// Within about 17 degrees.
    fn parallel(&self, other: &Bar) -> bool {
        (self.way[0] * other.way[1] - self.way[1] * other.way[0]).abs() <= 0.3
    }

    /// The share of the shorter one that lies beside the other.
    fn overlap(&self, other: &Bar) -> f64 {
        let (along, _) = self.offset(other);
        ((self.length + other.length) / 2.0 - along) / self.length.min(other.length)
    }
}

fn apart(a: Point, b: Point) -> f64 {
    (b[0] - a[0]).hypot(b[1] - a[1])
}

/// Two level strokes of about one length, one over the other, with no other ink on them.
fn equals(a: &Stroke, b: &Stroke, others: &[Stroke]) -> Option<WrittenSign> {
    let (one, two) = (a.bar()?, b.bar()?);
    let length = (one.length + two.length) / 2.0;
    let (_, gap) = one.offset(&two);
    let alike = one.length.min(two.length) >= 0.55 * one.length.max(two.length);
    if !(alike
        && one.parallel(&two)
        && one.overlap(&two) >= 0.6
        && (0.08..=0.7).contains(&(gap / length)))
    {
        return None;
    }
    // Ink on them makes them part of something else: the upright of an E or an F, the stroke of a ≠.
    let low = [
        a.low[0].min(b.low[0]) - 0.08 * length,
        a.low[1].min(b.low[1]) - 0.1 * length,
    ];
    let high = [
        a.high[0].max(b.high[0]) + 0.08 * length,
        a.high[1].max(b.high[1]) + 0.1 * length,
    ];
    let touched = others.iter().any(|s| {
        s.points
            .iter()
            .any(|p| (low[0]..=high[0]).contains(&p[0]) && (low[1]..=high[1]).contains(&p[1]))
    });
    // A third bar as near makes it a ≡ or a hatch.
    let reach = 1.5 * gap.max(0.2 * length);
    let third = others.iter().filter_map(Stroke::bar).any(|bar| {
        [&one, &two]
            .iter()
            .any(|b| b.parallel(&bar) && b.overlap(&bar) >= 0.4 && b.offset(&bar).1 <= reach)
    });
    (!touched && !third).then_some(WrittenSign::Equals)
}

/// A hook, taller than it is flat, that bulges to the right high up and comes back to end low near its middle, with
/// a dot under that end.
fn question(hook: &Stroke, dot: &Stroke) -> Option<WrittenSign> {
    let [width, height] = hook.size();
    let [dot_width, dot_height] = dot.size();
    if height < 2.0 * LEAST || !(0.22..=1.25).contains(&(width / height)) {
        return None;
    }
    let small = dot_width.max(dot_height) <= 0.25 * height;
    let start = hook.points[0];
    let end = hook.points[hook.points.len() - 1];
    // The first of the rightmost points: where the bulge turns back.
    let (turn, right) = hook
        .points
        .iter()
        .enumerate()
        .rev()
        .max_by(|a, b| a.1[0].total_cmp(&b.1[0]))?;
    // How far down the hook a height is, from 0 at its top to 1.
    let down = |y: f64| (y - hook.low[1]) / height;
    // Where the last fifth of it sets out: a ? ends going down, a 2 goes off to the right.
    let tail = hook.points[hook.points.len() * 4 / 5];
    let (across, fall) = (end[0] - tail[0], end[1] - tail[1]);
    let shaped = turn > 0
        && turn + 1 < hook.points.len()
        // Starts high, left of the bulge, and rises from there: a 7 sets out along its top.
        && (0.1..=0.55).contains(&down(start[1]))
        && right[0] - start[0] >= 0.35 * width
        // The bulge is in the upper part, and round: a 7 turns in its very top corner.
        && (0.08..=0.6).contains(&down(right[1]))
        // Ends at the foot, back from the bulge, on its way down.
        && down(end[1]) >= 0.8
        && right[0] - end[0] >= 0.15 * width
        && fall > 0.0
        && across <= 0.6 * fall;
    let under = [
        (dot.low[0] + dot.high[0]) / 2.0 - end[0],
        dot.low[1] - hook.high[1],
    ];
    let below = under[0].abs() <= 0.3 * height && (-0.08..=0.7).contains(&(under[1] / height));
    (small && shaped && below).then_some(WrittenSign::Question)
}

/// The sign the newest strokes end in, if they end in one. `strokes` are those just written, oldest first, as SYNS
/// bytes where they lie on the page: the last two are read as the sign, and the ones before them tell a `=` from the
/// bars of a letter or of a hatch.
#[uniffi::export]
pub fn written_sign(strokes: Vec<Vec<u8>>) -> Option<WrittenSign> {
    let mut read: Vec<Stroke> = strokes.into_iter().filter_map(Stroke::read).collect();
    let (b, a) = (read.pop()?, read.pop()?);
    equals(&a, &b, &read)
        .or_else(|| question(&a, &b))
        .or_else(|| question(&b, &a))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{SampleChannels, encode_samples};

    /// A letter's strokes through corner points, on a square 100 high, y down.
    type Drawn = &'static [&'static [Point]];

    const EQUALS: Drawn = &[&[[0.0, 40.0], [60.0, 40.0]], &[[0.0, 62.0], [60.0, 62.0]]];
    const HOOK: &[Point] = &[
        [2.0, 22.0],
        [12.0, 6.0],
        [30.0, 0.0],
        [48.0, 8.0],
        [52.0, 22.0],
        [44.0, 36.0],
        [30.0, 46.0],
        [26.0, 58.0],
        [26.0, 72.0],
    ];
    const DOT: &[Point] = &[[26.0, 92.0], [28.0, 94.0]];
    const QUESTION: Drawn = &[HOOK, DOT];

    /// What is not a sign.
    const NOT: [(&str, Drawn); 17] = [
        (
            "z",
            &[&[[0.0, 40.0], [50.0, 40.0], [0.0, 90.0], [50.0, 90.0]]],
        ),
        (
            "2 and a full stop",
            &[
                &[
                    [2.0, 20.0],
                    [20.0, 2.0],
                    [45.0, 12.0],
                    [40.0, 35.0],
                    [0.0, 80.0],
                    [50.0, 80.0],
                ],
                &[[66.0, 78.0], [68.0, 80.0]],
            ],
        ),
        (
            "7 and a dot",
            &[
                &[[0.0, 0.0], [50.0, 0.0], [20.0, 75.0]],
                &[[20.0, 92.0], [22.0, 94.0]],
            ],
        ),
        (
            "a bracket and a full stop",
            &[
                &[
                    [0.0, 0.0],
                    [18.0, 25.0],
                    [20.0, 50.0],
                    [14.0, 78.0],
                    [0.0, 100.0],
                ],
                &[[34.0, 84.0], [36.0, 86.0]],
            ],
        ),
        (
            "!",
            &[&[[10.0, 0.0], [11.0, 65.0]], &[[11.0, 90.0], [13.0, 92.0]]],
        ),
        (
            "i",
            &[&[[10.0, 30.0], [11.0, 90.0]], &[[10.0, 8.0], [12.0, 10.0]]],
        ),
        ("a hook alone", &[HOOK]),
        ("a minus", &[&[[0.0, 50.0], [60.0, 50.0]]]),
        (
            "a minus after a letter",
            &[&[[0.0, 20.0], [30.0, 80.0]], &[[50.0, 50.0], [90.0, 50.0]]],
        ),
        (
            "F",
            &[
                &[[0.0, 0.0], [0.0, 100.0]],
                &[[0.0, 0.0], [55.0, 0.0]],
                &[[0.0, 42.0], [45.0, 42.0]],
            ],
        ),
        (
            "two strokes of an E",
            &[
                &[[0.0, 0.0], [0.0, 100.0]],
                &[[0.0, 0.0], [60.0, 0.0]],
                &[[0.0, 50.0], [50.0, 50.0]],
                &[[0.0, 100.0], [60.0, 100.0]],
            ],
        ),
        (
            "the middle and foot of a small E",
            &[
                &[[0.0, 0.0], [0.0, 60.0], [60.0, 60.0]],
                &[[0.0, 0.0], [60.0, 0.0]],
                &[[0.0, 30.0], [55.0, 30.0]],
            ],
        ),
        (
            "a fraction bar under its top",
            &[&[[20.0, 0.0], [20.0, 35.0]], &[[0.0, 50.0], [50.0, 50.0]]],
        ),
        (
            "a hatch",
            &[
                &[[0.0, 20.0], [60.0, 20.0]],
                &[[0.0, 34.0], [60.0, 34.0]],
                &[[0.0, 48.0], [60.0, 48.0]],
                &[[0.0, 62.0], [60.0, 62.0]],
            ],
        ),
        (
            "not equal",
            &[
                &[[45.0, 25.0], [15.0, 80.0]],
                &[[0.0, 40.0], [60.0, 40.0]],
                &[[0.0, 62.0], [60.0, 62.0]],
            ],
        ),
        (
            "two dashes side by side",
            &[&[[0.0, 50.0], [30.0, 50.0]], &[[45.0, 52.0], [75.0, 52.0]]],
        ),
        (
            "two slopes",
            &[&[[0.0, 0.0], [40.0, 60.0]], &[[20.0, 0.0], [60.0, 60.0]]],
        ),
    ];

    /// Strokes scaled, leaned (`slant`, top to the right), turned by `turn` radians, and sampled with a small
    /// wobble, as a hand writes.
    fn written(drawn: Drawn, scale: f64, slant: f64, turn: f64) -> Vec<Vec<u8>> {
        let stroke = |corners: &&[Point]| {
            let mut points = vec![];
            for pair in corners.windows(2) {
                for i in 0..12 {
                    let f = f64::from(i) / 12.0;
                    points.push([0, 1].map(|k| pair[0][k] + (pair[1][k] - pair[0][k]) * f));
                }
            }
            points.push(corners[corners.len() - 1]);
            let n = points.len();
            let (x, y) = (points.iter().enumerate())
                .map(|(i, p)| {
                    let wobble = [0.6, -0.4, 0.2, -0.5][i % 4];
                    let (x, y) = (p[0] + slant * (100.0 - p[1]) + wobble, p[1] - wobble);
                    let (s, c) = turn.sin_cos();
                    (
                        (300.0 + scale * (x * c - y * s)) as f32,
                        (500.0 + scale * (x * s + y * c)) as f32,
                    )
                })
                .unzip();
            encode_samples(SampleChannels {
                x,
                y,
                pressure: vec![0.5; n],
                elapsed_ms: (0..n as u32).collect(),
                tilt: None,
                orientation: None,
            })
            .unwrap()
        };
        drawn.iter().map(stroke).collect()
    }

    /// Small and large, upright and leaning, a little turned.
    fn hands() -> impl Iterator<Item = (f64, f64, f64)> {
        [0.2, 0.45, 1.0, 3.0].into_iter().flat_map(|scale| {
            [-0.15, 0.0, 0.2, 0.35]
                .into_iter()
                .flat_map(move |slant| [-0.17, 0.0, 0.17].map(move |turn| (scale, slant, turn)))
        })
    }

    #[test]
    fn a_question_mark_and_an_equals_sign_of_many_hands_are_told() {
        for (scale, slant, turn) in hands() {
            let sign = |drawn| written_sign(written(drawn, scale, slant, turn));
            let hand = format!("scale {scale} slant {slant} turn {turn}");
            assert_eq!(sign(EQUALS), Some(WrittenSign::Equals), "{hand}");
            assert_eq!(sign(QUESTION), Some(WrittenSign::Question), "{hand}");
        }
        // The dot first, the bars the other way round, and after a sum.
        let mut dot_first = written(QUESTION, 1.0, 0.0, 0.0);
        dot_first.reverse();
        assert_eq!(written_sign(dot_first), Some(WrittenSign::Question));
        const BACK: Drawn = &[&[[60.0, 62.0], [0.0, 62.0]], &[[60.0, 40.0], [0.0, 40.0]]];
        assert_eq!(
            written_sign(written(BACK, 1.0, 0.0, 0.0)),
            Some(WrittenSign::Equals)
        );
        const SUM: Drawn = &[
            &[[-50.0, 20.0], [-20.0, 80.0]],
            &[[-20.0, 20.0], [-50.0, 80.0]],
            &[[0.0, 40.0], [60.0, 40.0]],
            &[[0.0, 62.0], [60.0, 62.0]],
        ];
        assert_eq!(
            written_sign(written(SUM, 0.4, 0.1, 0.0)),
            Some(WrittenSign::Equals)
        );
    }

    #[test]
    fn what_looks_like_them_is_passed_over() {
        for (name, drawn) in NOT {
            for (scale, slant, turn) in hands() {
                let sign = written_sign(written(drawn, scale, slant, turn));
                assert_eq!(sign, None, "{name} scale {scale} slant {slant} turn {turn}");
            }
        }
        assert_eq!(written_sign(vec![]), None);
        assert_eq!(written_sign(vec![vec![1, 2, 3], vec![]]), None);
    }
}
