//! Placement (companion ink v1 K3): labels pick among 8 slots round their anchor, curves bend off what is in the way.
//! A mark that would collide is moved, never dropped.
use super::geometry::{P, Rect, distance, quad_points};

/// Slots round an anchor, as (x, y) sides: right, below, left, above, then the corners.
pub(crate) const RIGHT: usize = 0;
pub(crate) const BELOW: usize = 1;
pub(crate) const ABOVE: usize = 3;
const SLOTS: [(f64, f64); 8] = [
    (1.0, 0.0),
    (0.0, 1.0),
    (-1.0, 0.0),
    (0.0, -1.0),
    (1.0, 1.0),
    (1.0, -1.0),
    (-1.0, 1.0),
    (-1.0, -1.0),
];
const GAPS: [f64; 3] = [8.0, 36.0, 80.0];

/// What a new mark must keep off, and the column it should stay inside.
#[derive(Clone)]
pub(crate) struct Scene {
    pub taken: Vec<Rect>,
    pub left: f64,
    pub right: f64,
}
impl Scene {
    /// How much of `r` lands on something or leaves the column.
    pub fn cost(&self, r: &Rect) -> f64 {
        let outside = (self.left - r.x0).max(0.0) + (r.x1 - self.right).max(0.0);
        outside * r.height() + self.taken.iter().map(|t| r.overlap(t)).sum::<f64>()
    }
    /// A `w` by `h` box beside `anchor`: the `prefer` slot if it is clear, else the cheapest of the 8, moving
    /// further out while all of them collide.
    pub fn slot(&self, w: f64, h: f64, anchor: Rect, prefer: usize) -> Rect {
        let centre = anchor.centre();
        let mut best = (f64::MAX, Rect::centred(centre, w, h));
        for gap in GAPS {
            for i in std::iter::once(prefer).chain((0..SLOTS.len()).filter(|i| *i != prefer)) {
                let (sx, sy) = SLOTS[i];
                let at = [
                    centre[0] + sx * ((anchor.width() + w) / 2.0 + gap),
                    centre[1] + sy * ((anchor.height() + h) / 2.0 + gap),
                ];
                let rect = Rect::centred(at, w, h);
                let cost = self.cost(&rect);
                if cost == 0.0 {
                    return rect;
                }
                if cost < best.0 {
                    best = (cost, rect);
                }
            }
        }
        best.1
    }
    /// Marks the room a drawn path takes, as small boxes along it.
    pub fn take_path(&mut self, points: &[P]) {
        for pair in points.windows(2) {
            self.taken.push(Rect::around(pair).grown(3.0));
        }
    }
}

/// The quadratic from `a` to `b` whose bulge crosses the least of `keep_off` (boxes holding either end do not
/// count). `bulges` are tried in order, as fractions of the length to the left of travel; the first clear one wins.
pub(crate) fn curve(a: P, b: P, bulges: &[f64], keep_off: &[Rect]) -> [P; 3] {
    let len = distance(a, b).max(1.0);
    let normal = [(b[1] - a[1]) / len, -(b[0] - a[0]) / len];
    let walls: Vec<&Rect> = keep_off
        .iter()
        .filter(|r| !r.contains(a) && !r.contains(b))
        .collect();
    let mut best: Option<(usize, [P; 3])> = None;
    for bulge in bulges {
        // The control point sits twice as far out as the curve reaches.
        let reach = 2.0 * bulge * len;
        let control = [0, 1].map(|i| (a[i] + b[i]) / 2.0 + normal[i] * reach);
        let curve = [a, control, b];
        let hits = quad_points(&curve, 24)
            .iter()
            .filter(|p| walls.iter().any(|r| r.contains(**p)))
            .count();
        if best.is_none_or(|(least, _)| hits < least) {
            best = Some((hits, curve));
        }
        if hits == 0 {
            break;
        }
    }
    best.map_or([a, a, b], |(_, curve)| curve)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scene(taken: Vec<Rect>) -> Scene {
        Scene {
            taken,
            left: 0.0,
            right: 1000.0,
        }
    }

    #[test]
    fn a_label_moves_off_what_is_there_and_stays_in_the_column() {
        let anchor = Rect::centred([500.0, 500.0], 100.0, 100.0);
        let clear = scene(vec![anchor]).slot(80.0, 30.0, anchor, RIGHT);
        assert!(clear.x0 > anchor.x1);
        let blocked = scene(vec![anchor, clear]).slot(80.0, 30.0, anchor, RIGHT);
        assert_eq!(blocked.overlap(&clear) + blocked.overlap(&anchor), 0.0);
        let edge = Rect::centred([980.0, 500.0], 40.0, 40.0);
        assert!(scene(vec![edge]).slot(120.0, 30.0, edge, RIGHT).x1 <= 1000.0);
    }

    #[test]
    fn a_curve_bends_round_a_box_in_its_way() {
        let wall = Rect::centred([500.0, 500.0], 100.0, 100.0);
        let curve = curve([200.0, 500.0], [800.0, 500.0], &[0.0, 0.2, -0.2], &[wall]);
        assert!(
            quad_points(&curve, 48).iter().all(|p| !wall.contains(*p)),
            "{curve:?}"
        );
    }
}
