//! Where a drawing that stands free goes: the clear place nearest to where it is wanted.
use super::HandlePoint;
use crate::{
    CoreResult, SketchRect,
    error::invalid,
    ink_item::{geometry::Rect, rect},
};

/// What a unit away from the wanted place costs on each side; below is 1.
const RIGHT: f64 = 1.1;
const LEFT: f64 = 1.5;
const ABOVE: f64 = 2.0;

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ClearSpotInput {
    /// The size of the box to be placed.
    pub width: f32,
    pub height: f32,
    /// What the box belongs by: wanted directly below it, left edges level. An empty one is a point, and the box is then
    /// wanted centred on it.
    pub near: SketchRect,
    /// What the box keeps off.
    pub taken: Vec<SketchRect>,
    /// The room left between the box and each of `taken`.
    pub gap: f32,
    #[uniffi(default = None)]
    pub left: Option<f32>,
    #[uniffi(default = None)]
    pub right: Option<f32>,
    #[uniffi(default = None)]
    pub top: Option<f32>,
}

/// The nearest `f32` that is not less.
fn up(v: f64) -> f32 {
    let near = v as f32;
    if f64::from(near) < v {
        near.next_up()
    } else {
        near
    }
}

fn down(v: f64) -> f32 {
    -up(-v)
}

/// The top left corner for the box. It never overlaps `taken` and keeps `gap` from it.
///
/// The wanted place if it is clear; otherwise the clear place nearest to it, a step down costing less than one to the
/// right, then to the left, then up. The box stays between `left` and `right` and not above `top`; one too wide for that
/// goes at `left`, below everything.
#[uniffi::export]
pub fn clear_spot(input: ClearSpotInput) -> CoreResult<HandlePoint> {
    let boxes = input.taken.iter().chain([&input.near]);
    let finite = boxes
        .flat_map(|r| [r.x, r.y, r.width, r.height])
        .chain([input.width, input.height, input.gap])
        .chain([input.left, input.right, input.top].into_iter().flatten())
        .all(f32::is_finite);
    if !finite || input.width < 0.0 || input.height < 0.0 {
        return Err(invalid("A box and what is round it must be finite"));
    }
    let (w, h) = (f64::from(input.width), f64::from(input.height));
    let gap = f64::from(input.gap).max(0.0);
    let left = input.left.unwrap_or(f32::MIN);
    let top = input.top.unwrap_or(f32::MIN);
    let right = input.right.map_or(f64::MAX, f64::from);

    let near = rect(&input.near);
    let (x, y) = if near.width() <= 0.0 || near.height() <= 0.0 {
        let [x, y] = near.centre();
        (x - w / 2.0, y - h / 2.0)
    } else {
        (near.x0, near.y1 + gap)
    };
    let far = down(right - w);
    let (wx, wy) = (
        f64::from(up(x).min(far).max(left)),
        f64::from(up(y).max(top)),
    );
    // For each thing to keep off, where the corner may not be: strictly inside. The edges are whole `f32`s, so a corner on
    // one still keeps the gap when it is handed back.
    let mut barred: Vec<Rect> = (input.taken.iter().map(rect))
        .map(|t| Rect {
            x0: down(t.x0 - gap - w).into(),
            y0: down(t.y0 - gap - h).into(),
            x1: up(t.x1 + gap).into(),
            y1: up(t.y1 + gap).into(),
        })
        .collect();
    barred.sort_by(|a, b| a.y0.total_cmp(&b.y0));
    let at = |x: f64, y: f64| {
        Ok(HandlePoint {
            x: x as f32,
            y: y as f32,
        })
    };
    if right - f64::from(left) < w {
        return at(left.into(), barred.iter().fold(wy, |y, b| y.max(b.y1)));
    }

    // The nearest clear place has its x where it is wanted or against something. Those are tried in the order of what the
    // step sideways costs, until that alone is as much as the best place found.
    let across = |x: f64| ((x - wx) * if x > wx { RIGHT } else { LEFT }).powi(2);
    let along = |y: f64| ((y - wy) * if y > wy { 1.0 } else { ABOVE }).powi(2);
    let mut xs: Vec<f64> = (barred.iter().flat_map(|b| [b.x0, b.x1]))
        .filter(|x| (f64::from(left)..=f64::from(far)).contains(x))
        .chain([wx])
        .collect();
    xs.sort_by(|a, b| across(*a).total_cmp(&across(*b)));
    xs.dedup();
    let (mut best, mut least) = ((wx, wy), f64::INFINITY);
    for x in xs {
        let sideways = across(x);
        if sideways >= least {
            break;
        }
        // The nearest free y in this column at or below the wanted one, and at or above it, in one pass down the column.
        let (mut below, mut above, mut free_from) = (wy, None, f64::MIN);
        for b in barred.iter().filter(|b| b.x0 < x && x < b.x1) {
            if free_from <= wy && b.y0 >= free_from {
                above = Some(b.y0.min(wy));
            }
            free_from = free_from.max(b.y1);
            if b.y0 < below && below < b.y1 {
                below = b.y1;
            }
        }
        if free_from <= wy {
            above = Some(wy);
        }
        for y in [Some(below), above].into_iter().flatten() {
            let cost = sideways + along(y);
            if y >= f64::from(top) && cost < least {
                (best, least) = ((x, y), cost);
            }
        }
    }
    at(best.0, best.1)
}
