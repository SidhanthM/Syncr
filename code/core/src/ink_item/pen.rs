//! The pen (companion ink v1 K5): a path in, stored samples out. It resamples, wanders a little, slows into corners
//! and presses by speed, nib angle and taper. The same path and seed give the same samples on every device: only
//! `+ - * / sqrt` are used.
//!
//! Ported from the prototype's `synth` with its lengths tripled into canvas units, played at the quick hand.
use super::geometry::{P, distance};
use crate::SampleChannels;

/// Playback is twice the prototype's natural speed, strokes and pauses alike.
const QUICK: f64 = 2.0;
/// The angle a Fountain nib is held at (0.7 radians), as its cosine and sine.
const NIB: (f64, f64) = (0.764_842_187_284_488_4, 0.644_217_687_237_691);
const NIB_SHARE: f64 = 0.45;

struct Hand {
    step: f64,
    wander: f64,
    wave: f64,
    bow: f64,
    speed: f64,
    ease: f64,
    corner: f64,
}
const SHAPE: Hand = Hand {
    step: 4.5,
    wander: 1.5,
    wave: 102.0,
    bow: 0.012,
    speed: 1860.0,
    ease: 78.0,
    corner: 2.2,
};
const LETTER: Hand = Hand {
    step: 2.1,
    wander: 0.36,
    wave: 27.0,
    bow: 0.0,
    speed: 1290.0,
    ease: 24.0,
    corner: 1.1,
};

struct Random(u32);
impl Random {
    /// The next value in [0, 1).
    fn next(&mut self) -> f64 {
        self.0 = self.0.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        f64::from(self.0) / 4_294_967_296.0
    }
}
/// Smooth noise in [-1, 1] along a line, from 64 values at whole steps.
fn noise(values: &[f64; 64], x: f64) -> f64 {
    let (i, f) = (x.floor(), x - x.floor());
    let at = |k: f64| values[(k as usize) & 63];
    let u = f * f * (3.0 - 2.0 * f);
    at(i) + (at(i + 1.0) - at(i)) * u
}

/// Points every `step` along the path, ends kept.
fn resample(path: &[P], step: f64) -> Vec<P> {
    let mut out = vec![path[0]];
    let mut carry = 0.0;
    for pair in path.windows(2) {
        let (a, b) = (pair[0], pair[1]);
        let len = distance(a, b);
        if len < 1e-6 {
            continue;
        }
        let mut d = step - carry;
        while d <= len {
            out.push([0, 1].map(|i| a[i] + (b[i] - a[i]) * d / len));
            d += step;
        }
        carry = len - (d - step);
    }
    let last = path[path.len() - 1];
    if out.len() < 2 || distance(last, out[out.len() - 1]) > step * 0.3 {
        out.push(last);
    }
    out
}
fn smoothed(points: Vec<P>, k: usize) -> Vec<P> {
    let n = points.len();
    (0..n)
        .map(|i| {
            let m = k.min(i).min(n - 1 - i);
            let window = &points[i - m..=i + m];
            [0, 1].map(|axis| window.iter().map(|p| p[axis]).sum::<f64>() / window.len() as f64)
        })
        .collect()
}
/// The unit vector from `a` to `b`, or none.
fn heading(a: P, b: P) -> P {
    let len = distance(a, b);
    if len < 1e-9 {
        [0.0, 0.0]
    } else {
        [(b[0] - a[0]) / len, (b[1] - a[1]) / len]
    }
}

