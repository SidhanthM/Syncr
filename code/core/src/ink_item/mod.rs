//! The companion's ink item, from its bytes to strokes ready to store (companion ink v1): the reader, the layout,
//! the lettering and the pen behind one object, [`InkSketcher`]. Nothing here runs while the user draws.
mod clusters;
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
pub use pen::ink_pause_ms;
pub use prompt::{FrozenInk, ink_prompt, ink_schema};

use crate::{
    Brush, BrushFamily, BrushSize, CompanionBody, CompanionItemView, CoreResult, InkColour,
    MAX_SKETCH_STROKES, MarkId, Oklch, PenFeel, SketchPart, SketchPartKind, SketchStep,
    encode_samples, error::invalid, new_id,
};
use geometry::{P, Rect};
use layout::{Element, Layout};
use reader::{ReadEvent, Reader, Skeleton};
use std::sync::{Arc, Mutex};

/// The accent (`mac-theme.json`, #d39999) as an ink, for everything a callout draws.
const ACCENT: Oklch = Oklch {
    l: 0.7385,
    c: 0.0699,
    h: 18.87,
};
/// Room between the anchored text and the top of the drawing.
const BELOW_ANCHOR: f64 = 40.0;

/// The stroke feel: the pen has already shaped each path, so the mesh adds no smoothing (its 20 ms default spans a
/// whole letter at the quick hand), and letters get no mesh taper, which is as long as they are.
fn feel(lettering: bool) -> Option<PenFeel> {
    Some(PenFeel {
        pressure: 50,
        smoothing: 0,
        taper: !lettering,
    })
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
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
/// One stroke, ready for `MarkMutation::AddStroke`.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct SketchStroke {
    pub mark_id: MarkId,
    /// SYNS bytes; times start at 0.
    pub samples: Vec<u8>,
    pub brush: Brush,
    /// 1-based.
    pub step: u32,
    /// Its index in the record's `parts`.
    pub part: u32,
    /// The pause before it, when playing.
    pub delay_ms: u32,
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
    /// The item is whole: `strokes` draws what no step named, and `record` is the `CompanionBody::Sketch` to
    /// store with the strokes, in one `Marks` command.
    Done {
        strokes: Vec<SketchStroke>,
        record: CompanionBody,
    },
    /// The whole item is refused: drop every stroke given so far and answer in words.
    Refused { reason: String },
}

struct Sketch {
    request: SketchRequest,
    reader: Reader,
    layout: Option<Layout>,
    parts: Vec<SketchPart>,
    steps: Vec<SketchStep>,
    drawn: Vec<String>,
    callouts: usize,
    strokes: u32,
    /// Where the pen last left the paper.
    pen: Option<P>,
    refused: bool,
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

/// Every element's final place, which is under the anchored text except for marks on handwriting.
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

#[derive(uniffi::Object)]
pub struct InkSketcher(Mutex<Sketch>);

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
        Ok(Arc::new(Self(Mutex::new(Sketch {
            request,
            reader: Reader::default(),
            layout: None,
            parts: vec![],
            steps: vec![],
            drawn: vec![],
            callouts: 0,
            strokes: 0,
            pen: None,
            refused: false,
        }))))
    }

    /// The next bytes of the item, however they are cut.
    pub fn feed(&self, bytes: Vec<u8>) -> Vec<SketchEvent> {
        let mut sketch = crate::lock(&self.0);
        let events = sketch.reader.feed(&bytes);
        sketch.take(events)
    }

    /// The stream ended.
    pub fn finish(&self) -> Vec<SketchEvent> {
        let mut sketch = crate::lock(&self.0);
        let events = sketch.reader.finish();
        sketch.take(events)
    }
}

/// Where a sketch's anchored text sits now: the column's left edge and the bottom of the anchored paragraph, in the
/// layout as it is (without the room kept for the sketch itself).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct AnchorPlace {
    pub anchor_id: MarkId,
    pub x: f32,
    pub y: f32,
}
/// The translation a stroke of a sketch is drawn and hit-tested through.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct StrokeShift {
    pub mark_id: MarkId,
    pub dx: f32,
    pub dy: f32,
}

