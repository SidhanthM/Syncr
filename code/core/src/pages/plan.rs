//! The commands behind "add a page after this one" and "rotate this page" (deepen link v2, part G),
//! composed once from a note snapshot for both apps. Each is one `Marks` command, so a page action and the
//! content moves it needs are one undo step. The operations are of today's kinds; nothing stored changes.
use crate::{error::invalid, *};

const GONE: &str = "That page no longer exists.";

fn live(note: &NoteSnapshot) -> impl Iterator<Item = &PageView> {
    note.pages.iter().filter(|p| !p.tombstone)
}

fn page<'a>(note: &'a NoteSnapshot, sheet_id: &SheetId) -> CoreResult<&'a PageView> {
    live(note)
        .find(|p| p.sheet_id == *sheet_id)
        .ok_or_else(|| invalid(GONE))
}

fn creation(note: &NoteSnapshot, sheet_id: &SheetId) -> CoreResult<OperationId> {
    note.sheets
        .iter()
        .find(|s| s.id == *sheet_id)
        .map(|s| s.creation_operation_id.clone())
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
    mutations: Vec<MarkMutation>,
) -> Command {
    dependencies.sort();
    dependencies.dedup();
    Command {
        operation_id,
        dependencies,
        body: CommandBody::Marks { mutations },
    }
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
#[uniffi::export]
pub fn plan_add_page(
    note: NoteSnapshot,
    slot: PageSlot,
    size: Option<PageDims>,
    operation_id: OperationId,
    sheet_id: SheetId,
) -> CoreResult<AddPagePlan> {
    let after: Option<SheetId> = match slot {
        PageSlot::First => None,
        PageSlot::Last => Some(
            live(&note)
                .last()
                .ok_or_else(|| invalid(GONE))?
                .sheet_id
                .clone(),
        ),
        PageSlot::After { sheet_id } => Some(sheet_id),
    };
    let first = note.sheets.first().ok_or_else(|| invalid(GONE))?;
    let mut dependencies = vec![first.creation_operation_id.clone()];
    let previous = match &after {
        Some(id) => {
            dependencies.push(creation(&note, id)?);
            live(&note).find(|p| &p.sheet_id == id)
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
        command: command(operation_id, dependencies, vec![add]),
        sheet_id,
    })
}

/// `outer` after `inner`.
fn compose(outer: &Affine, inner: &Affine) -> Affine {
    Affine {
        a: outer.a * inner.a + outer.c * inner.b,
        b: outer.b * inner.a + outer.d * inner.b,
        c: outer.a * inner.c + outer.c * inner.d,
        d: outer.b * inner.c + outer.d * inner.d,
        tx: outer.a * inner.tx + outer.c * inner.ty + outer.tx,
        ty: outer.b * inner.tx + outer.d * inner.ty + outer.ty,
    }
}

/// Turns each of `sheet_ids` by `quarters` quarter turns clockwise (1 clockwise, 2 half, 3 anticlockwise;
/// others wrap). A quarter turn swaps the page's size. Ink turns with the page, keeping its own transform
/// under the turn. A text block stays upright: only its corner follows the page, and its own scale and
/// rotation are kept. None when the turn is a whole one.
#[uniffi::export]
pub fn plan_rotate_pages(
    note: NoteSnapshot,
    sheet_ids: Vec<SheetId>,
    quarters: i32,
    operation_id: OperationId,
) -> CoreResult<Option<Command>> {
    let turns = quarters.rem_euclid(4);
    if turns == 0 {
        return Ok(None);
    }
    let mut mutations = vec![];
    let mut dependencies = vec![];
    for sheet_id in &sheet_ids {
        let p = page(&note, sheet_id)?;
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
            let (nx, ny) = (
                turn.a * x + turn.c * y + turn.tx,
                turn.b * x + turn.d * y + turn.ty,
            );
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
    }
    Ok(Some(command(operation_id, dependencies, mutations)))
}
