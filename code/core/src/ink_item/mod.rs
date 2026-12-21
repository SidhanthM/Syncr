//! The companion's ink item: whole-JSON parsing/sanitization, deterministic layout, Hershey lettering,
//! and Fountain pen synthesis. Sketches are stored parametrically (`CompanionBody::Sketch`) and
//! synthesized deterministically on load or playback via [`synthesize_sketch`].
mod clusters;
mod edit;
mod flow;
mod frames;
mod freehand;
pub(crate) mod geometry;
mod glyphs;
mod header;
mod hershey;
mod json_scan;
mod layout;
mod pen;
mod place;
mod prompt;
mod reader;
#[cfg(test)]
mod tests;
mod wait;

pub use clusters::{ClusterStroke, StrokeCluster, stroke_clusters};
pub use edit::{SketchChange, edit_sketch};
pub use pen::{SketchBeat, SketchPace, ink_pause_ms, sketch_pace, sketch_pens, sketch_starts};
pub use prompt::{
    FrozenInk, SketchQuery, SketchQueryInput, build_sketch_prompt_text, build_sketch_query,
    ink_marks_prompt, ink_marks_schema, ink_prompt, ink_schema,
};
pub use wait::{SketchWaitInput, SketchWaitView, sketch_wait_view};

use crate::{
    Brush, BrushFamily, BrushSize, CompanionBody, CoreResult, InkColour, MarkId, Oklch, PenFeel,
    PenLook, encode_samples, error::invalid, new_id,
};
use geometry::{P, Rect};
use layout::{Element, Layout, Role};
use reader::{MAX_ITEM_BYTES, MAX_STROKES, ParsedItem, Shape, Skeleton};
use std::sync::{Arc, Mutex};

/// The accent (`mac-theme.json`, #d39999) as an ink, for everything a callout draws.
const ACCENT: Oklch = Oklch {
    l: 0.7385,
    c: 0.0699,
    h: 18.87,
};
/// The lines of a quiet diagram: a grey that is faint on the dark page and on the light one.
const FAINT: Oklch = Oklch {
    l: 0.56,
    c: 0.008,
    h: 85.0,
};
/// Room between the anchored text and the top of the drawing.
pub(crate) const BELOW_ANCHOR: f64 = 40.0;
/// Layout and pen synthesizer version stamped on newly created `CompanionBody::Sketch` records.
// 2: freehand ends join the strokes before them, so an older record draws slightly differently, stroke for stroke.
pub const SKETCH_SYNTH_VERSION: u32 = 2;
/// Most nearby obstacles kept on one sketch record so re-synthesis matches initial placement without bloating storage.
pub(crate) const MAX_SKETCH_OBSTACLES: usize = 128;

/// The stroke feel: the pen has already shaped each path, so the mesh adds no smoothing (its 20 ms default spans a
/// whole letter at the quick hand), and letters get no mesh taper, which is as long as they are.
fn feel(lettering: bool) -> Option<PenFeel> {
    Some(PenFeel {
        pressure: 50,
        smoothing: 0,
        taper: !lettering,
    })
}

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct SketchRect {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

/// How a diagram looks. Freehand drawings and marks on handwriting have one look.
///
/// It is part of a sketch's record: the owner's edits name strokes by number, and another look draws other strokes.
/// For the same reason a look may not change what it draws once sketches are stored in it.
#[derive(
    Clone, Copy, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Enum,
)]
pub enum SketchStyle {
    /// Outlined nodes and ruled tables, all in one weight. Records without a style are in it.
    #[default]
    Boxed,
    /// Words with no outlines, a thinner pen, faint lines and more room.
    Quiet,
}
impl SketchStyle {
    pub(crate) fn is_boxed(&self) -> bool {
        *self == Self::Boxed
    }
}

/// Where a sketch goes, in the sheet's canvas units.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct SketchRequest {
    /// The same item and seed draw the same strokes.
    pub seed: u32,
    /// The companion anchor item the sketch hangs from.
    pub anchor_id: MarkId,
    /// The note's text column.
    pub column_x: f32,
    pub column_width: f32,
    /// The bottom of the anchored text: the drawing starts under it.
    pub anchor_y: f32,
    /// What labels and curves keep off, such as the user's strokes.
    pub obstacles: Vec<SketchRect>,
    /// The clusters tagged in the picture the request carries, as `stroke_clusters` gave them: what a
    /// `canvas_anchor` item may mark. Empty otherwise.
    #[uniffi(default = [])]
    pub clusters: Vec<StrokeCluster>,
    /// The look a diagram is drawn and kept in.
    pub style: SketchStyle,
}

