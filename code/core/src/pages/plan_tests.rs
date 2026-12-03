//! The add-a-page and rotate-a-page plans: built from an open note, committed by the core.
use crate::{
    test_support::{
        base,
        ink::{blob, brush},
        marks, new_note, png,
    },
    *,
};
use std::sync::Arc;

struct Device {
    _root: tempfile::TempDir,
    note: Arc<Note>,
    first: SheetId,
}
fn create() -> Device {
    let (root, _, request, note) = new_note("Plans", NoteKind::Note);
    Device {
        _root: root,
        note,
        first: request.first_sheet_id,
    }
}
fn add(d: &Device, slot: PageSlot, size: Option<PageDims>) -> SheetId {
    let plan = d
        .note
        .plan_add_page(slot, size, new_id().into(), new_id().into())
        .unwrap();
    d.note.submit(plan.command).unwrap();
    plan.sheet_id
}
fn live(d: &Device) -> Vec<(SheetId, f32, f32, bool)> {
    d.note
        .snapshot()
        .unwrap()
        .pages
        .iter()
        .filter(|p| !p.tombstone)
        .map(|p| (p.sheet_id.clone(), p.width, p.height, p.auto_height))
        .collect()
}
fn creation(d: &Device, sheet: &SheetId) -> OperationId {
    let snap = d.note.snapshot().unwrap();
    snap.sheets
        .iter()
        .find(|s| s.id == *sheet)
        .unwrap()
        .creation_operation_id
        .clone()
}
fn near(a: f64, b: f64) -> bool {
    (a - b).abs() < 1e-3
}

#[test]
fn a_page_after_the_auto_page_is_a4_and_after_a_sized_page_is_its_size() {
    let d = create();
    let rules = page_rules();
    let second = add(
        &d,
        PageSlot::After {
            sheet_id: d.first.clone(),
        },
        None,
    );
    let pages = live(&d);
    assert_eq!(
        pages.iter().map(|p| p.0.clone()).collect::<Vec<_>>(),
        [d.first.clone(), second.clone()]
    );
    assert_eq!(
        (pages[1].1, pages[1].2),
        (rules.new_page_width, rules.new_page_height)
    );
    assert!(pages[0].3 && !pages[1].3);
    // After a sized page: its own size, here wide.
    let wide = add(
        &d,
        PageSlot::After {
            sheet_id: second.clone(),
        },
        Some(PageDims {
            width: 2000.0,
            height: 900.0,
        }),
    );
    let third = add(
        &d,
        PageSlot::After {
            sheet_id: wide.clone(),
        },
        None,
    );
    let size = |id: &SheetId| {
        live(&d)
            .into_iter()
            .find(|p| p.0 == *id)
            .map(|p| (p.1, p.2))
            .unwrap()
    };
    assert_eq!(size(&third), (2000.0, 900.0));
}

#[test]
fn slots_first_last_and_after_place_the_page() {
    let d = create();
    let b = add(&d, PageSlot::Last, None);
    let c = add(&d, PageSlot::Last, None);
    let a = add(
        &d,
        PageSlot::First,
        Some(PageDims {
            width: 800.0,
            height: 800.0,
        }),
    );
    let m = add(
        &d,
        PageSlot::After {
            sheet_id: b.clone(),
        },
        None,
    );
    let ids: Vec<SheetId> = live(&d).into_iter().map(|p| p.0).collect();
    assert_eq!(ids, [a, d.first.clone(), b, m, c]);
}

