//! The waiting pen: what is drawn between a question and its answer. It underlines what was asked, goes on in loops
//! behind the words of the waiting line, and runs into the first letter or stroke. A moment comes from the clock and
//! the places alone, so both apps draw the same and nothing is stored. Points at 100 % zoom, y down.
use super::{SketchRect, geometry::P, pen::resample};
use std::f64::consts::{PI, TAU};

/// The underline, or the loop round handwriting, is done.
const UNDER: f64 = 0.85;
/// The pen is at the words, and the loops begin.
const START: f64 = 1.02;
/// New words, and the pen at its new place.
const CHANGE: f64 = 0.3;
/// The run into the first letter or stroke.
const HOP: f64 = 0.24;
/// How far the pencil leans from upright, in degrees, and how far over the owner's writing.
const LEAN: f64 = 26.0;
const LOW_LEAN: f64 = 80.0;
/// The loops' line in three widths: thin going up, full going down.
const LOOP_WIDTHS: [f64; 3] = [1.07, 1.55, 2.06];
/// The underline's widths, from where it swells to its full one.
const UNDER_WIDTHS: [f64; 3] = [0.7, 1.15, 1.6];
/// The loop round handwriting stands this far off it.
const AROUND: f64 = 14.0;

#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct WaitPoint {
    pub x: f32,
    pub y: f32,
}

/// One moment to draw. `t`, `words_since`, `before_since`, `answer_at` and `done_at` are seconds on one clock that
/// starts when the request goes out, and that the host stops while the owner's pen is down or nothing is shown.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct WaitPenInput {
    pub t: f32,
    /// A box round each typed line asked about, or round each piece of handwriting.
    pub asked: Vec<SketchRect>,
    pub handwriting: bool,
    /// Where the words of the waiting line start, on their baseline: where the answer's first letter will stand.
    pub x: f32,
    pub y: f32,
    /// The room from there to the right edge.
    pub width: f32,
    /// How wide the words shown now are, and when they appeared: 0 for the first ones.
    pub words_width: f32,
    pub words_since: f32,
    /// The same of the words before them. A width of 0: there were none.
    #[uniffi(default = 0.0)]
    pub before_width: f32,
    #[uniffi(default = 0.0)]
    pub before_since: f32,
    /// When the answer's first letter or stroke was in hand. Hold it for `wait_hop_ms`.
    #[uniffi(default = None)]
    pub answer_at: Option<f32>,
    /// Where the first stroke begins, when the answer is a drawing or marks. None: typed words come first.
    #[uniffi(default = None)]
    pub first_stroke: Option<WaitPoint>,
    /// When the last letter or stroke was down.
    #[uniffi(default = None)]
    pub done_at: Option<f32>,
    /// Reduce Motion: the words and a still pencil.
    #[uniffi(default = false)]
    pub still: bool,
}

/// Pieces of line of one width, to be stroked as one path with round caps in the accent colour.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct WaitStroke {
    pub width: f32,
    pub alpha: f32,
    /// Each a run of points, x then y.
    pub runs: Vec<Vec<f32>>,
}

/// Where the pencil's tip is, and how far it leans from upright, clockwise, in degrees.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct WaitPencil {
    pub x: f32,
    pub y: f32,
    pub lean: f32,
    pub alpha: f32,
}

#[derive(Clone, Debug, Default, PartialEq, uniffi::Record)]
pub struct WaitFrame {
    pub strokes: Vec<WaitStroke>,
    pub pencil: Option<WaitPencil>,
    /// How strongly the words shown now, and the ones before them, are drawn.
    pub words_alpha: f32,
    pub before_alpha: f32,
}

/// How long the pen takes into the first letter or stroke: the host holds the answer for this.
#[uniffi::export]
pub fn wait_hop_ms() -> u32 {
    (HOP * 1000.0) as u32
}

