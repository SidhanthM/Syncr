use crate::{test_support::new_note, *};
use std::sync::Arc;

fn setup() -> (
    tempfile::TempDir,
    Arc<SyncrLibrary>,
    Arc<Note>,
    CreateNoteRequest,
    MarkId,
) {
    let (root, lib, r, note) = new_note("Companion", NoteKind::Note);
    let block: MarkId = new_id().into();
    note.submit(Command {
        operation_id: new_id().into(),
        dependencies: vec![r.operation_id.clone()],
        body: CommandBody::Marks {
            mutations: vec![MarkMutation::AddText {
                mark_id: block.clone(),
                sheet_id: r.first_sheet_id.clone(),
                role: TextRole::Document,
                origin_x: 0.0,
                origin_y: 0.0,
                width: 1400.0,
                text: "Above.\nA cache is always fresh.\nBelow.".into(),
                style: TextStyle {
                    size: BrushSize::Medium,
                    colour: InkColour::Ink,
                },
            }],
        },
    })
    .unwrap();
    (root, lib, note, r, block)
}
fn command(mutations: Vec<CompanionMutation>, deps: Vec<OperationId>) -> Command {
    Command {
        operation_id: new_id().into(),
        dependencies: deps,
        body: CommandBody::CompanionMarks { mutations },
    }
}
fn anchor(block: &MarkId, id: &MarkId) -> CompanionMutation {
    CompanionMutation {
        id: id.clone(),
        base: Base::Absent,
        tombstone: false,
        body: CompanionBody::Anchor {
            target: AnchorTarget::Text {
                block_id: block.clone(),
                start: 7,
                end: 31,
                detached: false,
            },
            began: None,
        },
    }
}
fn margin(id: &MarkId, a: &MarkId) -> CompanionMutation {
    CompanionMutation {
        id: id.clone(),
        base: Base::Absent,
        tombstone: false,
        body: CompanionBody::MarginNote {
            anchor_id: a.clone(),
            kind: MarginKind::Flag,
            text: "How is this invalidated?".into(),
            reader: "Staff engineer".into(),
            state: MarginState::Pinned,
            sources: vec![],
        },
    }
}
fn splice(note: &Note, block: &MarkId, offset: u32, delete: u32, insert: &str) {
    let b = note
        .snapshot()
        .unwrap()
        .text_blocks
        .into_iter()
        .find(|b| b.id == *block)
        .unwrap();
    note.submit(Command {
        operation_id: new_id().into(),
        dependencies: vec![b.head.operation_id.clone()],
        body: CommandBody::Marks {
            mutations: vec![MarkMutation::SpliceText {
                mark_id: block.clone(),
                base: Base::Operation {
                    operation_id: b.head.operation_id,
                },
                offset,
                delete,
                insert: insert.into(),
            }],
        },
    })
    .unwrap();
}
fn agent_undo(note: &Note, redo: bool) {
    let s = note.agent_snapshot().unwrap();
    note.submit_agent(Command {
        operation_id: new_id().into(),
        dependencies: if redo {
            s.redo_dependencies
        } else {
            s.undo_dependencies
        },
        body: if redo {
            CommandBody::Redo {
                target_operation_id: s.redo_target.unwrap(),
            }
        } else {
            CommandBody::Undo {
                target_operation_id: s.undo_target.unwrap(),
            }
        },
    })
    .unwrap();
}
#[test]
fn anchors_follow_splices_and_agent_history_is_separate() {
    let (_root, _lib, note, _r, block) = setup();
    let a: MarkId = new_id().into();
    let m: MarkId = new_id().into();
    let user_target = note.snapshot().unwrap().undo_target;
    let c = command(
        vec![anchor(&block, &a), margin(&m, &a)],
        vec![
            note.snapshot().unwrap().text_blocks[0]
                .head
                .operation_id
                .clone(),
        ],
    );
    note.submit_agent(c.clone()).unwrap();
    assert!(note.submit_agent(c).unwrap().duplicate);
    assert_eq!(note.snapshot().unwrap().undo_target, user_target);
    assert_ne!(
        note.agent_author_id(),
        note.snapshot().unwrap().text_blocks[0].author_id
    );
    splice(&note, &block, 0, 0, "new\n");
    assert!(matches!(
        &note.snapshot().unwrap().companion_items[0].body,
        CompanionBody::Anchor {
            target: AnchorTarget::Text {
                start: 11,
                end: 35,
                detached: false,
                ..
            },
            ..
        }
    ));
    agent_undo(&note, false);
    assert!(
        note.snapshot()
            .unwrap()
            .companion_items
            .iter()
            .all(|v| v.tombstone)
    );
    agent_undo(&note, true);
    assert!(matches!(
        &note.snapshot().unwrap().companion_items[0].body,
        CompanionBody::Anchor {
            target: AnchorTarget::Text { start: 11, .. },
            ..
        }
    ));
    splice(&note, &block, 11, 24, "");
    assert!(matches!(
        &note.snapshot().unwrap().companion_items[0].body,
        CompanionBody::Anchor {
            target: AnchorTarget::Text {
                start: 11,
                end: 11,
                detached: true,
                ..
            },
            ..
        }
    ));
    let s = note.snapshot().unwrap();
    note.submit(Command {
        operation_id: new_id().into(),
        dependencies: s.undo_dependencies,
        body: CommandBody::Undo {
            target_operation_id: s.undo_target.unwrap(),
        },
    })
    .unwrap();
    assert!(matches!(
        &note.snapshot().unwrap().companion_items[0].body,
        CompanionBody::Anchor {
            target: AnchorTarget::Text {
                start: 11,
                end: 35,
                detached: false,
                ..
            },
            ..
        }
    ));
}
#[test]
fn agent_cannot_rewrite_text_and_bad_batches_are_atomic() {
    let (_root, _lib, note, _r, block) = setup();
    let before = note.snapshot().unwrap();
    let b = &before.text_blocks[0];
    assert!(
        note.submit_agent(Command {
            operation_id: new_id().into(),
            dependencies: vec![b.head.operation_id.clone()],
            body: CommandBody::Marks {
                mutations: vec![MarkMutation::SpliceText {
                    mark_id: block.clone(),
                    base: Base::Operation {
                        operation_id: b.head.operation_id.clone()
                    },
                    offset: 0,
                    delete: 0,
                    insert: "write my note".into()
                }]
            }
        })
        .is_err()
    );
    let a: MarkId = new_id().into();
    let mut bad = anchor(&block, &a);
    if let CompanionBody::Anchor {
        target: AnchorTarget::Text { end, .. },
        ..
    } = &mut bad.body
    {
        *end = 999999;
    }
    assert!(
        note.submit_agent(command(vec![bad], vec![b.head.operation_id.clone()]))
            .is_err()
    );
    assert_eq!(note.snapshot().unwrap(), before);
}
#[test]
fn threads_and_settings_survive_restart_and_export() {
    let (root, lib, note, r, block) = setup();
    let a: MarkId = new_id().into();
    let m: MarkId = new_id().into();
    let msg: MarkId = new_id().into();
    let c = command(
        vec![
            anchor(&block, &a),
            margin(&m, &a),
            CompanionMutation {
                id: msg,
                base: Base::Absent,
                tombstone: false,
                body: CompanionBody::ThreadMessage {
                    margin_id: m,
                    order: 0,
                    who: MessageWho::Companion,
                    text: "A durable reply".into(),
                    sources: vec![CompanionSource {
                        title: "Source".into(),
                        url: "https://example.com/source".into(),
                    }],
                },
            },
        ],
        vec![
            note.snapshot().unwrap().text_blocks[0]
                .head
                .operation_id
                .clone(),
        ],
    );
    note.submit_agent(c).unwrap();
    let s = CompanionSettings {
        tell: "Be brutal".into(),
        mode: CompanionMode::ThinksWithYou,
        web: false,
        active_reader: "editor".into(),
        colour: InkColour::Blue,
    };
    note.submit(Command {
        operation_id: new_id().into(),
        dependencies: vec![r.operation_id.clone()],
        body: CommandBody::SetCompanionSettings {
            settings: s.clone(),
            base: Base::Operation {
                operation_id: r.operation_id.clone(),
            },
        },
    })
    .unwrap();
    splice(&note, &block, 0, 0, "x");
    let exported = tempfile::tempdir().unwrap();
    note.export_copy(
        exported
            .path()
            .join(format!("{}.snote", r.note_id))
            .to_str()
            .unwrap()
            .into(),
    )
    .unwrap();
    let snapshot = note.snapshot().unwrap();
    note.close_note().unwrap();
    drop(note);
    drop(lib);
    let lib = open_library(root.path().to_str().unwrap().into()).unwrap();
    let note = lib.open_note(r.note_id.clone()).unwrap();
    assert_eq!(
        note.snapshot().unwrap().companion_items,
        snapshot.companion_items
    );
    assert_eq!(
        note.snapshot()
            .unwrap()
            .companion_settings
            .unwrap()
            .settings,
        s
    );
    let imported = open_library(exported.path().to_str().unwrap().into()).unwrap();
    let n = imported.open_note(r.note_id).unwrap();
    assert_eq!(
        n.snapshot().unwrap().companion_items,
        snapshot.companion_items
    );
}