/// One stroke synthesized by the pen.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct SketchStroke {
    pub mark_id: MarkId,
    /// SYNS bytes; times start at 0.
    pub samples: Vec<u8>,
    pub brush: Brush,
    /// 1-based step index.
    pub step: u32,
    /// Its part index within the sketch.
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
    /// What the arriving item is, as far as its bytes say so far. Sent from `feed`, before `SkeletonReady`, each time
    /// more is known; each one holds everything known, so the newest replaces the ones before.
    Header {
        frame: String,
        label: String,
        parts: Vec<String>,
    },
    /// The layout is fixed from here: nothing moves.
    SkeletonReady { bounds: SketchRect },
    /// A step's caption (companion text, not ink) and what it draws.
    Step {
        step: u32,
        caption: String,
        strokes: Vec<SketchStroke>,
    },
    Callout {
        step: u32,
        strokes: Vec<SketchStroke>,
    },
    /// The item is whole: `strokes` draws any remaining elements, and `record` is the parametric
    /// `CompanionBody::Sketch` to store in one `SetCompanionItem` mutation.
    Done {
        strokes: Vec<SketchStroke>,
        record: CompanionBody,
    },
    /// The whole item is refused: drop every stroke given so far and answer in words.
    Refused { reason: String },
}

/// Deterministic strokes and bounds synthesized from a stored parametric `CompanionBody::Sketch`.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct SynthesizedSketch {
    pub bounds: SketchRect,
    pub strokes: Vec<SketchStroke>,
    pub captions: Vec<String>,
    pub pinned: bool,
}

