//! The companion's drawings, as lines of the drawing language (`lines.rs`): each is read as it arrives, placed (`tidy.rs`),
//! lettered (`glyphs.rs`) and penned (`pen.rs`). A sketch keeps the lines ([`CompanionBody::Sketch`]) and is penned anew,
//! identically, by [`synthesize_sketch`].
mod clusters;
mod edit;
mod free;
pub(crate) mod geometry;
mod glyphs;
mod hershey;
mod lines;
mod pen;
mod prompt;
#[cfg(test)]
mod tests;
mod tidy;
mod wait;
mod waiting;

pub use clusters::{ClusterStroke, StrokeCluster, stroke_clusters};
pub use edit::{SketchChange, edit_sketch};
pub use free::{FreeSketch, check_drawing_lines, free_sketch};
pub use pen::{SketchBeat, ink_pause_ms, sketch_pens, sketch_starts};
pub use prompt::{
    SketchQuery, SketchQueryInput, build_sketch_prompt_text, build_sketch_query, drawing_guide,
    earlier_sketch, ink_prompt, sketch_lines, sketch_stands_free,
};
pub use wait::{WaitInput, WaitWords, wait_words};
pub use waiting::{
    WaitFrame, WaitPenInput, WaitPencil, WaitPoint, WaitStroke, wait_hop_ms, wait_pen,
};

use crate::{
    Brush, BrushFamily, BrushSize, CANVAS_PHONE_COLUMN, CompanionBody, CoreResult, InkColour,
    MarkId, Oklch, PenFeel, PenLook, encode_samples, error::invalid, new_id,
};
use geometry::{P, Rect, distance};
use lines::{Element, Line};
use std::{
    collections::BTreeSet,
    fmt::Write as _,
    sync::{Arc, Mutex},
};

/// The accent (`paper.json`, #d39999) as an ink, for marks on the person's handwriting.
const ACCENT: Oklch = Oklch {
    l: 0.7385,
    c: 0.0699,
    h: 18.87,
};
/// The one quiet grey, for a line marked SOFT.
const SOFT: Oklch = Oklch {
    l: 0.56,
    c: 0.008,
    h: 85.0,
};
/// The first line of a kept drawing made with the fine pen. One without it was made before, and is penned as it was.
const FINE_PEN: &str = "PEN FINE\n";
/// The line under it in a pinned drawing that stands free: the page's own ink, not marks on handwriting.
const INK_PEN: &str = "PEN INK\n";
/// How wide the page of a drawing is, where the column allows it.
const PAGE: f64 = 1000.0;
/// The margins the apps give a note's text inside the phone's column.
const TEXT_MARGINS: f64 = 200.0;
/// Room between the anchored text and the top of the page.
const BELOW_ANCHOR: f32 = 40.0;
/// The room for a drawing grows by this much at a time, so the text under it moves now and then, not all the time.
const ROOM_STEP: f64 = 120.0;
/// Before the fine pen, only writing smaller than this was drawn with the finest pen.
const FINE: f64 = 22.0;
/// The most a model may send, and the most pen travel one drawing may take: some twenty times a full one of each.
const MAX_BYTES: usize = 32 * 1024;
const MAX_TRAVEL: f64 = 200_000.0;

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct SketchRect {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

/// Where a sketch goes, in the sheet's canvas units.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct SketchRequest {
    /// The same lines and seed draw the same strokes.
    pub seed: u32,
    /// The companion anchor item the sketch hangs from.
    pub anchor_id: MarkId,
    /// The note's text column.
    pub column_x: f32,
    pub column_width: f32,
    /// The bottom of the anchored text: the drawing starts under it.
    pub anchor_y: f32,
    /// What writing keeps off, such as the user's strokes.
    pub obstacles: Vec<SketchRect>,
    /// The handwriting it marks: the clusters tagged in the request's picture, as `stroke_clusters` gave them. With none it is
    /// a drawing under the text.
    #[uniffi(default = [])]
    pub clusters: Vec<StrokeCluster>,
}