/// Whether a sketch marks the owner's handwriting (`canvas_anchor`): it is pinned to the canvas, takes no shift and
/// needs no room under a paragraph. Its record says so by holding callouts (`k…`) and nothing else.
#[uniffi::export]
pub fn sketch_pinned(body: CompanionBody) -> bool {
    matches!(&body, CompanionBody::Sketch { parts, .. }
        if !parts.is_empty() && parts.iter().all(|p| p.element.starts_with('k')))
}

/// How far each live sketch's strokes are drawn from where they are stored, so the sketch follows its text (U4):
/// `anchor now + offset - origin`. Strokes are never rewritten for it; apps recompute this only when the text's layout
/// changes. A sketch whose anchor is not placed is drawn where it is stored, and so is a pinned one.
#[uniffi::export]
pub fn sketch_shifts(items: Vec<CompanionItemView>, anchors: Vec<AnchorPlace>) -> Vec<StrokeShift> {
    let mut out = vec![];
    for item in items
        .iter()
        .filter(|i| !i.tombstone && !sketch_pinned(i.body.clone()))
    {
        let CompanionBody::Sketch {
            anchor_id,
            origin_x,
            origin_y,
            offset_x,
            offset_y,
            parts,
            ..
        } = &item.body
        else {
            continue;
        };
        let Some(place) = anchors.iter().find(|a| a.anchor_id == *anchor_id) else {
            continue;
        };
        let (dx, dy) = (place.x + offset_x - origin_x, place.y + offset_y - origin_y);
        for mark_id in parts.iter().flat_map(|p| &p.strokes) {
            out.push(StrokeShift {
                mark_id: mark_id.clone(),
                dx,
                dy,
            });
        }
    }
    out
}

impl Sketch {
    fn take(&mut self, events: Vec<ReadEvent>) -> Vec<SketchEvent> {
        let mut out = vec![];
        for event in events {
            if self.refused {
                break;
            }
            match self.event(event) {
                Ok(event) => out.push(event),
                Err(reason) => {
                    self.refused = true;
                    out.push(SketchEvent::Refused { reason });
                }
            }
        }
        out
    }

    fn event(&mut self, event: ReadEvent) -> Result<SketchEvent, String> {
        Ok(match event {
            ReadEvent::Refused(reason) => return Err(reason),
            ReadEvent::SkeletonReady(skeleton) => {
                let layout = lay_out(&skeleton, &self.request)?;
                let b = layout.bounds;
                self.layout = Some(layout);
                SketchEvent::SkeletonReady {
                    bounds: sketch_rect(b),
                }
            }
            ReadEvent::Step(step) => {
                self.steps.push(SketchStep {
                    caption: step.caption.clone(),
                    parts: vec![],
                });
                let number = self.steps.len();
                let strokes = self.show(&step.show, number)?;
                SketchEvent::Step {
                    step: number as u32,
                    caption: step.caption,
                    strokes,
                }
            }
            ReadEvent::Callout(c) => {
                // A callout may point at what no step has drawn yet.
                let mut strokes = self.show(&c.of, c.step)?;
                let index = self.callouts;
                self.callouts += 1;
                let layout = self.layout.as_mut().ok_or("The skeleton is missing")?;
                let element = layout.callout(index, c.kind, &c.of, &c.label)?;
                let wash = c.kind == reader::CalloutKind::Wash;
                strokes.extend(self.draw(&element, SketchPartKind::Callout, c.step, wash)?);
                SketchEvent::Callout {
                    step: c.step as u32,
                    strokes,
                }
            }
            ReadEvent::Done => {
                let layout = self.layout.as_ref().ok_or("The skeleton is missing")?;
                let all: Vec<String> = layout.elements.iter().map(|e| e.name.clone()).collect();
                if self.steps.is_empty() {
                    self.steps.push(SketchStep {
                        caption: String::new(),
                        parts: vec![],
                    });
                }
                let strokes = self.show(&all, self.steps.len())?;
                // Marks on handwriting with no callout: an empty drawing is not kept.
                if self.strokes == 0 {
                    return Err("Nothing to draw: answer in words".into());
                }
                let origin = [
                    self.request.column_x,
                    self.request.anchor_y + BELOW_ANCHOR as f32,
                ];
                SketchEvent::Done {
                    strokes,
                    record: CompanionBody::Sketch {
                        anchor_id: self.request.anchor_id.clone(),
                        origin_x: origin[0],
                        origin_y: origin[1],
                        offset_x: 0.0,
                        offset_y: BELOW_ANCHOR as f32,
                        parts: std::mem::take(&mut self.parts),
                        steps: std::mem::take(&mut self.steps),
                    },
                }
            }
        })
    }

