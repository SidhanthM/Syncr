//! Additive companion entities. Text remains owned by the text reducer; anchors follow
//! its single splice path. Entity history is isolated by the submitter's author ID.
#[cfg(test)]
mod golden_tests;
mod stand;
#[cfg(test)]
mod stand_tests;
#[cfg(test)]
mod tests;
mod threads;
#[cfg(test)]
mod threads_tests;

pub use stand::{
    AnswerView, AsideSide, StandTo, StandWords, Standing, companion_answers, stand_command,
};
pub use threads::{
    AskThreadInput, CompanionWords, ThreadMessageRow, ThreadView, ask_thread_command,
    clip_ask_text, companion_threads, companion_words, margin_state_command,
};

use crate::{
    error::{collision, dependency, invalid, limit, missing, stale},
    model::reducer::{Side, State, check_base, check_history_head, head, require},
    model::text::TextChange,
    *,
};
use std::{collections::HashSet, sync::Arc};

fn bounded(value: &str, max: usize, empty: bool) -> CoreResult<()> {
    if value.len() > max {
        return Err(limit("Companion text exceeds limit"));
    }
    if value.contains('\0') || (!empty && value.trim().is_empty()) {
        return Err(invalid("Invalid companion text"));
    }
    Ok(())
}
fn finite(values: &[f64]) -> CoreResult<()> {
    if values.iter().any(|v| !v.is_finite()) {
        return Err(invalid("Companion coordinates must be finite"));
    }
    Ok(())
}
fn sources(values: &[CompanionSource]) -> CoreResult<()> {
    if values.len() > 10 {
        return Err(limit("Too many companion sources"));
    }
    for value in values {
        bounded(&value.title, 256, false)?;
        bounded(&value.url, 2048, false)?;
        let host = value
            .url
            .strip_prefix("https://")
            .and_then(|s| s.split('/').next());
        if host.is_none_or(|s| s.is_empty() || s.contains('@'))
            || value.url.chars().any(char::is_whitespace)
        {
            return Err(invalid("Source must be an HTTPS URL"));
        }
    }
    Ok(())
}
pub(crate) fn settings(value: &CompanionSettings) -> CoreResult<()> {
    bounded(&value.tell, 4096, true)?;
    bounded(&value.active_reader, 128, true)
}
pub(crate) fn validate(body: &CompanionBody) -> CoreResult<()> {
    if serde_json::to_vec(body)
        .map_err(|_| invalid("Invalid companion body"))?
        .len()
        > match body {
            // The owner's cuts are sample bytes: room for a whole dense drawing of them, up to what an operation carries.
            CompanionBody::Sketch { .. } | CompanionBody::OldSketch { .. } => {
                crate::model::text::MAX_TEXT_BYTES
            }
            _ => 64 * 1024,
        }
    {
        return Err(limit("Companion item exceeds its size limit"));
    }
    match body {
        CompanionBody::Anchor { target, .. } => match target {
            AnchorTarget::Text {
                block_id,
                start,
                end,
                ..
            } => {
                crate::model::validation::id(block_id.as_str())?;
                if start > end {
                    return Err(invalid("Invalid anchor range"));
                }
            }
            AnchorTarget::Canvas {
                sheet_id,
                x,
                y,
                width,
                height,
            } => {
                crate::model::validation::id(sheet_id.as_str())?;
                finite(&[*x, *y, *width, *height])?;
                if *width <= 0.0 || *height <= 0.0 {
                    return Err(invalid("Invalid anchor rectangle"));
                }
            }
        },
        CompanionBody::MarginNote {
            anchor_id,
            text,
            reader,
            sources: urls,
            ..
        } => {
            crate::model::validation::id(anchor_id.as_str())?;
            bounded(text, 8192, false)?;
            bounded(reader, 128, false)?;
            sources(urls)?;
        }
        CompanionBody::ThreadMessage {
            margin_id,
            text,
            sources: urls,
            ..
        } => {
            crate::model::validation::id(margin_id.as_str())?;
            bounded(text, 8192, false)?;
            sources(urls)?;
        }
        // Stored by older builds. Kept so their notes open, merge and sync; what they drew is never read.
        CompanionBody::Picture {
            anchor_id, title, ..
        } => {
            crate::model::validation::id(anchor_id.as_str())?;
            bounded(title, 256, false)?;
        }
        CompanionBody::OldSketch { anchor_id, .. } => {
            crate::model::validation::id(anchor_id.as_str())?;
        }
        CompanionBody::Sketch {
            anchor_id,
            lines,
            offset_x,
            offset_y,
            edits,
            ..
        } => {
            crate::model::validation::id(anchor_id.as_str())?;
            finite(&[*offset_x, *offset_y].map(f64::from))?;
            bounded(lines, 128 * 1024, false)?;
            sketch_edits(edits)?;
        }
        CompanionBody::Stand { anchor_id, how } => {
            crate::model::validation::id(anchor_id.as_str())?;
            if let Standing::Aside { by, x, y, .. } = how {
                finite(&[*x, *y].map(f64::from))?;
                if let Some(by) = by {
                    crate::model::validation::id(by.as_str())?;
                }
            }
        }
        CompanionBody::Ink {
            anchor_id,
            strokes,
            x,
            y,
            room,
        } => {
            crate::model::validation::id(anchor_id.as_str())?;
            let (into, under) = room.as_ref().map_or((0.0, 0.0), |r| (r.into, r.under));
            finite(&[*x, *y, into, under].map(f64::from))?;
            if strokes.is_empty() || strokes.len() > crate::MAX_INK_STROKES {
                return Err(limit("An ink record names 1 to 1000 strokes"));
            }
            for stroke in strokes {
                crate::model::validation::id(stroke.as_str())?;
            }
        }
    }
    Ok(())
}
fn sketch_edits(edits: &[SketchEdit]) -> CoreResult<()> {
    // One per stroke, so the drawing's own stroke count bounds them; the record's size limit bounds the rest.
    let mut indexes = HashSet::new();
    for edit in edits {
        if !indexes.insert(edit.index) {
            return Err(invalid("A sketch stroke has one edit"));
        }
        for part in &edit.parts {
            crate::model::validation::affine(&part.transform)?;
            if let Some(brush) = &part.brush {
                crate::ink::brush::validate(brush)?;
            }
            match &part.samples {
                Some(blob) => drop(crate::decode_samples(blob.clone())?),
                None if edit.parts.len() > 1 => {
                    return Err(invalid("Only a whole stroke can keep its drawn samples"));
                }
                None => {}
            }
        }
    }
    Ok(())
}
/// Whether the record holds changes of the owner's, which the companion may not touch.
pub(crate) fn owner_edited(body: &CompanionBody) -> bool {
    matches!(body, CompanionBody::Sketch { edits, .. } | CompanionBody::OldSketch { edits, .. } if !edits.is_empty())
}
/// Sample bytes as base64 text: the item is JSON, where a byte array would take three times the room.
mod base64_bytes {
    use base64::{Engine, engine::general_purpose::STANDARD};
    use serde::{Deserialize, Deserializer, Serializer, de::Error};
    pub fn serialize<S: Serializer>(value: &Option<Vec<u8>>, s: S) -> Result<S::Ok, S::Error> {
        match value {
            Some(bytes) => s.serialize_str(&STANDARD.encode(bytes)),
            None => s.serialize_none(),
        }
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Option<Vec<u8>>, D::Error> {
        Option::<String>::deserialize(d)?
            .map(|text| STANDARD.decode(text).map_err(D::Error::custom))
            .transpose()
    }
}
#[derive(Clone, serde::Serialize, serde::Deserialize)]
pub(crate) struct AnchorRestore {
    pub id: MarkId,
    pub target: AnchorTarget,
}

impl State {
    pub(crate) fn anchor_positions(&self, block: &MarkId) -> Vec<AnchorRestore> {
        self.companion_items
            .iter()
            .filter_map(|v| match &v.body {
                CompanionBody::Anchor {
                    target: target @ AnchorTarget::Text { block_id, .. },
                    ..
                } if block_id == block => Some(AnchorRestore {
                    id: v.id.clone(),
                    target: target.clone(),
                }),
                _ => None,
            })
            .collect()
    }
    /// Runs `edit` on every companion item `of` picks, current or held by undo and redo, copying only the lists that
    /// hold one.
    fn edit_items(
        &mut self,
        of: impl Fn(&CompanionItemView) -> bool,
        mut edit: impl FnMut(&mut CompanionItemView),
    ) {
        if self.companion_items.iter().any(&of) {
            for item in Arc::make_mut(&mut self.companion_items) {
                if of(item) {
                    edit(item);
                }
            }
        }
        for h in self.histories.values_mut() {
            for action in h.undo.iter_mut().chain(h.redo.iter_mut()) {
                let held = action.before.companion.iter();
                if !held.chain(&action.after.companion).any(&of) {
                    continue;
                }
                let action = Arc::make_mut(action);
                let held = action.before.companion.iter_mut();
                for item in held.chain(&mut action.after.companion) {
                    if of(item) {
                        edit(item);
                    }
                }
            }
        }
    }
    pub(crate) fn restore_anchor_positions(&mut self, values: &[AnchorRestore]) {
        self.edit_items(
            |item| {
                matches!(item.body, CompanionBody::Anchor { .. })
                    && values.iter().any(|v| v.id == item.id)
            },
            |item| {
                if let CompanionBody::Anchor { target, .. } = &mut item.body
                    && let Some(value) = values.iter().find(|v| v.id == item.id)
                {
                    *target = value.target.clone();
                }
            },
        );
    }
    /// Of `before`, taken ahead of an edit of `block`, the places `inverse` would not give back to the anchors as they are now: those are all an
    /// undo has to keep. Typing moves no anchor in a way that cannot be taken back, so it keeps none.
    pub(crate) fn lost_positions(
        &self,
        block: &MarkId,
        before: Vec<AnchorRestore>,
        inverse: &TextChange,
    ) -> Vec<AnchorRestore> {
        before
            .into_iter()
            .zip(self.anchor_positions(block))
            .filter_map(|(was, mut now)| {
                follow(&mut now.target, inverse);
                (now.target != was.target).then_some(was)
            })
            .collect()
    }
    pub(crate) fn detach_block_anchors(&mut self, block: &MarkId, deleted: bool) {
        let mut positions = self.anchor_positions(block);
        for position in &mut positions {
            if let AnchorTarget::Text {
                start,
                end,
                detached,
                ..
            } = &mut position.target
            {
                *detached = deleted || start == end;
            }
        }
        self.restore_anchor_positions(&positions);
    }
    pub(crate) fn apply_companion(
        &mut self,
        mutations: &[CompanionMutation],
        op: &OperationId,
        author: &AuthorId,
        deps: &HashSet<&OperationId>,
    ) -> CoreResult<()> {
        let mut before = vec![];
        let mut after = vec![];
        for m in mutations {
            let (old, new) = self.apply_companion_item(m, op, author, deps)?;
            before.push(old);
            after.push(new);
        }
        let side = |companion| Side {
            companion,
            ..Side::default()
        };
        self.push_step(op, author, side(before), side(after));
        Ok(())
    }
    /// One item added or replaced; returns (before, after). The caller records the undo step.
    pub(crate) fn apply_companion_item(
        &mut self,
        m: &CompanionMutation,
        op: &OperationId,
        author: &AuthorId,
        deps: &HashSet<&OperationId>,
    ) -> CoreResult<(CompanionItemView, CompanionItemView)> {
        let current = self.companion_items.iter().position(|v| v.id == m.id);
        let mut old = if let Some(index) = current {
            let value = &self.companion_items[index];
            check_base(&m.base, &value.head, deps)?;
            if std::mem::discriminant(&value.body) != std::mem::discriminant(&m.body) {
                return Err(invalid("Companion item kind is immutable"));
            }
            value.clone()
        } else {
            if !matches!(m.base, Base::Absent) || self.mark_id_taken(&m.id) {
                return Err(collision());
            }
            if self.companion_items.len() >= 10000 {
                return Err(limit("Too many companion items"));
            }
            CompanionItemView {
                id: m.id.clone(),
                author_id: author.clone(),
                head: head(op),
                tombstone: true,
                body: m.body.clone(),
            }
        };
        let (mut body, places) = self.placed_body(&m.body, &m.id, deps)?;
        if let (CompanionBody::Anchor { began, .. }, CompanionBody::Anchor { began: first, .. }) =
            (&mut body, &old.body)
            && current.is_some()
        {
            *began = *first;
        }
        self.remember_places(&m.id, places);
        if current.is_none() {
            old.body = body.clone();
        }
        let value = CompanionItemView {
            id: m.id.clone(),
            author_id: old.author_id.clone(),
            head: head(op),
            tombstone: m.tombstone,
            body,
        };
        if let Some(index) = current {
            Arc::make_mut(&mut self.companion_items)[index] = value.clone();
        } else {
            Arc::make_mut(&mut self.companion_items).push(value.clone());
        }
        Ok((old, value))
    }
    /// The texts `c` anchors something to that were edited after the operations it names: the other device had not seen those edits.
    pub(crate) fn outdated_anchors<'a>(&self, c: &'a Command) -> Vec<&'a MarkId> {
        let mutations: Vec<&CompanionMutation> = match &c.body {
            CommandBody::CompanionMarks { mutations } => mutations.iter().collect(),
            CommandBody::Marks { mutations } => mutations
                .iter()
                .filter_map(|m| match m {
                    MarkMutation::SetCompanionItem { mutation } => Some(mutation),
                    _ => None,
                })
                .collect(),
            _ => vec![],
        };
        mutations
            .into_iter()
            .filter_map(|m| match &m.body {
                CompanionBody::Anchor {
                    target: AnchorTarget::Text { block_id, .. },
                    ..
                } => Some(block_id),
                _ => None,
            })
            .filter(|id| {
                self.text_blocks
                    .iter()
                    .any(|b| b.id == **id && !c.dependencies.contains(&b.head.operation_id))
            })
            .collect()
    }
    /// `body`, once what it hangs from is there. An anchor made on an older text is moved with the edits made since (`text_missed`), as it would
    /// have been had it come first, so the order two devices met in does not matter; with it, where it was before each of them.
    fn placed_body(
        &self,
        body: &CompanionBody,
        item_id: &MarkId,
        deps: &HashSet<&OperationId>,
    ) -> CoreResult<(CompanionBody, Vec<(OperationId, AnchorTarget)>)> {
        let mut body = body.clone();
        let mut places = vec![];
        if let CompanionBody::Anchor { target, .. } = &mut body
            && let AnchorTarget::Text { block_id, .. } = target
            && let Some(block) = self.text_blocks.iter().find(|b| b.id == *block_id)
            && !deps.contains(&block.head.operation_id)
        {
            let (_, edits) = self
                .text_missed
                .iter()
                .find(|(id, _)| id == block_id)
                .ok_or_else(dependency)?;
            for edit in edits {
                let before = target.clone();
                follow(target, &edit.change);
                // An undo puts back what stood before the edit it takes back.
                if let Some((_, place)) = places
                    .iter()
                    .find(|(op, _)| Some(op) == edit.undid.as_ref())
                {
                    *target = AnchorTarget::clone(place);
                }
                places.push((edit.operation.clone(), before));
            }
        }
        match &mut body {
            CompanionBody::Anchor { target, .. } => match target {
                AnchorTarget::Text {
                    block_id,
                    start,
                    end,
                    detached,
                } => {
                    let block = self
                        .text_blocks
                        .iter()
                        .find(|b| b.id == *block_id)
                        .ok_or_else(missing)?;
                    if *end as usize > block.text.len()
                        || !block.text.is_char_boundary(*start as usize)
                        || !block.text.is_char_boundary(*end as usize)
                        || (!*detached && start == end)
                    {
                        return Err(invalid("Anchor range must name existing text"));
                    }
                }
                AnchorTarget::Canvas { sheet_id, .. } => {
                    let sheet = self
                        .sheets
                        .iter()
                        .find(|s| s.id == *sheet_id)
                        .ok_or_else(missing)?;
                    require(deps, &sheet.creation)?;
                }
            },
            CompanionBody::MarginNote { anchor_id, .. }
            | CompanionBody::Picture { anchor_id, .. }
            | CompanionBody::OldSketch { anchor_id, .. }
            | CompanionBody::Sketch { anchor_id, .. }
            | CompanionBody::Stand { anchor_id, .. }
            | CompanionBody::Ink { anchor_id, .. } => {
                // Live is enough here and below, and only for an edit made here: a pin, a move or a removal made on the other device since
                // must not have one device refuse what the other keeps. What hangs from a removed item stays, hidden.
                self.companion_items
                    .iter()
                    .find(|v| {
                        v.id == *anchor_id
                            && !(self.made_here && v.tombstone)
                            && matches!(v.body, CompanionBody::Anchor { .. })
                    })
                    .ok_or_else(missing)?;
                if let CompanionBody::Stand {
                    how: Standing::Aside { by: Some(by), .. },
                    ..
                } = &body
                {
                    self.companion_items
                        .iter()
                        .find(|v| v.id == *by && matches!(v.body, CompanionBody::Anchor { .. }))
                        .ok_or_else(missing)?;
                }
            }
            CompanionBody::ThreadMessage {
                margin_id, order, ..
            } => {
                self.companion_items
                    .iter()
                    .find(|v| {
                        v.id == *margin_id
                            && !(self.made_here && v.tombstone)
                            && matches!(v.body, CompanionBody::MarginNote { .. })
                    })
                    .ok_or_else(missing)?;
                if self.companion_items.iter().any(|v| v.id != *item_id && !v.tombstone && matches!(&v.body, CompanionBody::ThreadMessage { margin_id: id, order: n, .. } if id == margin_id && n == order)) { return Err(invalid("Thread order must be unique")); }
            }
        }
        Ok((body, places))
    }
    /// An anchor that came after edits of its text was at `places` before them: undoing one puts it back there, as on the device that had it first.
    fn remember_places(&mut self, id: &MarkId, places: Vec<(OperationId, AnchorTarget)>) {
        for (operation, target) in places {
            let AnchorTarget::Text { block_id, .. } = &target else {
                continue;
            };
            for h in self.histories.values_mut() {
                for action in h.undo.iter_mut().chain(h.redo.iter_mut()) {
                    if action.operation != operation {
                        continue;
                    }
                    let texts = &mut Arc::make_mut(action).before.texts;
                    for edit in texts.iter_mut().filter(|e| e.mark_id == *block_id) {
                        edit.anchor_restore.retain(|r| r.id != *id);
                        edit.anchor_restore.push(AnchorRestore {
                            id: id.clone(),
                            target: target.clone(),
                        });
                    }
                }
            }
        }
    }
    pub(crate) fn check_companion_history(
        &self,
        values: &[CompanionItemView],
        author: &AuthorId,
        deps: &HashSet<&OperationId>,
    ) -> CoreResult<()> {
        let h = self.histories.get(author).ok_or_else(stale)?;
        for v in values {
            let current = self
                .companion_items
                .iter()
                .find(|c| c.id == v.id)
                .ok_or_else(stale)?;
            check_history_head(&h.expected, (&v.id).into(), &current.head, deps)?;
        }
        Ok(())
    }
    pub(crate) fn move_anchors(&mut self, block: &MarkId, offset: u32, delete: u32, insert: u32) {
        fn move_item(
            value: &mut CompanionItemView,
            block: &MarkId,
            offset: u32,
            delete: u32,
            insert: u32,
        ) {
            let CompanionBody::Anchor {
                target:
                    AnchorTarget::Text {
                        block_id,
                        start,
                        end,
                        detached,
                    },
                ..
            } = &mut value.body
            else {
                return;
            };
            if block_id != block {
                return;
            }
            move_passage(start, end, detached, offset, delete, insert);
        }
        self.edit_items(
            |v| {
                matches!(&v.body, CompanionBody::Anchor { target: AnchorTarget::Text { block_id, .. }, .. }
                    if block_id == block)
            },
            |v| move_item(v, block, offset, delete, insert),
        );
    }
}

