//! Ink belongs to the words it was written by. A drawing keeps its own room under its paragraph, so typed text never
//! runs through it; a mark on words goes where those words go and pushes nothing. Stored strokes are never moved:
//! `ink_home` says, when the pen lifts, what a stroke belongs to, and `layout_ink` says where it is shown now.
//!
//! Offsets are UTF-8 bytes in the document. A note with no `Ink` record needs neither call to be laid out.
use super::PT;
use crate::{
    AnchorTarget, Base, CompanionBody, CompanionItemView, CompanionMutation, MarkId, SketchRect,
    new_id,
};
use std::collections::{BTreeMap, HashMap, HashSet};

/// Clear space kept round a drawing: 8 pt.
const PAD: f32 = 8.0 * PT;
/// How close a stroke must be to belong to a drawing: 27 pt.
const NEAR: f32 = 80.0;
/// The most strokes one record names.
pub(crate) const MAX_INK_STROKES: usize = 1000;
/// The core's limit on companion items.
const MAX_ITEMS: usize = 10_000;

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct InkRoom {
    /// How far the drawing already reached into the paragraph after its own when it was made: that may stay, so that
    /// lifting the pen moves nothing.
    pub into: f32,
    /// The same for the first paragraph that stands wholly below it, which may be a later one: never past the clear
    /// space kept there, so no words are under it.
    pub under: f32,
    /// Drawn across words on purpose: words touching it push nothing.
    pub over: bool,
}
/// What the newest record says about one stroke. A drawing's room is what the newest record of its anchor says: that
/// one was measured on the whole drawing as it then stood.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct InkTie {
    pub stroke: MarkId,
    pub anchor_id: MarkId,
    pub block_id: MarkId,
    /// The byte whose paragraph holds the stroke: a mark's first word, a drawing's paragraph end. A mark's reference
    /// point is the top left of the character here.
    pub at: u32,
    pub x: f32,
    pub y: f32,
    pub room: Option<InkRoom>,
}
/// A box round words: of one word, or of all the words on one visual line. Blank space has none.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct InkWord {
    pub start: u32,
    pub end: u32,
    pub rect: SketchRect,
}
/// One logical line of the document, blank ones too.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct InkParagraph {
    pub start: u32,
    /// Before its line break.
    pub end: u32,
    /// The top of its first visual line and the foot of its last.
    pub top: f32,
    pub bottom: f32,
    pub words: Vec<InkWord>,
}
/// A stroke with a home, to be shown.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct InkTied {
    pub tie: InkTie,
    /// The box of the stored stroke, its width included, before any shift.
    pub bounds: SketchRect,
    /// For a mark: where the character at `tie.at` is now, on the page without ink room. A drawing ignores it.
    pub point_x: f32,
    pub point_y: f32,
}
/// An answer that stands `Inside` the text: it takes room as a drawing does.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct InkInside {
    /// The answer's anchor.
    pub id: MarkId,
    /// The end of the words it hangs from.
    pub at: u32,
    /// `aside_box` on the page without ink room.
    pub rect: SketchRect,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct InkLayoutInput {
    pub column_left: f32,
    pub column_right: f32,
    /// The page as laid out with every room but ink's: take out what the last call added.
    pub paragraphs: Vec<InkParagraph>,
    pub ties: Vec<InkTied>,
    pub inside: Vec<InkInside>,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct InkShift {
    /// The stroke, or the anchor of an answer inside the text.
    pub id: MarkId,
    pub dx: f32,
    pub dy: f32,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct InkPlaced {
    /// The room to add after each paragraph.
    pub rooms: Vec<f32>,
    pub shifts: Vec<InkShift>,
    /// The blank paragraphs under a drawing: the caret goes to the first line below them.
    pub covered: Vec<u32>,
}

/// The tie of every stroke that has one, from the note's items. Ask again when they change.
#[uniffi::export]
pub fn ink_ties(items: Vec<CompanionItemView>) -> Vec<InkTie> {
    let anchors: HashMap<&MarkId, (&MarkId, u32, u32)> = items
        .iter()
        .filter(|v| !v.tombstone)
        .filter_map(|v| match &v.body {
            CompanionBody::Anchor {
                target:
                    AnchorTarget::Text {
                        block_id,
                        start,
                        end,
                        ..
                    },
                ..
            } => Some((&v.id, (block_id, *start, *end))),
            _ => None,
        })
        .collect();
    let later = |a: &CompanionItemView, b: &CompanionItemView| {
        (&a.head.operation_id, &a.id) > (&b.head.operation_id, &b.id)
    };
    let mut newest: BTreeMap<&MarkId, &CompanionItemView> = BTreeMap::new();
    let mut drawings: HashMap<&MarkId, (&CompanionItemView, &InkRoom)> = HashMap::new();
    for item in items.iter().filter(|v| !v.tombstone) {
        let CompanionBody::Ink {
            anchor_id,
            strokes,
            room,
            ..
        } = &item.body
        else {
            continue;
        };
        if let Some(room) = room {
            let held = drawings.entry(anchor_id).or_insert((item, room));
            if later(item, held.0) {
                *held = (item, room);
            }
        }
        for stroke in strokes {
            let held = newest.entry(stroke).or_insert(item);
            if later(item, held) {
                *held = item;
            }
        }
    }
    newest
        .into_iter()
        .filter_map(|(stroke, item)| {
            let CompanionBody::Ink {
                anchor_id,
                x,
                y,
                room,
                ..
            } = &item.body
            else {
                return None;
            };
            let (block_id, start, end) = *anchors.get(anchor_id)?;
            Some(InkTie {
                stroke: stroke.clone(),
                anchor_id: anchor_id.clone(),
                block_id: block_id.clone(),
                at: if room.is_some() { end } else { start },
                x: *x,
                y: *y,
                room: room
                    .as_ref()
                    .map(|own| drawings.get(anchor_id).map_or(own, |d| d.1).clone()),
            })
        })
        .collect()
}

/// A box by its edges.
#[derive(Clone, Copy)]
struct Edges {
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,
}
impl Edges {
    fn of(r: &SketchRect) -> Self {
        Self {
            left: r.x,
            top: r.y,
            right: r.x + r.width,
            bottom: r.y + r.height,
        }
    }
    fn moved(self, dx: f32, dy: f32) -> Self {
        Self {
            left: self.left + dx,
            top: self.top + dy,
            right: self.right + dx,
            bottom: self.bottom + dy,
        }
    }
    fn grown(self, by: f32) -> Self {
        Self {
            left: self.left - by,
            top: self.top - by,
            right: self.right + by,
            bottom: self.bottom + by,
        }
    }
    fn union(self, o: Self) -> Self {
        Self {
            left: self.left.min(o.left),
            top: self.top.min(o.top),
            right: self.right.max(o.right),
            bottom: self.bottom.max(o.bottom),
        }
    }
    fn meets(self, o: Self) -> bool {
        self.left < o.right && o.left < self.right && self.top < o.bottom && o.top < self.bottom
    }
}

fn paragraph_of(paragraphs: &[InkParagraph], at: u32) -> usize {
    paragraphs
        .partition_point(|p| p.start <= at)
        .saturating_sub(1)
}
/// Whether a stroke, moved by (dx, dy), lies on the paragraph's words. Stroke by stroke: the box round a whole
/// drawing has empty corners, which words may reach.
fn touches(paragraph: &InkParagraph, pushed: f32, strokes: &[Edges], dx: f32, dy: f32) -> bool {
    paragraph.words.iter().any(|w| {
        let word = Edges::of(&w.rect).moved(0.0, pushed);
        strokes.iter().any(|s| s.moved(dx, dy).meets(word))
    })
}

/// One drawing or answer that hangs from a paragraph.
struct Hung<'a> {
    paragraph: usize,
    /// Its box from the reference point: the column's left edge and the paragraph's foot. And each stroke's.
    rel: Edges,
    strokes: Vec<Edges>,
    into: f32,
    under: f32,
    over: bool,
    /// Each part and the reference point it was made at.
    parts: Vec<(&'a MarkId, f32, f32)>,
}

/// Shifts and rooms from the paragraphs' tops and bottoms, in one pass from the top.
#[uniffi::export]
pub fn layout_ink(input: InkLayoutInput) -> InkPlaced {
    let paragraphs = &input.paragraphs;
    let n = paragraphs.len();
    let mut placed = InkPlaced {
        rooms: vec![0.0; n],
        shifts: Vec::with_capacity(input.ties.len() + input.inside.len()),
        covered: vec![],
    };
    if n == 0 {
        return placed;
    }
    let width = input.column_right - input.column_left;
    // By anchor: the strokes of one drawing.
    let mut drawings: BTreeMap<&MarkId, Hung> = BTreeMap::new();
    for t in &input.ties {
        let Some(room) = &t.tie.room else { continue };
        let rel = Edges::of(&t.bounds).moved(-t.tie.x, -t.tie.y);
        let hung = drawings.entry(&t.tie.anchor_id).or_insert_with(|| Hung {
            paragraph: paragraph_of(paragraphs, t.tie.at),
            rel,
            strokes: vec![],
            into: 0.0,
            under: 0.0,
            over: false,
            parts: vec![],
        });
        hung.rel = hung.rel.union(rel);
        hung.strokes.push(rel);
        hung.into = hung.into.max(room.into);
        hung.under = hung.under.max(room.under);
        hung.over |= room.over;
        hung.parts.push((&t.tie.stroke, t.tie.x, t.tie.y));
    }
    let mut hung: Vec<Hung> = drawings.into_values().collect();
    for a in &input.inside {
        let p = paragraph_of(paragraphs, a.at);
        let foot = paragraphs[p].bottom;
        let rel = Edges::of(&a.rect).moved(-input.column_left, -foot);
        hung.push(Hung {
            paragraph: p,
            rel,
            strokes: vec![rel],
            into: 0.0,
            under: 0.0,
            over: false,
            parts: vec![(&a.id, input.column_left, foot)],
        });
    }
    // A stable sort: ties keep the order of their anchors.
    hung.sort_by(|a, b| {
        a.paragraph
            .cmp(&b.paragraph)
            .then(a.rel.top.total_cmp(&b.rel.top))
    });
    // The room opened above each paragraph so far.
    let mut pushed = vec![0.0f32; n];
    let mut shown: Vec<Edges> = vec![];
    for h in &hung {
        let p = h.paragraph;
        let dy = h.rel.top;
        let height = h.rel.bottom - h.rel.top;
        let mut top = paragraphs[p].bottom + pushed[p] + dy;
        // Where it was made or let go. Only words that start above this push it down: once it has slipped under its own
        // paragraph, the next line, closer than `PAD`, would else count as above it, and so on to the end of the note.
        let wanted = top;
        let at_top = |top: f32| h.rel.moved(input.column_left, top - dy);
        let on = |q: usize, pushed: f32, top: f32| {
            touches(
                &paragraphs[q],
                pushed,
                &h.strokes,
                input.column_left,
                top - dy,
            )
        };
        // Beside its own paragraph, whose words have grown into it: it slips under them.
        if dy < 0.0 && !h.over && on(p, pushed[p], top) {
            top = paragraphs[p].bottom + pushed[p] + PAD;
        }
        let in_column = h.rel.right > 0.0 && h.rel.left < width;
        if in_column {
            let worded = |q: &usize| !paragraphs[*q].words.is_empty();
            let next = (p + 1..n).find(worded);
            for q in (p + 1..n).filter(worded) {
                let at = paragraphs[q].top + pushed[q];
                // What it reached into when it was made may stay, unless words would touch it where they then stand.
                let spare = (top + height + PAD - h.into - at).max(0.0);
                let known =
                    Some(q) == next && h.into > 0.0 && (h.over || !on(q, pushed[q] + spare, top));
                // Words that start above it push it down.
                if at < wanted - 0.5 && !known {
                    top = top.max(paragraphs[q].bottom + pushed[q] + PAD);
                    continue;
                }
                // Level with it or below: they go under it.
                let need = top + height + PAD - if known { h.into } else { 0.0 } - at;
                if need > 0.5 {
                    open(&mut placed.rooms, &mut pushed, q, need);
                }
                // Drawn beside several paragraphs: the first of the others whose words reach it goes under it too.
                if known
                    && !h.over
                    && let Some(r) = (q + 1..n).filter(worded).find(|&r| {
                        paragraphs[r].top + pushed[r] < top + height && on(r, pushed[r], top)
                    })
                {
                    let need = top + height + PAD - h.under - paragraphs[r].top - pushed[r];
                    open(&mut placed.rooms, &mut pushed, r, need);
                }
                break;
            }
        }
        let foot = top - dy;
        for &(id, x, y) in &h.parts {
            placed.shifts.push(InkShift {
                id: id.clone(),
                dx: input.column_left - x,
                dy: foot - y,
            });
        }
        if in_column {
            shown.push(at_top(top));
        }
    }
    for t in input.ties.iter().filter(|t| t.tie.room.is_none()) {
        placed.shifts.push(InkShift {
            id: t.tie.stroke.clone(),
            dx: t.point_x - t.tie.x,
            dy: t.point_y + pushed[paragraph_of(paragraphs, t.tie.at)] - t.tie.y,
        });
    }
    for (q, p) in paragraphs.iter().enumerate() {
        let (top, bottom) = (p.top + pushed[q], p.bottom + pushed[q]);
        if p.words.is_empty() && shown.iter().any(|b| b.top < bottom && top < b.bottom) {
            placed.covered.push(q as u32);
        }
    }
    placed
}
/// Opens `need` above paragraph `q`, which is never the first.
fn open(rooms: &mut [f32], pushed: &mut [f32], q: usize, need: f32) {
    rooms[q - 1] += need;
    for above in &mut pushed[q..] {
        *above += need;
    }
}

/// A stroke that already has a home, as it is shown.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct InkHeld {
    pub tie: InkTie,
    pub bounds: SketchRect,
    pub dx: f32,
    pub dy: f32,
}
/// A stroke to give a home: a new one (no shift), or one moved or cut from another, with the shift it is shown at.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct InkDrawn {
    pub stroke: MarkId,
    pub bounds: SketchRect,
    pub dx: f32,
    pub dy: f32,
}
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct InkHomeInput {
    pub column_left: f32,
    pub column_right: f32,
    pub block_id: MarkId,
    /// The page as shown, every room included. Give one box a word on the lines a stroke is on; one a line is enough
    /// elsewhere.
    pub paragraphs: Vec<InkParagraph>,
    pub held: Vec<InkHeld>,
    /// In the order they were made.
    pub strokes: Vec<InkDrawn>,
    /// The note's companion items now: past the limit a stroke is saved without a home.
    pub items: u32,
}

