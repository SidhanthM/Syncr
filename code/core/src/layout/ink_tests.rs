use super::*;
use crate::{
    AnchorTarget, AuthorId, CompanionBody, CompanionItemView, EntityHead, MarkId, OperationId,
    SketchRect,
};
use std::collections::HashMap;

const LEFT: f32 = 100.0;
const RIGHT: f32 = 1500.0;
/// Two devices' fonts, by the width of one letter.
const FONTS: [f32; 2] = [24.0, 21.0];

/// A page set in a font of one width: 57 to a line, 16 between lines, 10 between paragraphs.
fn typeset(text: &str, letter: f32, rooms: &[f32]) -> Vec<InkParagraph> {
    let (mut start, mut y) = (0u32, 260.0f32);
    text.split('\n')
        .enumerate()
        .map(|(q, line)| {
            let (top, mut x, mut at) = (y, LEFT, start);
            let mut words = vec![];
            for word in line.split(' ') {
                let width = word.len() as f32 * letter;
                if x > LEFT && x + width > RIGHT {
                    (x, y) = (LEFT, y + 73.0);
                }
                if !word.is_empty() {
                    words.push(InkWord {
                        start: at,
                        end: at + word.len() as u32,
                        rect: SketchRect {
                            x,
                            y,
                            width,
                            height: 57.0,
                        },
                    });
                }
                x += width + letter;
                at += word.len() as u32 + 1;
            }
            let paragraph = InkParagraph {
                start,
                end: start + line.len() as u32,
                top,
                bottom: y + 57.0,
                words,
            };
            start += line.len() as u32 + 1;
            y += 67.0 + rooms.get(q).copied().unwrap_or(0.0);
            paragraph
        })
        .collect()
}

/// A note as the core would hold it: its text, its strokes and the records.
#[derive(Default)]
struct Doc {
    text: String,
    strokes: Vec<(MarkId, SketchRect)>,
    items: Vec<CompanionItemView>,
    step: u32,
}
struct Shown {
    paragraphs: Vec<InkParagraph>,
    placed: InkPlaced,
    /// Each tied stroke where it is shown.
    strokes: HashMap<MarkId, SketchRect>,
}
impl Doc {
    fn save(&mut self, mutations: Vec<crate::CompanionMutation>) {
        self.step += 1;
        let operation_id: OperationId = format!("{:06}", self.step).into();
        self.items
            .extend(mutations.into_iter().map(|m| CompanionItemView {
                id: m.id,
                author_id: AuthorId::from("me".to_string()),
                head: EntityHead {
                    operation_id: operation_id.clone(),
                    confirmed_revision: None,
                },
                tombstone: m.tombstone,
                body: m.body,
            }));
    }
    fn tied(&self, base: &[InkParagraph]) -> Vec<InkTied> {
        let bounds: HashMap<_, _> = self.strokes.iter().cloned().collect();
        ink_ties(self.items.clone())
            .into_iter()
            .map(|tie| {
                let word = base
                    .iter()
                    .flat_map(|p| &p.words)
                    .find(|w| w.end > tie.at)
                    .map_or((0.0, 0.0), |w| (w.rect.x, w.rect.y));
                InkTied {
                    bounds: bounds[&tie.stroke].clone(),
                    point_x: word.0,
                    point_y: word.1,
                    tie,
                }
            })
            .collect()
    }
    fn show(&self, letter: f32) -> Shown {
        let base = typeset(&self.text, letter, &[]);
        let ties = self.tied(&base);
        let placed = layout_ink(InkLayoutInput {
            column_left: LEFT,
            column_right: RIGHT,
            paragraphs: base,
            ties: ties.clone(),
            inside: vec![],
        });
        let strokes = ties
            .iter()
            .map(|t| {
                let shift = placed.shifts.iter().find(|s| s.id == t.tie.stroke).unwrap();
                let mut shown = t.bounds.clone();
                shown.x += shift.dx;
                shown.y += shift.dy;
                (t.tie.stroke.clone(), shown)
            })
            .collect();
        Shown {
            paragraphs: typeset(&self.text, letter, &placed.rooms),
            placed,
            strokes,
        }
    }
    /// The pen lifts: the stroke is drawn where the page showed it.
    fn lift(&mut self, letter: f32, bounds: SketchRect) -> MarkId {
        let shown = self.show(letter);
        let held = self
            .tied(&typeset(&self.text, letter, &[]))
            .into_iter()
            .map(|t| {
                let shift = shown.placed.shifts.iter().find(|s| s.id == t.tie.stroke);
                let shift = shift.unwrap();
                InkHeld {
                    tie: t.tie,
                    bounds: t.bounds,
                    dx: shift.dx,
                    dy: shift.dy,
                }
            })
            .collect();
        let stroke: MarkId = format!("stroke{}", self.strokes.len()).into();
        let mutations = ink_home(InkHomeInput {
            column_left: LEFT,
            column_right: RIGHT,
            block_id: "block".into(),
            paragraphs: shown.paragraphs,
            held,
            strokes: vec![InkDrawn {
                stroke: stroke.clone(),
                bounds: bounds.clone(),
                dx: 0.0,
                dy: 0.0,
            }],
            items: self.items.len() as u32,
        });
        self.strokes.push((stroke.clone(), bounds));
        self.save(mutations);
        stroke
    }
    /// Typed words move the anchors as the core's splice does.
    fn insert(&mut self, at: usize, words: &str) {
        self.text.insert_str(at, words);
        let (at, n) = (at as u32, words.len() as u32);
        for item in &mut self.items {
            if let CompanionBody::Anchor {
                target: AnchorTarget::Text { start, end, .. },
                ..
            } = &mut item.body
            {
                if *start >= at {
                    *start += n;
                }
                if *end > at {
                    *end += n;
                }
                *end = (*end).max(*start);
            }
        }
    }
    fn room_of(&self, stroke: &MarkId) -> Option<InkRoom> {
        ink_ties(self.items.clone())
            .into_iter()
            .find(|t| t.stroke == *stroke)
            .and_then(|t| t.room)
    }
}