/// The waiting pen at `input.t`.
#[uniffi::export]
pub fn wait_pen(input: WaitPenInput) -> WaitFrame {
    let t = f64::from(input.t);
    let mut frame = WaitFrame::default();
    let asked: Vec<[f64; 4]> = input
        .asked
        .iter()
        .map(|r| [r.x, r.y, r.width, r.height].map(f64::from))
        .collect();
    let under = underlines(&asked, input.handwriting);
    let answer = input.answer_at.map(f64::from);
    // After the answer's arrival, in seconds; negative or none while it is awaited.
    let h = answer.map(|at| t - at).filter(|h| *h >= 0.0);
    let start = [f64::from(input.x), f64::from(input.y)];

    // What was asked, underlined once. The line goes when the answer is down; a loop over handwriting when it starts.
    let drawn = if input.still { 1.0 } else { smooth(t / UNDER) };
    let fade = match (input.handwriting, input.done_at, h) {
        (true, _, Some(h)) => 1.0 - clamp(h / 0.3),
        (false, Some(done), _) => 1.0 - clamp((t - f64::from(done)) / 0.3),
        _ => 1.0,
    };
    let (tapered, reading) = draw_under(&under, drawn);
    if fade > 0.0 {
        push(&mut frame.strokes, &UNDER_WIDTHS, tapered, fade);
    }

    let begin = after(&input, input.words_width);
    if input.still {
        if h.is_none() {
            let line = pose(&input, 3.4 + CHANGE);
            frame.words_alpha = 1.0;
            frame.pencil = pencil(line.tip, LEAN, 0.0, 1.0);
            push_loops(&mut frame.strokes, &line.loops, 1.0);
        }
        return frame;
    }
    // Along the bottom of a loop round handwriting the pencil lies low, clear of the writing.
    let low = match (input.handwriting, around_bottom(&asked)) {
        (true, Some(bottom)) => smooth((reading[1] - bottom + 35.0) / 14.0),
        _ => 0.0,
    };
    let Some(h) = h else {
        if t < UNDER {
            frame.pencil = pencil(reading, mix(LEAN, LOW_LEAN, low), 0.0, 1.0);
        } else if t < START {
            let from = under.last().and_then(|l| l.last()).copied();
            let tip = fly(from.unwrap_or(begin), begin, (t - UNDER) / (START - UNDER));
            frame.pencil = pencil(tip, LEAN, 0.0, 1.0);
        } else {
            let line = pose(&input, t - START);
            frame.words_alpha = line.shown as f32;
            frame.before_alpha = line.before as f32;
            let lean = LEAN - line.rest * 7.0;
            frame.pencil = pencil(line.tip, lean, line.rest * 3.5, 1.0);
            push_loops(&mut frame.strokes, &line.loops, 1.0);
        }
        return frame;
    };
    // The answer is here: the loops as they were then are pulled straight.
    let tt = answer.unwrap_or_default() - START;
    let line = (tt > 0.0).then(|| pose(&input, tt));
    // Where the pencil was, lifted as it may have been.
    let rest = line.as_ref().map_or(0.0, |l| l.rest);
    let tip = line.as_ref().map_or(reading, |l| l.tip);
    let from = [tip[0] + rest * 3.5 * 0.35, tip[1] - rest * 3.5];
    let lean = LEAN - rest * 7.0;
    let first = input.first_stroke.map(|p| [f64::from(p.x), f64::from(p.y)]);
    if let Some(line) = &line {
        match first {
            // Words next: the line draws in to the place where typing begins.
            None if h < HOP + 0.02 => {
                let leave = ease_out(h / 0.14);
                frame.words_alpha = (1.0 - clamp(leave * 1.6)) as f32;
                let shut = smooth(h / HOP);
                if shut < 1.0 {
                    push_loops(
                        &mut frame.strokes,
                        &straighten(line, start, leave, shut),
                        1.0,
                    );
                }
            }
            None => {}
            Some(first) => {
                let leave = ease_out(h / 0.18);
                if h < 0.2 {
                    frame.words_alpha = (1.0 - clamp(leave * 1.6)) as f32;
                    push_loops(
                        &mut frame.strokes,
                        &straighten(line, start, leave, 0.0),
                        1.0,
                    );
                }
                let end = line.tip[0];
                if input.handwriting {
                    // The straight line leaves from its left.
                    if (0.2..0.42).contains(&h) {
                        let gone = smooth((h - 0.2) / 0.22);
                        let path = [[mix(start[0], end, gone), start[1]], [end, start[1]]];
                        push_loops(&mut frame.strokes, &resample(&path, 3.0), 1.0);
                    }
                } else {
                    // It runs out into the first stroke.
                    let k = (h - 0.2) / 0.5;
                    if (0.0..1.0).contains(&k) {
                        let to = if h < HOP {
                            fly(line.tip, first, h / HOP)
                        } else {
                            first
                        };
                        let far = (start[0] + 6.0).max(end.min(first[0] - 46.0));
                        let e = [mix(end, far, smooth(h / 0.2)), start[1]];
                        let path = run_out(start, e, to);
                        let skip = (smooth(k) * (path.len() - 1) as f64) as usize;
                        push_loops(&mut frame.strokes, &path[skip..], 1.0);
                    }
                }
            }
        }
    }
    match first {
        // The pen goes straight on into a drawing.
        Some(first) if h < HOP => {
            let lean = mix(lean, LEAN, h / HOP);
            frame.pencil = pencil(fly(from, first, h / HOP), lean, 0.0, 1.0);
        }
        // For words it lifts away.
        None if h < 0.22 => {
            let gone = smooth(h / 0.2);
            frame.pencil = pencil(from, lean, gone * 9.0, 1.0 - gone);
        }
        _ => {}
    }
    frame
}

