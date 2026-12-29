use crate::{test_support::new_note, *};

/// The Challenge question as both apps stored it before the core owned it. Stored threads are recognised by these bytes.
const STORED_CHALLENGE: &str = "Do not explain this. Ask me one short question that tests whether I understand it, using my own words where you can.";

fn item(id: &str, body: CompanionBody) -> CompanionItemView {
    CompanionItemView {
        id: id.into(),
        author_id: "a".to_string().into(),
        head: EntityHead {
            operation_id: format!("op-{id}").into(),
            confirmed_revision: None,
        },
        tombstone: false,
        body,
    }
}
fn anchor(id: &str, end: u32, detached: bool) -> CompanionItemView {
    item(
        id,
        CompanionBody::Anchor {
            target: AnchorTarget::Text {
                block_id: "b".into(),
                start: 0,
                end,
                detached,
            },
            began: None,
        },
    )
}
fn note(
    id: &str,
    anchor_id: &str,
    kind: MarginKind,
    reader: &str,
    state: MarginState,
) -> CompanionItemView {
    item(
        id,
        CompanionBody::MarginNote {
            anchor_id: anchor_id.into(),
            kind,
            text: "text".into(),
            reader: reader.into(),
            state,
            sources: vec![],
        },
    )
}
fn said(id: &str, thread: &str, order: u32, who: MessageWho, text: &str) -> CompanionItemView {
    item(
        id,
        CompanionBody::ThreadMessage {
            margin_id: thread.into(),
            order,
            who,
            text: text.into(),
            sources: vec![],
        },
    )
}
fn ask(state: MarginState, first: &str) -> Vec<CompanionItemView> {
    vec![
        anchor("a", 9, false),
        note("q", "a", MarginKind::Question, "You", state),
        said("m1", "q", 0, MessageWho::You, first),
        said("m2", "q", 1, MessageWho::Companion, "Because."),
    ]
}
fn thread(items: Vec<CompanionItemView>, id: &str) -> Option<ThreadView> {
    companion_threads(items)
        .into_iter()
        .find(|t| t.root_id.as_str() == id)
}

#[test]
fn the_fixed_words_are_the_bytes_already_stored() {
    let words = companion_words();
    assert_eq!(words.challenge_question, STORED_CHALLENGE);
    assert_eq!(words.challenge_question.len(), 116);
    assert_eq!(words.ask_reader, "You");
    assert_eq!(
        words.mark_instruction,
        "Explain this: mark what matters, and what is wrong if anything is."
    );
    assert_eq!(
        words.default_settings,
        CompanionSettings {
            tell: String::new(),
            mode: CompanionMode::WhenAsked,
            web: false,
            active_reader: "staff-engineer".into(),
            colour: InkColour::Ink,
        }
    );
}

#[test]
fn an_ask_is_cut_at_4000_characters_and_at_8192_bytes_on_a_character() {
    assert_eq!(clip_ask_text("short".into()), "short");
    assert_eq!(clip_ask_text(String::new()), "");
    let long = "x".repeat(5000);
    assert_eq!(clip_ask_text(long).chars().count(), 4000);
    // Two-byte characters: 4000 of them are 8000 bytes, under the byte limit.
    assert_eq!(clip_ask_text("é".repeat(4100)).chars().count(), 4000);
    // Four-byte characters: the byte limit bites first, on a whole character.
    let emoji = clip_ask_text("🦉".repeat(4000));
    assert_eq!(emoji.chars().count(), 2048);
    assert_eq!(emoji.len(), 8192);
    // Three-byte characters stop at the last whole one under 8192 bytes.
    let cjk = clip_ask_text("字".repeat(4000));
    assert_eq!((cjk.chars().count(), cjk.len()), (2730, 8190));
    // Exactly 4000 stays whole.
    assert_eq!(clip_ask_text("y".repeat(4000)).len(), 4000);
}

