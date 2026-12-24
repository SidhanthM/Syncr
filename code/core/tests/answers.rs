//! What a note remembers about answers and handwriting, through the public API: one Undo takes each change back, and
//! two devices offline are never refused.
mod common;
use common::*;
use std::sync::Arc;
use syncr_core::*;

fn submit(note: &Note, body: CommandBody, dependencies: Vec<OperationId>) -> OperationId {
    let operation_id: OperationId = new_id().into();
    note.submit(Command {
        operation_id: operation_id.clone(),
        dependencies,
        body,
    })
    .unwrap();
    operation_id
}
/// Undo (or Redo) as the apps make it.
fn history(note: &Note, redo: bool) {
    let s = note.snapshot().unwrap();
    let (target, dependencies) = if redo {
        (s.redo_target, s.redo_dependencies)
    } else {
        (s.undo_target, s.undo_dependencies)
    };
    let target_operation_id = target.expect("a step is offered");
    let body = if redo {
        CommandBody::Redo {
            target_operation_id,
        }
    } else {
        CommandBody::Undo {
            target_operation_id,
        }
    };
    submit(note, body, dependencies);
}
fn items(note: &Note) -> Vec<CompanionItemView> {
    note.snapshot().unwrap().companion_items
}
fn add(body: CompanionBody) -> CompanionMutation {
    CompanionMutation {
        id: new_id().into(),
        base: Base::Absent,
        tombstone: false,
        body,
    }
}
fn write(note: &Note, request: &CreateNoteRequest, text: &str) -> TextBlockView {
    let mark_id: MarkId = new_id().into();
    let text = MarkMutation::AddText {
        mark_id,
        sheet_id: request.first_sheet_id.clone(),
        role: TextRole::Document,
        origin_x: 0.0,
        origin_y: 0.0,
        width: 1400.0,
        text: text.into(),
        style: TextStyle {
            size: BrushSize::Medium,
            colour: InkColour::Ink,
        },
    };
    note.submit(marks(vec![text], vec![request.operation_id.clone()]))
        .unwrap();
    note.snapshot().unwrap().text_blocks[0].clone()
}
/// An answer Syncr began by itself: its words on the first five bytes. The anchor's ID.
fn answer(note: &Note, block: &TextBlockView) -> MarkId {
    let anchor = add(CompanionBody::Anchor {
        target: AnchorTarget::Text {
            block_id: block.id.clone(),
            start: 0,
            end: 5,
            detached: false,
        },
        began: Some(Began::Sum),
    });
    let anchor_id = anchor.id.clone();
    let words = add(CompanionBody::MarginNote {
        anchor_id: anchor_id.clone(),
        kind: MarginKind::Explanation,
        text: "Because.".into(),
        reader: "Editor".into(),
        state: MarginState::Open,
        sources: vec![],
    });
    note.submit_agent(Command {
        operation_id: new_id().into(),
        dependencies: vec![block.head.operation_id.clone()],
        body: CommandBody::CompanionMarks {
            mutations: vec![anchor, words],
        },
    })
    .unwrap();
    anchor_id
}
fn stand(note: &Note, anchor: &MarkId, to: StandTo) {
    note.submit(stand_command(items(note), anchor.clone(), to).unwrap())
        .unwrap();
}
fn dragged(block: &TextBlockView) -> StandTo {
    StandTo::Aside {
        words: Some(StandWords {
            block_id: block.id.clone(),
            block_head: block.head.operation_id.clone(),
            start: 0,
            end: 12,
        }),
        side: AsideSide::Right,
        x: 30.0,
        y: 4.0,
    }
}
fn answers(note: &Note) -> Vec<(usize, Standing)> {
    companion_answers(items(note))
        .into_iter()
        .map(|a| (a.words.len(), a.stand))
        .collect()
}

#[test]
fn plain_undo_takes_back_a_fold_a_drag_and_a_removal_of_an_answer_syncr_began() {
    let (_root, _library, request, note) = new_note("n");
    let block = write(&note, &request, "A hash table");
    let anchor = answer(&note, &block);
    assert_eq!(answers(&note), [(1, Standing::InText)]);

    stand(&note, &anchor, StandTo::Folded);
    assert_eq!(answers(&note), [(1, Standing::Folded)]);
    history(&note, false);
    assert_eq!(answers(&note), [(1, Standing::InText)]);
    history(&note, true);
    assert_eq!(answers(&note), [(1, Standing::Folded)]);

    stand(&note, &anchor, dragged(&block));
    assert!(matches!(
        answers(&note)[0].1,
        Standing::Aside { by: Some(_), .. }
    ));
    history(&note, false);
    assert_eq!(answers(&note), [(1, Standing::Folded)]);

    // x, as the owner: the words go.
    let words = items(&note)
        .into_iter()
        .find(|v| !v.tombstone && matches!(v.body, CompanionBody::MarginNote { .. }))
        .unwrap();
    let gone = CompanionMutation {
        id: words.id,
        base: base(&words.head.operation_id),
        tombstone: true,
        body: words.body,
    };
    submit(
        &note,
        CommandBody::CompanionMarks {
            mutations: vec![gone],
        },
        vec![words.head.operation_id],
    );
    assert_eq!(answers(&note), []);
    history(&note, false);
    assert_eq!(answers(&note), [(1, Standing::Folded)]);
}