/// One stroke synthesized by the pen.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct SketchStroke {
    pub mark_id: MarkId,
    /// SYNS bytes; times start at 0.
    pub samples: Vec<u8>,
    pub brush: Brush,
    /// The stage it belongs to, from 1: `SketchEvent::Say`.
    pub step: u32,
    /// The element it draws, from 0.
    pub part: u32,
    /// The pause before it when playing, after the stroke before it in its lane.
    pub delay_ms: u32,
    /// Strokes of one lane are drawn in order by one hand; lanes draw at the same time. See `sketch_starts`.
    pub lane: u32,
    /// Its place in what the record draws with no edits. With `piece` it names the stroke for as long as the record
    /// is unchanged; `mark_id` is new at every synthesis.
    pub index: u32,
    /// Its number among the pieces the eraser left of stroke `index`; none for a whole stroke.
    pub piece: Option<u32>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum SketchEvent {
    /// A stage of the drawing begins: what the companion says while its strokes are drawn (its words, not ink).
    Say { step: u32, caption: String },
    /// One element: its line, for `SketchQueryInput::earlier`, and its strokes. It stays where it is drawn.
    Drawn {
        line: String,
        strokes: Vec<SketchStroke>,
    },
    /// The room the drawing takes, each time it needs more; only its bottom moves.
    Room { bounds: SketchRect },
    /// The drawing is whole: `record` is the `CompanionBody::Sketch` to store in one `SetCompanionItem` mutation.
    Done { record: CompanionBody },
    /// The whole drawing is refused: drop every stroke given so far and answer in words.
    Refused { reason: String },
}

/// Deterministic strokes and bounds synthesized from a stored `CompanionBody::Sketch`.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct SynthesizedSketch {
    pub bounds: SketchRect,
    pub strokes: Vec<SketchStroke>,
    /// What each stage says, in order.
    pub captions: Vec<String>,
}

pub(crate) fn rect(r: &SketchRect) -> Rect {
    Rect {
        x0: r.x.into(),
        y0: r.y.into(),
        x1: f64::from(r.x) + f64::from(r.width),
        y1: f64::from(r.y) + f64::from(r.height),
    }
}

fn sketch_rect(r: Rect) -> SketchRect {
    SketchRect {
        x: r.x0 as f32,
        y: r.y0 as f32,
        width: r.width() as f32,
        height: r.height() as f32,
    }
}

/// The page a drawing is made on, in canvas units: under the text, centred in its column, or, for marks, from the handwriting's
/// top left corner.
struct Page {
    /// Where its corner is: from the column's left edge and the text's bottom, or on the canvas.
    offset: (f32, f32),
    width: f64,
    /// How far down it reaches before anything is drawn.
    height: f64,
    /// How far left and right writing may go.
    sides: (f64, f64),
}

impl Page {
    fn of(request: &SketchRequest) -> Self {
        let column = f64::from(request.column_width);
        let marked = request.clusters.iter().map(|c| rect(&c.bounds));
        if let Some(all) = marked.reduce(Rect::union) {
            let left = f64::from(request.column_x);
            return Self {
                offset: (all.x0 as f32, all.y0 as f32),
                width: all.width(),
                height: all.height(),
                sides: (
                    (left - all.x0).min(0.0),
                    (left + column - all.x0).max(all.width()),
                ),
            };
        }
        // Never wider than the phone's column, so both apps show all of it.
        let column = column.clamp(300.0, f64::from(CANVAS_PHONE_COLUMN) - TEXT_MARGINS);
        let width = column.min(PAGE);
        let margin = (column - width) / 2.0;
        Self {
            offset: (margin as f32, BELOW_ANCHOR),
            width,
            height: 0.0,
            sides: (-margin, width + margin),
        }
    }
}

/// A kept drawing's lines: whether they ask for the fine pen and for the page's own ink, and the lines after those that
/// say so.
fn pens(mut lines: &str) -> (bool, bool, &str) {
    let (mut fine, mut ink) = (false, false);
    loop {
        if let Some(rest) = lines.strip_prefix(FINE_PEN) {
            (fine, lines) = (true, rest);
        } else if let Some(rest) = lines.strip_prefix(INK_PEN) {
            (ink, lines) = (true, rest);
        } else {
            return (fine, ink, lines);
        }
    }
}