#[test]
fn an_ask_sits_under_its_passage_until_pinned_or_a_challenge() {
    let under = thread(ask(MarginState::Open, "Why?"), "q").unwrap();
    assert!(under.is_ask && !under.in_margin && !under.is_challenge);
    assert_eq!(under.anchor_end, Some(9));
    let pinned = thread(ask(MarginState::Pinned, "Why?"), "q").unwrap();
    assert!(pinned.in_margin);
    let challenge = thread(ask(MarginState::Open, STORED_CHALLENGE), "q").unwrap();
    assert!(challenge.in_margin && challenge.is_challenge && challenge.is_ask);
    // Close is not exact: one more word is an ordinary ask.
    let near = thread(
        ask(MarginState::Open, &format!("{STORED_CHALLENGE} Please.")),
        "q",
    )
    .unwrap();
    assert!(!near.in_margin && !near.is_challenge);
}

#[test]
fn a_challenge_needs_its_first_message_by_you() {
    let mut items = ask(MarginState::Open, STORED_CHALLENGE);
    items[2] = said("m1", "q", 0, MessageWho::Companion, STORED_CHALLENGE);
    let t = thread(items, "q").unwrap();
    assert!(!t.is_challenge && !t.in_margin);
    // The first message is the one with the lowest order, not the first item.
    let mut items = ask(MarginState::Open, "Why?");
    items.insert(2, said("m0", "q", 0, MessageWho::You, STORED_CHALLENGE));
    items[3] = said("m1", "q", 1, MessageWho::You, "Why?");
    assert!(thread(items, "q").unwrap().in_margin);
}

#[test]
fn a_note_the_companion_wrote_is_in_the_margin_with_or_without_messages() {
    let items = vec![
        anchor("a", 9, false),
        note(
            "n",
            "a",
            MarginKind::Explanation,
            "Staff",
            MarginState::Open,
        ),
    ];
    let t = thread(items, "n").unwrap();
    assert!(t.in_margin && !t.is_ask && t.messages.is_empty());
    // A question by someone other than "You" is not an ask.
    let items = vec![
        anchor("a", 9, false),
        note("n", "a", MarginKind::Question, "Staff", MarginState::Open),
    ];
    let t = thread(items, "n").unwrap();
    assert!(!t.is_ask && t.in_margin);
    // "You" on an explanation is not an ask either.
    let items = vec![
        anchor("a", 9, false),
        note("n", "a", MarginKind::Explanation, "You", MarginState::Open),
    ];
    assert!(!thread(items, "n").unwrap().is_ask);
}

#[test]
fn dismissed_and_removed_things_are_not_threads() {
    assert!(thread(ask(MarginState::Dismissed, "Why?"), "q").is_none());
    let mut items = ask(MarginState::Open, "Why?");
    items[1].tombstone = true;
    assert!(companion_threads(items).is_empty());
    // A removed message is left out; the rest keep their order.
    let mut items = ask(MarginState::Open, "Why?");
    items[3].tombstone = true;
    let t = thread(items, "q").unwrap();
    assert_eq!(
        t.messages,
        vec![ThreadMessageRow {
            who: MessageWho::You,
            text: "Why?".into()
        }]
    );
}

#[test]
fn messages_with_one_number_come_in_the_order_of_their_ids() {
    let mut items = ask(MarginState::Open, "Why?");
    items.insert(2, said("m9", "q", 1, MessageWho::Companion, "Also."));
    let texts: Vec<_> = thread(items, "q")
        .unwrap()
        .messages
        .into_iter()
        .map(|m| m.text)
        .collect();
    assert_eq!(texts, ["Why?", "Because.", "Also."]);
}

#[test]
fn messages_come_in_order_whatever_order_the_items_are_in() {
    let mut items = ask(MarginState::Open, "Why?");
    items.swap(2, 3);
    let t = thread(items, "q").unwrap();
    let who: Vec<_> = t.messages.iter().map(|m| m.who.clone()).collect();
    assert_eq!(who, vec![MessageWho::You, MessageWho::Companion]);
}

