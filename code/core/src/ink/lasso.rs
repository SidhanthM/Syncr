//! The lasso rule, one for the phone and the Mac: a stroke is taken when at least half its points, placed by its
//! transform, are inside the loop (even-odd).

use crate::types::Affine;

/// A stroke's points (x and y only) and where its transform puts them.
#[derive(Clone, Debug, uniffi::Record)]
pub struct LassoStroke {
    pub x: Vec<f32>,
    pub y: Vec<f32>,
    pub transform: Affine,
}

/// The loop's edges, bucketed by horizontal band, so a point is tested against only the edges that cross its band.
struct Loop {
    edges: Vec<[f32; 4]>,
    bands: Vec<Vec<usize>>,
    min: (f32, f32),
    max: (f32, f32),
    band: f32,
}

impl Loop {
    /// `polygon` is x0, y0, x1, y1, ...; fewer than three corners encloses nothing.
    fn new(polygon: &[f32]) -> Option<Loop> {
        let corners: Vec<(f32, f32)> = polygon.chunks_exact(2).map(|p| (p[0], p[1])).collect();
        if corners.len() < 3 {
            return None;
        }
        let mut min = (f32::MAX, f32::MAX);
        let mut max = (f32::MIN, f32::MIN);
        for &(x, y) in &corners {
            min = (min.0.min(x), min.1.min(y));
            max = (max.0.max(x), max.1.max(y));
        }
        let count = (corners.len() / 2).clamp(1, 512);
        let mut found = Loop {
            edges: Vec::with_capacity(corners.len()),
            bands: vec![Vec::new(); count],
            min,
            max,
            band: ((max.1 - min.1) / count as f32).max(1e-6),
        };
        for (i, &(x0, y0)) in corners.iter().enumerate() {
            let (x1, y1) = corners[(i + 1) % corners.len()];
            for k in found.row(y0.min(y1))..=found.row(y0.max(y1)) {
                found.bands[k].push(i);
            }
            found.edges.push([x0, y0, x1, y1]);
        }
        Some(found)
    }

    fn row(&self, y: f32) -> usize {
        (((y - self.min.1) / self.band) as usize).min(self.bands.len() - 1)
    }

    fn contains(&self, x: f32, y: f32) -> bool {
        if x < self.min.0 || x > self.max.0 || y < self.min.1 || y > self.max.1 {
            return false;
        }
        let mut inside = false;
        for &e in &self.bands[self.row(y)] {
            let [x0, y0, x1, y1] = self.edges[e];
            if (y0 > y) != (y1 > y) && x < (x1 - x0) * (y - y0) / (y1 - y0) + x0 {
                inside = !inside;
            }
        }
        inside
    }

    fn takes(&self, stroke: &LassoStroke) -> bool {
        let count = stroke.x.len().min(stroke.y.len());
        let need = count.div_ceil(2);
        let t = &stroke.transform;
        let mut inside = 0;
        for i in 0..count {
            let (x, y) = (f64::from(stroke.x[i]), f64::from(stroke.y[i]));
            let px = (t.a * x + t.c * y + t.tx) as f32;
            let py = (t.b * x + t.d * y + t.ty) as f32;
            inside += usize::from(self.contains(px, py));
            // Stop as soon as the answer is certain either way.
            if inside >= need {
                return true;
            }
            if inside + (count - i - 1) < need {
                return false;
            }
        }
        false
    }
}

/// Which of `strokes` the lasso `polygon` (x0, y0, x1, y1, ...) takes, one answer for each.
#[uniffi::export]
pub fn lasso_takes(polygon: Vec<f32>, strokes: Vec<LassoStroke>) -> Vec<bool> {
    let found = Loop::new(&polygon);
    strokes
        .iter()
        .map(|s| found.as_ref().is_some_and(|l| l.takes(s)))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stroke(points: &[(f32, f32)], tx: f64) -> LassoStroke {
        LassoStroke {
            x: points.iter().map(|p| p.0).collect(),
            y: points.iter().map(|p| p.1).collect(),
            transform: Affine {
                a: 1.0,
                b: 0.0,
                c: 0.0,
                d: 1.0,
                tx,
                ty: 0.0,
            },
        }
    }

    #[test]
    fn a_stroke_is_taken_when_half_its_placed_points_are_inside() {
        let square = vec![0.0, 0.0, 100.0, 0.0, 100.0, 100.0, 0.0, 100.0];
        let half = stroke(
            &[(10.0, 50.0), (90.0, 50.0), (110.0, 50.0), (190.0, 50.0)],
            0.0,
        );
        let third = stroke(&[(10.0, 50.0), (110.0, 50.0), (150.0, 50.0)], 0.0);
        let outside = stroke(&[(190.0, 50.0), (200.0, 50.0)], 0.0);
        let moved_in = stroke(&[(190.0, 50.0), (200.0, 50.0)], -180.0);
        let empty = stroke(&[], 0.0);
        assert_eq!(
            lasso_takes(
                square.clone(),
                vec![half.clone(), third, outside, moved_in, empty]
            ),
            [true, false, false, true, false]
        );
        assert_eq!(lasso_takes(square[..4].to_vec(), vec![half]), [false]);
    }
}
