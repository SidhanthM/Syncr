//! Companion threads, shared by phone and Mac: an ask is an anchor, a note read by "You", and ordered messages. Placement,
//! fixed words and commands live here.
use crate::{
    error::{invalid, limit},
    *,
};
use std::collections::HashMap;

/// The reader of an ask's parent note: how an ask is told from a note the companion wrote.
const ASK_READER: &str = "You";
/// Challenge's exact question: an owner thread starting with it sits in the margin, so changing it moves every stored
/// Challenge.
const CHALLENGE_QUESTION: &str = "Do not explain this. Ask me one short question that tests whether I understand it, using my own words where you can.";
/// An ask on handwriting alone: answered by marking it.
const MARK_INSTRUCTION: &str = "Explain this: mark what matters, and what is wrong if anything is.";
/// The most characters of an ask kept.
const MAX_ASK_CHARS: usize = 4000;
/// The most bytes a thread message may hold (the core's own limit on companion message text).
const MAX_MESSAGE_BYTES: usize = 8192;

/// The fixed words and the default settings, so neither app keeps a copy.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct CompanionWords {
    /// Who an ask's parent note is read by.
    pub ask_reader: String,
    pub challenge_question: String,
    pub mark_instruction: String,
    /// What a note's settings are before the owner changes them.
    pub default_settings: CompanionSettings,
}

#[uniffi::export]
pub fn companion_words() -> CompanionWords {
    CompanionWords {
        ask_reader: ASK_READER.into(),
        challenge_question: CHALLENGE_QUESTION.into(),
        mark_instruction: MARK_INSTRUCTION.into(),
        default_settings: CompanionSettings {
            tell: String::new(),
            mode: CompanionMode::WhenAsked,
            web: false,
            active_reader: "staff-engineer".into(),
            colour: InkColour::Ink,
        },
    }
}

/// A stored ask or reply: at most 4,000 characters and the thread message byte limit, cut on a char boundary.
#[uniffi::export]
pub fn clip_ask_text(text: String) -> String {
    let mut end = 0;
    for (n, (at, c)) in text.char_indices().enumerate() {
        let next = at + c.len_utf8();
        if n == MAX_ASK_CHARS || next > MAX_MESSAGE_BYTES {
            break;
        }
        end = next;
    }
    text[..end].to_owned()
}

#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ThreadMessageRow {
    pub who: MessageWho,
    pub text: String,
}

/// One thread of a note, from stored data alone.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ThreadView {
    /// The margin note (or, for a thread hung from a bare anchor, the anchor) the messages belong to.
    pub root_id: MarkId,
    /// Where its passage ends, in UTF-8 bytes. None when the anchor is gone, detached or not on text.
    pub anchor_end: Option<u32>,
    /// A question by "You": the owner's ask, not a note the companion wrote.
    pub is_ask: bool,
    /// Its first message is exactly the Challenge question, by the owner.
    pub is_challenge: bool,
    /// In the margin, else under its passage. Asks sit under unless pinned or a Challenge; other notes in the margin;
    /// bare-anchor threads under unless a Challenge.
    pub in_margin: bool,
    /// Live messages in order.
    pub messages: Vec<ThreadMessageRow>,
}

/// Every live, undismissed margin note (messages may be empty) and every live anchor with direct messages, in item order.
#[uniffi::export]
pub fn companion_threads(items: Vec<CompanionItemView>) -> Vec<ThreadView> {
    let live: Vec<&CompanionItemView> = items.iter().filter(|i| !i.tombstone).collect();
    let by_id: HashMap<&MarkId, &CompanionItemView> = live.iter().map(|i| (&i.id, *i)).collect();
    let mut messages: HashMap<&MarkId, Vec<(u32, &MarkId, &MessageWho, &String)>> = HashMap::new();
    for item in &live {
        if let CompanionBody::ThreadMessage {
            margin_id,
            order,
            who,
            text,
            ..
        } = &item.body
        {
            messages
                .entry(margin_id)
                .or_default()
                .push((*order, &item.id, who, text));
        }
    }
    let anchor_end = |anchor_id: &MarkId| match by_id.get(anchor_id).map(|a| &a.body) {
        Some(CompanionBody::Anchor {
            target:
                AnchorTarget::Text {
                    end,
                    detached: false,
                    ..
                },
            ..
        }) => Some(*end),
        _ => None,
    };
    let rows = |id: &MarkId| -> Vec<ThreadMessageRow> {
        let mut said = messages.get(id).cloned().unwrap_or_default();
        // Two devices can hold one number; the ID settles it the same way on both.
        said.sort_by_key(|m| (m.0, m.1));
        said.into_iter()
            .map(|(_, _, who, text)| ThreadMessageRow {
                who: who.clone(),
                text: text.clone(),
            })
            .collect()
    };
    let challenge = |rows: &[ThreadMessageRow]| {
        rows.first()
            .is_some_and(|m| m.who == MessageWho::You && m.text == CHALLENGE_QUESTION)
    };
    let mut threads = Vec::new();
    for item in &live {
        match &item.body {
            CompanionBody::MarginNote {
                anchor_id,
                kind,
                reader,
                state,
                ..
            } if *state != MarginState::Dismissed => {
                let messages = rows(&item.id);
                let is_ask = *kind == MarginKind::Question && reader == ASK_READER;
                let is_challenge = challenge(&messages);
                let pinned = *state == MarginState::Pinned;
                threads.push(ThreadView {
                    root_id: item.id.clone(),
                    anchor_end: anchor_end(anchor_id),
                    is_ask,
                    is_challenge,
                    in_margin: !is_ask || is_challenge || pinned,
                    messages,
                });
            }
            CompanionBody::Anchor { target, .. } if messages.contains_key(&item.id) => {
                let messages = rows(&item.id);
                let is_challenge = challenge(&messages);
                threads.push(ThreadView {
                    root_id: item.id.clone(),
                    anchor_end: match target {
                        AnchorTarget::Text {
                            end,
                            detached: false,
                            ..
                        } => Some(*end),
                        _ => None,
                    },
                    is_ask: false,
                    is_challenge,
                    in_margin: is_challenge,
                    messages,
                });
            }
            _ => {}
        }
    }
    threads
}

