//! The companion's ink item: whole-JSON parsing/sanitization, deterministic layout, Hershey lettering,
//! and Fountain pen synthesis. Sketches are stored parametrically (`CompanionBody::Sketch`) and
//! synthesized deterministically on load or playback via [`synthesize_sketch`].
mod clusters;
mod edit;
mod frames;
mod geometry;
mod glyphs;
mod hershey;
mod layout;
mod pen;
mod place;
mod prompt;
mod reader;
#[cfg(test)]
mod tests;

pub use clusters::{ClusterStroke, StrokeCluster, stroke_clusters};
pub use edit::{SketchChange, edit_sketch};
pub use pen::ink_pause_ms;
pub use prompt::{FrozenInk, ink_marks_prompt, ink_marks_schema, ink_prompt, ink_schema};

use crate::{
    Brush, BrushFamily, BrushSize, CompanionBody, CoreResult, InkColour, MarkId, Oklch, PenFeel,
    encode_samples, error::invalid, new_id,
};
use geometry::{P, Rect};
use layout::{Element, Layout};
use reader::{MAX_ITEM_BYTES, ParsedItem, Skeleton};
use std::sync::{Arc, Mutex};

/// The accent (`mac-theme.json`, #d39999) as an ink, for everything a callout draws.
const ACCENT: Oklch = Oklch {
    l: 0.7385,
    c: 0.0699,
    h: 18.87,
};
/// Room between the anchored text and the top of the drawing.
pub(crate) const BELOW_ANCHOR: f64 = 40.0;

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
    /// The pause before it, when playing.
    pub delay_ms: u32,
    /// Its place in what the record draws with no edits. With `piece` it names the stroke for as long as the record
    /// is unchanged; `mark_id` is new at every synthesis.
    pub index: u32,
    /// Its number among the pieces the eraser left of stroke `index`; none for a whole stroke.
    pub piece: Option<u32>,
}

#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum SketchEvent {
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

/// Every element's final place, under the anchored text except for marks on handwriting.
fn lay_out(skeleton: &Skeleton, r: &SketchRequest) -> Result<Layout, String> {
    let obstacles: Vec<Rect> = r.obstacles.iter().map(rect).collect();
    let (left, width) = (r.column_x.into(), r.column_width.into());
    let top = f64::from(r.anchor_y) + BELOW_ANCHOR;
    Ok(match skeleton {
        Skeleton::Graph(g) => layout::graph(g, left, width, top, &obstacles),
        Skeleton::Cells(g) => frames::cells(g, left, width, top, &obstacles),
        Skeleton::Lanes(g) => frames::lanes(g, left, width, top, &obstacles),
        Skeleton::Axes(g) => frames::axes(g, left, width, top, &obstacles),
        Skeleton::Marks(m) => frames::marks(m, &r.clusters, left, width, &obstacles)?,
    })
}

struct Synth {
    seed: u32,
    layout: Layout,
    drawn: Vec<String>,
    part_count: u32,
    stroke_count: u32,
    pen: Option<P>,
    step_started: Vec<bool>,
}

impl Synth {
    fn new(seed: u32, layout: Layout, steps: usize) -> Self {
        Self {
            seed,
            layout,
            drawn: vec![],
            part_count: 0,
            stroke_count: 0,
            pen: None,
            step_started: vec![false; steps.max(1)],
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
        let size = if shrunk {
            BrushSize::Small
        } else {
            BrushSize::Medium
        };
        let mut ink = Brush::plain(BrushFamily::Pen, size, InkColour::Ink);
        ink.custom_ink = accent.then_some(ACCENT);
        let mut line = ink.clone();
        ink.feel = feel(true);
        line.feel = feel(false);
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
        self.part(step, paths, false, &line, &mut out)?;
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
            self.part(step, paths, true, &ink, &mut out)?;
        }
        Ok(out)
    }

