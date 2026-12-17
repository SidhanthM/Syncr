//! The commands behind "add a page after this one" and "rotate this page" (deepen link v2, part G),
//! composed once from an open note's state (`Note::plan_add_page`, `Note::plan_rotate_pages`) for both apps.
//! The operations are of today's kinds; nothing stored changes.
use crate::{
    error::{internal, invalid, limit},
    library::sync::sha256,
    model::{
        reducer::State,
        validation::{self, MAX_GESTURE_TARGETS},
    },
    *,
};
use std::collections::HashSet;

const GONE: &str = "That page no longer exists.";

fn live(pages: &[PageView]) -> impl Iterator<Item = &PageView> {
    pages.iter().filter(|p| !p.tombstone)
}

fn page<'a>(pages: &'a [PageView], sheet_id: &SheetId) -> CoreResult<&'a PageView> {
    live(pages)
        .find(|p| p.sheet_id == *sheet_id)
        .ok_or_else(|| invalid(GONE))
}

fn creation(note: &State, sheet_id: &SheetId) -> CoreResult<OperationId> {
    note.sheets
        .iter()
        .find(|s| s.id == *sheet_id)
        .map(|s| s.creation.clone())
        .ok_or_else(|| invalid(GONE))
}

fn operation_base(operation_id: &OperationId) -> Base {
    Base::Operation {
        operation_id: operation_id.clone(),
    }
}

fn command(
    operation_id: OperationId,
    mut dependencies: Vec<OperationId>,
    body: CommandBody,
) -> Command {
    dependencies.sort();
    dependencies.dedup();
    Command {
        operation_id,
        dependencies,
        body,
    }
}

/// The ID of a further command of a plan: the millisecond of the caller's operation ID, and for the rest bits of
/// a hash of that ID and `kind`. So a plan names the same commands every time, and the caller mints one ID.
fn derived_id(operation_id: &OperationId, kind: &str) -> CoreResult<OperationId> {
    validation::id(operation_id.as_str())?;
    let from: ulid::Ulid = operation_id.as_str().parse().map_err(|_| internal())?;
    let hash = sha256(format!("{operation_id}/{kind}").as_bytes());
    let bits = u128::from_be_bytes(*hash.first_chunk().ok_or_else(internal)?);
    Ok(ulid::Ulid::from_parts(from.timestamp_ms(), bits)
        .to_string()
        .into())
}

/// Where a new page goes.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum PageSlot {
    First,
    Last,
    After { sheet_id: SheetId },
}

/// A page size in note units.
#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct PageDims {
    pub width: f32,
    pub height: f32,
}

/// The command that adds a page, and the new page's sheet.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct AddPagePlan {
    pub command: Command,
    pub sheet_id: SheetId,
}

/// A page at `slot`, `size` large; without a size, the size of the page before it, or A4 when that is the old
/// auto-height page (or there is none). It depends on the note's first sheet and on the sheet it follows.
/// `operation_id` and `sheet_id` are the new IDs the caller minted.
pub(crate) fn plan_add_page(
    note: &State,
    slot: PageSlot,
    size: Option<PageDims>,
    operation_id: OperationId,
    sheet_id: SheetId,
) -> CoreResult<AddPagePlan> {
    // No page's height is read: after the auto-height page the size is A4's, whatever that page's is.
    let pages = note.page_views(0.0);
    let after: Option<SheetId> = match slot {
        PageSlot::First => None,
        PageSlot::Last => Some(
            live(&pages)
                .last()
                .ok_or_else(|| invalid(GONE))?
                .sheet_id
                .clone(),
        ),
        PageSlot::After { sheet_id } => Some(sheet_id),
    };
    let first = note.sheets.first().ok_or_else(|| invalid(GONE))?;
    let mut dependencies = vec![first.creation.clone()];
    let previous = match &after {
        Some(id) => {
            dependencies.push(creation(note, id)?);
            live(&pages).find(|p| &p.sheet_id == id)
        }
        None => None,
    };
    let rules = page_rules();
    let size = size.unwrap_or(match previous {
        Some(p) if !p.auto_height => PageDims {
            width: p.width,
            height: p.height,
        },
        _ => PageDims {
            width: rules.new_page_width,
            height: rules.new_page_height,
        },
    });
    let add = MarkMutation::AddPage {
        sheet_id: sheet_id.clone(),
        after,
        width: size.width,
        height: size.height,
    };
    Ok(AddPagePlan {
        command: command(
            operation_id,
            dependencies,
            CommandBody::Marks {
                mutations: vec![add],
            },
        ),
        sheet_id,
    })
}