fn clamp(x: f64) -> f64 {
    x.clamp(0.0, 1.0)
}
fn mix(a: f64, b: f64, t: f64) -> f64 {
    a + (b - a) * t
}
fn smooth(x: f64) -> f64 {
    let x = clamp(x);
    x * x * (3.0 - 2.0 * x)
}
fn ease_out(x: f64) -> f64 {
    1.0 - (1.0 - clamp(x)).powi(3)
}

fn pencil(tip: P, lean: f64, lift: f64, alpha: f64) -> Option<WaitPencil> {
    (alpha > 0.0).then(|| WaitPencil {
        x: (tip[0] + lift * 0.35) as f32,
        y: (tip[1] - lift) as f32,
        lean: lean as f32,
        alpha: alpha as f32,
    })
}

/// A hop from `a` to `b`, a little off the paper.
fn fly(a: P, b: P, f: f64) -> P {
    let f = smooth(f);
    let hop = ((b[0] - a[0]).hypot(b[1] - a[1]) * 0.12).min(16.0);
    [
        mix(a[0], b[0], f),
        mix(a[1], b[1], f) - (f * PI).sin() * hop,
    ]
}

/// The box round all that was asked.
fn union(asked: &[[f64; 4]]) -> Option<[f64; 4]> {
    let ends = |r: &[f64; 4]| [r[0], r[1], r[0] + r[2], r[1] + r[3]];
    asked.iter().map(ends).reduce(|a, b| {
        [
            a[0].min(b[0]),
            a[1].min(b[1]),
            a[2].max(b[2]),
            a[3].max(b[3]),
        ]
    })
}

fn around_bottom(asked: &[[f64; 4]]) -> Option<f64> {
    union(asked).map(|b| b[3] + AROUND)
}