fn meets(a: &SketchRect, b: &SketchRect) -> bool {
    a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height
}
fn covered_words(shown: &Shown, stroke: &SketchRect) -> usize {
    shown
        .paragraphs
        .iter()
        .flat_map(|p| &p.words)
        .filter(|w| meets(&w.rect, stroke))
        .count()
}

struct Rand(u64);
impl Rand {
    fn below(&mut self, n: u32) -> u32 {
        self.0 = self
            .0
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        ((self.0 >> 33) % u64::from(n)) as u32
    }
    fn words(&mut self, n: u32) -> String {
        const BAG: [&str; 8] = [
            "a", "hash", "takes", "any", "input", "and", "number", "lookup",
        ];
        (0..n)
            .map(|_| BAG[self.below(8) as usize])
            .collect::<Vec<_>>()
            .join(" ")
    }
    fn note(&mut self) -> Doc {
        let mut paragraphs = vec![];
        for _ in 0..2 + self.below(4) {
            let n = 1 + self.below(40);
            paragraphs.push(self.words(n));
            paragraphs.extend((0..self.below(8)).map(|_| String::new()));
        }
        Doc {
            text: paragraphs.join("\n"),
            ..Doc::default()
        }
    }
    /// Words typed at the end of one paragraph.
    fn edit(&mut self, doc: &mut Doc) {
        let ends: Vec<usize> = doc
            .text
            .match_indices('\n')
            .map(|(i, _)| i)
            .chain([doc.text.len()])
            .collect();
        let at = ends[self.below(ends.len() as u32) as usize];
        let n = 1 + self.below(40);
        let words = self.words(n);
        let blank = at == 0 || doc.text.as_bytes()[at - 1] == b'\n';
        doc.insert(at, &if blank { words } else { format!(" {words}") });
    }
}

/// Five strokes of a small tree at (x, y), 520 by 330.
fn tree(x: f32, y: f32) -> [SketchRect; 5] {
    let r = |dx: f32, dy: f32, width, height| SketchRect {
        x: x + dx,
        y: y + dy,
        width,
        height,
    };
    [
        r(200.0, 0.0, 120.0, 90.0),
        r(90.0, 88.0, 135.0, 140.0),
        r(0.0, 230.0, 130.0, 95.0),
        r(295.0, 88.0, 145.0, 144.0),
        r(390.0, 235.0, 130.0, 95.0),
    ]
}