#[test]
fn one_device_folds_and_the_other_drags_while_apart_and_the_newer_stands() {
    let (mac_root, _mac_library, request, mac) = new_note("n");
    let block = write(&mac, &request, "A hash table");
    let anchor = answer(&mac, &block);
    let copy = |from: &Note, to: &std::path::Path| {
        let file = path(&to.join(new_id()));
        from.export_copy(file.clone()).unwrap();
        file
    };
    let phone_root = tempfile::tempdir().unwrap();
    let phone_library = open_library(path(phone_root.path())).unwrap();
    phone_library
        .install_copy(copy(&mac, mac_root.path()))
        .unwrap();
    let phone: Arc<Note> = phone_library.open_note(request.note_id.clone()).unwrap();
    assert_eq!(companion_answers(items(&phone))[0].began, Some(Began::Sum));

    stand(&mac, &anchor, StandTo::Folded);
    stand(&phone, &anchor, dragged(&block));
    let report = mac.merge_copy(copy(&phone, phone_root.path())).unwrap();
    assert!(report.rejected.is_empty(), "{:?}", report.rejected);
    let report = phone.merge_copy(copy(&mac, mac_root.path())).unwrap();
    assert!(report.rejected.is_empty(), "{:?}", report.rejected);
    assert_eq!(answers(&mac), answers(&phone));
    assert!(matches!(answers(&mac)[0].1, Standing::Aside { .. }));
    assert_eq!(companion_answers(items(&mac))[0].began, Some(Began::Sum));

    // A later write of the anchor that says nothing about it keeps why it began.
    let held = items(&phone).into_iter().find(|v| v.id == anchor).unwrap();
    let CompanionBody::Anchor { target, .. } = held.body else {
        panic!()
    };
    let again = CompanionMutation {
        id: held.id,
        base: base(&held.head.operation_id),
        tombstone: false,
        body: CompanionBody::Anchor {
            target,
            began: None,
        },
    };
    phone
        .submit(Command {
            operation_id: new_id().into(),
            dependencies: vec![held.head.operation_id, block.head.operation_id.clone()],
            body: CommandBody::CompanionMarks {
                mutations: vec![again],
            },
        })
        .unwrap();
    assert_eq!(companion_answers(items(&phone))[0].began, Some(Began::Sum));
}

#[test]
fn one_undo_takes_a_stroke_and_what_ties_it_to_its_words() {
    let (_root, _library, request, note) = new_note("n");
    let block = write(&note, &request, "A hash table");
    let stroke: MarkId = new_id().into();
    let records = ink_home(InkHomeInput {
        column_left: 100.0,
        column_right: 1500.0,
        block_id: block.id.clone(),
        paragraphs: vec![InkParagraph {
            start: 0,
            end: 12,
            top: 260.0,
            bottom: 317.0,
            words: vec![InkWord {
                start: 0,
                end: 12,
                rect: SketchRect {
                    x: 100.0,
                    y: 260.0,
                    width: 300.0,
                    height: 57.0,
                },
            }],
        }],
        held: vec![],
        strokes: vec![InkDrawn {
            stroke: stroke.clone(),
            bounds: SketchRect {
                x: 500.0,
                y: 400.0,
                width: 200.0,
                height: 100.0,
            },
            dx: 0.0,
            dy: 0.0,
        }],
        items: 0,
    });
    let mut mutations = vec![MarkMutation::AddStroke {
        mark_id: stroke.clone(),
        sheet_id: request.first_sheet_id.clone(),
        samples: blob(),
        brush: brush(),
    }];
    mutations.extend(
        records
            .into_iter()
            .map(|mutation| MarkMutation::SetCompanionItem { mutation }),
    );
    note.submit(marks(
        mutations,
        vec![
            request.operation_id.clone(),
            block.head.operation_id.clone(),
        ],
    ))
    .unwrap();
    let ties = ink_ties(items(&note));
    assert_eq!((ties.len(), &ties[0].stroke, ties[0].at), (1, &stroke, 12));
    // The phone's Undo refuses a step that depends on text: this one does not.
    let s = note.snapshot().unwrap();
    assert!(!s.undo_dependencies.contains(&block.head.operation_id));
    history(&note, false);
    assert!(ink_ties(items(&note)).is_empty());
    assert!(note.snapshot().unwrap().strokes.iter().all(|v| v.tombstone));
    history(&note, true);
    assert_eq!(ink_ties(items(&note)), ties);
}