/// Under each typed line a straight line; round handwriting one loose loop whose ends pass each other.
fn underlines(asked: &[[f64; 4]], handwriting: bool) -> Vec<Vec<P>> {
    if !handwriting {
        let line = |r: &[f64; 4]| {
            let y = r[1] + r[3] + 1.0;
            resample(&[[r[0], y], [r[0] + r[2], y]], 3.0)
        };
        return asked.iter().map(line).collect();
    }
    let Some([x0, y0, x1, y1]) = union(asked) else {
        return vec![];
    };
    let centre = [(x0 + x1) / 2.0, (y0 + y1) / 2.0];
    let half = [(x1 - x0) / 2.0 + AROUND, (y1 - y0) / 2.0 + AROUND];
    let squared = |v: f64| v.signum() * v.abs().powf(0.54);
    let path: Vec<P> = (0..=70)
        .map(|i| {
            let f = f64::from(i) / 70.0;
            let a = 2.3 + TAU * 1.05 * f;
            let k = 0.955 + 0.085 * f + 0.012 * (a * 3.0 + 1.0).sin();
            [
                centre[0] + half[0] * k * squared(a.cos()) + 2.5 * (a + 0.6).sin(),
                centre[1] + half[1] * k * squared(a.sin()),
            ]
        })
        .collect();
    vec![resample(&path, 3.0)]
}

/// One width's run of points.
type Run = (usize, Vec<P>);

/// `line` cut into runs where the width of its pieces changes; `of` gives each piece's width, by number.
fn runs(line: &[P], of: impl Fn(usize) -> usize) -> Vec<Run> {
    let mut out: Vec<Run> = vec![];
    for (i, pair) in line.windows(2).enumerate() {
        let width = of(i);
        match out.last_mut() {
            Some((w, run)) if *w == width => run.push(pair[1]),
            _ => out.push((width, pair.to_vec())),
        }
    }
    out
}

/// The part drawn so far of the lines under what was asked, swelling after its start and thinning to its end, and
/// where the pen is.
fn draw_under(lines: &[Vec<P>], drawn: f64) -> (Vec<Run>, P) {
    // Every piece is the same length, but for the last of each line.
    let all: usize = lines.iter().map(|l| l.len() - 1).sum();
    let mut left = (drawn * all as f64).round() as usize;
    let (mut out, mut tip) = (vec![], lines.first().map_or([0.0, 0.0], |l| l[0]));
    for line in lines {
        let pieces = line.len() - 1;
        let take = left.min(pieces);
        if take == 0 {
            break;
        }
        left -= take;
        tip = line[take];
        let width = |i: usize| {
            let s = (i as f64 + 0.5) / pieces as f64;
            let tail = if take < pieces {
                1.0
            } else {
                mix(0.245, 1.0, smooth((1.0 - s) / 0.25))
            };
            let share = mix(0.35, 1.0, smooth(s / 0.12)).min(tail);
            match share {
                s if s < 0.58 => 0,
                s if s < 0.86 => 1,
                _ => 2,
            }
        };
        out.extend(runs(&line[..=take], width));
    }
    (out, tip)
}

fn push<const N: usize>(out: &mut Vec<WaitStroke>, widths: &[f64; N], runs: Vec<Run>, alpha: f64) {
    for (n, width) in widths.iter().enumerate() {
        let flat: Vec<Vec<f32>> = runs
            .iter()
            .filter(|(w, _)| *w == n)
            .map(|(_, run)| run.iter().flat_map(|p| p.map(|v| v as f32)).collect())
            .collect();
        if !flat.is_empty() {
            out.push(WaitStroke {
                width: *width as f32,
                alpha: alpha as f32,
                runs: flat,
            });
        }
    }
}

/// The loops' line, thin going up and full going down.
fn push_loops(out: &mut Vec<WaitStroke>, line: &[P], alpha: f64) {
    let width = |i: usize| {
        let (a, b) = (line[i], line[i + 1]);
        let (dx, dy) = (b[0] - a[0], b[1] - a[1]);
        let length = dx.hypot(dy);
        let down = clamp(dy / if length > 0.0 { length } else { 1.0 });
        // The oldest of it runs out thin.
        match () {
            () if i < 14 => 0,
            () if down > 0.62 => 2,
            () if down > 0.12 || dy.abs() < 0.12 * length => 1,
            () => 0,
        }
    };
    push(out, &LOOP_WIDTHS, runs(line, width), alpha);
}