/// The companion changes only what it wrote, by either command shape; it may still hang new items on the user's.
#[test]
fn agent_cannot_change_another_authors_companion_items() {
    let (_root, _lib, note, _r, block) = setup();
    let (a, m, reply): (MarkId, MarkId, MarkId) =
        (new_id().into(), new_id().into(), new_id().into());
    let message = |id: &MarkId, order, who, text: &str| CompanionMutation {
        id: id.clone(),
        base: Base::Absent,
        tombstone: false,
        body: CompanionBody::ThreadMessage {
            margin_id: m.clone(),
            order,
            who,
            text: text.into(),
            sources: vec![],
        },
    };
    let text_head = note.snapshot().unwrap().text_blocks[0]
        .head
        .operation_id
        .clone();
    note.submit(command(
        vec![
            anchor(&block, &a),
            margin(&m, &a),
            message(&reply, 0, MessageWho::You, "USER WROTE THIS"),
        ],
        vec![text_head.clone()],
    ))
    .unwrap();
    let before = note.snapshot().unwrap();
    let head = before.companion_items[0].head.operation_id.clone();
    let on_item = |id: &MarkId, tombstone, edit: &dyn Fn(&mut CompanionBody)| {
        let mut body = before
            .companion_items
            .iter()
            .find(|v| v.id == *id)
            .unwrap()
            .body
            .clone();
        edit(&mut body);
        CompanionMutation {
            id: id.clone(),
            base: Base::Operation {
                operation_id: head.clone(),
            },
            tombstone,
            body,
        }
    };
    let forged = on_item(&reply, false, &|body| {
        if let CompanionBody::ThreadMessage { text, .. } = body {
            *text = "AGENT FORGED".into();
        }
    });
    let dismissed = on_item(&m, false, &|body| {
        if let CompanionBody::MarginNote { state, .. } = body {
            *state = MarginState::Dismissed;
        }
    });
    let unanchored = on_item(&a, true, &|_| {});
    let deps = vec![head.clone(), text_head];
    for mutation in [forged, dismissed, unanchored] {
        assert!(
            note.submit_agent(command(vec![mutation.clone()], deps.clone()))
                .is_err()
        );
        let by_ink = Command {
            operation_id: new_id().into(),
            dependencies: deps.clone(),
            body: CommandBody::Marks {
                mutations: vec![MarkMutation::SetCompanionItem { mutation }],
            },
        };
        assert!(note.submit_agent(by_ink).is_err());
    }
    assert_eq!(note.snapshot().unwrap(), before);
    let answer: MarkId = new_id().into();
    note.submit_agent(command(
        vec![message(&answer, 1, MessageWho::Companion, "An answer.")],
        deps,
    ))
    .unwrap();
}

