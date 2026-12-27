//! A drawing given whole that stands free: on the canvas, in the page's own ink, at the nearest clear place.
use super::{
    Drawing, FINE_PEN, INK_PEN, InkSketcher, SketchEvent, SketchRect, SketchRequest, extent,
    geometry::Rect, lines, pens, sketch_rect,
};
use crate::{
    CANVAS_PHONE_COLUMN, ClearSpotInput, CompanionBody, CoreResult, MarkId, clear_spot,
    error::invalid,
};

const NOTHING: &str = "None of the lines draws anything.";

/// A free drawing: the record to keep under `anchor_id`, and where on the canvas its ink goes.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FreeSketch {
    pub record: CompanionBody,
    pub bounds: SketchRect,
}

/// Refuses a whole drawing's lines that cannot be a drawing of its own: ones with an `AT` line, ones that draw nothing and
/// ones over the limits. The reason says what to do, for whoever wrote them. `free_sketch` checks this itself; call it
/// before anything is stored for a drawing that hangs under text.
#[uniffi::export]
pub fn check_drawing_lines(lines: String) -> CoreResult<()> {
    read_whole("".into(), lines, 0).map(|_| ())
}

/// The lines as the sketcher keeps them, or why they are refused.
fn read_whole(anchor_id: MarkId, lines: String, seed: u32) -> CoreResult<String> {
    let marks = lines
        .lines()
        .any(|line| lines::soft(line).1.split_whitespace().next() == Some("AT"));
    if marks {
        return Err(invalid(
            "AT is for marks on handwriting. Give the lines without it.",
        ));
    }
    if Drawing::read(&lines).elements.is_empty() {
        return Err(invalid(NOTHING));
    }
    let sketcher = InkSketcher::new(SketchRequest {
        seed,
        anchor_id,
        column_x: 0.0,
        column_width: CANVAS_PHONE_COLUMN,
        anchor_y: 0.0,
        obstacles: vec![],
        clusters: vec![],
    })?;
    let mut events = sketcher.feed(lines.into_bytes());
    events.extend(sketcher.finish());
    match events.pop() {
        Some(SketchEvent::Done {
            record: CompanionBody::Sketch { lines, .. },
        }) => Ok(lines),
        Some(SketchEvent::Refused { reason }) => Err(invalid(&reason)),
        _ => Err(invalid(NOTHING)),
    }
}

/// Reads a whole drawing and pins it, in the page's own ink, where `clear_spot` puts it. The box it places is the drawing
/// with the card the app hangs under it: at least `card_width` wide, and `card_height` more below. `spot.width` and
/// `spot.height` are not read.
#[uniffi::export]
pub fn free_sketch(
    anchor_id: MarkId,
    lines: String,
    seed: u32,
    card_width: f32,
    card_height: f32,
    spot: ClearSpotInput,
) -> CoreResult<FreeSketch> {
    if !card_width.is_finite() || !card_height.is_finite() {
        return Err(invalid("The card's size must be finite"));
    }
    let lines = read_whole(anchor_id.clone(), lines, seed)?;
    let text = pens(&lines).2;
    let drawn = Drawing::read(text).elements;
    let own = drawn.iter().map(extent).reduce(Rect::union);
    let own = sketch_rect(own.ok_or_else(|| invalid(NOTHING))?);
    let at = clear_spot(ClearSpotInput {
        width: own.width.max(card_width),
        height: own.height + card_height,
        ..spot
    })?;
    Ok(FreeSketch {
        record: CompanionBody::Sketch {
            anchor_id,
            lines: format!("{FINE_PEN}{INK_PEN}{text}"),
            seed,
            offset_x: at.x - own.x,
            offset_y: at.y - own.y,
            pinned: true,
            edits: vec![],
        },
        bounds: SketchRect {
            x: at.x,
            y: at.y,
            ..own
        },
    })
}
