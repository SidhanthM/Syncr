use super::*;
use crate::{AsideSide, MarginPolicy, SketchRect};

const LEFT: f32 = 100.0;
const RIGHT: f32 = 1500.0;

fn rect(x: f32, y: f32, width: f32, height: f32) -> SketchRect {
    SketchRect {
        x,
        y,
        width,
        height,
    }
}
fn paragraph(start: u32, top: f32) -> InkParagraph {
    InkParagraph {
        start,
        end: start + 3,
        top,
        bottom: top + 57.0,
        words: vec![InkWord {
            start,
            end: start + 3,
            rect: rect(LEFT, top, 72.0, 57.0),
        }],
    }
}
fn drop_at(policy: MarginPolicy, at: SketchRect, obstacles: Vec<SketchRect>) -> AsideDropped {
    aside_drop(AsideDropInput {
        policy,
        column_left: LEFT,
        column_right: RIGHT,
        paragraphs: vec![paragraph(0, 260.0), paragraph(4, 500.0)],
        dropped: at,
        obstacles,
    })
}
/// The box the record gives on a page with `column` and the words' line at `by_top`.
fn stands(d: &AsideDropped, column: (f32, f32), by_top: f32) -> SketchRect {
    aside_box(AsideBoxInput {
        side: d.side,
        x: d.x,
        y: d.y,
        column_left: column.0,
        column_right: column.1,
        by_top,
        width: d.landed.width,
        height: d.landed.height,
    })
}

#[test]
fn a_drop_is_told_from_the_words_above_and_reads_back_to_the_same_box() {
    for (x, side) in [
        (1600.0, AsideSide::Right),
        (-700.0, AsideSide::Left),
        (300.0, AsideSide::Inside),
        // Partly on the words is in the text.
        (1400.0, AsideSide::Inside),
    ] {
        let d = drop_at(MarginPolicy::Desktop, rect(x, 540.0, 600.0, 90.0), vec![]);
        assert_eq!((d.side, d.start, d.end), (side, Some(4), Some(7)), "{x}");
        assert_eq!(
            stands(&d, (LEFT, RIGHT), 500.0),
            rect(x, 540.0, 600.0, 90.0)
        );
    }
    // Above all words it hangs from the first of them.
    let above = drop_at(
        MarginPolicy::Desktop,
        rect(1600.0, 100.0, 600.0, 90.0),
        vec![],
    );
    assert_eq!((above.start, above.y), (Some(0), -160.0));
}

#[test]
fn a_wider_column_keeps_it_beside_the_words() {
    let right = drop_at(
        MarginPolicy::Desktop,
        rect(1520.0, 500.0, 400.0, 90.0),
        vec![],
    );
    assert_eq!(
        stands(&right, (LEFT, 2200.0), 900.0),
        rect(2220.0, 900.0, 400.0, 90.0)
    );
    let left = drop_at(
        MarginPolicy::Desktop,
        rect(-350.0, 500.0, 400.0, 90.0),
        vec![],
    );
    assert_eq!(stands(&left, (50.0, 1500.0), 500.0).x + 400.0, 0.0);
}

#[test]
fn it_lands_below_what_it_is_put_on_and_clear_of_the_phones_edge() {
    let ink = rect(1600.0, 520.0, 200.0, 100.0);
    let second = rect(1600.0, 660.0, 200.0, 100.0);
    let d = drop_at(
        MarginPolicy::Desktop,
        rect(1600.0, 540.0, 600.0, 90.0),
        vec![second, ink],
    );
    assert_eq!(d.landed.y, 760.0 + 30.0);
    let near = drop_at(
        MarginPolicy::Phone,
        rect(1510.0, 540.0, 600.0, 90.0),
        vec![],
    );
    assert_eq!((near.landed.x, near.x), (RIGHT + 108.0, 108.0));
    let near = drop_at(
        MarginPolicy::Phone,
        rect(-520.0, 540.0, 600.0, 90.0),
        vec![],
    );
    assert_eq!(near.landed.x + 600.0, LEFT - 108.0);
}

#[test]
fn a_note_without_words_counts_from_the_top_of_the_page() {
    let d = aside_drop(AsideDropInput {
        policy: MarginPolicy::Desktop,
        column_left: LEFT,
        column_right: RIGHT,
        paragraphs: vec![],
        dropped: rect(1600.0, 540.0, 600.0, 90.0),
        obstacles: vec![],
    });
    assert_eq!((d.start, d.end, d.y), (None, None, 540.0));
}