/// One stroke along `path` (at least one point), `smooth` neighbours averaged each side.
pub(crate) fn stroke(path: &[P], smooth: usize, lettering: bool, seed: u32) -> SampleChannels {
    let hand = if lettering { &LETTER } else { &SHAPE };
    let mut random = Random(seed.max(1));
    let mut wobble = Random(seed.wrapping_mul(7).wrapping_add(3).max(1));
    let values: [f64; 64] = std::array::from_fn(|_| wobble.next() * 2.0 - 1.0);
    let p = smoothed(resample(path, hand.step), smooth);
    let n = p.len();
    let mut s = vec![0.0; n];
    for i in 1..n {
        s[i] = s[i - 1] + distance(p[i - 1], p[i]);
    }
    let len = s[n - 1].max(0.01);
    // Only a straight line bows.
    let bow = if path.len() == 2 {
        (random.next() - 0.5) * 2.0 * hand.bow * len
    } else {
        0.0
    };
    let phase = random.next() * 50.0;
    let q: Vec<P> = (0..n)
        .map(|i| {
            let [tx, ty] = heading(p[i.saturating_sub(1)], p[(i + 1).min(n - 1)]);
            let along = s[i] / len;
            // A parabola stands for the half sine: zero at both ends, one in the middle.
            let d = noise(&values, s[i] / hand.wave + phase) * hand.wander
                + bow * 4.0 * along * (1.0 - along);
            [p[i][0] - ty * d, p[i][1] + tx * d]
        })
        .collect();
    const K: usize = 4;
    let mut direction = vec![[0.0, 0.0]; n];
    let raw: Vec<f64> = (0..n)
        .map(|i| {
            let before = heading(q[i.saturating_sub(K)], q[i]);
            let after = heading(q[i], q[(i + K).min(n - 1)]);
            direction[i] = if i + 1 < n { after } else { before };
            // The chord between the two headings stands for the angle between them.
            let turn = if i < K || i + K >= n {
                0.0
            } else {
                distance(before, after)
            };
            let ease = 1f64
                .min((s[i] + 9.0) / hand.ease)
                .min((len - s[i] + 9.0) / hand.ease);
            hand.speed * ((0.25 + 0.75 * ease) / (1.0 + hand.corner * turn)).max(0.16)
        })
        .collect();
    let speed: Vec<f64> = (0..n)
        .map(|i| (raw[i.saturating_sub(1)] + raw[i] + raw[(i + 1).min(n - 1)]) / 3.0)
        .collect();
    let (taper_in, taper_out) = ((len * 0.25).min(21.0), (len * 0.35).min(39.0));
    let mut seconds = 0.0;
    let mut out = SampleChannels {
        x: Vec::with_capacity(n),
        y: Vec::with_capacity(n),
        pressure: Vec::with_capacity(n),
        elapsed_ms: Vec::with_capacity(n),
        tilt: None,
        orientation: None,
    };
    for i in 0..n {
        if i > 0 {
            seconds += (s[i] - s[i - 1]) / ((speed[i] + speed[i - 1]) / 2.0);
        }
        let mut pressure = (1.08 - 0.8 * speed[i] / hand.speed).clamp(0.0, 1.0);
        let across = (direction[i][1] * NIB.0 - direction[i][0] * NIB.1).abs();
        pressure *= 1.0 - NIB_SHARE + NIB_SHARE * 1.6 * across;
        if len > 15.0 {
            pressure *= 1f64
                .min((s[i] + 4.5) / taper_in)
                .min((len - s[i]) / taper_out + 0.1);
        }
        out.x.push(q[i][0] as f32);
        out.y.push(q[i][1] as f32);
        out.pressure.push(pressure.clamp(0.08, 1.0) as f32);
        out.elapsed_ms
            .push((seconds * 1000.0 / QUICK).round() as u32);
    }
    out
}

/// The pen's time off the paper before a stroke: a base gap plus the hop from where the last stroke ended, longer
/// at the start of a step and short between the strokes of one label. Replay needs only the stored strokes.
#[uniffi::export]
pub fn ink_pause_ms(
    from_x: f32,
    from_y: f32,
    to_x: f32,
    to_y: f32,
    same_label: bool,
    new_step: bool,
) -> u32 {
    let hop = distance([from_x.into(), from_y.into()], [to_x.into(), to_y.into()]);
    let base = if same_label { 0.03 } else { 0.08 };
    let step = if new_step { 0.34 } else { 0.0 };
    ((base + hop / 3300.0 + step) * 1000.0 / QUICK).round() as u32
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_stroke_slows_into_a_corner_and_tapers_at_its_ends() {
        let corner = stroke(&[[0.0, 0.0], [300.0, 0.0], [300.0, 300.0]], 2, false, 7);
        let times = &corner.elapsed_ms;
        let n = times.len();
        let near = |x: f32, y: f32| {
            (0..n)
                .min_by_key(|i| ((corner.x[*i] - x).abs() + (corner.y[*i] - y).abs()) as u32)
                .unwrap()
        };
        let pace = |i: usize| times[i + 6] - times[i - 6];
        assert!(pace(near(300.0, 0.0)) > pace(near(150.0, 0.0)));
        assert!(corner.pressure[0] < corner.pressure[n / 4]);
        assert!(corner.pressure[n - 1] < corner.pressure[n / 4]);
        // 600 units at the quick hand: a few tenths of a second.
        assert!((150..700).contains(&times[n - 1]), "{}", times[n - 1]);
    }

    #[test]
    fn the_same_path_and_seed_give_the_same_stroke() {
        let path = [[10.0, 10.0], [200.0, 40.0]];
        assert_eq!(stroke(&path, 2, false, 3), stroke(&path, 2, false, 3));
        assert_ne!(stroke(&path, 2, false, 3), stroke(&path, 2, false, 4));
        assert_eq!(stroke(&[[1.0, 1.0]], 1, true, 0).x.len(), 2);
    }

    #[test]
    fn pauses_grow_with_the_hop() {
        assert_eq!(ink_pause_ms(0.0, 0.0, 0.0, 0.0, true, false), 15);
        assert_eq!(ink_pause_ms(0.0, 0.0, 0.0, 0.0, false, false), 40);
        assert_eq!(ink_pause_ms(0.0, 0.0, 330.0, 0.0, false, true), 260);
    }
}