/// A drawing's lines, read: its elements, and before which of them each caption is said.
#[derive(Default)]
struct Drawing {
    elements: Vec<Element>,
    says: Vec<(usize, String)>,
    /// The elements drawn in the quiet grey.
    soft: BTreeSet<usize>,
}

impl Drawing {
    fn read(text: &str) -> Self {
        let (mut drawing, mut pen) = (Self::default(), None);
        for line in text.lines() {
            let (soft, line) = lines::soft(line);
            match lines::read(line, [0.0, 0.0], &mut pen) {
                Some(Line::Draw(elements)) => {
                    elements.into_iter().for_each(|e| drawing.push(e, soft));
                }
                Some(Line::Say(caption)) => drawing.says.push((drawing.elements.len(), caption)),
                Some(Line::At(_)) | None => {}
            }
        }
        drawing
    }

    fn push(&mut self, element: Element, soft: bool) {
        if soft {
            self.soft.insert(self.elements.len());
        }
        self.elements.push(element);
    }

    /// Element `index` as its line.
    fn line(&self, index: usize) -> String {
        let soft = if self.soft.contains(&index) {
            "SOFT "
        } else {
            ""
        };
        format!("{soft}{}", self.elements[index])
    }

    fn text(&self) -> String {
        let mut out = String::new();
        let mut says = self.says.iter().peekable();
        for i in 0..self.elements.len() {
            while let Some((_, caption)) = says.next_if(|(at, _)| *at <= i) {
                let _ = writeln!(out, "SAY {caption}");
            }
            let _ = writeln!(out, "{}", self.line(i));
        }
        for (_, caption) in says {
            let _ = writeln!(out, "SAY {caption}");
        }
        out
    }

    /// The stage element `index` belongs to, from 1.
    fn step(&self, index: usize) -> u32 {
        let said = self.says.iter().filter(|(at, _)| *at <= index).count();
        said.max(1) as u32
    }
}

/// The room an element takes on its page.
fn extent(element: &Element) -> Rect {
    match element {
        Element::Writing { at, size, text } => tidy::writing_box(*at, *size, text),
        _ => Rect::around(&element.outline(0)),
    }
}

/// The hands part way through a drawing.
struct Hands {
    seed: u32,
    /// The page's corner on the canvas.
    origin: P,
    /// Marks on handwriting: one hand, a fine pen, the accent.
    marks: bool,
    /// The fine pen for everything, straight lines even. Off only for a drawing kept before it.
    fine_pen: bool,
    /// Something has been written.
    words: bool,
    strokes: u32,
    elements: u32,
    step: u32,
    travel: f64,
    /// Where each lane's pen last was.
    pens: [Option<[f32; 2]>; pen::PENS as usize],
}

impl Hands {
    fn new(seed: u32, origin: P, marks: bool, fine_pen: bool) -> Self {
        Self {
            seed,
            origin,
            marks,
            fine_pen,
            words: false,
            strokes: 0,
            elements: 0,
            step: 0,
            travel: 0.0,
            pens: [None; pen::PENS as usize],
        }
    }

    /// The seed of the stroke after those drawn.
    fn next_seed(&self) -> u32 {
        self.seed
            .wrapping_add(self.strokes.wrapping_add(1).wrapping_mul(131))
    }