/// Random drawings, a home asked at each pen lift with the page sometimes moved between the lifts: no lift moves
/// anything, and after an edit no device shows a drawing torn or on words.
#[test]
fn no_lift_and_no_edit_tears_or_covers_a_drawing() {
    let mut rand = Rand(7);
    let (mut drawings, mut rewritten) = (0, 0);
    for round in 0..1500 {
        let mut doc = rand.note();
        let at = (
            100.0 + rand.below(850) as f32,
            320.0 + rand.below(1200) as f32,
        );
        let strokes = tree(at.0, at.1);
        if strokes
            .iter()
            .any(|s| covered_words(&doc.show(24.0), s) > 0)
        {
            continue;
        }
        drawings += 1;
        let mut ids: Vec<MarkId> = vec![];
        // Where each stroke stands from the first, as the hand drew them.
        let mut apart: Vec<(f32, f32)> = vec![];
        let mut moved = (0.0, 0.0);
        for (n, s) in strokes.iter().enumerate() {
            if n == 3 && round % 2 == 0 {
                rand.edit(&mut doc);
                let first = &doc.show(24.0).strokes[&ids[0]];
                moved = (first.x - strokes[0].x, first.y - strokes[0].y);
            }
            let mut drawn = s.clone();
            drawn.x += moved.0;
            drawn.y += moved.1;
            // The place it is now drawn at may have words since the edit.
            if covered_words(&doc.show(24.0), &drawn) > 0 {
                break;
            }
            let before = doc.show(24.0);
            let records = doc.items.len();
            let id = doc.lift(24.0, drawn.clone());
            let after = doc.show(24.0);
            rewritten += usize::from(doc.items.len() > records + 2);
            assert_eq!(after.placed.rooms.len(), before.placed.rooms.len());
            for (a, b) in after.placed.rooms.iter().zip(&before.placed.rooms) {
                assert!((a - b).abs() < 1.0, "round {round}: a lift opened room");
            }
            for (old, was) in &before.strokes {
                let now = &after.strokes[old];
                assert!((now.y - was.y).abs() < 1.0, "round {round}: a lift moved");
            }
            assert!(
                (after.strokes[&id].y - drawn.y).abs() < 1.0,
                "round {round}"
            );
            apart.push((s.x - strokes[0].x, s.y - strokes[0].y));
            ids.push(id);
        }
        rand.edit(&mut doc);
        for letter in FONTS {
            let shown = doc.show(letter);
            for (n, id) in ids.iter().enumerate() {
                let (now, first) = (&shown.strokes[id], &shown.strokes[&ids[0]]);
                if let Some(room) = doc.room_of(id) {
                    assert!(
                        (now.y - first.y - apart[n].1).abs() < 1.0
                            || doc.room_of(&ids[0]).is_none(),
                        "round {round}, {letter}: torn"
                    );
                    assert!(
                        room.over || covered_words(&shown, now) == 0,
                        "round {round}, {letter}: words run through a drawing"
                    );
                }
            }
        }
    }
    assert!(drawings > 500, "{drawings}");
    assert!(rewritten > 0, "no drawing ever got another paragraph");
}

#[derive(serde::Deserialize)]
struct Vectors {
    column_left: f32,
    column_right: f32,
    vectors: Vec<Vector>,
}
#[derive(serde::Deserialize)]
struct Vector {
    name: String,
    made: Vec<InkParagraph>,
    strokes: Vec<InkDrawn>,
    after: Vec<InkParagraph>,
    /// Where each mark's words are after the edit.
    points: HashMap<String, (f32, f32)>,
    expected: InkPlaced,
}