struct Member {
    stroke: MarkId,
    shown: Edges,
    /// The shift it is shown at.
    dx: f32,
    dy: f32,
    /// The paragraph foot its shift amounts to: its record's `y`, moved by the shift.
    foot: f32,
    /// What its record will say, when it needs a new one.
    write: Option<(f32, f32)>,
}
struct Drawing {
    anchor: MarkId,
    paragraph: usize,
    room: InkRoom,
    members: Vec<Member>,
}

/// What the strokes belong to, asked when the pen lifts: a mark on words, part of a drawing near by, or a drawing
/// that hangs from the paragraph above it. The answer is new anchors and records, to be saved in the same command as
/// the strokes (`MarkMutation::SetCompanionItem`, anchors first), with the document block's head among its
/// dependencies. The same call gives an old note's ink its homes, just before its first text edit, as its own command.
#[uniffi::export]
pub fn ink_home(input: InkHomeInput) -> Vec<CompanionMutation> {
    let paragraphs = &input.paragraphs;
    if paragraphs.is_empty() {
        return vec![];
    }
    let lines = lines_of(paragraphs);
    let redone: HashSet<&MarkId> = input.strokes.iter().map(|s| &s.stroke).collect();
    let mut drawings: Vec<Drawing> = vec![];
    let mut at: HashMap<&MarkId, usize> = HashMap::new();
    for held in &input.held {
        let Some(room) = &held.tie.room else { continue };
        if held.tie.block_id != input.block_id || redone.contains(&held.tie.stroke) {
            continue;
        }
        let i = *at.entry(&held.tie.anchor_id).or_insert_with(|| {
            drawings.push(Drawing {
                anchor: held.tie.anchor_id.clone(),
                paragraph: paragraph_of(paragraphs, held.tie.at),
                room: room.clone(),
                members: vec![],
            });
            drawings.len() - 1
        });
        drawings[i].members.push(Member {
            stroke: held.tie.stroke.clone(),
            shown: Edges::of(&held.bounds).moved(held.dx, held.dy),
            dx: held.dx,
            dy: held.dy,
            foot: held.tie.y + held.dy,
            write: None,
        });
    }
    let mut anchors: Vec<(MarkId, u32, u32)> = vec![];
    let mut marks: Vec<(MarkId, f32, f32, MarkId)> = vec![];
    for s in &input.strokes {
        let b = Edges::of(&s.bounds).moved(s.dx, s.dy);
        let close: Vec<usize> = (0..drawings.len())
            .filter(|&i| {
                (drawings[i].members.iter().map(|m| m.shown))
                    .reduce(Edges::union)
                    .is_some_and(|d| d.grown(NEAR).meets(b))
            })
            .collect();
        // Level with words but not on any, and close to a drawing: part of the drawing.
        let mark = mark_on(&lines, b)
            .filter(|_| close.is_empty() || lines.iter().any(|l| l.rect.meets(b)));
        if let Some((start, end, x, y)) = mark {
            let anchor = anchor_for(&mut anchors, start, end);
            marks.push((s.stroke.clone(), x - s.dx, y - s.dy, anchor));
            continue;
        }
        let whole = close
            .iter()
            .flat_map(|&i| drawings[i].members.iter().map(|m| m.shown))
            .fold(b, Edges::union);
        // The last paragraph with words that starts above it.
        let p = paragraphs
            .iter()
            .rposition(|p| !p.words.is_empty() && p.top <= whole.top + 1.0)
            .unwrap_or(0);
        let after = || paragraphs[p + 1..].iter().filter(|q| !q.words.is_empty());
        let in_column = whole.right > input.column_left && whole.left < input.column_right;
        let reach = |q: Option<&InkParagraph>| {
            q.filter(|_| in_column)
                .map_or(0.0, |q| (whole.bottom + PAD - q.top).max(0.0))
        };
        let room = InkRoom {
            into: reach(after().next()),
            under: reach(after().find(|q| q.top >= whole.bottom - 0.5)),
            over: lines.iter().any(|l| {
                l.rect.meets(b)
                    || (close.iter().flat_map(|&i| &drawings[i].members))
                        .any(|m| l.rect.meets(m.shown))
            }),
        };
        let foot = paragraphs[p].bottom;
        let anchor = close
            .iter()
            .find(|&&i| drawings[i].paragraph == p)
            .map(|&i| drawings[i].anchor.clone())
            .unwrap_or_else(|| {
                let id: MarkId = new_id().into();
                anchors.push((id.clone(), paragraphs[p].start, paragraphs[p].end));
                id
            });
        let mut members = vec![];
        // Last first, so that the earlier places still hold.
        for &i in close.iter().rev() {
            let mut drawing = drawings.remove(i);
            // A drawing is written again, each stroke where it is shown, only when it gets another anchor, or when
            // the layout had pushed it from where its records say: the new stroke would move it.
            for m in &mut drawing.members {
                if drawing.anchor != anchor || (m.foot - foot).abs() > 0.5 {
                    m.write = Some((input.column_left - m.dx, foot - m.dy));
                    m.foot = foot;
                }
            }
            members.extend(drawing.members);
        }
        members.push(Member {
            stroke: s.stroke.clone(),
            shown: b,
            dx: s.dx,
            dy: s.dy,
            foot,
            write: Some((input.column_left - s.dx, foot - s.dy)),
        });
        drawings.push(Drawing {
            anchor,
            paragraph: p,
            room,
            members,
        });
    }
    // One record for each anchor and reference point.
    let mut records: Vec<Record> = vec![];
    let mut seen: HashMap<(MarkId, i64, i64), usize> = HashMap::new();
    let mut write = |anchor: &MarkId, x: f32, y: f32, room: Option<&InkRoom>, stroke: MarkId| {
        let key = (anchor.clone(), (x * 100.0) as i64, (y * 100.0) as i64);
        match seen.get(&key) {
            Some(&i) if records[i].strokes.len() < MAX_INK_STROKES => {
                records[i].strokes.push(stroke)
            }
            _ => {
                seen.insert(key, records.len());
                records.push(Record {
                    anchor_id: anchor.clone(),
                    x,
                    y,
                    room: room.cloned(),
                    strokes: vec![stroke],
                });
            }
        }
    };
    for d in &drawings {
        for m in &d.members {
            if let Some((x, y)) = m.write {
                write(&d.anchor, x, y, Some(&d.room), m.stroke.clone());
            }
        }
    }
    for (stroke, x, y, anchor) in marks {
        write(&anchor, x, y, None, stroke);
    }
    let used: HashSet<&MarkId> = records.iter().map(|r| &r.anchor_id).collect();
    let add = |id, body| CompanionMutation {
        id,
        base: Base::Absent,
        tombstone: false,
        body,
    };
    let mut out: Vec<CompanionMutation> = anchors
        .into_iter()
        .filter(|(id, ..)| used.contains(id))
        .map(|(id, start, end)| {
            add(
                id,
                CompanionBody::Anchor {
                    target: AnchorTarget::Text {
                        block_id: input.block_id.clone(),
                        start,
                        end,
                        detached: start == end,
                    },
                    began: None,
                },
            )
        })
        .collect();
    out.extend(records.into_iter().map(|r| {
        add(
            new_id().into(),
            CompanionBody::Ink {
                anchor_id: r.anchor_id,
                strokes: r.strokes,
                x: r.x,
                y: r.y,
                room: r.room,
            },
        )
    }));
    if input.items as usize + out.len() > MAX_ITEMS {
        return vec![];
    }
    out
}

