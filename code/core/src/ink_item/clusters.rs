//! The owner's handwriting in numbered clusters, about one written token each (companion ink v1 K8). A pure function
//! of what the app passes: no note is read and nothing is locked.
//!
//! The yardstick is the writing's own height, the third quartile of the strokes' heights. Strokes join across a word's
//! letter gap but not its word space; strokes written far apart in time must nearly touch.
use super::{SketchRect, geometry::Rect, rect, sketch_rect};
use crate::{AuthorId, MarkId};

pub(crate) const MAX_CLUSTERS: usize = 24;
/// The side of the square a cluster's number goes in.
const TAG: f64 = 32.0;
/// Where the square may stand round its cluster, as (x, y) sides, best first; and how far off, nearest first.
const SIDES: [(f64, f64); 8] = [
    (0.0, -1.0),
    (1.0, 0.0),
    (0.0, 1.0),
    (-1.0, 0.0),
    (1.0, 1.0),
    (1.0, -1.0),
    (-1.0, 1.0),
    (-1.0, -1.0),
];
const GAPS: [f64; 3] = [8.0, 36.0, 80.0];
/// Strokes begun within this of each other are one burst of writing.
const BURST_MS: u64 = 3000;

/// One live stroke of the sheet, as the app already holds it.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ClusterStroke {
    /// Its time is the one the stroke was made.
    pub mark_id: MarkId,
    pub author_id: AuthorId,
    pub highlighter: bool,
    /// The box round it as drawn, in the sheet's canvas units.
    pub bounds: SketchRect,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct StrokeCluster {
    /// From 1, in reading order. The item calls it `m` and this number.
    pub number: u32,
    pub bounds: SketchRect,
    /// Where the number is written in the picture sent to the model: just outside `bounds`.
    pub tag: SketchRect,
    pub strokes: Vec<MarkId>,
}

#[derive(Clone)]
struct Group {
    bounds: Rect,
    strokes: Vec<MarkId>,
}

/// The room between two boxes, across and down.
fn gaps(a: &Rect, b: &Rect) -> (f64, f64) {
    (
        (a.x0.max(b.x0) - a.x1.min(b.x1)).max(0.0),
        (a.y0.max(b.y0) - a.y1.min(b.y1)).max(0.0),
    )
}

/// Merges the two nearest, a gap along the line counting for less than one between lines, until `max` are left.
fn merge_to(groups: &mut Vec<Group>, max: usize) {
    let apart = |a: &Group, b: &Group| {
        let (across, down) = gaps(&a.bounds, &b.bounds);
        across + 3.0 * down
    };
    let nearest = |groups: &[Option<Group>], i: usize| {
        let me = groups[i].as_ref()?;
        groups
            .iter()
            .enumerate()
            .filter(|(j, _)| *j != i)
            .filter_map(|(j, g)| Some((apart(me, g.as_ref()?), j)))
            .min_by(|a, b| a.0.total_cmp(&b.0))
    };
    let mut left = groups.len();
    if left <= max {
        return;
    }
    let mut slots: Vec<Option<Group>> = groups.drain(..).map(Some).collect();
    let mut near: Vec<_> = (0..slots.len()).map(|i| nearest(&slots, i)).collect();
    while left > max {
        let Some((i, j)) = near
            .iter()
            .enumerate()
            .filter(|(i, _)| slots[*i].is_some())
            .filter_map(|(i, n)| n.map(|(d, j)| (d, i, j)))
            .min_by(|a, b| a.0.total_cmp(&b.0))
            .map(|(_, i, j)| (i, j))
        else {
            break;
        };
        let (Some(gone), Some(kept)) = (slots[j].take(), slots[i].as_mut()) else {
            break;
        };
        kept.bounds = kept.bounds.union(gone.bounds);
        kept.strokes.extend(gone.strokes);
        left -= 1;
        near[i] = nearest(&slots, i);
        for k in 0..slots.len() {
            let (Some(other), Some(merged)) = (&slots[k], &slots[i]) else {
                continue;
            };
            if k == i {
                continue;
            }
            let d = apart(other, merged);
            match near[k] {
                Some((_, n)) if n == i || n == j => near[k] = nearest(&slots, k),
                Some((best, _)) if d < best => near[k] = Some((d, i)),
                _ => {}
            }
        }
    }
    groups.extend(slots.into_iter().flatten());
}

