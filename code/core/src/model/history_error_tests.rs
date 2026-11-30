//! Which error a refused undo gives, per kind of entity and in which order the checks run. Sync turns the error into
//! the reason an operation was rejected, so the order is behaviour. `apply_history` checks companion items, pictures
//! and pages, then the target, then strokes, then text.
use crate::{model::reducer::State, test_support::new_note, *};

fn id<T: From<String>>(n: u32) -> T {
    T::from(format!("{n:026}"))
}

fn at(operation: u32) -> Base {
    Base::Operation {
        operation_id: id(operation),
    }
}

fn command(operation: u32, deps: &[u32], body: CommandBody) -> Command {
    Command {
        operation_id: id(operation),
        dependencies: deps.iter().map(|d| id(*d)).collect(),
        body,
    }
}

const CREATION: u32 = 1;
const SHEET: u32 = 3;
/// The action the user undoes, and the other author's change on top of it.
const ACTION: u32 = 10;
const CHANGE: u32 = 20;

#[derive(Clone, Copy, Debug, PartialEq)]
enum Kind {
    Stroke,
    Text,
    Companion,
    Image,
    Page,
}
const KINDS: [Kind; 5] = [
    Kind::Stroke,
    Kind::Text,
    Kind::Companion,
    Kind::Image,
    Kind::Page,
];

fn anchor() -> CompanionBody {
    CompanionBody::Anchor {
        target: AnchorTarget::Canvas {
            sheet_id: id(SHEET),
            x: 0.0,
            y: 0.0,
            width: 1.0,
            height: 1.0,
        },
    }
}

fn add_stroke(mark: u32) -> MarkMutation {
    MarkMutation::AddStroke {
        mark_id: id(mark),
        sheet_id: id(SHEET),
        samples: vec![],
        brush: crate::test_support::brush(),
    }
}

fn add_text(mark: u32) -> MarkMutation {
    MarkMutation::AddText {
        mark_id: id(mark),
        sheet_id: id(SHEET),
        role: TextRole::Free,
        origin_x: 0.0,
        origin_y: 0.0,
        width: 100.0,
        text: "t".into(),
        style: TextStyle {
            size: BrushSize::Small,
            colour: InkColour::Ink,
        },
    }
}

/// The command that makes one entity of `kind`.
fn action(kind: Kind) -> CommandBody {
    let marks = |m| CommandBody::Marks { mutations: vec![m] };
    match kind {
        Kind::Stroke => marks(add_stroke(30)),
        Kind::Text => marks(add_text(30)),
        Kind::Companion => CommandBody::CompanionMarks {
            mutations: vec![CompanionMutation {
                id: id(30),
                base: Base::Absent,
                tombstone: false,
                body: anchor(),
            }],
        },
        Kind::Image => CommandBody::ImageMarks {
            mutations: vec![ImageMutation::Add {
                image_id: id(30),
                bytes: vec![],
                media_type: ImageMediaType::Png,
                pixel_width: 1,
                pixel_height: 1,
                placement: ImagePlacement::Canvas {
                    sheet_id: id(SHEET),
                    x: 0.0,
                    y: 0.0,
                    width: 1.0,
                    height: 1.0,
                },
            }],
        },
        Kind::Page => marks(MarkMutation::AddPage {
            sheet_id: id(30),
            after: None,
            width: 1000.0,
            height: 1000.0,
        }),
    }
}

/// A change to that entity which moves its head.
fn change(kind: Kind) -> CommandBody {
    let marks = |m| CommandBody::Marks { mutations: vec![m] };
    match kind {
        Kind::Stroke => marks(MarkMutation::DeleteStroke {
            mark_id: id(30),
            base: at(ACTION),
        }),
        Kind::Text => marks(MarkMutation::DeleteText {
            mark_id: id(30),
            base: at(ACTION),
        }),
        Kind::Companion => CommandBody::CompanionMarks {
            mutations: vec![CompanionMutation {
                id: id(30),
                base: at(ACTION),
                tombstone: true,
                body: anchor(),
            }],
        },
        Kind::Image => CommandBody::ImageMarks {
            mutations: vec![ImageMutation::Delete {
                image_id: id(30),
                base: at(ACTION),
            }],
        },
        Kind::Page => marks(MarkMutation::ResizePage {
            sheet_id: id(30),
            base: at(ACTION),
            width: 1200.0,
            height: 1200.0,
        }),
    }
}