/// `outer` after `inner`.
pub(crate) fn compose(outer: &Affine, inner: &Affine) -> Affine {
    Affine {
        a: outer.a * inner.a + outer.c * inner.b,
        b: outer.b * inner.a + outer.d * inner.b,
        c: outer.a * inner.c + outer.c * inner.d,
        d: outer.b * inner.c + outer.d * inner.d,
        tx: outer.a * inner.tx + outer.c * inner.ty + outer.tx,
        ty: outer.b * inner.tx + outer.d * inner.ty + outer.ty,
    }
}

/// Where `t` puts the point `(x, y)`.
pub(crate) fn apply(t: &Affine, x: f64, y: f64) -> (f64, f64) {
    (t.a * x + t.c * y + t.tx, t.b * x + t.d * y + t.ty)
}

/// Turns each of `sheet_ids` (one named twice, once) by `quarters` quarter turns clockwise (1 clockwise, 2 half, 3 anticlockwise;
/// others wrap). A quarter turn swaps the page's size. Ink turns with the page, keeping its own transform
/// under the turn. A text block or picture stays upright: a block's corner and a picture's centre follow the
/// page, and each keeps its own size. A companion anchor's rectangle turns with the ink it marks.
///
/// The commands to submit, in order, as one undo step: the `Marks` command (`operation_id`: pages, ink and
/// text), then one for the pictures and one for the anchors if the pages have any, under IDs derived from
/// `operation_id`. None for a whole turn. `pages` are the note's, with the heights the turn goes by.
pub(crate) fn plan_rotate_pages(
    note: &State,
    pages: &[PageView],
    sheet_ids: Vec<SheetId>,
    quarters: i32,
    operation_id: OperationId,
) -> CoreResult<Vec<Command>> {
    let turns = quarters.rem_euclid(4);
    if turns == 0 || sheet_ids.is_empty() {
        return Ok(vec![]);
    }
    let (mut mutations, mut dependencies) = (vec![], vec![]);
    let (mut pictures, mut picture_deps) = (vec![], vec![]);
    let (mut anchors, mut anchor_deps) = (vec![], vec![]);
    let mut seen = HashSet::new();
    for sheet_id in sheet_ids.iter().filter(|id| seen.insert(*id)) {
        let p = page(pages, sheet_id)?;
        let (w, h) = (f64::from(p.width), f64::from(p.height));
        let turn = match turns {
            1 => Affine {
                a: 0.0,
                b: 1.0,
                c: -1.0,
                d: 0.0,
                tx: h,
                ty: 0.0,
            },
            2 => Affine {
                a: -1.0,
                b: 0.0,
                c: 0.0,
                d: -1.0,
                tx: w,
                ty: h,
            },
            _ => Affine {
                a: 0.0,
                b: -1.0,
                c: 1.0,
                d: 0.0,
                tx: 0.0,
                ty: w,
            },
        };
        let (width, height) = if turns % 2 == 1 {
            (p.height, p.width)
        } else {
            (p.width, p.height)
        };
        mutations.push(MarkMutation::ResizePage {
            sheet_id: sheet_id.clone(),
            base: operation_base(&p.head.operation_id),
            width,
            height,
        });
        dependencies.push(p.head.operation_id.clone());
        for stroke in note
            .strokes
            .iter()
            .filter(|s| &s.sheet_id == sheet_id && !s.tombstone)
        {
            mutations.push(MarkMutation::TransformStroke {
                mark_id: stroke.id.clone(),
                base: operation_base(&stroke.head.operation_id),
                transform: compose(&turn, &stroke.transform),
            });
            dependencies.push(stroke.head.operation_id.clone());
        }
        for block in note
            .text_blocks
            .iter()
            .filter(|b| &b.sheet_id == sheet_id && !b.tombstone)
        {
            let x = f64::from(block.origin_x) + block.transform.tx;
            let y = f64::from(block.origin_y) + block.transform.ty;
            let (nx, ny) = apply(&turn, x, y);
            let moved = Affine {
                tx: block.transform.tx + nx - x,
                ty: block.transform.ty + ny - y,
                ..block.transform.clone()
            };
            mutations.push(MarkMutation::TransformText {
                mark_id: block.id.clone(),
                base: operation_base(&block.head.operation_id),
                transform: moved,
            });
            dependencies.push(block.head.operation_id.clone());
        }
        for image in note.images.iter().filter(|i| !i.tombstone) {
            let ImagePlacement::Canvas {
                sheet_id: on,
                x,
                y,
                width,
                height,
            } = &image.placement
            else {
                continue;
            };
            if on != sheet_id {
                continue;
            }
            let (cx, cy) = apply(&turn, x + width / 2.0, y + height / 2.0);
            pictures.push(ImageMutation::Move {
                image_id: image.id.clone(),
                base: operation_base(&image.head.operation_id),
                placement: ImagePlacement::Canvas {
                    sheet_id: sheet_id.clone(),
                    x: cx - width / 2.0,
                    y: cy - height / 2.0,
                    width: *width,
                    height: *height,
                },
            });
            picture_deps.push(image.head.operation_id.clone());
            picture_deps.push(creation(note, sheet_id)?);
        }
        for item in note.companion_items.iter().filter(|v| !v.tombstone) {
            let CompanionBody::Anchor {
                target:
                    AnchorTarget::Canvas {
                        sheet_id: on,
                        x,
                        y,
                        width,
                        height,
                    },
            } = &item.body
            else {
                continue;
            };
            if on != sheet_id {
                continue;
            }
            let (x0, y0) = apply(&turn, *x, *y);
            let (x1, y1) = apply(&turn, x + width, y + height);
            anchors.push(CompanionMutation {
                id: item.id.clone(),
                base: operation_base(&item.head.operation_id),
                tombstone: false,
                body: CompanionBody::Anchor {
                    target: AnchorTarget::Canvas {
                        sheet_id: sheet_id.clone(),
                        x: x0.min(x1),
                        y: y0.min(y1),
                        width: (x1 - x0).abs(),
                        height: (y1 - y0).abs(),
                    },
                },
            });
            anchor_deps.push(item.head.operation_id.clone());
            anchor_deps.push(creation(note, sheet_id)?);
        }
    }
    // Pictures need no check: a note holds fewer than one batch takes.
    if mutations.len() > MAX_GESTURE_TARGETS || anchors.len() > MAX_GESTURE_TARGETS {
        return Err(limit("These pages hold too much to turn at once"));
    }
    let mut commands = vec![command(
        operation_id.clone(),
        dependencies,
        CommandBody::Marks { mutations },
    )];
    if !pictures.is_empty() {
        commands.push(command(
            derived_id(&operation_id, "pictures")?,
            picture_deps,
            CommandBody::ImageMarks {
                mutations: pictures,
            },
        ));
    }
    if !anchors.is_empty() {
        commands.push(command(
            derived_id(&operation_id, "anchors")?,
            anchor_deps,
            CommandBody::CompanionMarks { mutations: anchors },
        ));
    }
    Ok(commands)
}
