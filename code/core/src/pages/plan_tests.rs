//! The add-a-page and rotate-a-page plans: built from a snapshot, committed by the core.
use crate::{
    test_support::{base, brush, new_note},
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
fn marks(deps: Vec<OperationId>, mutations: Vec<MarkMutation>) -> Command {
    Command {
        operation_id: new_id().into(),
        dependencies: deps,
        body: CommandBody::Marks { mutations },
    }
}
fn add(d: &Device, slot: PageSlot, size: Option<PageDims>) -> SheetId {
    let snapshot = d.note.snapshot().unwrap();
    let plan = plan_add_page(snapshot, slot, size, new_id().into(), new_id().into()).unwrap();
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
fn a_page_after_the_old_page_is_a4_and_after_a_sized_page_is_its_size() {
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
    let snap = d.note.snapshot().unwrap();
    let plan = plan_add_page(
        snap.clone(),
        PageSlot::After {
            sheet_id: second.clone(),
        },
        None,
        "op".into(),
        "new".into(),
    )
    .unwrap();
    let mut want = vec![creation(&d, &d.first), creation(&d, &second)];
    want.sort();
    assert_eq!(plan.command.dependencies, want);
    assert_eq!(plan.sheet_id.as_str(), "new");
    assert_eq!(plan.command.operation_id.as_str(), "op");
    // After the first sheet itself: one dependency, not two.
    let one = plan_add_page(
        snap.clone(),
        PageSlot::After {
            sheet_id: d.first.clone(),
        },
        None,
        "op".into(),
        "n".into(),
    )
    .unwrap();
    assert_eq!(one.command.dependencies, [creation(&d, &d.first)]);
    // First: only the first sheet.
    let first =
        plan_add_page(snap.clone(), PageSlot::First, None, "op".into(), "n".into()).unwrap();
    assert_eq!(first.command.dependencies, [creation(&d, &d.first)]);
    let Err(CoreError::InvalidInput { detail, .. }) = plan_add_page(
        snap,
        PageSlot::After {
            sheet_id: "nope".into(),
        },
        None,
        "op".into(),
        "n".into(),
    ) else {
        panic!("a missing page was added after")
    };
    assert_eq!(detail, "That page no longer exists.");
}

fn ink_and_text(d: &Device, sheet: &SheetId) -> (MarkId, MarkId) {
    let stroke: MarkId = new_id().into();
    let text: MarkId = new_id().into();
    let samples = encode_samples(SampleChannels {
        x: vec![10.0, 20.0],
        y: vec![30.0, 31.0],
        pressure: vec![0.5, 0.6],
        elapsed_ms: vec![0, 4],
        tilt: None,
        orientation: None,
    })
    .unwrap();
    d.note
        .submit(marks(
            vec![creation(d, sheet)],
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
            vec![head.clone()],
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
    let command = plan_rotate_pages(
        d.note.snapshot().unwrap(),
        vec![page.clone()],
        1,
        new_id().into(),
    )
    .unwrap()
    .unwrap();
    d.note.submit(command).unwrap();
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
    let before = d.note.snapshot().unwrap();
    assert!(
        plan_rotate_pages(before.clone(), vec![page.clone()], 0, new_id().into())
            .unwrap()
            .is_none()
    );
    assert!(
        plan_rotate_pages(before.clone(), vec![page.clone()], 4, new_id().into())
            .unwrap()
            .is_none()
    );
    assert!(
        plan_rotate_pages(before.clone(), vec![page.clone()], -4, new_id().into())
            .unwrap()
            .is_none()
    );
    let same = |a: Option<Command>, b: Option<Command>| {
        let (a, b) = (a.unwrap(), b.unwrap());
        assert_eq!((a.dependencies, a.body), (b.dependencies, b.body));
    };
    same(
        plan_rotate_pages(before.clone(), vec![page.clone()], 3, "x".into()).unwrap(),
        plan_rotate_pages(before.clone(), vec![page.clone()], -1, "x".into()).unwrap(),
    );
    same(
        plan_rotate_pages(before.clone(), vec![page.clone()], 1, "x".into()).unwrap(),
        plan_rotate_pages(before.clone(), vec![page.clone()], 5, "x".into()).unwrap(),
    );
    for _ in 0..4 {
        let c = plan_rotate_pages(
            d.note.snapshot().unwrap(),
            vec![page.clone()],
            1,
            new_id().into(),
        )
        .unwrap()
        .unwrap();
        d.note.submit(c).unwrap();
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
    let c = plan_rotate_pages(
        d.note.snapshot().unwrap(),
        vec![a.clone(), b.clone()],
        2,
        new_id().into(),
    )
    .unwrap()
    .unwrap();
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
    let Err(CoreError::InvalidInput { detail, .. }) = plan_rotate_pages(
        d.note.snapshot().unwrap(),
        vec!["nope".into()],
        1,
        new_id().into(),
    ) else {
        panic!("a missing page turned")
    };
    assert_eq!(detail, "That page no longer exists.");
}