/// Moves an anchor's passage as one edit of its text does (`State::apply_text_edit`).
fn follow(target: &mut AnchorTarget, change: &TextChange) {
    let AnchorTarget::Text {
        start,
        end,
        detached,
        ..
    } = target
    else {
        return;
    };
    match change {
        TextChange::Splice {
            offset,
            delete,
            insert,
        } => move_passage(start, end, detached, *offset, *delete, insert.len() as u32),
        TextChange::Tombstone(deleted) => *detached = *deleted || start == end,
        _ => {}
    }
}

/// Where a passage is after one splice of its text; detached when all of it went.
fn move_passage(
    start: &mut u32,
    end: &mut u32,
    detached: &mut bool,
    offset: u32,
    delete: u32,
    insert: u32,
) {
    let cut_end = offset.saturating_add(delete);
    let map = |p: u32, right: bool| {
        if p < offset || (p == offset && !right) {
            p
        } else if p >= cut_end {
            p.saturating_sub(delete).saturating_add(insert)
        } else {
            offset.saturating_add(if right { insert } else { 0 })
        }
    };
    // At an insertion at the start, the original passage follows the insertion.
    let new_start = map(*start, true);
    let new_end = map(*end, false).max(new_start);
    if delete > 0 && offset <= *start && cut_end >= *end {
        *detached = true;
    }
    *start = new_start;
    *end = new_end;
}

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum CompanionMode {
    Off,
    WhenAsked,
    ThinksWithYou,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum MarginKind {
    Question,
    Explanation,
    Flag,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum MarginState {
    Open,
    Pinned,
    Dismissed,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum MessageWho {
    You,
    Companion,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct CompanionSource {
    pub title: String,
    pub url: String,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum AnchorTarget {
    Text {
        block_id: MarkId,
        start: u32,
        end: u32,
        detached: bool,
    },
    Canvas {
        sheet_id: SheetId,
        x: f64,
        y: f64,
        width: f64,
        height: f64,
    },
}
/// Why Syncr began an answer by itself.
#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum Began {
    /// A written ?.
    Question,
    /// A written =.
    Sum,
    /// A long pause.
    Noticed,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum CompanionBody {
    Anchor {
        target: AnchorTarget,
        /// Why Syncr began the answer that hangs here by itself. None: the owner asked, or it is no answer's. Set when
        /// the anchor is first stored and kept from then on.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        #[uniffi(default = None)]
        began: Option<Began>,
    },
    MarginNote {
        anchor_id: MarkId,
        kind: MarginKind,
        text: String,
        reader: String,
        state: MarginState,
        sources: Vec<CompanionSource>,
    },
    ThreadMessage {
        margin_id: MarkId,
        order: u32,
        who: MessageWho,
        text: String,
        sources: Vec<CompanionSource>,
    },
    /// Made by builds before ink. Read, merged and synced; never shown, and the companion cannot add one.
    Picture {
        anchor_id: MarkId,
        title: String,
        svg: String,
    },
    /// A sketch as builds before the drawing language stored it, by the kind of drawing it was. Read, merged and synced;
    /// never shown, and the companion cannot add one. Its JSON is part of stored identities: nothing here may change.
    #[serde(rename = "Sketch")]
    OldSketch {
        anchor_id: MarkId,
        item_json: String,
        seed: u32,
        column_width: f32,
        offset_x: f32,
        offset_y: f32,
        #[serde(default)]
        clusters: Vec<crate::StrokeCluster>,
        #[serde(default)]
        captions: Vec<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        edits: Vec<SketchEdit>,
        #[serde(default, skip_serializing_if = "is_zero")]
        synth_version: u32,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        obstacles: Vec<crate::SketchRect>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        style: Option<String>,
    },
    /// A drawing the companion made, kept as its lines in the drawing language and penned anew whenever it is shown,
    /// in place of the 50 to 500 strokes it comes to.
    #[serde(rename = "Lines")]
    Sketch {
        anchor_id: MarkId,
        /// Everything in its final place, in canvas units from the corner of the sketch's own page.
        lines: String,
        /// The hand's chance: the same lines and seed draw the same strokes.
        seed: u32,
        /// Where the page's corner is: from the column's left edge and the anchored text's bottom, or, for a pinned
        /// one, on the canvas.
        offset_x: f32,
        offset_y: f32,
        /// Marks on handwriting: it stays where that is, and takes no room under a paragraph.
        pinned: bool,
        /// The owner's changes to the drawn strokes, as `edit_sketch` writes them. The last one for a stroke wins.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        #[uniffi(default = [])]
        edits: Vec<SketchEdit>,
    },
    /// Where the answer hung from `anchor_id` stands. The newest live record for an anchor wins; none means in the text.
    Stand { anchor_id: MarkId, how: Standing },
    /// Ties handwriting to the words it was written by. `x`, `y` is where the anchor's reference point was when these
    /// strokes were made: the shift shown is where it is now minus that, so no stored stroke is ever moved. The newest
    /// live record for a stroke wins.
    Ink {
        anchor_id: MarkId,
        strokes: Vec<MarkId>,
        x: f32,
        y: f32,
        /// A drawing, which keeps its own room under its paragraph. None: a mark on words, which goes where they go.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        #[uniffi(default = None)]
        room: Option<crate::InkRoom>,
    },
}
fn is_zero(v: &u32) -> bool {
    *v == 0
}
/// What one drawn stroke of a sketch has become.
// shortcut: `index` names the same stroke only while the core pens an item the same way; keep every stroke's samples
// in the record if the letters or the pen change after launch.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct SketchEdit {
    /// The stroke's place in what the record draws with no edits. One past the end is ignored.
    pub index: u32,
    /// What is drawn instead, in order; none: the stroke is erased.
    pub parts: Vec<SketchPart>,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct SketchPart {
    /// A piece the eraser left, as SYNS bytes in the sketch's own coordinates (what `synthesize_sketch(body, 0, 0)`
    /// draws in). None: the whole stroke as drawn, allowed only as the one part.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        with = "base64_bytes"
    )]
    #[uniffi(default = None)]
    pub samples: Option<Vec<u8>>,
    /// Moves, resizes and turns the points, in the sketch's own coordinates. Line width stays the brush's.
    pub transform: Affine,
    /// None: as drawn.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[uniffi(default = None)]
    pub brush: Option<Brush>,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct CompanionItemView {
    pub id: MarkId,
    pub author_id: AuthorId,
    pub head: EntityHead,
    pub tombstone: bool,
    pub body: CompanionBody,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct CompanionSettings {
    pub tell: String,
    pub mode: CompanionMode,
    pub web: bool,
    pub active_reader: String,
    pub colour: InkColour,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct CompanionSettingsView {
    pub head: EntityHead,
    pub settings: CompanionSettings,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct CompanionMutation {
    pub id: MarkId,
    pub base: Base,
    pub tombstone: bool,
    pub body: CompanionBody,
}