#[test]
fn shared_vectors_give_the_expected_ink() {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../shared/layout/ink-v1.json");
    let all: Vectors = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    assert!(all.vectors.len() >= 3);
    for v in all.vectors {
        let mut doc = Doc::default();
        doc.save(ink_home(InkHomeInput {
            column_left: all.column_left,
            column_right: all.column_right,
            block_id: "block".into(),
            paragraphs: v.made.clone(),
            held: vec![],
            strokes: v.strokes.clone(),
            items: 0,
        }));
        // The edit of each vector is one insertion, which the anchors follow.
        let mut ties = ink_ties(doc.items.clone());
        let words = |page: &[InkParagraph]| -> Vec<InkWord> {
            page.iter().flat_map(|p| p.words.clone()).collect()
        };
        let (made, after) = (words(&v.made), words(&v.after));
        let end = |page: &[InkParagraph]| page.last().unwrap().end;
        let added = end(&v.after) - end(&v.made);
        let at = made
            .iter()
            .zip(&after)
            .find(|(a, b)| a.start != b.start || a.end != b.end)
            .map_or(end(&v.made), |(a, b)| a.start.min(b.start));
        for tie in &mut ties {
            if tie.at >= at {
                tie.at += added;
            }
        }
        let tied = |paragraphs: &[InkParagraph], ties: Vec<InkTie>| InkLayoutInput {
            column_left: all.column_left,
            column_right: all.column_right,
            paragraphs: paragraphs.to_vec(),
            ties: ties
                .into_iter()
                .map(|tie| {
                    let bounds = v.strokes.iter().find(|s| s.stroke == tie.stroke);
                    let point = v.points.get(tie.stroke.as_str()).copied();
                    InkTied {
                        bounds: bounds.unwrap().bounds.clone(),
                        point_x: point.map_or(tie.x, |p| p.0),
                        point_y: point.map_or(tie.y, |p| p.1),
                        tie,
                    }
                })
                .collect(),
            inside: vec![],
        };
        // Lifting the pen moved nothing.
        let mut lift = tied(&v.made, ink_ties(doc.items.clone()));
        for t in &mut lift.ties {
            (t.point_x, t.point_y) = (t.tie.x, t.tie.y);
        }
        let lift = layout_ink(lift);
        assert!(lift.rooms.iter().all(|r| *r == 0.0), "{}", v.name);
        assert!(
            lift.shifts.iter().all(|s| s.dx == 0.0 && s.dy == 0.0),
            "{}: {:?}",
            v.name,
            lift.shifts
        );
        let mut placed = layout_ink(tied(&v.after, ties));
        placed.shifts.sort_by(|a, b| a.id.cmp(&b.id));
        assert_eq!(placed, v.expected, "{}", v.name);
        // Apart from the figures: no words under a drawing, and every mark still on its words.
        let mut pushed = 0.0;
        for (q, paragraph) in v.after.iter().enumerate() {
            for word in &paragraph.words {
                let mut word = word.rect.clone();
                word.y += pushed;
                for s in v
                    .strokes
                    .iter()
                    .filter(|s| !v.points.contains_key(s.stroke.as_str()))
                {
                    let mut stroke = s.bounds.clone();
                    let shift = placed.shifts.iter().find(|x| x.id == s.stroke).unwrap();
                    stroke.y += shift.dy;
                    assert!(
                        !meets(&word, &stroke),
                        "{}: {} on words",
                        v.name,
                        s.stroke.as_str()
                    );
                }
            }
            pushed += placed.rooms[q];
        }
        for (mark, point) in &v.points {
            let shift = placed
                .shifts
                .iter()
                .find(|x| x.id.as_str() == mark)
                .unwrap();
            let tie = ink_ties(doc.items.clone());
            let tie = tie.iter().find(|t| t.stroke.as_str() == mark).unwrap();
            let above: f32 = (v.after.iter().zip(&placed.rooms))
                .take_while(|(p, _)| p.words.iter().all(|w| w.rect.y < point.1))
                .map(|(_, r)| r)
                .sum();
            assert_eq!(
                (tie.x + shift.dx, tie.y + shift.dy),
                (point.0, point.1 + above),
                "{}: {mark} left its words",
                v.name
            );
        }
    }
}

fn line(y: f32, words: &str) -> InkParagraph {
    let mut p = typeset(words, 24.0, &[]).remove(0);
    let down = y - p.top;
    (p.top, p.bottom) = (p.top + down, p.bottom + down);
    p.words.iter_mut().for_each(|w| w.rect.y += down);
    p
}
fn drawn(stroke: &str, x: f32, y: f32, width: f32, height: f32) -> InkDrawn {
    InkDrawn {
        stroke: stroke.to_string().into(),
        bounds: SketchRect {
            x,
            y,
            width,
            height,
        },
        dx: 0.0,
        dy: 0.0,
    }
}
fn home(
    paragraphs: Vec<InkParagraph>,
    strokes: Vec<InkDrawn>,
    items: u32,
) -> Vec<crate::CompanionMutation> {
    ink_home(InkHomeInput {
        column_left: LEFT,
        column_right: RIGHT,
        block_id: "block".into(),
        paragraphs,
        held: vec![],
        strokes,
        items,
    })
}