#[test]
fn a_thread_ends_where_a_live_text_anchor_does() {
    let with = |a: CompanionItemView| {
        thread(
            vec![
                a,
                note("q", "a", MarginKind::Question, "You", MarginState::Open),
            ],
            "q",
        )
        .unwrap()
        .anchor_end
    };
    assert_eq!(with(anchor("a", 12, false)), Some(12));
    assert_eq!(with(anchor("a", 12, true)), None);
    let mut gone = anchor("a", 12, false);
    gone.tombstone = true;
    assert_eq!(with(gone), None);
    let canvas = item(
        "a",
        CompanionBody::Anchor {
            target: AnchorTarget::Canvas {
                sheet_id: "s".into(),
                x: 0.0,
                y: 0.0,
                width: 1.0,
                height: 1.0,
            },
            began: None,
        },
    );
    assert_eq!(with(canvas), None);
}

#[test]
fn a_thread_hung_from_a_bare_anchor_sits_under_its_passage_unless_a_challenge() {
    let bare = |first: &str| {
        vec![
            anchor("a", 5, false),
            said("m", "a", 0, MessageWho::You, first),
        ]
    };
    let t = thread(bare("hello"), "a").unwrap();
    assert!(!t.in_margin && !t.is_ask && t.anchor_end == Some(5));
    assert!(thread(bare(STORED_CHALLENGE), "a").unwrap().in_margin);
    // An anchor with no messages is not a thread.
    assert!(companion_threads(vec![anchor("a", 5, false)]).is_empty());
}

fn live_ask() -> (tempfile::TempDir, std::sync::Arc<Note>, MarkId, OperationId) {
    let (root, _lib, r, note) = new_note("Ask", NoteKind::Note);
    let block: MarkId = new_id().into();
    let receipt = note
        .submit(Command {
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
                    text: "Why is a cache fast?".into(),
                    style: TextStyle {
                        size: BrushSize::Medium,
                        colour: InkColour::Ink,
                    },
                }],
            },
        })
        .unwrap();
    let head = note
        .snapshot()
        .unwrap()
        .text_blocks
        .iter()
        .find(|b| b.id == block)
        .unwrap()
        .head
        .operation_id
        .clone();
    let _ = receipt;
    (root, note, block, head)
}

fn input(block: &MarkId, head: &OperationId, answer: Option<&str>) -> AskThreadInput {
    AskThreadInput {
        block_id: block.clone(),
        block_head: head.clone(),
        start: 0,
        end: 20,
        thread_id: new_id().into(),
        question: "Why?".into(),
        answer: answer.map(Into::into),
    }
}

#[test]
fn an_ask_command_is_stored_and_read_back_as_a_thread() {
    let (_root, note, block, head) = live_ask();
    let asked = input(&block, &head, Some("Because it is near."));
    let thread_id = asked.thread_id.clone();
    let command = ask_thread_command(asked).unwrap();
    assert_eq!(command.dependencies, vec![head.clone()]);
    note.submit(command).unwrap();
    let t = thread(note.snapshot().unwrap().companion_items, thread_id.as_str()).unwrap();
    assert!(t.is_ask && !t.in_margin);
    assert_eq!(t.anchor_end, Some(20));
    assert_eq!(
        t.messages,
        vec![
            ThreadMessageRow {
                who: MessageWho::You,
                text: "Why?".into()
            },
            ThreadMessageRow {
                who: MessageWho::Companion,
                text: "Because it is near.".into()
            },
        ]
    );
}

#[test]
fn an_ask_without_an_answer_has_three_items_and_a_long_question_is_clipped() {
    let (_root, note, block, head) = live_ask();
    let mut asked = input(&block, &head, None);
    asked.question = "🦉".repeat(4000);
    let command = ask_thread_command(asked).unwrap();
    let CommandBody::CompanionMarks { mutations } = &command.body else {
        panic!()
    };
    assert_eq!(mutations.len(), 3);
    let CompanionBody::MarginNote {
        text, reader, kind, ..
    } = &mutations[1].body
    else {
        panic!()
    };
    assert_eq!((text.as_str(), reader.as_str()), ("Question", "You"));
    assert_eq!(*kind, MarginKind::Question);
    let CompanionBody::ThreadMessage {
        order, text, who, ..
    } = &mutations[2].body
    else {
        panic!()
    };
    assert_eq!((*order, text.len(), who), (0, 8192, &MessageWho::You));
    // The core takes it.
    note.submit(command).unwrap();
}