/// Where the pen starts behind words `width` wide.
fn after(input: &WaitPenInput, width: f32) -> P {
    [
        f64::from(input.x) + f64::from(width) + 7.0,
        f64::from(input.y),
    ]
}

/// The waiting line `tt` seconds after the loops could first begin.
struct Line {
    tip: P,
    loops: Vec<P>,
    shown: f64,
    before: f64,
    rest: f64,
}

fn pose(input: &WaitPenInput, tt: f64) -> Line {
    let since = f64::from(input.words_since);
    // The words appeared at `since` on the request's clock; the first ones count from `START`.
    let changed = since > 0.0 && input.before_width > 0.0;
    let at = if changed { since - START } else { 0.0 };
    let age = (tt - at).max(0.0);
    let start = after(input, input.words_width);
    if changed && age < CHANGE {
        let earlier = WaitPenInput {
            words_width: input.before_width,
            words_since: input.before_since,
            before_width: if input.before_since > 0.0 { 1.0 } else { 0.0 },
            before_since: 0.0,
            ..input.clone()
        };
        let old = pose(&earlier, at);
        let f = smooth(age / CHANGE);
        return Line {
            tip: [
                mix(old.tip[0], start[0], f),
                mix(old.tip[1], start[1], f) - (f * PI).sin() * 5.0,
            ],
            loops: vec![],
            shown: smooth((age - 0.1) / 0.16),
            before: 1.0 - smooth(age / 0.12),
            rest: 0.0,
        };
    }
    let a = age - if changed { CHANGE } else { 0.0 };
    let shown = if changed { 1.0 } else { smooth(age / 0.16) };
    let room = f64::from(input.width - input.words_width);
    let whole = ((room - 20.0) / PITCH * 0.8).clamp(2.0, 8.5);
    if a <= 0.0 {
        return Line {
            tip: start,
            loops: vec![],
            shown,
            before: 0.0,
            rest: 0.0,
        };
    }
    let loops = Loops {
        start,
        high: 11.0,
        room: whole * 4.5,
        live: whole * 0.62,
        gone: whole,
    }
    .points(a);
    Line {
        tip: loops.last().copied().unwrap_or(start),
        loops,
        shown,
        before: 0.0,
        rest: resting(a),
    }
}

/// The loops pulled straight by `leave`, and drawn in to the first letter by `shut`.
fn straighten(line: &Line, start: P, leave: f64, shut: f64) -> Vec<P> {
    let loops = if line.loops.is_empty() {
        vec![start, line.tip]
    } else {
        line.loops.clone()
    };
    let from = mix(loops[0][0], start[0], leave);
    let to = mix(line.tip[0], start[0] + 3.0, shut);
    let straight: Vec<P> = loops
        .iter()
        .map(|p| [p[0], mix(p[1], start[1], leave)])
        .filter(|p| p[0] <= to)
        .collect();
    let joined = straight.first().map_or(to, |p| p[0].min(to));
    let mut out = resample(&[[from, start[1]], [joined.max(from), start[1]]], 3.0);
    out.extend(straight);
    out
}

/// Straight from `start` to `e`, then a curve that sets out level and ends in `to`.
fn run_out(start: P, e: P, to: P) -> Vec<P> {
    let mut out = resample(&[start, e], 3.0);
    let middle = [mix(e[0], to[0], 0.55), e[1]];
    let n = ((to[0] - e[0]).hypot(to[1] - e[1]) / 3.0).max(4.0) as u32;
    out.extend((1..=n).map(|i| {
        let f = f64::from(i) / f64::from(n);
        let m = 1.0 - f;
        [0, 1].map(|k| m * m * e[k] + 2.0 * f * m * middle[k] + f * f * to[k])
    }));
    out
}