#[test]
fn an_old_drawing_gets_one_record_and_a_full_note_gets_none() {
    let page = vec![line(260.0, "How a lookup works:")];
    let strokes: Vec<InkDrawn> = tree(400.0, 420.0)
        .into_iter()
        .enumerate()
        .map(|(n, s)| drawn(&format!("s{n}"), s.x, s.y, s.width, s.height))
        .collect();
    let made = home(page.clone(), strokes.clone(), 0);
    assert_eq!(made.len(), 2, "one anchor, one record: {made:?}");
    assert!(
        matches!(&made[1].body, CompanionBody::Ink { strokes, room: Some(_), .. } if strokes.len() == 5)
    );
    assert!(home(page.clone(), strokes.clone(), 9_999).is_empty());
    assert!(home(vec![], strokes, 0).is_empty());
}

#[test]
fn a_circle_round_a_word_on_a_second_line_marks_that_line() {
    let mut page = line(
        260.0,
        "so a bad hash makes every lookup slow and the list is walked again",
    );
    let second = page
        .words
        .iter()
        .find(|w| w.rect.y > 260.0)
        .unwrap()
        .clone();
    page.bottom = second.rect.y + 57.0;
    let made = home(
        vec![page],
        vec![drawn(
            "o",
            second.rect.x - 18.0,
            second.rect.y - 12.0,
            second.rect.width + 36.0,
            81.0,
        )],
        0,
    );
    let CompanionBody::Anchor {
        target: AnchorTarget::Text { start, end, .. },
        ..
    } = made[0].body
    else {
        panic!("{made:?}")
    };
    assert_eq!((start, end), (second.start, second.end));
}

#[test]
fn an_answer_put_down_inside_the_text_gets_room() {
    let mut page = vec![line(260.0, "one"), line(327.0, "two")];
    (page[1].start, page[1].end) = (4, 7);
    let placed = layout_ink(InkLayoutInput {
        column_left: LEFT,
        column_right: RIGHT,
        paragraphs: page,
        ties: vec![],
        inside: vec![InkInside {
            id: "a".to_string().into(),
            at: 3,
            rect: SketchRect {
                x: 200.0,
                y: 320.0,
                width: 600.0,
                height: 100.0,
            },
        }],
    });
    // Under "one", over "two": the second goes below it.
    assert_eq!(placed.rooms, vec![320.0 + 100.0 + 24.0 - 327.0, 0.0]);
    assert_eq!((placed.shifts[0].dx, placed.shifts[0].dy), (0.0, 0.0));
}

/// Not a limit: the figure the report states. `cargo test --locked --lib ink_cost -- --ignored --nocapture`.
#[test]
#[ignore = "timing printout"]
fn ink_cost_of_one_key() {
    let mut rand = Rand(3);
    let paragraphs: Vec<String> = (0..60).map(|_| rand.words(40)).collect();
    let mut doc = Doc {
        text: paragraphs.join("\n"),
        ..Doc::default()
    };
    for d in 0..50u16 {
        for n in 0..10u16 {
            let y = 500.0 + f32::from(d) * 260.0 + f32::from(n);
            doc.lift(
                24.0,
                drawn("x", 300.0 + f32::from(n) * 26.0, y, 24.0, 60.0).bounds,
            );
        }
    }
    let base = typeset(&doc.text, 24.0, &[]);
    let input = InkLayoutInput {
        column_left: LEFT,
        column_right: RIGHT,
        ties: doc.tied(&base),
        paragraphs: base,
        inside: vec![],
    };
    let items = doc.items.clone();
    let start = std::time::Instant::now();
    for _ in 0..100 {
        ink_ties(items.clone());
        layout_ink(input.clone());
    }
    println!(
        "{} strokes, {} items: {:?} a key",
        input.ties.len(),
        items.len(),
        start.elapsed() / 100
    );
}