#[test]
fn an_add_depends_on_the_first_sheet_and_the_one_it_follows_and_refuses_a_missing_page() {
    let d = create();
    let second = add(&d, PageSlot::Last, None);
    let add = |slot, operation: &str, sheet: &str| {
        d.note
            .plan_add_page(slot, None, operation.into(), sheet.into())
    };
    let after = |id: &SheetId| PageSlot::After {
        sheet_id: id.clone(),
    };
    let plan = add(after(&second), "op", "new").unwrap();
    let mut want = vec![creation(&d, &d.first), creation(&d, &second)];
    want.sort();
    assert_eq!(plan.command.dependencies, want);
    assert_eq!(plan.sheet_id.as_str(), "new");
    assert_eq!(plan.command.operation_id.as_str(), "op");
    // After the first sheet itself: one dependency, not two.
    let one = add(after(&d.first), "op", "n").unwrap();
    assert_eq!(one.command.dependencies, [creation(&d, &d.first)]);
    // First: only the first sheet.
    let first = add(PageSlot::First, "op", "n").unwrap();
    assert_eq!(first.command.dependencies, [creation(&d, &d.first)]);
    let Err(CoreError::InvalidInput { detail, .. }) = add(after(&"nope".into()), "op", "n") else {
        panic!("a missing page was added after")
    };
    assert_eq!(detail, "That page no longer exists.");
}

/// Plans a turn and submits every command of it.
fn turn(d: &Device, sheets: &[&SheetId], quarters: i32) {
    let sheets = sheets.iter().map(|s| (*s).clone()).collect();
    for command in d
        .note
        .plan_rotate_pages(sheets, quarters, new_id().into())
        .unwrap()
    {
        d.note.submit(command).unwrap();
    }
}

fn ink_and_text(d: &Device, sheet: &SheetId) -> (MarkId, MarkId) {
    let stroke: MarkId = new_id().into();
    let text: MarkId = new_id().into();
    let samples = blob(&[(10.0, 30.0, 0.5, 0), (20.0, 31.0, 0.6, 4)]);
    d.note
        .submit(marks(
            vec![
                MarkMutation::AddStroke {
                    mark_id: stroke.clone(),
                    sheet_id: sheet.clone(),
                    samples,
                    brush: brush(),
                },
                MarkMutation::AddText {
                    mark_id: text.clone(),
                    sheet_id: sheet.clone(),
                    role: TextRole::Free,
                    origin_x: 100.0,
                    origin_y: 50.0,
                    width: 400.0,
                    text: "hello".into(),
                    style: TextStyle {
                        size: BrushSize::Medium,
                        colour: InkColour::Ink,
                    },
                },
            ],
            vec![creation(d, sheet)],
        ))
        .unwrap();
    // The block carries a scale and a shift of its own.
    let head = d
        .note
        .snapshot()
        .unwrap()
        .text_blocks
        .iter()
        .find(|b| b.id == text)
        .unwrap()
        .head
        .operation_id
        .clone();
    d.note
        .submit(marks(
            vec![MarkMutation::TransformText {
                mark_id: text.clone(),
                base: base(&head),
                transform: Affine {
                    a: 2.0,
                    b: 0.0,
                    c: 0.0,
                    d: 2.0,
                    tx: 10.0,
                    ty: 20.0,
                },
            }],
            vec![head.clone()],
        ))
        .unwrap();
    (stroke, text)
}

#[test]
fn a_quarter_turn_swaps_the_page_turns_the_ink_and_moves_only_the_corner_of_a_text_block() {
    let d = create();
    let page = add(
        &d,
        PageSlot::Last,
        Some(PageDims {
            width: 1600.0,
            height: 2262.9,
        }),
    );
    let (stroke, text) = ink_and_text(&d, &page);
    turn(&d, &[&page], 1);
    let snap = d.note.snapshot().unwrap();
    let p = snap.pages.iter().find(|p| p.sheet_id == page).unwrap();
    assert_eq!((p.width, p.height), (2262.9, 1600.0));
    // Clockwise: (x, y) goes to (height - y, x). The stroke started with the identity.
    let t = &snap
        .strokes
        .iter()
        .find(|s| s.id == stroke)
        .unwrap()
        .transform;
    assert_eq!((t.a, t.b, t.c, t.d), (0.0, 1.0, -1.0, 0.0));
    assert!(near(t.tx, 2262.9f32 as f64) && near(t.ty, 0.0), "{t:?}");
    // The block keeps its scale; its corner (110, 70) lands at (2262.9 - 70, 110).
    let b = snap.text_blocks.iter().find(|b| b.id == text).unwrap();
    assert_eq!(
        (b.transform.a, b.transform.b, b.transform.c, b.transform.d),
        (2.0, 0.0, 0.0, 2.0)
    );
    assert!(
        near(
            f64::from(b.origin_x) + b.transform.tx,
            2262.9f32 as f64 - 70.0
        ),
        "{:?}",
        b.transform
    );
    assert!(
        near(f64::from(b.origin_y) + b.transform.ty, 110.0),
        "{:?}",
        b.transform
    );
}