/// One loop's room along the line.
const PITCH: f64 = 17.0;
/// Loop heights of one long unreadable phrase. 0 is a flat join, where the hand rests, as when thinking.
const HEIGHTS: [f64; 19] = [
    0.62, 1.0, 0.55, 0.66, 0.0, 1.05, 0.5, 0.72, 0.58, 0.0, 0.6, 0.52, 1.1, 0.0, 0.95, 0.6, 0.5,
    0.7, 0.0,
];

fn height(u: f64) -> f64 {
    if u < 0.0 {
        0.0
    } else {
        HEIGHTS[u as usize % HEIGHTS.len()]
    }
}

/// Seconds to write loop `i`: tall ones take longer, a flat join ends in a pause.
fn takes(i: usize) -> f64 {
    let h = HEIGHTS[i % HEIGHTS.len()];
    if h > 0.0 { 0.42 + 0.26 * h } else { 0.95 }
}

/// The loop being written `t` seconds in, and how far into it, from 0 to 1.
fn writing(t: f64) -> (usize, f64) {
    let phrase: f64 = (0..HEIGHTS.len()).map(takes).sum();
    let done = (t / phrase).floor();
    let (mut i, mut at) = (done as usize * HEIGHTS.len(), done * phrase);
    while at + takes(i) <= t {
        at += takes(i);
        i += 1;
    }
    (i, clamp((t - at) / takes(i)))
}

/// How many loops are written `t` seconds in.
fn written(t: f64) -> f64 {
    if t <= 0.0 {
        return 0.0;
    }
    let (i, f) = writing(t);
    i as f64
        + if HEIGHTS[i % HEIGHTS.len()] > 0.0 {
            f + (f * TAU).sin() * 0.03
        } else {
            smooth(f / 0.45)
        }
}

/// How much the pen rests, from 0 to 1, to lift the pencil a little.
fn resting(t: f64) -> f64 {
    let (i, f) = writing(t);
    if HEIGHTS[i % HEIGHTS.len()] > 0.0 {
        0.0
    } else {
        (clamp((f - 0.45) / 0.55) * PI).sin()
    }
}

/// The running loops: whole for `live` loops behind the pen, a straight line after `gone`, and held within `room`.
struct Loops {
    start: P,
    high: f64,
    room: f64,
    live: f64,
    gone: f64,
}

impl Loops {
    fn reach(&self, u: f64) -> f64 {
        let (free, x) = (self.gone * PITCH, u * PITCH);
        if x < free {
            x
        } else {
            free + self.room * (1.0 - (-(x - free) / self.room).exp())
        }
    }

    /// Where the point written at loop `u` lies when `now` loops are written.
    fn at(&self, u: f64, now: f64) -> P {
        let age = now - u;
        let tight = 1.0 - smooth((age - self.live) / (self.gone - self.live));
        let turn = (u - u.floor()) * TAU;
        let k = height(u) * self.high * tight;
        let y = -k * (1.0 - turn.cos()) / 2.0;
        [
            self.start[0] + self.reach(now) - age * PITCH + k * 0.52 * turn.sin() - y * 0.95,
            self.start[1] + y + (u * 1.7).sin() * 0.5,
        ]
    }

