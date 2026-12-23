//! The owner's edits to a stored sketch: put on its drawn strokes, and written into its record. The record stays one
//! companion item, so it keeps following the text and keeping its room.
use super::{SketchRect, SketchStroke, geometry::Rect, rect, sketch_rect, synthesize_sketch};
use crate::{
    Affine, Brush, CompanionBody, CoreResult, MarkId, SketchEdit, SketchPart, decode_samples,
    encode_samples, error::invalid, model::reducer::IDENTITY, new_id,
};
use std::collections::BTreeMap;

/// One gesture's change to the stroke `synthesize_sketch` gave as `index` and `piece`, in the coordinates it was
/// synthesized in.
#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum SketchChange {
    /// The eraser's: what is left of the stroke, as SYNS bytes where it lies now. None: it is gone.
    Replace {
        index: u32,
        piece: Option<u32>,
        pieces: Vec<Vec<u8>>,
    },
    /// Move, resize or turn.
    Transform {
        index: u32,
        piece: Option<u32>,
        transform: Affine,
    },
    Restyle {
        index: u32,
        piece: Option<u32>,
        brush: Brush,
    },
}

/// `outer` after `inner`.
fn compose(outer: &Affine, inner: &Affine) -> Affine {
    Affine {
        a: outer.a * inner.a + outer.c * inner.b,
        b: outer.b * inner.a + outer.d * inner.b,
        c: outer.a * inner.c + outer.c * inner.d,
        d: outer.b * inner.c + outer.d * inner.d,
        tx: outer.a * inner.tx + outer.c * inner.ty + outer.tx,
        ty: outer.b * inner.tx + outer.d * inner.ty + outer.ty,
    }
}

/// Where `t` puts the point `(x, y)`.
fn place(t: &Affine, x: f64, y: f64) -> (f64, f64) {
    (t.a * x + t.c * y + t.tx, t.b * x + t.d * y + t.ty)
}

fn translation((tx, ty): (f64, f64)) -> Affine {
    Affine { tx, ty, ..IDENTITY }
}

/// Where the sketch's own coordinates start.
pub(super) fn origin(column_x: f32, anchor_y: f32, offset_x: f32, offset_y: f32) -> (f64, f64) {
    (
        f64::from(column_x + offset_x),
        f64::from(anchor_y + offset_y),
    )
}

/// The samples with every point put through `map`, and those points.
fn mapped(blob: &[u8], map: &Affine) -> CoreResult<(Vec<u8>, Vec<[f64; 2]>)> {
    let mut channels = decode_samples(blob.to_vec())?;
    let mut points = Vec::with_capacity(channels.x.len());
    for (x, y) in channels.x.iter_mut().zip(&mut channels.y) {
        let p = place(map, f64::from(*x), f64::from(*y));
        (*x, *y) = (p.0 as f32, p.1 as f32);
        points.push([p.0, p.1]);
    }
    Ok((encode_samples(channels)?, points))
}

/// `strokes` as `edits` leave them. `bounds` grows to hold what was edited.
pub(super) fn apply(
    strokes: Vec<SketchStroke>,
    edits: &[SketchEdit],
    origin: (f64, f64),
    bounds: &mut SketchRect,
) -> Vec<SketchStroke> {
    let mut out = Vec::with_capacity(strokes.len());
    let mut held: Rect = rect(bounds);
    for stroke in strokes {
        let Some(edit) = edits.iter().rev().find(|e| e.index == stroke.index) else {
            out.push(stroke);
            continue;
        };
        for (n, part) in edit.parts.iter().enumerate() {
            // The drawn samples are already in place; a piece's own start at the sketch's origin.
            let from = match part.samples {
                Some(_) => IDENTITY,
                None => translation((-origin.0, -origin.1)),
            };
            let map = compose(&translation(origin), &compose(&part.transform, &from));
            // A part that cannot be drawn is left out: the rest of the note still opens.
            let Ok((samples, points)) =
                mapped(part.samples.as_ref().unwrap_or(&stroke.samples), &map)
            else {
                continue;
            };
            held = held.union(Rect::around(&points));
            out.push(SketchStroke {
                mark_id: if n == 0 {
                    stroke.mark_id.clone()
                } else {
                    MarkId::from(new_id())
                },
                samples,
                brush: part.brush.clone().unwrap_or_else(|| stroke.brush.clone()),
                delay_ms: if n == 0 { stroke.delay_ms } else { 0 },
                piece: part.samples.as_ref().map(|_| n as u32),
                ..stroke
            });
        }
    }
    *bounds = sketch_rect(held);
    out
}