#[test]
fn turns_wrap_a_whole_turn_is_nothing_and_four_quarters_come_home() {
    let d = create();
    let page = add(
        &d,
        PageSlot::Last,
        Some(PageDims {
            width: 1600.0,
            height: 2262.9,
        }),
    );
    let (stroke, text) = ink_and_text(&d, &page);
    let plan = |quarters, operation: &str| {
        d.note
            .plan_rotate_pages(vec![page.clone()], quarters, operation.into())
            .unwrap()
    };
    for whole in [0, 4, -4] {
        assert!(plan(whole, "x").is_empty(), "{whole}");
    }
    let same = |a: Vec<Command>, b: Vec<Command>| {
        assert_eq!((a.len(), b.len()), (1, 1));
        assert_eq!(
            (&a[0].dependencies, &a[0].body),
            (&b[0].dependencies, &b[0].body)
        );
    };
    same(plan(3, "x"), plan(-1, "x"));
    same(plan(1, "x"), plan(5, "x"));
    for _ in 0..4 {
        turn(&d, &[&page], 1);
    }
    let snap = d.note.snapshot().unwrap();
    let p = snap.pages.iter().find(|p| p.sheet_id == page).unwrap();
    assert_eq!((p.width, p.height), (1600.0, 2262.9));
    let t = &snap
        .strokes
        .iter()
        .find(|s| s.id == stroke)
        .unwrap()
        .transform;
    assert!(
        near(t.a, 1.0)
            && near(t.b, 0.0)
            && near(t.c, 0.0)
            && near(t.d, 1.0)
            && near(t.tx, 0.0)
            && near(t.ty, 0.0),
        "{t:?}"
    );
    let b = snap.text_blocks.iter().find(|b| b.id == text).unwrap();
    assert!(
        near(b.transform.tx, 10.0) && near(b.transform.ty, 20.0) && b.transform.a == 2.0,
        "{:?}",
        b.transform
    );
}

#[test]
fn a_rotation_is_one_undo_step_and_several_pages_turn_in_one_command() {
    let d = create();
    let a = add(
        &d,
        PageSlot::Last,
        Some(PageDims {
            width: 1000.0,
            height: 1500.0,
        }),
    );
    let b = add(
        &d,
        PageSlot::Last,
        Some(PageDims {
            width: 800.0,
            height: 1200.0,
        }),
    );
    let mut commands = d
        .note
        .plan_rotate_pages(vec![a.clone(), b.clone()], 2, new_id().into())
        .unwrap();
    assert_eq!(commands.len(), 1);
    let c = commands.remove(0);
    let CommandBody::Marks { mutations } = &c.body else {
        panic!()
    };
    assert_eq!(mutations.len(), 2);
    d.note.submit(c).unwrap();
    let size = |id: &SheetId| {
        live(&d)
            .into_iter()
            .find(|p| p.0 == *id)
            .map(|p| (p.1, p.2))
            .unwrap()
    };
    assert_eq!((size(&a), size(&b)), ((1000.0, 1500.0), (800.0, 1200.0)));
    let snap = d.note.snapshot().unwrap();
    d.note
        .submit(Command {
            operation_id: new_id().into(),
            dependencies: snap.undo_dependencies.clone(),
            body: CommandBody::Undo {
                target_operation_id: snap.undo_target.clone().unwrap(),
            },
        })
        .unwrap();
    // One undo put both pages back (a half turn keeps the size, so check the stroke-free heads moved on).
    let after = d.note.snapshot().unwrap();
    assert_ne!(after.undo_target, snap.undo_target);
    assert_eq!(after.redo_target, snap.undo_target);
    let Err(CoreError::InvalidInput { detail, .. }) =
        d.note
            .plan_rotate_pages(vec!["nope".into()], 1, new_id().into())
    else {
        panic!("a missing page turned")
    };
    assert_eq!(detail, "That page no longer exists.");
}