    /// The strokes of the next element. Several hands draw a picture at once; from the first word on there is something
    /// to follow, and one hand does it all in order.
    fn draw(
        &mut self,
        element: &Element,
        step: u32,
        soft: bool,
    ) -> Result<Vec<SketchStroke>, String> {
        let (fine, lettering, smooth, paths) = match element {
            Element::Writing { at, size, text } => {
                let (width, lines) = glyphs::write(text, *size);
                let left = at[0] - width / 2.0;
                let placed = lines
                    .into_iter()
                    .map(|l| l.into_iter().map(|p| [left + p[0], at[1] + p[1]]).collect())
                    .collect::<Vec<Vec<P>>>();
                (*size < FINE, true, 1, placed)
            }
            Element::Dot { .. } => (false, true, 0, vec![element.outline(0)]),
            _ => {
                let smooth = usize::from(!element.straight());
                (
                    false,
                    false,
                    smooth,
                    vec![element.outline(self.next_seed())],
                )
            }
        };
        self.words |= matches!(element, Element::Writing { .. });
        let lane = if self.marks || self.words {
            0
        } else {
            self.elements % pen::PENS
        };
        let size = if fine || self.marks || self.fine_pen {
            BrushSize::Small
        } else {
            BrushSize::Medium
        };
        let mut brush = Brush::plain(BrushFamily::Pen, size, InkColour::Ink);
        brush.custom_ink = if soft {
            Some(SOFT)
        } else {
            self.marks.then_some(ACCENT)
        };
        brush.look = (self.fine_pen && element.straight()).then_some(PenLook::Fineliner);
        // The pen has already shaped each path, so the mesh adds no smoothing (its 20 ms default spans a whole letter) and
        // letters get no mesh taper (it is as long as they are).
        brush.feel = Some(PenFeel {
            pressure: 50,
            smoothing: 0,
            taper: !lettering,
        });
        let part = self.elements;
        self.elements += 1;
        let mut out = Vec::with_capacity(paths.len());
        for (index, path) in paths.into_iter().enumerate() {
            self.travel += path.windows(2).map(|w| distance(w[0], w[1])).sum::<f64>();
            if self.travel > MAX_TRAVEL {
                return Err("The drawing is too much to draw".into());
            }
            let placed: Vec<P> = path
                .iter()
                .map(|p| [self.origin[0] + p[0], self.origin[1] + p[1]])
                .collect();
            let samples = pen::stroke(&placed, smooth, lettering, self.next_seed());
            let from = [samples.x[0], samples.y[0]];
            let new_step = step > self.step && self.strokes > 0;
            self.step = self.step.max(step);
            // Every stroke but the very first lifts the pen; a hand that has drawn nothing yet has no hop.
            let was = self.pens[lane as usize].or_else(|| (self.strokes > 0).then_some(from));
            let same_label = lettering && index > 0;
            let delay_ms = was.map_or(0, |p| {
                ink_pause_ms(p[0], p[1], from[0], from[1], same_label, new_step)
            });
            let last = samples.x.len() - 1;
            self.pens[lane as usize] = Some([samples.x[last], samples.y[last]]);
            out.push(SketchStroke {
                mark_id: MarkId::from(new_id()),
                samples: encode_samples(samples).map_err(|_| "A stroke could not be stored")?,
                brush: brush.clone(),
                step,
                part,
                delay_ms,
                lane,
                index: self.strokes,
                piece: None,
            });
            self.strokes += 1;
        }
        Ok(out)
    }
}

/// A drawing being read, line by line.
struct Draft {
    request: SketchRequest,
    page: Page,
    origin: P,
    /// The person's ink, on the page.
    ink: Vec<Rect>,
    /// What has arrived of the next line, and how much has arrived in all.
    line: Vec<u8>,
    arrived: usize,
    done: bool,
    drawing: Drawing,
    /// Each element of the drawing where and as large as it was asked for, before writing was moved off what was in its way.
    asked: Vec<Element>,
    /// What the lines are measured from; none after an `AT` that names no mark.
    from: Option<P>,
    pen: Option<P>,
    hands: Hands,
    room: Option<f64>,
}

impl Draft {
    fn new(request: SketchRequest) -> Self {
        let (page, marks) = (Page::of(&request), !request.clusters.is_empty());
        let (x, y) = if marks {
            (0.0, 0.0)
        } else {
            (request.column_x, request.anchor_y)
        };
        let corner = edit::origin(x, y, page.offset.0, page.offset.1);
        let origin = [corner.0, corner.1];
        let marked = request.clusters.iter().map(|c| &c.bounds);
        let ink = marked
            .chain(&request.obstacles)
            .map(|r| rect(r).moved([-origin[0], -origin[1]]))
            .collect();
        Self {
            hands: Hands::new(request.seed, origin, marks, true),
            request,
            page,
            origin,
            ink,
            line: vec![],
            arrived: 0,
            done: false,
            drawing: Drawing::default(),
            asked: vec![],
            from: Some([0.0, 0.0]),
            pen: None,
            room: None,
        }
    }