/// The record with a gesture's changes written into it, for one `SetCompanionItem` with the item's head as base.
/// `column_x` and `anchor_y` are those of the synthesis the changes were made on, and every `index` and `piece` is as
/// that synthesis gave it, however many changes name one stroke. A record left drawing nothing is for the caller to
/// remove.
#[uniffi::export]
pub fn edit_sketch(
    body: CompanionBody,
    column_x: f32,
    anchor_y: f32,
    changes: Vec<SketchChange>,
) -> CoreResult<CompanionBody> {
    let drawn = synthesize_sketch(body.clone(), column_x, anchor_y)?;
    let mut body = body;
    let CompanionBody::Sketch {
        offset_x,
        offset_y,
        pinned,
        edits,
        ..
    } = &mut body
    else {
        return Err(invalid("Expected a CompanionBody::Sketch"));
    };
    let origin = if *pinned {
        origin(0.0, 0.0, *offset_x, *offset_y)
    } else {
        origin(column_x, anchor_y, *offset_x, *offset_y)
    };
    let back = translation((-origin.0, -origin.1));
    // Each touched stroke's parts, one slot per piece as drawn, so piece numbers hold through the whole gesture.
    let mut touched: BTreeMap<u32, Vec<Vec<SketchPart>>> = BTreeMap::new();
    for change in changes {
        let (index, piece) = match &change {
            SketchChange::Replace { index, piece, .. }
            | SketchChange::Transform { index, piece, .. }
            | SketchChange::Restyle { index, piece, .. } => (*index, *piece),
        };
        if !drawn
            .strokes
            .iter()
            .any(|s| s.index == index && s.piece == piece)
        {
            return Err(invalid("The sketch draws no such stroke"));
        }
        let slots = touched.entry(index).or_insert_with(|| {
            match edits.iter().rev().find(|e| e.index == index) {
                Some(edit) => edit.parts.iter().map(|p| vec![p.clone()]).collect(),
                None => vec![vec![SketchPart {
                    samples: None,
                    transform: IDENTITY,
                    brush: None,
                }]],
            }
        });
        let slot = &mut slots[piece.unwrap_or(0) as usize];
        match change {
            SketchChange::Replace { pieces, .. } => {
                let brush = slot.first().and_then(|p| p.brush.clone());
                *slot = pieces
                    .into_iter()
                    .map(|blob| {
                        Ok(SketchPart {
                            samples: Some(mapped(&blob, &back)?.0),
                            transform: IDENTITY,
                            brush: brush.clone(),
                        })
                    })
                    .collect::<CoreResult<_>>()?;
            }
            SketchChange::Transform { transform, .. } => {
                crate::model::validation::affine(&transform)?;
                let own = compose(&back, &compose(&transform, &translation(origin)));
                for part in slot {
                    part.transform = compose(&own, &part.transform);
                }
            }
            SketchChange::Restyle { brush, .. } => {
                crate::ink::brush::validate(&brush)?;
                for part in slot {
                    part.brush = Some(brush.clone());
                }
            }
        }
    }
    edits.retain(|e| !touched.contains_key(&e.index));
    edits.extend(touched.into_iter().map(|(index, slots)| SketchEdit {
        index,
        parts: slots.concat(),
    }));
    // Refused here, where the app can still say so, not after it has drawn and queued the command.
    crate::companion::validate(&body)?;
    Ok(body)
}