#[test]
fn a_bad_ask_is_refused_before_it_is_stored() {
    let (_root, _note, block, head) = live_ask();
    let refused = |edit: &dyn Fn(&mut AskThreadInput)| {
        let mut i = input(&block, &head, Some("Answer."));
        edit(&mut i);
        ask_thread_command(i).is_err()
    };
    assert!(refused(&|i| i.start = i.end + 1));
    // An empty passage is stored, as the Mac always did.
    assert!(!refused(&|i| i.end = i.start));
    assert!(refused(&|i| i.question = "  \n".into()));
    assert!(refused(&|i| i.answer = Some(" ".into())));
    assert!(refused(&|i| i.answer = Some("x".repeat(8193))));
    assert!(!refused(&|i| i.answer = Some("x".repeat(8192))));
}

#[test]
fn pinning_names_the_note_and_its_anchor_and_needs_the_head_it_was_shown() {
    let items = ask(MarginState::Open, "Why?");
    let note_head = items[1].head.operation_id.clone();
    let pin = |head: Option<&OperationId>| {
        margin_state_command(
            items.clone(),
            "q".into(),
            head.cloned(),
            MarginState::Pinned,
        )
    };
    let command = pin(Some(&note_head)).unwrap();
    assert_eq!(
        command.dependencies,
        vec![OperationId::from("op-a"), OperationId::from("op-q")]
    );
    let CommandBody::CompanionMarks { mutations } = &command.body else {
        panic!()
    };
    assert_eq!(
        mutations[0].base,
        Base::Operation {
            operation_id: note_head
        }
    );
    let CompanionBody::MarginNote {
        state,
        reader,
        text,
        anchor_id,
        ..
    } = &mutations[0].body
    else {
        panic!()
    };
    assert_eq!(
        (state, reader.as_str(), text.as_str(), anchor_id.as_str()),
        (&MarginState::Pinned, "You", "text", "a")
    );
    assert!(pin(None).is_ok());
    assert!(pin(Some(&"op-old".into())).is_err());
}

#[test]
fn only_a_live_margin_note_with_an_anchor_can_be_pinned() {
    let state = |items: Vec<CompanionItemView>, id: &str| {
        margin_state_command(items, id.into(), None, MarginState::Dismissed)
            .err()
            .map(|e| e.to_string())
    };
    let items = ask(MarginState::Open, "Why?");
    assert!(state(items.clone(), "nope").is_some());
    assert_eq!(
        state(items.clone(), "m1").unwrap(),
        "Only margin notes can be pinned or dismissed."
    );
    let mut gone = items.clone();
    gone[1].tombstone = true;
    assert!(state(gone, "q").is_some());
    let mut orphan = items;
    orphan.remove(0);
    assert_eq!(
        state(orphan, "q").unwrap(),
        "This response's anchor is no longer available."
    );
}

#[test]
fn a_pin_is_stored_by_the_core() {
    let (_root, note, block, head) = live_ask();
    let asked = input(&block, &head, Some("Because."));
    let id = asked.thread_id.clone();
    note.submit(ask_thread_command(asked).unwrap()).unwrap();
    let items = note.snapshot().unwrap().companion_items;
    let seen = items
        .iter()
        .find(|i| i.id == id)
        .unwrap()
        .head
        .operation_id
        .clone();
    note.submit(margin_state_command(items, id.clone(), Some(seen), MarginState::Pinned).unwrap())
        .unwrap();
    let t = thread(note.snapshot().unwrap().companion_items, id.as_str()).unwrap();
    assert!(t.in_margin);
}