    /// The line `t` seconds in, oldest point first; the last is the pen's tip.
    fn points(&self, t: f64) -> Vec<P> {
        let now = written(t);
        let from = (now - self.reach(now) / PITCH).max(0.0);
        let n = (((now - from) * 26.0).ceil() as u32).max(2);
        let mut points: Vec<P> = (0..=n)
            .map(|i| self.at(mix(from, now, f64::from(i) / f64::from(n)), now))
            .collect();
        points[0][0] = points[0][0].max(self.start[0]);
        points
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scene(handwriting: bool) -> WaitPenInput {
        let line = |y: f32, width: f32| SketchRect {
            x: 40.0,
            y,
            width,
            height: 20.0,
        };
        WaitPenInput {
            t: 0.0,
            asked: vec![line(100.0, 400.0), line(122.0, 200.0)],
            handwriting,
            x: 40.0,
            y: 175.0,
            width: 600.0,
            words_width: 140.0,
            words_since: 0.0,
            before_width: 0.0,
            before_since: 0.0,
            answer_at: None,
            first_stroke: None,
            done_at: None,
            still: false,
        }
    }

    fn at(input: &WaitPenInput, t: f32) -> WaitFrame {
        wait_pen(WaitPenInput { t, ..input.clone() })
    }

    fn points(frame: &WaitFrame) -> impl Iterator<Item = [f32; 2]> + '_ {
        let runs = frame.strokes.iter().flat_map(|s| &s.runs);
        runs.flat_map(|r| r.chunks(2).map(|p| [p[0], p[1]]))
    }

    fn pen(frame: &WaitFrame) -> [f32; 2] {
        let p = frame.pencil.expect("a pencil");
        [p.x, p.y]
    }

    fn close(a: [f32; 2], b: [f32; 2]) -> bool {
        (a[0] - b[0]).abs() < 0.01 && (a[1] - b[1]).abs() < 0.01
    }

    #[test]
    fn it_underlines_then_goes_to_the_words_and_loops() {
        let typed = scene(false);
        // Halfway along the first line, nothing yet under the second.
        let half = at(&typed, 0.3);
        assert!(points(&half).all(|p| p[1] == 121.0 && p[0] < 440.0));
        assert_eq!(pen(&half)[1], 121.0);
        assert_eq!(half.words_alpha, 0.0);
        let whole = at(&typed, 0.85);
        assert_eq!(pen(&whole), [240.0, 143.0]);
        assert!(points(&whole).any(|p| p == [440.0, 121.0]));
        // Behind the words, then on in loops that stay right of them and above the next words.
        assert_eq!(pen(&at(&typed, 1.02)), [187.0, 175.0]);
        for tenth in 12..600 {
            let frame = at(&typed, tenth as f32 / 10.0);
            assert_eq!(frame.words_alpha, 1.0, "{tenth}");
            let tip = pen(&frame);
            assert!((187.0..400.0).contains(&tip[0]), "{tenth} {tip:?}");
            assert!((155.0..182.0).contains(&tip[1]), "{tenth} {tip:?}");
            let loops: Vec<_> = points(&frame).filter(|p| p[1] > 150.0).collect();
            assert!(loops.len() > 1);
            assert!(loops.iter().all(|p| p[0] >= 180.0 && p[0] < 410.0));
        }
    }

    #[test]
    fn handwriting_gets_one_loop_round_it_and_the_pencil_lies_low_at_its_foot() {
        let hand = scene(true);
        let whole = at(&hand, 0.85);
        let (mut low, mut high) = ([f32::MAX; 2], [f32::MIN; 2]);
        for p in points(&whole) {
            for k in 0..2 {
                (low[k], high[k]) = (low[k].min(p[k]), high[k].max(p[k]));
            }
        }
        // Round both boxes: 40 to 440 by 100 to 142.
        assert!(low[0] < 40.0 && low[1] < 100.0 && high[0] > 440.0 && high[1] > 142.0);
        let leans: Vec<f32> = (0..85)
            .map(|i| at(&hand, i as f32 / 100.0).pencil.unwrap().lean)
            .collect();
        assert!(leans.contains(&80.0) && leans.contains(&26.0));
    }

