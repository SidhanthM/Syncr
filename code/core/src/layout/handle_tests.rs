use super::*;
use crate::SketchRect;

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
/// An answer of 400 by 300 with its top at 600.
fn place(x: f32, writing: Vec<SketchRect>, view: Option<(f32, f32)>) -> HandlePlace {
    answer_handle(HandleInput {
        answer: rect(x, 600.0, 400.0, 300.0),
        column_left: LEFT,
        column_right: RIGHT,
        writing,
        view: view.map(|(left, right)| HandleView { left, right }),
    })
}
/// The shelf's height: 9 pt under the answer.
const SHELF: f32 = 927.0;

/// No writing within 40 pt of the loop on its height, and none under the line.
fn clear(answer: &SketchRect, at: HandlePlace, writing: &[SketchRect]) -> bool {
    let line = handle_shape(answer.clone(), at.right, at.x, at.y, at.level).line;
    writing.iter().all(|b| {
        let beside = b.y < at.y + 30.0 && b.y + b.height > at.y - 30.0;
        let near = b.x < at.x + 138.0 && b.x + b.width > at.x - 138.0;
        !(beside && near)
            && line
                .iter()
                .all(|p| p.x < b.x || p.x > b.x + b.width || p.y < b.y || p.y > b.y + b.height)
    })
}

#[test]
fn in_free_space_the_loop_takes_its_own_place_towards_the_middle_of_the_column() {
    let answer_at_the_right = place(1600.0, vec![], None);
    assert_eq!(
        answer_at_the_right,
        HandlePlace {
            right: false,
            x: 1600.0 - 18.0 - 156.0,
            y: SHELF - 114.0,
            level: None,
        }
    );
    let at_the_left = place(-700.0, vec![], None);
    assert_eq!(
        (at_the_left.right, at_the_left.x),
        (true, -300.0 + 18.0 + 156.0)
    );
}

#[test]
fn the_line_runs_from_the_loop_to_the_near_corner_and_on_under_the_answer() {
    let answer = rect(1600.0, 600.0, 400.0, 300.0);
    let shape = handle_shape(answer, false, 1426.0, SHELF - 114.0, None);
    let (first, last) = (shape.line[0], *shape.line.last().unwrap());
    // It leaves the loop's edge and ends past the far corner, the shelf bent up.
    assert!(((first.x - 1426.0).abs() - 18.0).abs() < 10.0 && first.y > SHELF - 114.0);
    assert_eq!((last.x, last.y), (2000.0 + 24.0, SHELF - 9.0));
    assert!(
        shape.line.iter().any(|p| (p.x, p.y) == (1582.0, SHELF)),
        "the corner"
    );
    assert_eq!(shape.ring.len(), 45);
}

#[test]
fn close_to_the_column_the_loop_stands_on_the_other_side_of_the_writing() {
    // Words end just left of an answer at the right: "17 mod 5 =" must not get a 0.
    let words = vec![rect(100.0, 780.0, 1420.0, 57.0)];
    let answer = rect(1530.0, 600.0, 400.0, 300.0);
    let at = place(1530.0, words.clone(), None);
    assert!(clear(&answer, at, &words), "{at:?}");
    assert!(
        !at.right && at.y != SHELF - 114.0,
        "another height first: {at:?}"
    );
}

#[test]
fn writing_in_the_way_moves_it_up_or_down_then_across_then_under_the_shelf() {
    // One line of words where the loop would stand: another height, at most 78 pt above the corner.
    let line = vec![rect(1200.0, 790.0, 300.0, 57.0)];
    let at = place(1600.0, line.clone(), None);
    assert!(
        !at.right && at.y < SHELF - 41.0 && at.y >= SHELF - 234.0,
        "{at:?}"
    );
    assert!(clear(&rect(1600.0, 600.0, 400.0, 300.0), at, &line));
    // Writing all down the inside: the other side.
    let block = vec![rect(900.0, 600.0, 620.0, 340.0)];
    let at = place(1600.0, block.clone(), None);
    assert!(at.right, "{at:?}");
    assert!(clear(&rect(1600.0, 600.0, 400.0, 300.0), at, &block));
    // Both sides: right under the shelf.
    let both = vec![
        rect(900.0, 600.0, 620.0, 340.0),
        rect(2050.0, 600.0, 500.0, 340.0),
    ];
    let at = place(1600.0, both, None);
    assert_eq!((at.right, at.x, at.y), (false, 1618.0, SHELF + 45.0));
}

#[test]
fn the_phones_edge_turns_it_to_the_side_that_shows() {
    let at = place(1600.0, vec![], Some((1500.0, 2580.0)));
    assert!(at.right, "{at:?}");
}

#[test]
fn an_answer_out_of_view_reaches_back_into_the_page() {
    let view = Some((60.0, 1540.0));
    let free = place(1700.0, vec![], view);
    // 110 pt inside the text's edge.
    assert_eq!(
        (free.x, free.y, free.level),
        (RIGHT - 330.0, SHELF - 114.0, None)
    );
    let left = place(-700.0, vec![], view);
    assert_eq!((left.right, left.x), (true, LEFT + 330.0));
    // Words that reach to 80 pt short of the edge: less line.
    let less = place(1700.0, vec![rect(100.0, 300.0, 1100.0, 700.0)], view);
    assert_eq!((less.x, less.level), (RIGHT - 150.0, None));
    // In view again, or with no view, it is beside its answer.
    assert_eq!(place(1700.0, vec![], None).x, 1700.0 - 18.0 - 156.0);
}

#[test]
fn an_answer_out_of_view_takes_the_end_of_the_nearest_short_line_before_the_margin() {
    let view = Some((60.0, 1540.0));
    // Full lines all the way down the answer, but one short one a paragraph above and another far below.
    let full = |y: f32| rect(100.0, y, 1390.0, 57.0);
    let mut writing: Vec<SketchRect> = (0..12).map(|n| full(516.0 + 73.0 * n as f32)).collect();
    let short = rect(100.0, 370.0, 500.0, 57.0);
    writing.push(short.clone());
    writing.push(rect(100.0, 1600.0, 500.0, 57.0));
    let at = place(1700.0, writing.clone(), view);
    assert_eq!(
        (at.right, at.x, at.y, at.level),
        (false, RIGHT - 330.0, 370.0 + 28.5, Some(1540.0))
    );
    // Level to the screen's edge, and only then to the shelf.
    let line = handle_shape(
        rect(1700.0, 600.0, 400.0, 300.0),
        at.right,
        at.x,
        at.y,
        at.level,
    )
    .line;
    assert_eq!((line[1].x, line[1].y), (1540.0, at.y));
    assert_eq!((line[2].x, line[2].y), (1682.0, SHELF));
    // A longer short line: the loop stands just after its words.
    writing[12] = rect(100.0, 370.0, 1100.0, 57.0);
    assert_eq!(place(1700.0, writing.clone(), view).x, 1200.0 + 138.0);
    // No short line at all: the margin beside the text.
    writing.truncate(12);
    let margin = place(1700.0, writing, view);
    assert_eq!(
        (margin.x, margin.y, margin.level),
        (RIGHT + 33.0, SHELF - 114.0, None)
    );
}