    /// Draws those of the named elements that are not drawn yet, in the order named, after the frame.
    fn show(&mut self, names: &[String], step: usize) -> Result<Vec<SketchStroke>, String> {
        let layout = self.layout.as_ref().ok_or("The skeleton is missing")?;
        let frame: Vec<String> = layout.frame.iter().map(|e| e.name.clone()).collect();
        let mut out = vec![];
        for name in frame.iter().chain(names) {
            if self.drawn.contains(name) {
                continue;
            }
            let layout = self.layout.as_ref().ok_or("The skeleton is missing")?;
            let Some(element) = layout.element(name).cloned() else {
                continue;
            };
            self.drawn.push(name.clone());
            let kind = if name.starts_with(['c', 'e', 'f']) {
                SketchPartKind::Edge
            } else {
                SketchPartKind::Node
            };
            out.extend(self.draw(&element, kind, step, false)?);
        }
        Ok(out)
    }

    /// An element's lines, then its lettering, each a part of its own in step `step`.
    fn draw(
        &mut self,
        element: &Element,
        kind: SketchPartKind,
        step: usize,
        wash: bool,
    ) -> Result<Vec<SketchStroke>, String> {
        // Emphasis is in the accent: callouts, and a region's hatching.
        let accent = kind == SketchPartKind::Callout || element.name.starts_with('r');
        let shrunk = self.layout.as_ref().is_some_and(|l| l.scale < 0.7);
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
        self.part(&element.name, kind, step, paths, false, &line, &mut out)?;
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
            self.part(
                &element.name,
                SketchPartKind::Label,
                step,
                paths,
                true,
                &ink,
                &mut out,
            )?;
        }
        Ok(out)
    }

    // One part's worth of inputs, each from a different source.
    #[allow(clippy::too_many_arguments)]
    fn part(
        &mut self,
        element: &str,
        kind: SketchPartKind,
        step: usize,
        paths: Vec<(Vec<P>, usize)>,
        lettering: bool,
        brush: &Brush,
        out: &mut Vec<SketchStroke>,
    ) -> Result<(), String> {
        if paths.is_empty() {
            return Ok(());
        }
        let part = self.parts.len() as u32;
        let new_step = self.steps[step - 1].parts.is_empty() && self.pen.is_some();
        let mut ids = vec![];
        for (index, (points, smooth)) in paths.into_iter().enumerate() {
            self.strokes += 1;
            if self.strokes as usize > MAX_SKETCH_STROKES {
                return Err("The drawing needs more strokes than one sketch holds".into());
            }
            let seed = self
                .request
                .seed
                .wrapping_add(self.strokes.wrapping_mul(131));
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
            let mark_id = MarkId::from(new_id());
            ids.push(mark_id.clone());
            out.push(SketchStroke {
                mark_id,
                samples: encode_samples(samples).map_err(|_| "A stroke could not be stored")?,
                brush: brush.clone(),
                step: step as u32,
                part,
                delay_ms,
            });
        }
        self.parts.push(SketchPart {
            kind,
            element: element.into(),
            strokes: ids,
        });
        self.steps[step - 1].parts.push(part);
        Ok(())
    }
}