/// An `Ink` record about to be written.
struct Record {
    anchor_id: MarkId,
    x: f32,
    y: f32,
    room: Option<InkRoom>,
    strokes: Vec<MarkId>,
}

/// One new anchor for each passage marked in this call.
fn anchor_for(anchors: &mut Vec<(MarkId, u32, u32)>, start: u32, end: u32) -> MarkId {
    if let Some((id, ..)) = anchors.iter().find(|a| (a.1, a.2) == (start, end)) {
        return id.clone();
    }
    let id: MarkId = new_id().into();
    anchors.push((id.clone(), start, end));
    id
}

struct Line<'a> {
    rect: Edges,
    words: &'a [InkWord],
}
/// The visual lines: the boxes of a paragraph that share a top.
fn lines_of(paragraphs: &[InkParagraph]) -> Vec<Line<'_>> {
    paragraphs
        .iter()
        .flat_map(|p| p.words.chunk_by(|a, b| (a.rect.y - b.rect.y).abs() < 0.5))
        .filter_map(|words| {
            let rect = words
                .iter()
                .map(|w| Edges::of(&w.rect))
                .reduce(Edges::union)?;
            Some(Line { rect, words })
        })
        .collect()
}
/// The words a stroke marks, and the top left of the first: it touches words, and those lines cover at least half its
/// height. They are the words of the line it covers most.
fn mark_on(lines: &[Line], b: Edges) -> Option<(u32, u32, f32, f32)> {
    let touched: Vec<(&Line, f32)> = lines
        .iter()
        .filter(|l| {
            Edges {
                top: l.rect.top - 13.0,
                bottom: l.rect.bottom + 13.0,
                ..l.rect
            }
            .meets(b)
        })
        // An underline lies under its line.
        .map(|l| {
            (
                l,
                (l.rect.bottom + 26.0).min(b.bottom) - l.rect.top.max(b.top),
            )
        })
        .collect();
    let covered: f32 = touched.iter().map(|t| t.1).sum();
    let line = touched.iter().max_by(|a, b| a.1.total_cmp(&b.1))?.0;
    if covered < (b.bottom - b.top) * 0.5 {
        return None;
    }
    let under = || {
        line.words
            .iter()
            .filter(|w| w.rect.x + w.rect.width > b.left + 4.0 && w.rect.x < b.right - 4.0)
    };
    let from = under().min_by_key(|w| w.start)?;
    let end = under().map(|w| w.end).max()?;
    Some((from.start, end, from.rect.x, from.rect.y))
}