/// A direct ask to store: passage (`start`..`end`, UTF-8 bytes in the block), question and optional answer.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct AskThreadInput {
    pub block_id: MarkId,
    /// The head operation of the block the passage is in.
    pub block_head: OperationId,
    pub start: u32,
    pub end: u32,
    /// The ID the thread's margin note takes (the caller needs it before the command is made).
    pub thread_id: MarkId,
    pub question: String,
    #[uniffi(default = None)]
    pub answer: Option<String>,
}

/// Stores an ask: anchor, parent note ("Question", read by "You"), question as message 0, answer as 1 if any.
#[uniffi::export]
pub fn ask_thread_command(input: AskThreadInput) -> CoreResult<Command> {
    if input.start > input.end {
        return Err(invalid("The passage to ask about ends before it starts"));
    }
    if input.question.trim().is_empty() {
        return Err(invalid("The question is empty"));
    }
    if let Some(answer) = &input.answer {
        if answer.trim().is_empty() {
            return Err(invalid("The answer was empty"));
        }
        if answer.len() > MAX_MESSAGE_BYTES {
            return Err(limit("The answer is too long to store"));
        }
    }
    let anchor_id: MarkId = new_id().into();
    let message = |order: u32, who: MessageWho, text: String| CompanionMutation {
        id: new_id().into(),
        base: Base::Absent,
        tombstone: false,
        body: CompanionBody::ThreadMessage {
            margin_id: input.thread_id.clone(),
            order,
            who,
            text,
            sources: vec![],
        },
    };
    let mut mutations = vec![
        CompanionMutation {
            id: anchor_id.clone(),
            base: Base::Absent,
            tombstone: false,
            body: CompanionBody::Anchor {
                target: AnchorTarget::Text {
                    block_id: input.block_id.clone(),
                    start: input.start,
                    end: input.end,
                    detached: false,
                },
                began: None,
            },
        },
        CompanionMutation {
            id: input.thread_id.clone(),
            base: Base::Absent,
            tombstone: false,
            body: CompanionBody::MarginNote {
                anchor_id,
                kind: MarginKind::Question,
                text: "Question".into(),
                reader: ASK_READER.into(),
                state: MarginState::Open,
                sources: vec![],
            },
        },
        message(0, MessageWho::You, clip_ask_text(input.question.clone())),
    ];
    if let Some(answer) = input.answer {
        mutations.push(message(1, MessageWho::Companion, answer));
    }
    Ok(Command {
        operation_id: new_id().into(),
        dependencies: vec![input.block_head],
        body: CommandBody::CompanionMarks { mutations },
    })
}

/// Pins, dismisses or reopens margin note `item_id`; a different `expected_head` means it changed. Depends on note and anchor
/// heads, sorted.
#[uniffi::export]
pub fn margin_state_command(
    items: Vec<CompanionItemView>,
    item_id: MarkId,
    expected_head: Option<OperationId>,
    state: MarginState,
) -> CoreResult<Command> {
    let item = items.iter().find(|i| i.id == item_id && !i.tombstone);
    let item = match (item, &expected_head) {
        (Some(item), Some(head)) if item.head.operation_id != *head => None,
        (item, _) => item,
    }
    .ok_or_else(|| invalid("This response changed. Reopen it and try again."))?;
    let CompanionBody::MarginNote {
        anchor_id,
        kind,
        text,
        reader,
        sources,
        ..
    } = &item.body
    else {
        return Err(invalid("Only margin notes can be pinned or dismissed."));
    };
    let anchor = items
        .iter()
        .find(|i| i.id == *anchor_id)
        .ok_or_else(|| invalid("This response's anchor is no longer available."))?;
    let mut dependencies = vec![
        item.head.operation_id.clone(),
        anchor.head.operation_id.clone(),
    ];
    dependencies.sort();
    dependencies.dedup();
    Ok(Command {
        operation_id: new_id().into(),
        dependencies,
        body: CommandBody::CompanionMarks {
            mutations: vec![CompanionMutation {
                id: item.id.clone(),
                base: Base::Operation {
                    operation_id: item.head.operation_id.clone(),
                },
                tombstone: false,
                body: CompanionBody::MarginNote {
                    anchor_id: anchor_id.clone(),
                    kind: kind.clone(),
                    text: text.clone(),
                    reader: reader.clone(),
                    state,
                    sources: sources.clone(),
                },
            }],
        },
    })
}