/// An item the user removed, by tombstone or by undoing its add, stays the user's: the companion can neither bring it
/// back nor write over it, by either command shape, before or after a reopen.
#[test]
fn agent_cannot_revive_what_the_user_removed() {
    for by_undo in [false, true] {
        let (_root, lib, note, r, block) = setup();
        let a: MarkId = new_id().into();
        let text_head = note.snapshot().unwrap().text_blocks[0]
            .head
            .operation_id
            .clone();
        note.submit(command(vec![anchor(&block, &a)], vec![text_head.clone()]))
            .unwrap();
        let added = note.snapshot().unwrap();
        if by_undo {
            note.submit(Command {
                operation_id: new_id().into(),
                dependencies: added.undo_dependencies.clone(),
                body: CommandBody::Undo {
                    target_operation_id: added.undo_target.clone().unwrap(),
                },
            })
            .unwrap();
        } else {
            let mut removal = anchor(&block, &a);
            removal.base = Base::Operation {
                operation_id: added.companion_items[0].head.operation_id.clone(),
            };
            removal.tombstone = true;
            note.submit(command(
                vec![removal],
                vec![
                    added.companion_items[0].head.operation_id.clone(),
                    text_head.clone(),
                ],
            ))
            .unwrap();
        }
        note.close_note().unwrap();
        let note = lib.open_note(r.note_id).unwrap();
        let before = note.snapshot().unwrap();
        let held = &before.companion_items[0];
        assert!(held.id == a && held.tombstone, "still listed: {by_undo}");
        for (base, tombstone) in [
            (
                Base::Operation {
                    operation_id: held.head.operation_id.clone(),
                },
                false,
            ),
            (
                Base::Operation {
                    operation_id: held.head.operation_id.clone(),
                },
                true,
            ),
            (Base::Absent, false),
        ] {
            let mut mutation = anchor(&block, &a);
            mutation.base = base;
            mutation.tombstone = tombstone;
            let deps = vec![held.head.operation_id.clone(), text_head.clone()];
            assert!(
                note.submit_agent(command(vec![mutation.clone()], deps.clone()))
                    .is_err()
            );
            let by_ink = Command {
                operation_id: new_id().into(),
                dependencies: deps,
                body: CommandBody::Marks {
                    mutations: vec![MarkMutation::SetCompanionItem { mutation }],
                },
            };
            assert!(note.submit_agent(by_ink).is_err());
        }
        assert_eq!(note.snapshot().unwrap(), before);
    }
}