fn rect(r: &SketchRect) -> Rect {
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

/// Bounds `request.obstacles` to at most `MAX_SKETCH_OBSTACLES` nearest to the sketch's focus, preserving order.
fn capped_obstacles(skeleton: &Skeleton, r: &SketchRequest) -> Vec<SketchRect> {
    if matches!(skeleton, Skeleton::Freehand(_)) {
        return vec![];
    }
    if r.obstacles.len() <= MAX_SKETCH_OBSTACLES {
        return r.obstacles.clone();
    }
    let focus = if matches!(skeleton, Skeleton::Marks(_)) && !r.clusters.is_empty() {
        let n = r.clusters.len() as f64;
        let sx: f64 = r.clusters.iter().map(|c| rect(&c.bounds).centre()[0]).sum();
        let sy: f64 = r.clusters.iter().map(|c| rect(&c.bounds).centre()[1]).sum();
        [sx / n, sy / n]
    } else {
        [
            f64::from(r.column_x) + f64::from(r.column_width) * 0.5,
            f64::from(r.anchor_y) + BELOW_ANCHOR + 250.0,
        ]
    };
    let mut ranked: Vec<(usize, f64)> = r
        .obstacles
        .iter()
        .enumerate()
        .map(|(i, o)| {
            let c = rect(o).centre();
            let dx = c[0] - focus[0];
            let dy = c[1] - focus[1];
            (i, dx * dx + dy * dy)
        })
        .collect();
    ranked.sort_by(|a, b| a.1.total_cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
    ranked.truncate(MAX_SKETCH_OBSTACLES);
    ranked.sort_by_key(|(i, _)| *i);
    ranked
        .into_iter()
        .map(|(i, _)| r.obstacles[i].clone())
        .collect()
}

/// Filters `active` obstacles to those near `bounds` and normalises them for storage (anchor-relative for
/// text-anchored diagrams, canvas-relative for pinned marks).
fn stored_obstacles(
    skeleton: &Skeleton,
    r: &SketchRequest,
    active: &[SketchRect],
    bounds: Rect,
) -> Vec<SketchRect> {
    if matches!(skeleton, Skeleton::Freehand(_)) || active.is_empty() {
        return vec![];
    }
    let region = bounds.grown(400.0);
    let pinned = matches!(skeleton, Skeleton::Marks(_));
    active
        .iter()
        .filter(|o| {
            let ro = rect(o);
            ro.x0 <= region.x1 && ro.x1 >= region.x0 && ro.y0 <= region.y1 && ro.y1 >= region.y0
        })
        .map(|o| {
            if pinned {
                o.clone()
            } else {
                SketchRect {
                    x: o.x - r.column_x,
                    y: o.y - r.anchor_y,
                    width: o.width,
                    height: o.height,
                }
            }
        })
        .collect()
}

/// Every element's final place, under the anchored text except for marks on handwriting.
fn lay_out(
    skeleton: &Skeleton,
    r: &SketchRequest,
    active: &[SketchRect],
) -> Result<Layout, String> {
    let obstacles: Vec<Rect> = active.iter().map(rect).collect();
    let (left, width) = (r.column_x.into(), r.column_width.into());
    let top = f64::from(r.anchor_y) + BELOW_ANCHOR;
    Ok(match skeleton {
        Skeleton::Graph(g) if r.style == SketchStyle::Quiet && g.shape == Shape::Layers => {
            flow::flow(g, r.seed, left, width, top, &obstacles)
                .unwrap_or_else(|| layout::graph(g, r.style, left, width, top, &obstacles))
        }
        Skeleton::Graph(g) => layout::graph(g, r.style, left, width, top, &obstacles),
        Skeleton::Cells(g) => frames::cells(g, r.style, left, width, top, &obstacles),
        Skeleton::Lanes(g) => frames::lanes(g, r.style, left, width, top, &obstacles),
        Skeleton::Axes(g) => frames::axes(g, left, width, top, &obstacles),
        Skeleton::Marks(m) => frames::marks(m, &r.clusters, left, width, &obstacles)?,
        Skeleton::Freehand(_) => return Err("A freehand drawing has no layout".into()),
    })
}

struct Synth {
    seed: u32,
    layout: Layout,
    drawn: Vec<String>,
    part_count: u32,
    stroke_count: u32,
    /// Where each lane's pen last was.
    pens: [Option<P>; pen::PENS as usize],
    /// How many elements each step has drawn.
    elements: Vec<u32>,
    step_started: Vec<bool>,
    /// How many lanes the step's elements take turns on.
    lanes: u32,
    /// A quiet diagram: the first letters of the elements whose lines are faint.
    quiet: Option<&'static [char]>,
}

impl Synth {
    fn new(seed: u32, layout: Layout, steps: usize) -> Self {
        Self {
            seed,
            layout,
            drawn: vec![],
            part_count: 0,
            stroke_count: 0,
            pens: [None; pen::PENS as usize],
            elements: vec![0; steps.max(1)],
            step_started: vec![false; steps.max(1)],
            lanes: pen::PENS,
            quiet: None,
        }
    }

    fn show(&mut self, names: &[String], step: usize) -> Result<Vec<SketchStroke>, String> {
        let frame: Vec<String> = self.layout.frame.iter().map(|e| e.name.clone()).collect();
        let mut out = vec![];
        for name in frame.iter().chain(names) {
            if self.drawn.contains(name) {
                continue;
            }
            let Some(element) = self.layout.element(name).cloned() else {
                continue;
            };
            self.drawn.push(name.clone());
            out.extend(self.draw(&element, false, step, false)?);
        }
        Ok(out)
    }

    fn draw(
        &mut self,
        element: &Element,
        is_callout: bool,
        step: usize,
        wash: bool,
    ) -> Result<Vec<SketchStroke>, String> {
        let accent = is_callout || element.name.starts_with('r');
        let shrunk = self.layout.scale < 0.7;
        // A plot's curves are what it says, so they keep their weight.
        let thin = self.quiet.is_some() && !element.name.starts_with('c');
        let size = if shrunk || thin {
            BrushSize::Small
        } else {
            BrushSize::Medium
        };
        let mut ink = Brush::plain(BrushFamily::Pen, size, InkColour::Ink);
        ink.custom_ink = accent.then_some(ACCENT);
        let mut line = ink.clone();
        ink.feel = feel(true);
        line.feel = feel(false);
        if thin && element.name.starts_with('r') {
            line.look = Some(PenLook::Fineliner);
        }
        if self.quiet.is_some_and(|q| element.name.starts_with(q)) {
            // Faint or the page's ink, and an even line or the pen's own: no grey is brighter than `FAINT` on both
            // the dark page and the light one.
            (line.look, line.custom_ink) = match element.role {
                Role::Plain => (Some(PenLook::Fineliner), Some(FAINT)),
                Role::Whisper => (None, Some(FAINT)),
                Role::Spine => (Some(PenLook::Fineliner), None),
                Role::Return => (Some(PenLook::Ballpoint), None),
            };
            if element.name.starts_with('e') {
                // What an arrow says is second to the words it joins.
                ink.custom_ink = Some(FAINT);
            }
        }
        if wash {
            line.family = BrushFamily::Highlighter;
            line.size = BrushSize::Large;
        }
        let mut out = vec![];
        let paths: Vec<_> = element
            .paths
            .iter()
            .map(|p| (p.points.clone(), p.smooth))
            .collect();
        // The whole element is one hand's work, except a table's ruling and a plot's hatching: many separate lines,
        // which the hands share.
        let shared = element.name.starts_with('r')
            || (self.layout.table.is_some() && element.name.starts_with('f'));
        let count = &mut self.elements[step.saturating_sub(1)];
        let lane = *count % self.lanes;
        *count += 1;
        self.part(step, lane, paths, false, &line, &mut out)?;
        if shared {
            // Only the lane changes, so one pen plays it as before.
            for (i, stroke) in (0..).zip(&mut out) {
                stroke.lane = (lane + i) % self.lanes;
            }
        }
        if let Some(label) = &element.label {
            let (width, lines) = glyphs::write(&label.text, label.cap);
            let c = label.rect.centre();
            let paths = lines
                .into_iter()
                .map(|l| {
                    let placed = l
                        .into_iter()
                        .map(|p| [c[0] - width / 2.0 + p[0], c[1] + p[1]])
                        .collect();
                    (placed, 1)
                })
                .collect();
            self.part(step, lane, paths, true, &ink, &mut out)?;
        }
        Ok(out)
    }

    /// The seed of the stroke after those drawn.
    fn next_seed(&self) -> u32 {
        self.seed
            .wrapping_add(self.stroke_count.wrapping_add(1).wrapping_mul(131))
    }

    fn part(
        &mut self,
        step: usize,
        lane: u32,
        paths: Vec<(Vec<P>, usize)>,
        lettering: bool,
        brush: &Brush,
        out: &mut Vec<SketchStroke>,
    ) -> Result<(), String> {
        if paths.is_empty() {
            return Ok(());
        }
        let part = self.part_count;
        self.part_count += 1;
        let (step_idx, hand) = (step.saturating_sub(1), lane as usize);
        let new_step = !self.step_started[step_idx] && self.stroke_count > 0;
        self.step_started[step_idx] = true;
        for (index, (points, smooth)) in paths.into_iter().enumerate() {
            let changes_step = index == 0 && new_step;
            let seed = self.next_seed();
            self.stroke_count += 1;
            let samples = pen::stroke(&points, smooth, lettering, seed);
            let from = [samples.x[0], samples.y[0]];
            // Every stroke but the very first lifts the pen; a hand that has drawn nothing yet has no hop.
            let was = self.pens[hand]
                .map(|p| [p[0] as f32, p[1] as f32])
                .or_else(|| (self.stroke_count > 1).then_some(from));
            let delay_ms = was.map_or(0, |p| {
                ink_pause_ms(
                    p[0],
                    p[1],
                    from[0],
                    from[1],
                    lettering && index > 0,
                    changes_step,
                )
            });
            let n = samples.x.len() - 1;
            self.pens[hand] = Some([samples.x[n].into(), samples.y[n].into()]);
            out.push(SketchStroke {
                mark_id: MarkId::from(new_id()),
                samples: encode_samples(samples).map_err(|_| "A stroke could not be stored")?,
                brush: brush.clone(),
                step: step as u32,
                part,
                delay_ms,
                lane,
                index: self.stroke_count - 1,
                piece: None,
            });
        }
        Ok(())
    }
}

/// The parametric record of a whole item.
fn sketch_record(
    parsed: &ParsedItem,
    request: &SketchRequest,
    obstacles: Vec<SketchRect>,
) -> CompanionBody {
    CompanionBody::Sketch {
        anchor_id: request.anchor_id.clone(),
        item_json: parsed.normalized_json.clone(),
        seed: request.seed,
        column_width: request.column_width,
        offset_x: 0.0,
        offset_y: 0.0,
        clusters: if matches!(parsed.skeleton, Skeleton::Marks(_)) {
            request.clusters.clone()
        } else {
            vec![]
        },
        captions: captions(parsed),
        edits: vec![],
        synth_version: SKETCH_SYNTH_VERSION,
        obstacles,
        // What has one look keeps no style, so giving it another one later changes no stored sketch.
        style: match parsed.skeleton {
            Skeleton::Marks(_) | Skeleton::Freehand(_) => SketchStyle::Boxed,
            _ => request.style,
        },
    }
}

fn captions(parsed: &ParsedItem) -> Vec<String> {
    parsed.steps.iter().map(|s| s.caption.clone()).collect()
}

/// What is left of a freehand item once it is whole: the strokes `pen` has not drawn, and the record.
fn finish_freehand(
    mut pen: freehand::Drawer,
    parsed: &ParsedItem,
    item: &reader::Freehand,
    request: &SketchRequest,
) -> Result<Vec<SketchEvent>, String> {
    let mut events = vec![];
    for stroke in item.strokes.iter().skip(pen.drawn()) {
        events.push(pen.draw(stroke)?);
    }
    events.extend(pen.rest());
    events.push(SketchEvent::Done {
        strokes: vec![],
        record: sketch_record(parsed, request, vec![]),
    });
    Ok(events)
}

/// Synthesizes all events (and final parametric record) from a parsed item and request. A freehand drawing is
/// trimmed to what it draws.
fn build_events(parsed: ParsedItem, request: &SketchRequest) -> Result<Vec<SketchEvent>, String> {
    if let Skeleton::Freehand(item) = &parsed.skeleton {
        let (pen, ready) = freehand::Drawer::trimmed(request, item, parsed.steps.clone())?;
        let mut events = vec![ready];
        events.extend(finish_freehand(pen, &parsed, item, request)?);
        return Ok(events);
    }
    let active_obstacles = capped_obstacles(&parsed.skeleton, request);
    let layout = lay_out(&parsed.skeleton, request, &active_obstacles)?;
    let mut bounds = layout.bounds;
    let step_count = parsed.steps.len().max(1);
    let mut synth = Synth::new(request.seed, layout, step_count);
    // Marks on the owner's handwriting are one hand's.
    if matches!(parsed.skeleton, Skeleton::Marks(_)) {
        synth.lanes = 1;
    }
    if request.style == SketchStyle::Quiet {
        synth.quiet = match parsed.skeleton {
            Skeleton::Graph(_) => Some(&['e']),
            Skeleton::Lanes(_) => Some(&['e', 'n']),
            Skeleton::Cells(_) | Skeleton::Axes(_) => Some(&['f']),
            Skeleton::Marks(_) | Skeleton::Freehand(_) => None,
        };
    }
    let mut events = vec![SketchEvent::SkeletonReady {
        bounds: sketch_rect(bounds),
    }];

    for (i, step) in parsed.steps.iter().enumerate() {
        let number = i + 1;
        let strokes = synth.show(&step.show, number)?;
        events.push(SketchEvent::Step {
            step: number as u32,
            caption: step.caption.clone(),
            strokes,
        });
    }

    for (index, c) in parsed.callouts.iter().enumerate() {
        let mut strokes = synth.show(&c.of, c.step)?;
        let element = synth.layout.callout(index, c.kind, &c.of, &c.label)?;
        bounds = bounds.union(element.rect);
        let wash = c.kind == reader::CalloutKind::Wash;
        strokes.extend(synth.draw(&element, true, c.step, wash)?);
        events.push(SketchEvent::Callout {
            step: c.step as u32,
            strokes,
        });
    }

    let all: Vec<String> = synth
        .layout
        .elements
        .iter()
        .map(|e| e.name.clone())
        .collect();
    let tail_strokes = synth.show(&all, step_count)?;
    if synth.stroke_count == 0 {
        return Err("Nothing to draw: answer in words".into());
    }
    if let Some(SketchEvent::SkeletonReady { bounds: b }) = events.first_mut() {
        *b = sketch_rect(bounds);
    }

    let kept_obstacles = stored_obstacles(&parsed.skeleton, request, &active_obstacles, bounds);
    let record = sketch_record(&parsed, request, kept_obstacles);
    events.push(SketchEvent::Done {
        strokes: tail_strokes,
        record,
    });
    Ok(events)
}

struct SketchBuffer {
    request: SketchRequest,
    bytes: Vec<u8>,
    done: bool,
    scan: freehand::Scan,
    header: header::HeaderScan,
    /// A freehand drawing being drawn as it arrives, and how many parts it has.
    live: Option<(freehand::Drawer, usize)>,
}

impl SketchBuffer {
    /// Draws whatever strokes of a freehand item have closed since the last call.
    fn stream(&mut self) -> Result<Vec<SketchEvent>, String> {
        let mut events = vec![];
        while let Some(found) = self.scan.next(&self.bytes) {
            match found {
                freehand::Found::Header(range) => {
                    if let Some((parts, steps)) = reader::freehand_header(&self.bytes[range])? {
                        let (pen, ready) = freehand::Drawer::live(&self.request, steps);
                        self.live = Some((pen, parts));
                        events.push(ready);
                    }
                }
                freehand::Found::Stroke(range) => {
                    let Some((pen, parts)) = &mut self.live else {
                        continue;
                    };
                    if pen.drawn() >= MAX_STROKES {
                        return Err("The drawing has too many strokes".into());
                    }
                    events.push(pen.draw(&reader::parse_stroke(&self.bytes[range], *parts)?)?);
                }
            }
        }
        Ok(events)
    }

    fn whole(&mut self) -> Result<Vec<SketchEvent>, String> {
        let parsed = reader::parse_item(&self.bytes)?;
        let Skeleton::Freehand(item) = &parsed.skeleton else {
            return build_events(parsed, &self.request);
        };
        let mut events = vec![];
        let pen = match self.live.take() {
            Some((pen, _)) => pen,
            None => {
                let (pen, ready) = freehand::Drawer::live(&self.request, parsed.steps.clone());
                events.push(ready);
                pen
            }
        };
        events.extend(finish_freehand(pen, &parsed, item, &self.request)?);
        Ok(events)
    }
}

#[derive(uniffi::Object)]
pub struct InkSketcher(Mutex<SketchBuffer>);

#[uniffi::export]
impl InkSketcher {
    #[uniffi::constructor]
    pub fn new(request: SketchRequest) -> CoreResult<Arc<Self>> {
        let finite = [request.column_x, request.column_width, request.anchor_y]
            .into_iter()
            .chain(
                request
                    .obstacles
                    .iter()
                    .chain(request.clusters.iter().map(|c| &c.bounds))
                    .flat_map(|r| [r.x, r.y, r.width, r.height]),
            )
            .all(f32::is_finite);
        if !finite || request.column_width <= 0.0 {
            return Err(invalid(
                "Sketch column, obstacles and clusters must be finite",
            ));
        }
        Ok(Arc::new(Self(Mutex::new(SketchBuffer {
            request,
            bytes: Vec::new(),
            done: false,
            scan: freehand::Scan::default(),
            header: header::HeaderScan::default(),
            live: None,
        }))))
    }

    /// Buffers incoming bytes of the ink item. Returns `Refused` immediately if the payload exceeds budget.
    // It also names the item as it arrives (`Header`). A freehand item also draws here, stroke by stroke as each one closes.
    pub fn feed(&self, bytes: Vec<u8>) -> Vec<SketchEvent> {
        let mut buf = crate::lock(&self.0);
        if buf.done {
            return vec![];
        }
        if buf.bytes.len().saturating_add(bytes.len()) > MAX_ITEM_BYTES {
            buf.done = true;
            return vec![SketchEvent::Refused {
                reason: "The item is longer than an ink item may be".into(),
            }];
        }
        buf.bytes.extend_from_slice(&bytes);
        let buf = &mut *buf;
        match buf.stream() {
            Ok(mut events) => {
                if let Some(header) = buf.header.read(&buf.bytes) {
                    events.insert(0, header);
                }
                events
            }
            Err(reason) => {
                buf.done = true;
                vec![SketchEvent::Refused { reason }]
            }
        }
    }

    /// Parses the buffered ink item in one shot and emits its synthesized events (or `Refused`).
    pub fn finish(&self) -> Vec<SketchEvent> {
        let mut buf = crate::lock(&self.0);
        if buf.done {
            return vec![];
        }
        buf.done = true;
        match buf.whole() {
            Ok(events) => events,
            Err(reason) => vec![SketchEvent::Refused { reason }],
        }
    }
}

/// Whether a sketch marks the owner's handwriting (`canvas_anchor`): pinned to the canvas, keeping no room
/// under a paragraph.
#[uniffi::export]
pub fn sketch_pinned(body: CompanionBody) -> bool {
    match &body {
        CompanionBody::Sketch {
            clusters,
            item_json,
            ..
        } => !clusters.is_empty() || item_json.contains("\"canvas_anchor\""),
        _ => false,
    }
}

/// Deterministically synthesizes a stored parametric `CompanionBody::Sketch` into strokes and bounds at
/// `(column_x + offset_x, anchor_y + offset_y)` (or at its stored clusters + offset when pinned).
///
/// Hosts can call this once with `(0.0, 0.0)` to cache anchor-relative GPU meshes and draw them translated
/// by the live paragraph position, or pass the live `(column_x, anchor_y)` directly for replay or copying
/// into ink. A pinned sketch ignores both. The owner's edits are applied, and `bounds` also holds every edited
/// stroke, so a part dragged lower makes the room under the paragraph taller; erasing never makes it smaller.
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
        anchor_id,
        item_json,
        seed,
        column_width,
        offset_x,
        offset_y,
        clusters,
        edits,
        obstacles,
        style,
        ..
    } = body
    else {
        return Err(invalid("Expected a CompanionBody::Sketch"));
    };
    let parsed = reader::parse_item(item_json.as_bytes()).map_err(|e| invalid(&e))?;
    let captions = captions(&parsed);
    let pinned = matches!(parsed.skeleton, Skeleton::Marks(_));
    // A pinned note is placed against the column, so it must not move with whatever a host passes.
    let (column_x, anchor_y) = if pinned {
        (0.0, 0.0)
    } else {
        (column_x, anchor_y)
    };
    let shifted_clusters: Vec<StrokeCluster> = if pinned && (offset_x != 0.0 || offset_y != 0.0) {
        clusters
            .into_iter()
            .map(|mut c| {
                c.bounds.x += offset_x;
                c.bounds.y += offset_y;
                c.tag.x += offset_x;
                c.tag.y += offset_y;
                c
            })
            .collect()
    } else {
        clusters
    };
    let (obs_dx, obs_dy) = if pinned {
        (offset_x, offset_y)
    } else {
        (column_x + offset_x, anchor_y + offset_y)
    };
    let shifted_obstacles: Vec<SketchRect> = if obs_dx != 0.0 || obs_dy != 0.0 {
        obstacles
            .into_iter()
            .map(|mut o| {
                o.x += obs_dx;
                o.y += obs_dy;
                o
            })
            .collect()
    } else {
        obstacles
    };
    let request = SketchRequest {
        seed,
        anchor_id,
        column_x: column_x + offset_x,
        column_width: column_width.max(300.0),
        anchor_y: anchor_y + offset_y,
        obstacles: shifted_obstacles,
        clusters: shifted_clusters,
        style,
    };
    let events = build_events(parsed, &request).map_err(|e| invalid(&e))?;
    let mut bounds = SketchRect {
        x: 0.0,
        y: 0.0,
        width: 0.0,
        height: 0.0,
    };
    let mut strokes = vec![];
    for event in events {
        match event {
            // Only `feed` names an item.
            SketchEvent::Header { .. } => {}
            SketchEvent::SkeletonReady { bounds: b } => bounds = b,
            SketchEvent::Step { strokes: s, .. }
            | SketchEvent::Callout { strokes: s, .. }
            | SketchEvent::Done { strokes: s, .. } => {
                strokes.extend(s);
            }
            SketchEvent::Refused { reason } => return Err(invalid(&reason)),
        }
    }
    let origin = edit::origin(column_x, anchor_y, offset_x, offset_y);
    let strokes = edit::apply(strokes, &edits, origin, &mut bounds);
    Ok(SynthesizedSketch {
        bounds,
        strokes,
        captions,
        pinned,
    })
}