    fn feed(&mut self, bytes: &[u8]) -> Result<Vec<SketchEvent>, String> {
        self.arrived = self.arrived.saturating_add(bytes.len());
        if self.arrived > MAX_BYTES {
            return Err("The drawing is longer than one may be".into());
        }
        let mut events = vec![];
        for part in bytes.split_inclusive(|b| *b == b'\n') {
            self.line.extend_from_slice(part);
            if part.ends_with(b"\n") {
                self.read_line(&mut events)?;
            }
        }
        Ok(events)
    }

    /// Draws the line that has arrived.
    fn read_line(&mut self, events: &mut Vec<SketchEvent>) -> Result<(), String> {
        let bytes = std::mem::take(&mut self.line);
        let line = String::from_utf8_lossy(&bytes);
        let (soft, line) = lines::soft(&line);
        let elements = match lines::read(line, self.from.unwrap_or_default(), &mut self.pen) {
            Some(Line::Say(caption)) => {
                let at = self.drawing.elements.len();
                self.drawing.says.push((at, caption.clone()));
                let step = self.drawing.says.len() as u32;
                events.push(SketchEvent::Say { step, caption });
                return Ok(());
            }
            Some(Line::At(number)) => {
                let mark = self.request.clusters.iter().find(|c| c.number == number);
                let corner = mark.map(|c| rect(&c.bounds));
                self.from = corner.map(|r| [r.x0 - self.origin[0], r.y0 - self.origin[1]]);
                self.pen = None;
                return Ok(());
            }
            // Where a mark that does not exist is, nobody can say.
            Some(Line::Draw(_)) if self.from.is_none() => return Ok(()),
            Some(Line::Draw(elements)) => elements,
            None => return Ok(()),
        };
        for mut element in elements {
            self.asked.push(element.clone());
            self.place(&mut element, [&self.drawing.elements, &[]]);
            let bottom = extent(&element).y1.max(self.page.height);
            if self.room.is_none_or(|room| bottom > room) {
                let room = (bottom / ROOM_STEP).ceil() * ROOM_STEP;
                self.room = Some(room);
                let page = Rect {
                    x0: 0.0,
                    y0: 0.0,
                    x1: self.page.width,
                    y1: room,
                };
                let bounds = sketch_rect(page.moved(self.origin));
                events.push(SketchEvent::Room { bounds });
            }
            let at = self.drawing.elements.len();
            let strokes = self.hands.draw(&element, self.drawing.step(at), soft)?;
            self.drawing.push(element, soft);
            events.push(SketchEvent::Drawn {
                line: self.drawing.line(at),
                strokes,
            });
        }
        Ok(())
    }

    /// Moves writing off what is in its way.
    fn place(&self, element: &mut Element, drawn: [&[Element]; 2]) {
        if let Element::Writing { at, size, text } = element {
            let around = tidy::Around {
                drawn,
                ink: &self.ink,
                sides: self.page.sides,
                // A drawing of its own starts below the person's text; marks on handwriting may reach above the topmost.
                top: (!self.hands.marks).then_some(0.0),
            };
            (*at, *size) = tidy::clear(*at, *size, text, &around);
        }
    }

    fn finish(&mut self) -> Result<Vec<SketchEvent>, String> {
        let mut events = vec![];
        self.read_line(&mut events)?;
        if self.drawing.elements.is_empty() {
            return Err("Nothing to draw: answer in words".into());
        }
        // A later line may cross earlier writing: what is kept has that put right. Each is placed again from what was asked,
        // so writing is never shrunk twice.
        for i in 0..self.drawing.elements.len() {
            let mut element = self.asked[i].clone();
            let (before, after) = self.drawing.elements.split_at(i);
            self.place(&mut element, [before, &after[1..]]);
            self.drawing.elements[i] = element;
        }
        events.push(SketchEvent::Done {
            record: CompanionBody::Sketch {
                anchor_id: self.request.anchor_id.clone(),
                lines: format!("{FINE_PEN}{}", self.drawing.text()),
                seed: self.request.seed,
                offset_x: self.page.offset.0,
                offset_y: self.page.offset.1,
                pinned: self.hands.marks,
                edits: vec![],
            },
        });
        Ok(events)
    }
}