#[test]
fn a_turn_moves_the_pictures_and_anchors_of_a_page_in_commands_of_their_own() {
    let d = create();
    let page = add(
        &d,
        PageSlot::Last,
        Some(PageDims {
            width: 1000.0,
            height: 2000.0,
        }),
    );
    let (anchor, picture): (MarkId, MarkId) = (new_id().into(), new_id().into());
    let target = |x, y, width, height| AnchorTarget::Canvas {
        sheet_id: page.clone(),
        x,
        y,
        width,
        height,
    };
    let place = |x, y, width, height| ImagePlacement::Canvas {
        sheet_id: page.clone(),
        x,
        y,
        width,
        height,
    };
    d.note
        .submit(Command {
            operation_id: new_id().into(),
            dependencies: vec![creation(&d, &page)],
            body: CommandBody::CompanionMarks {
                mutations: vec![CompanionMutation {
                    id: anchor.clone(),
                    base: Base::Absent,
                    tombstone: false,
                    body: CompanionBody::Anchor {
                        target: target(100.0, 200.0, 300.0, 50.0),
                    },
                }],
            },
        })
        .unwrap();
    d.note
        .submit(Command {
            operation_id: new_id().into(),
            dependencies: vec![creation(&d, &page)],
            body: CommandBody::ImageMarks {
                mutations: vec![ImageMutation::Add {
                    image_id: picture.clone(),
                    bytes: png(),
                    media_type: ImageMediaType::Png,
                    pixel_width: 1,
                    pixel_height: 1,
                    placement: place(100.0, 200.0, 300.0, 50.0),
                }],
            },
        })
        .unwrap();
    // A page named twice turns once, and the same plan names the same commands.
    let operation: OperationId = new_id().into();
    let plan = |sheets| {
        d.note
            .plan_rotate_pages(sheets, 1, operation.clone())
            .unwrap()
    };
    let commands = plan(vec![page.clone(), page.clone()]);
    assert_eq!(commands, plan(vec![page.clone()]));
    assert_eq!(commands.len(), 3);
    for command in commands {
        d.note.submit(command).unwrap();
    }
    let snap = d.note.snapshot().unwrap();
    // Clockwise on a page 2000 tall: (x, y) goes to (2000 - y, x). The anchor turns; the picture only follows.
    assert_eq!(
        snap.companion_items
            .iter()
            .find(|v| v.id == anchor)
            .unwrap()
            .body,
        CompanionBody::Anchor {
            target: target(1750.0, 100.0, 50.0, 300.0)
        }
    );
    assert_eq!(
        snap.images
            .iter()
            .find(|v| v.id == picture)
            .unwrap()
            .placement,
        place(1625.0, 225.0, 300.0, 50.0)
    );
}

#[test]
fn turning_the_auto_page_goes_by_the_height_its_content_gives_it() {
    let d = create();
    d.note
        .submit(marks(
            vec![MarkMutation::AddStroke {
                mark_id: new_id().into(),
                sheet_id: d.first.clone(),
                samples: blob(&[(10.0, 5000.0, 0.5, 0), (20.0, 5001.0, 0.6, 4)]),
                brush: brush(),
            }],
            vec![creation(&d, &d.first)],
        ))
        .unwrap();
    let before = live(&d).remove(0);
    assert!(before.3 && before.2 > 5000.0);
    turn(&d, &[&d.first], 1);
    let after = live(&d).remove(0);
    assert_eq!((after.1, after.2, after.3), (before.2, before.1, false));
}