/// A picture stored before ink: kept and readable after a reopen, and the companion can add neither one nor its embed
/// line. The owner's `submit` stands in for the build that stored it.
#[test]
fn a_stored_picture_stays_readable_and_the_companion_cannot_add_one() {
    let (_root, lib, note, r, block) = setup();
    let a: MarkId = new_id().into();
    let picture: MarkId = new_id().into();
    let body = CompanionBody::Picture {
        anchor_id: a.clone(),
        title: "Flow".into(),
        svg: r#"<svg viewBox="0 0 320 200"/>"#.into(),
    };
    let head = note.snapshot().unwrap().text_blocks[0]
        .head
        .operation_id
        .clone();
    let add = command(
        vec![
            anchor(&block, &a),
            CompanionMutation {
                id: picture.clone(),
                base: Base::Absent,
                tombstone: false,
                body: body.clone(),
            },
        ],
        vec![head.clone()],
    );
    assert!(note.submit_agent(add.clone()).is_err());
    // Nor by way of ink, whose marks command carries companion items too.
    let CommandBody::CompanionMarks { mutations } = add.body.clone() else {
        unreachable!()
    };
    let by_ink = Command {
        operation_id: new_id().into(),
        dependencies: add.dependencies.clone(),
        body: CommandBody::Marks {
            mutations: mutations
                .into_iter()
                .map(|mutation| MarkMutation::SetCompanionItem { mutation })
                .collect(),
        },
    };
    assert!(note.submit_agent(by_ink).is_err());
    note.submit(add).unwrap();
    let embed = Command {
        operation_id: new_id().into(),
        dependencies: vec![head.clone()],
        body: CommandBody::Marks {
            mutations: vec![MarkMutation::SpliceText {
                mark_id: block,
                base: Base::Operation { operation_id: head },
                offset: 0,
                delete: 0,
                insert: format!("\n![[syncr-drawing:{}]]\n", picture.as_str()),
            }],
        },
    };
    assert!(note.submit_agent(embed).is_err());
    // Nor change one that is already there, tombstoned or not.
    for tombstone in [true, false] {
        let held = note.snapshot().unwrap().companion_items[1].clone();
        let again = |tombstone| {
            command(
                vec![CompanionMutation {
                    id: picture.clone(),
                    base: Base::Operation {
                        operation_id: held.head.operation_id.clone(),
                    },
                    tombstone,
                    body: body.clone(),
                }],
                vec![
                    held.head.operation_id.clone(),
                    note.snapshot().unwrap().companion_items[0]
                        .head
                        .operation_id
                        .clone(),
                ],
            )
        };
        // Refused as a picture, not only as the user's: a build before ink stored them as the companion's own.
        for removed in [false, true] {
            let refused = note.submit_agent(again(removed)).unwrap_err();
            assert!(format!("{refused:?}").contains("picture"), "{refused:?}");
        }
        note.submit(again(tombstone)).unwrap();
    }
    note.close_note().unwrap();
    let reopened = lib.open_note(r.note_id).unwrap();
    assert_eq!(reopened.snapshot().unwrap().companion_items[1].body, body);
}

/// The canonical bytes of a stored picture, as an independent encoder writes them (`fixtures/picture-v2/generate.py`).
#[test]
fn a_stored_picture_keeps_its_canonical_bytes() {
    fn numbered<T: From<String>>(n: u32) -> T {
        T::from(format!("{n:026}"))
    }
    let vector: Command = serde_json::from_str(include_str!(
        "../../fixtures/picture-v2/picture.command.json"
    ))
    .unwrap();
    assert_eq!(
        crate::model::canonical::command(&vector, &numbered(1), &numbered(2))
            .unwrap()
            .iter()
            .map(|v| format!("{v:02x}"))
            .collect::<String>(),
        include_str!("../../fixtures/picture-v2/picture.hex").trim()
    );
}