/// Reads one drawing as it arrives and draws each line of it at once.
#[derive(uniffi::Object)]
pub struct InkSketcher(Mutex<Draft>);

impl InkSketcher {
    /// `read` of a drawing that is not over yet; a refusal ends it.
    fn events(
        &self,
        read: impl FnOnce(&mut Draft) -> Result<Vec<SketchEvent>, String>,
    ) -> Vec<SketchEvent> {
        let mut draft = crate::lock(&self.0);
        if draft.done {
            return vec![];
        }
        read(&mut draft).unwrap_or_else(|reason| {
            draft.done = true;
            vec![SketchEvent::Refused { reason }]
        })
    }
}

#[uniffi::export]
impl InkSketcher {
    #[uniffi::constructor]
    pub fn new(request: SketchRequest) -> CoreResult<Arc<Self>> {
        let clusters = request.clusters.iter().map(|c| &c.bounds);
        let finite = [request.column_x, request.column_width, request.anchor_y]
            .into_iter()
            .chain(
                (request.obstacles.iter().chain(clusters))
                    .flat_map(|r| [r.x, r.y, r.width, r.height]),
            )
            .all(f32::is_finite);
        if !finite || request.column_width <= 0.0 {
            return Err(invalid(
                "Sketch column, obstacles and clusters must be finite",
            ));
        }
        Ok(Arc::new(Self(Mutex::new(Draft::new(request)))))
    }

    /// The next bytes, however they are cut: what every line they end draws.
    pub fn feed(&self, bytes: Vec<u8>) -> Vec<SketchEvent> {
        self.events(|draft| draft.feed(&bytes))
    }

    /// The bytes have ended: the last line, and the record (or `Refused`, when nothing was drawn).
    pub fn finish(&self) -> Vec<SketchEvent> {
        self.events(|draft| {
            let events = draft.finish()?;
            draft.done = true;
            Ok(events)
        })
    }
}

/// Pens a stored `CompanionBody::Sketch`, deterministically, at `(column_x + offset_x, anchor_y + offset_y)`, or at its canvas
/// offset when it is pinned. Pass `(0.0, 0.0)` to cache anchor-relative meshes, or the live position for replay or copying into
/// ink. The owner's edits are applied, `bounds` holds every edited stroke, and erasing never shrinks it.
#[uniffi::export]
pub fn synthesize_sketch(
    body: CompanionBody,
    column_x: f32,
    anchor_y: f32,
) -> CoreResult<SynthesizedSketch> {
    if !column_x.is_finite() || !anchor_y.is_finite() {
        return Err(invalid("Sketch anchor coordinates must be finite"));
    }
    let CompanionBody::Sketch {
        lines,
        seed,
        offset_x,
        offset_y,
        pinned,
        edits,
        ..
    } = body
    else {
        return Err(invalid("Expected a CompanionBody::Sketch"));
    };
    let (column_x, anchor_y) = if pinned {
        (0.0, 0.0)
    } else {
        (column_x, anchor_y)
    };
    let origin = edit::origin(column_x, anchor_y, offset_x, offset_y);
    let corner = [origin.0, origin.1];
    let (fine, ink, text) = pens(&lines);
    let drawing = Drawing::read(text);
    let extents = drawing.elements.iter().map(extent);
    let whole = extents
        .reduce(Rect::union)
        .ok_or_else(|| invalid("The sketch draws nothing"))?;
    let mut bounds = sketch_rect(whole.moved(corner));
    let mut hands = Hands::new(seed, corner, pinned && !ink, fine);
    let mut strokes = vec![];
    for (i, element) in drawing.elements.iter().enumerate() {
        strokes.extend(
            hands
                .draw(element, drawing.step(i), drawing.soft.contains(&i))
                .map_err(|e| invalid(&e))?,
        );
    }
    let strokes = edit::apply(strokes, &edits, origin, &mut bounds);
    Ok(SynthesizedSketch {
        bounds,
        strokes,
        captions: drawing
            .says
            .into_iter()
            .map(|(_, caption)| caption)
            .collect(),
    })
}