fn outcome(result: CoreResult<ChangeKind>) -> &'static str {
    match result {
        Ok(_) => "ok",
        Err(CoreError::StaleBase { .. }) => "stale",
        Err(CoreError::MissingDependency { .. }) => "missing",
        Err(e) => panic!("{e:?}"),
    }
}

#[test]
fn a_refused_undo_gives_the_same_error_for_each_kind_and_in_the_same_order() {
    let (_root, lib, request, note) = new_note("Undo", NoteKind::Note);
    let user = lib.author_id();
    let other = note.agent_author_id();
    let mut base = request.clone();
    base.operation_id = id(CREATION);
    base.first_sheet_id = id(SHEET);
    for kind in KINDS {
        let mut state = State::new(&base);
        state
            .apply(&command(ACTION, &[CREATION], action(kind)), &user)
            .unwrap();
        // The caller throws the state away on an error, so each attempt gets its own.
        let undo = |state: &State, target: u32, deps: &[u32]| {
            let c = command(
                40,
                deps,
                CommandBody::Undo {
                    target_operation_id: id(target),
                },
            );
            outcome(state.clone().apply(&c, &user))
        };
        assert_eq!(undo(&state, ACTION, &[ACTION]), "ok", "{kind:?}");
        assert_eq!(undo(&state, ACTION, &[]), "missing", "{kind:?}");
        assert_eq!(undo(&state, 99, &[ACTION]), "stale", "{kind:?}");
        // Wrong target and a missing dependency at once: whichever is checked first.
        let first = match kind {
            Kind::Companion | Kind::Image | Kind::Page => "missing",
            Kind::Stroke | Kind::Text => "stale",
        };
        assert_eq!(undo(&state, 99, &[]), first, "{kind:?}");

        state
            .apply(&command(CHANGE, &[ACTION, CREATION], change(kind)), &other)
            .unwrap();
        // Someone else's change on top: stale, and that is said before any dependency is looked for.
        assert_eq!(undo(&state, ACTION, &[CHANGE]), "stale", "{kind:?}");
        assert_eq!(undo(&state, ACTION, &[]), "stale", "{kind:?}");
    }
}

#[test]
fn a_mixed_undo_checks_pages_before_the_target_and_strokes_before_text() {
    let (_root, lib, request, note) = new_note("Mixed undo", NoteKind::Note);
    let user = lib.author_id();
    let other = note.agent_author_id();
    let mut base = request.clone();
    base.operation_id = id(CREATION);
    base.first_sheet_id = id(SHEET);
    let make = |mutations| {
        let mut state = State::new(&base);
        let c = command(ACTION, &[CREATION], CommandBody::Marks { mutations });
        state.apply(&c, &user).unwrap();
        state
    };
    let undo = |state: &State, target: u32, deps: &[u32]| {
        let c = command(
            40,
            deps,
            CommandBody::Undo {
                target_operation_id: id(target),
            },
        );
        outcome(state.clone().apply(&c, &user))
    };

    let CommandBody::Marks { mutations: page } = action(Kind::Page) else {
        unreachable!()
    };
    let state = make(vec![add_stroke(31), page[0].clone()]);
    assert_eq!(undo(&state, 99, &[]), "missing");

    // Both heads are the action's until another author moves one of them.
    for (moved, mutation, expected) in [
        (
            "stroke",
            MarkMutation::DeleteStroke {
                mark_id: id(31),
                base: at(ACTION),
            },
            // The stroke is stale; the text's head is not in the dependencies either.
            "stale",
        ),
        (
            "text",
            MarkMutation::DeleteText {
                mark_id: id(32),
                base: at(ACTION),
            },
            // The stroke's head is missing from the dependencies, and it is checked first.
            "missing",
        ),
    ] {
        let mut state = make(vec![add_stroke(31), add_text(32)]);
        let c = command(
            CHANGE,
            &[ACTION],
            CommandBody::Marks {
                mutations: vec![mutation],
            },
        );
        state.apply(&c, &other).unwrap();
        assert_eq!(undo(&state, ACTION, &[]), expected, "{moved} moved");
    }
}