/// A square beside `anchor`: the first clear one, else the one that covers least.
fn tag_place(taken: &[Rect], (left, right): (f64, f64), anchor: Rect) -> Rect {
    let centre = anchor.centre();
    let mut best = (f64::MAX, anchor);
    for gap in GAPS {
        for (x, y) in SIDES {
            let at = [
                centre[0] + x * ((anchor.width() + TAG) / 2.0 + gap),
                centre[1] + y * ((anchor.height() + TAG) / 2.0 + gap),
            ];
            let square = Rect::centred(at, TAG, TAG);
            let outside = (left - square.x0).max(0.0) + (square.x1 - right).max(0.0);
            let covered: f64 = taken.iter().map(|t| square.overlap(t)).sum();
            let cost = outside * TAG + covered;
            if cost == 0.0 {
                return square;
            }
            if cost < best.0 {
                best = (cost, square);
            }
        }
    }
    best.1
}

/// The owner's strokes whose centres lie in `region`, as at most 24 clusters: the same every time, however the
/// strokes are ordered. The companion's strokes and highlighting are left out.
#[uniffi::export]
pub fn stroke_clusters(
    strokes: Vec<ClusterStroke>,
    companion: AuthorId,
    region: SketchRect,
) -> Vec<StrokeCluster> {
    let region = rect(&region);
    let mut mine: Vec<(MarkId, u64, Rect)> = strokes
        .into_iter()
        .filter(|s| s.author_id != companion && !s.highlighter)
        .filter_map(|s| {
            let bounds = rect(&s.bounds);
            let c = bounds.centre();
            let inside =
                c[0] >= region.x0 && c[0] <= region.x1 && c[1] >= region.y0 && c[1] <= region.y1;
            let made = s.mark_id.as_str().parse::<ulid::Ulid>();
            inside.then(|| (s.mark_id, made.map_or(0, |u| u.timestamp_ms()), bounds))
        })
        .collect();
    if mine.is_empty() {
        return vec![];
    }
    mine.sort_by(|a, b| a.0.cmp(&b.0));
    let mut heights: Vec<f64> = mine.iter().map(|s| s.2.height()).collect();
    heights.sort_by(f64::total_cmp);
    let size = heights[heights.len() * 3 / 4].clamp(16.0, 160.0);
    // shortcut: a long rule, bar or ring joins nothing, so it never bridges the words beside it; a drawing with
    // shapes inside shapes would need real containment.
    let alone: Vec<bool> = mine
        .iter()
        .map(|(_, _, b)| {
            let (long, short) = (b.width().max(b.height()), b.width().min(b.height()));
            long > 3.0 * size && (short < 0.3 * size || short > 2.5 * size)
        })
        .collect();
    let mut parent: Vec<usize> = (0..mine.len()).collect();
    fn root(parent: &mut [usize], mut i: usize) -> usize {
        while parent[i] != i {
            parent[i] = parent[parent[i]];
            i = parent[i];
        }
        i
    }
    for i in 0..mine.len() {
        for j in 0..i {
            let (across, down) = gaps(&mine[i].2, &mine[j].2);
            let burst = mine[i].1.abs_diff(mine[j].1) <= BURST_MS;
            let reach = if burst { 0.6 } else { 0.25 } * size;
            if !alone[i] && !alone[j] && across <= reach && down <= 0.35 * size {
                let (a, b) = (root(&mut parent, i), root(&mut parent, j));
                parent[a.max(b)] = a.min(b);
            }
        }
    }
    let mut at = vec![usize::MAX; mine.len()];
    let mut groups: Vec<Group> = vec![];
    for (i, (mark_id, _, bounds)) in mine.into_iter().enumerate() {
        // A root is the lowest index of its group, so it is always met first.
        let r = root(&mut parent, i);
        if r == i {
            at[i] = groups.len();
            groups.push(Group {
                bounds,
                strokes: vec![mark_id],
            });
        } else {
            let group = &mut groups[at[r]];
            group.bounds = group.bounds.union(bounds);
            group.strokes.push(mark_id);
        }
    }
    merge_to(&mut groups, MAX_CLUSTERS);
    // Reading order: lines from the top, each from the left.
    let middle = |g: &Group| g.bounds.centre()[1];
    groups.sort_by(|a, b| middle(a).total_cmp(&middle(b)));
    let mut start = 0;
    for i in 1..=groups.len() {
        if i == groups.len() || middle(&groups[i]) - middle(&groups[i - 1]) > 0.7 * size {
            groups[start..i].sort_by(|a, b| a.bounds.x0.total_cmp(&b.bounds.x0));
            start = i;
        }
    }
    let mut taken: Vec<Rect> = groups.iter().map(|g| g.bounds).collect();
    let sides = (region.x0 - TAG - 8.0, region.x1 + TAG + 8.0);
    groups
        .into_iter()
        .enumerate()
        .map(|(i, g)| {
            let tag = tag_place(&taken, sides, g.bounds);
            taken.push(tag);
            StrokeCluster {
                number: i as u32 + 1,
                bounds: sketch_rect(g.bounds),
                tag: sketch_rect(tag),
                strokes: g.strokes,
            }
        })
        .collect()
}
