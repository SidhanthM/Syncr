//! Where an answer dragged out of the text stands, told from the words and not from the page: the two devices break
//! lines at different widths.
use super::{InkParagraph, PT};
use crate::{AsideSide, MarginPolicy, SketchRect};

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct AsideBoxInput {
    pub side: AsideSide,
    pub x: f32,
    pub y: f32,
    pub column_left: f32,
    pub column_right: f32,
    /// The top of the line that holds the end of the words it hangs from, now; 0 without any.
    pub by_top: f32,
    pub width: f32,
    pub height: f32,
}
/// The answer's box. One that stands `Inside` also takes room: hand this box, on the page without ink room, to
/// `layout_ink`.
#[uniffi::export]
pub fn aside_box(input: AsideBoxInput) -> SketchRect {
    let x = match input.side {
        AsideSide::Left => input.column_left - input.x - input.width,
        AsideSide::Right => input.column_right + input.x,
        AsideSide::Inside => input.column_left + input.x,
    };
    SketchRect {
        x,
        y: input.by_top + input.y,
        width: input.width,
        height: input.height,
    }
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct AsideDropInput {
    pub policy: MarginPolicy,
    pub column_left: f32,
    pub column_right: f32,
    /// The document's paragraphs as they lie once the answer has left the text.
    pub paragraphs: Vec<InkParagraph>,
    /// The answer's box where it was let go.
    pub dropped: SketchRect,
    /// Ink and other things aside: on top of one, it lands just below.
    pub obstacles: Vec<SketchRect>,
}
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct AsideDropped {
    pub side: AsideSide,
    pub x: f32,
    pub y: f32,
    /// Where it lands.
    pub landed: SketchRect,
    /// The words it hangs from, as byte offsets in the document (`StandWords`); None: it has none to hang from.
    pub start: Option<u32>,
    pub end: Option<u32>,
}

/// The record for an answer let go at `dropped`: the side, the distances and the words above it.
#[uniffi::export]
pub fn aside_drop(input: AsideDropInput) -> AsideDropped {
    let mut at = input.dropped;
    let mut taken = input.obstacles;
    taken.sort_by(|a, b| a.y.total_cmp(&b.y));
    for t in &taken {
        // With room for the handle under it.
        if t.x < at.x + at.width + 6.0 * PT
            && t.x + t.width > at.x - 6.0 * PT
            && t.y < at.y + at.height + 22.0 * PT
            && t.y + t.height > at.y - 4.0 * PT
        {
            at.y = t.y + t.height + 10.0 * PT;
        }
    }
    let side = if at.x >= input.column_right {
        AsideSide::Right
    } else if at.x + at.width <= input.column_left {
        AsideSide::Left
    } else {
        AsideSide::Inside
    };
    // On the phone a thing beside the text stands clear of the screen's edge, not half in it.
    let clear = match input.policy {
        MarginPolicy::Phone => 36.0 * PT,
        MarginPolicy::Desktop => 0.0,
    };
    match side {
        AsideSide::Right => at.x = at.x.max(input.column_right + clear),
        AsideSide::Left => at.x = at.x.min(input.column_left - clear - at.width),
        AsideSide::Inside => {}
    }
    let x = match side {
        AsideSide::Left => input.column_left - (at.x + at.width),
        AsideSide::Right => at.x - input.column_right,
        AsideSide::Inside => at.x - input.column_left,
    };
    let worded = || input.paragraphs.iter().filter(|p| !p.words.is_empty());
    let by = worded()
        .take_while(|p| p.top <= at.y + 1.0)
        .last()
        .or_else(|| worded().next());
    let by_top = by
        .and_then(|p| p.words.iter().map(|w| w.rect.y).max_by(f32::total_cmp))
        .unwrap_or(0.0);
    AsideDropped {
        side,
        x,
        y: at.y - by_top,
        start: by.map(|p| p.start),
        end: by.map(|p| p.end),
        landed: at,
    }
}