    #[test]
    fn new_words_move_the_pen_to_behind_them() {
        let first = scene(false);
        let second = WaitPenInput {
            words_width: 200.0,
            words_since: 5.0,
            before_width: 140.0,
            ..first.clone()
        };
        let (was, moving, there) = (at(&first, 5.0), at(&second, 5.15), at(&second, 5.3));
        assert!(close(pen(&at(&second, 5.0)), pen(&was)));
        assert!(moving.before_alpha == 0.0 && moving.words_alpha > 0.0 && moving.words_alpha < 1.0);
        assert!(close(pen(&there), [247.0, 175.0]));
        // A third change remembers the second without the first.
        let third = WaitPenInput {
            words_width: 100.0,
            words_since: 8.0,
            before_width: 200.0,
            before_since: 5.0,
            ..first
        };
        assert!(close(pen(&at(&third, 8.0)), pen(&at(&second, 8.0))));
    }

    #[test]
    fn typing_next_draws_the_line_in_and_a_drawing_next_takes_the_pen_to_its_first_stroke() {
        let words = WaitPenInput {
            answer_at: Some(4.0),
            done_at: Some(9.0),
            ..scene(false)
        };
        assert_eq!(pen(&at(&words, 4.0)), pen(&at(&scene(false), 4.0)));
        // Into the first letter: the line ends there and the pencil has gone.
        let shut = at(&words, 4.23);
        assert!(shut.pencil.is_none() && shut.words_alpha == 0.0);
        assert!(points(&shut).filter(|p| p[1] > 150.0).all(|p| p[0] <= 45.0));
        // The underline stays while the words are typed, and goes when they are down.
        let typing = at(&words, 6.0);
        assert!(points(&typing).all(|p| p[1] == 121.0 || p[1] == 143.0));
        assert!(!typing.strokes.is_empty() && at(&words, 9.3).strokes.is_empty());

        let drawing = WaitPenInput {
            answer_at: Some(4.0),
            first_stroke: Some(WaitPoint { x: 300.0, y: 260.0 }),
            ..scene(false)
        };
        assert_eq!(wait_hop_ms(), 240);
        assert_eq!(pen(&at(&drawing, 4.239999)), [300.0, 260.0]);
        assert!(at(&drawing, 4.25).pencil.is_none());
        // Its line runs out behind it and is gone.
        assert!(points(&at(&drawing, 4.3)).any(|p| p[1] > 200.0));
        assert!(points(&at(&drawing, 4.71)).all(|p| p[1] <= 143.0));
        // An answer before the loops began comes straight from the underline.
        let quick = WaitPenInput {
            answer_at: Some(0.5),
            ..drawing
        };
        assert!(at(&quick, 0.6).pencil.is_some());
    }

    #[test]
    fn reduce_motion_holds_still() {
        let still = WaitPenInput {
            still: true,
            ..scene(false)
        };
        assert_eq!(at(&still, 0.0), at(&still, 20.0));
        assert_eq!(at(&still, 0.0).words_alpha, 1.0);
        let answered = WaitPenInput {
            answer_at: Some(2.0),
            ..still
        };
        let frame = at(&answered, 3.0);
        assert!(frame.pencil.is_none() && frame.words_alpha == 0.0);
    }

    #[test]
    fn nothing_to_underline_and_no_room_are_still_drawn() {
        let bare = WaitPenInput {
            asked: vec![],
            width: 0.0,
            words_width: 0.0,
            ..scene(true)
        };
        for t in [0.0, 0.9, 3.0, 600.0] {
            let frame = at(&bare, t);
            assert!(points(&frame).all(|p| p[0].is_finite() && p[1].is_finite()));
            assert!(frame.pencil.is_some());
        }
    }

    #[test]
    #[cfg_attr(debug_assertions, ignore = "timed: cargo test --release")]
    fn a_frame_costs_microseconds() {
        for handwriting in [false, true] {
            let input = scene(handwriting);
            let start = std::time::Instant::now();
            for i in 0..10_000 {
                std::hint::black_box(at(&input, (i % 1200) as f32 / 120.0));
            }
            let each = start.elapsed() / 10_000;
            println!("a frame of the waiting pen: {each:?}");
            assert!(each.as_micros() < 200, "{each:?}");
        }
    }
}
