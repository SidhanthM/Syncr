//! Where an answer stands: in the text, folded, or dragged to the side. One small record for each answer, keyed by
//! the answer's anchor, so it depends on the answer alone and never on the text. A change writes a new record and the
//! newest wins, so two devices offline are never refused and one Undo takes back one change.
use crate::{error::missing, *};
use std::collections::HashMap;

#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum AsideSide {
    Left,
    Right,
    /// Put down in the text: it gets its own room there, as handwriting does.
    Inside,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum Standing {
    InText,
    Folded,
    /// Dragged: it folds no more. `x` counts outward from that edge of the column (`Inside`: from the left one), `y`
    /// from the top of the line that holds the end of `by`'s words; without `by` (a note with no words), from the top
    /// of the page.
    Aside {
        by: Option<MarkId>,
        side: AsideSide,
        x: f32,
        y: f32,
    },
}
/// The words an aside answer hangs from, as `aside_drop` gives them, in the document block.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct StandWords {
    pub block_id: MarkId,
    pub block_head: OperationId,
    pub start: u32,
    pub end: u32,
}
/// The owner's change to where an answer stands.
#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum StandTo {
    InText,
    Folded,
    Aside {
        words: Option<StandWords>,
        side: AsideSide,
        x: f32,
        y: f32,
    },
}
/// The words and drawings that hang from one anchor: what folds, moves and is removed together.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct AnswerView {
    pub anchor_id: MarkId,
    /// Margin notes, in stored order.
    pub words: Vec<MarkId>,
    /// Drawings, in stored order. One that marks handwriting is no part of an answer.
    pub drawings: Vec<MarkId>,
    pub stand: Standing,
    /// Why Syncr began it by itself; None: the owner asked.
    pub began: Option<Began>,
    /// Where the words an aside answer hangs from are now.
    pub by: Option<AnchorTarget>,
}

/// The note's answers, in the order their first parts were stored.
#[uniffi::export]
pub fn companion_answers(items: Vec<CompanionItemView>) -> Vec<AnswerView> {
    let mut stands: HashMap<&MarkId, (&CompanionItemView, &Standing)> = HashMap::new();
    let mut anchors: HashMap<&MarkId, (&AnchorTarget, Option<Began>)> = HashMap::new();
    let mut answers: Vec<AnswerView> = vec![];
    let mut at: HashMap<&MarkId, usize> = HashMap::new();
    for item in items.iter().filter(|v| !v.tombstone) {
        let (anchor_id, drawing) = match &item.body {
            CompanionBody::Anchor { target, began } => {
                anchors.insert(&item.id, (target, *began));
                continue;
            }
            CompanionBody::Stand { anchor_id, how } => {
                let newest = stands.entry(anchor_id).or_insert((item, how));
                if (&item.head.operation_id, &item.id) > (&newest.0.head.operation_id, &newest.0.id)
                {
                    *newest = (item, how);
                }
                continue;
            }
            CompanionBody::MarginNote {
                anchor_id, state, ..
            } if *state != MarginState::Dismissed => (anchor_id, false),
            CompanionBody::Sketch {
                anchor_id,
                pinned: false,
                ..
            } => (anchor_id, true),
            _ => continue,
        };
        let n = *at.entry(anchor_id).or_insert_with(|| {
            answers.push(AnswerView {
                anchor_id: anchor_id.clone(),
                words: vec![],
                drawings: vec![],
                stand: Standing::InText,
                began: None,
                by: None,
            });
            answers.len() - 1
        });
        let parts = if drawing {
            &mut answers[n].drawings
        } else {
            &mut answers[n].words
        };
        parts.push(item.id.clone());
    }
    for answer in &mut answers {
        if let Some((_, how)) = stands.get(&answer.anchor_id) {
            answer.stand = (*how).clone();
        }
        answer.began = anchors.get(&answer.anchor_id).and_then(|a| a.1);
        if let Standing::Aside { by: Some(by), .. } = &answer.stand {
            answer.by = anchors.get(by).map(|a| a.0.clone());
        }
    }
    answers
}

/// The command that folds, unfolds, drags or puts back the answer on `anchor_id`. The owner's, whoever wrote the
/// answer: submit it with `Note::submit`.
#[uniffi::export]
pub fn stand_command(
    items: Vec<CompanionItemView>,
    anchor_id: MarkId,
    to: StandTo,
) -> CoreResult<Command> {
    let anchor = items
        .iter()
        .find(|v| {
            v.id == anchor_id && !v.tombstone && matches!(v.body, CompanionBody::Anchor { .. })
        })
        .ok_or_else(missing)?;
    let mut dependencies = vec![anchor.head.operation_id.clone()];
    let mut mutations = vec![];
    let mut add = |body| {
        let id: MarkId = new_id().into();
        mutations.push(CompanionMutation {
            id: id.clone(),
            base: Base::Absent,
            tombstone: false,
            body,
        });
        id
    };
    let how = match to {
        StandTo::InText => Standing::InText,
        StandTo::Folded => Standing::Folded,
        StandTo::Aside { words, side, x, y } => {
            let by = words.map(|w| {
                dependencies.push(w.block_head);
                add(CompanionBody::Anchor {
                    target: AnchorTarget::Text {
                        block_id: w.block_id,
                        start: w.start,
                        end: w.end,
                        detached: w.start == w.end,
                    },
                    began: None,
                })
            });
            Standing::Aside { by, side, x, y }
        }
    };
    add(CompanionBody::Stand { anchor_id, how });
    Ok(Command {
        operation_id: new_id().into(),
        dependencies,
        body: CommandBody::CompanionMarks { mutations },
    })
}