    fn part(
        &mut self,
        step: usize,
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
        let step_idx = step.saturating_sub(1);
        let new_step = !self.step_started[step_idx] && self.pen.is_some();
        self.step_started[step_idx] = true;
        for (index, (points, smooth)) in paths.into_iter().enumerate() {
            self.stroke_count += 1;
            let seed = self.seed.wrapping_add(self.stroke_count.wrapping_mul(131));
            let samples = pen::stroke(&points, smooth, lettering, seed);
            let from = [samples.x[0], samples.y[0]];
            let delay_ms = self.pen.map_or(0, |p| {
                ink_pause_ms(
                    p[0] as f32,
                    p[1] as f32,
                    from[0],
                    from[1],
                    lettering && index > 0,
                    new_step && index == 0,
                )
            });
            let n = samples.x.len() - 1;
            self.pen = Some([samples.x[n].into(), samples.y[n].into()]);
            out.push(SketchStroke {
                mark_id: MarkId::from(new_id()),
                samples: encode_samples(samples).map_err(|_| "A stroke could not be stored")?,
                brush: brush.clone(),
                step: step as u32,
                part,
                delay_ms,
                index: self.stroke_count - 1,
                piece: None,
            });
        }
        Ok(())
    }
}

/// Synthesizes all events (and final parametric record) from a parsed item and request.
fn build_events(parsed: ParsedItem, request: &SketchRequest) -> Result<Vec<SketchEvent>, String> {
    let is_marks = matches!(parsed.skeleton, Skeleton::Marks(_));
    let layout = lay_out(&parsed.skeleton, request)?;
    let mut bounds = layout.bounds;
    let step_count = parsed.steps.len().max(1);
    let mut synth = Synth::new(request.seed, layout, step_count);
    let mut events = vec![SketchEvent::SkeletonReady {
        bounds: sketch_rect(bounds),
    }];
    let mut captions = Vec::with_capacity(parsed.steps.len());

    for (i, step) in parsed.steps.iter().enumerate() {
        let number = i + 1;
        captions.push(step.caption.clone());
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

    let record = CompanionBody::Sketch {
        anchor_id: request.anchor_id.clone(),
        item_json: parsed.normalized_json,
        seed: request.seed,
        column_width: request.column_width,
        offset_x: 0.0,
        offset_y: 0.0,
        clusters: if is_marks {
            request.clusters.clone()
        } else {
            vec![]
        },
        captions,
        edits: vec![],
    };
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
        }))))
    }

    /// Buffers incoming bytes of the ink item. Returns `Refused` immediately if the payload exceeds budget.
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
        vec![]
    }

    /// Parses the buffered ink item in one shot and emits its synthesized events (or `Refused`).
    pub fn finish(&self) -> Vec<SketchEvent> {
        let mut buf = crate::lock(&self.0);
        if buf.done {
            return vec![];
        }
        buf.done = true;
        match reader::parse_item(&buf.bytes).and_then(|item| build_events(item, &buf.request)) {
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
        ..
    } = body
    else {
        return Err(invalid("Expected a CompanionBody::Sketch"));
    };
    let parsed = reader::parse_item(item_json.as_bytes()).map_err(|e| invalid(&e))?;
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
    let request = SketchRequest {
        seed,
        anchor_id,
        column_x: column_x + offset_x,
        column_width: column_width.max(300.0),
        anchor_y: anchor_y + offset_y,
        obstacles: vec![],
        clusters: shifted_clusters,
    };
    let events = build_events(parsed, &request).map_err(|e| invalid(&e))?;
    let mut bounds = SketchRect {
        x: 0.0,
        y: 0.0,
        width: 0.0,
        height: 0.0,
    };
    let mut strokes = vec![];
    let mut captions = vec![];
    for event in events {
        match event {
            SketchEvent::SkeletonReady { bounds: b } => bounds = b,
            SketchEvent::Step {
                caption,
                strokes: s,
                ..
            } => {
                captions.push(caption);
                strokes.extend(s);
            }
            SketchEvent::Callout { strokes: s, .. } | SketchEvent::Done { strokes: s, .. } => {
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
