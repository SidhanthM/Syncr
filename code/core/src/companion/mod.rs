//! Additive companion entities. Text remains owned by the text reducer; anchors follow
//! its single splice path. Entity history is isolated by the submitter's author ID.
#[cfg(test)]
mod golden_tests;
#[cfg(test)]
mod tests;

use crate::{
    error::{collision, invalid, limit, missing, stale},
    model::reducer::{Action, Side, State, check_base, check_history_head, head, require},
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
        > 65536
    {
        return Err(limit("Companion item exceeds 64 KiB"));
    }
    match body {
        CompanionBody::Anchor { target } => match target {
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
        CompanionBody::Picture {
            anchor_id,
            title,
            svg,
        } => {
            crate::model::validation::id(anchor_id.as_str())?;
            bounded(title, 256, false)?;
            let clean = filter_picture(svg.clone()).map_err(|_| invalid("Invalid picture SVG"))?;
            if clean != *svg {
                return Err(invalid("Picture SVG must be filtered before submission"));
            }
        }
        CompanionBody::Drawing {
            anchor_id,
            title,
            width,
            height,
            steps,
        } => {
            crate::model::validation::id(anchor_id.as_str())?;
            bounded(title, 256, false)?;
            finite(&[*width, *height])?;
            if !(100.0..=1600.0).contains(width)
                || !(100.0..=1600.0).contains(height)
                || steps.is_empty()
                || steps.len() > 12
            {
                return Err(invalid("Invalid drawing box or steps"));
            }
            if steps.iter().map(|s| s.primitives.len()).sum::<usize>() > 400 {
                return Err(limit("Drawing exceeds 400 primitives"));
            }
            let point = |x: f64, y: f64| -> CoreResult<()> {
                finite(&[x, y])?;
                if x < 0.0 || y < 0.0 || x > *width || y > *height {
                    return Err(invalid("Drawing point outside box"));
                }
                Ok(())
            };
            for step in steps {
                bounded(&step.caption, 512, true)?;
                for p in &step.primitives {
                    match p {
                        DrawingPrimitive::Line { from, to }
                        | DrawingPrimitive::Arrow { from, to } => {
                            point(from.x, from.y)?;
                            point(to.x, to.y)?;
                        }
                        DrawingPrimitive::Polyline { points }
                        | DrawingPrimitive::ShadedRegion { points } => {
                            let min = if matches!(p, DrawingPrimitive::ShadedRegion { .. }) {
                                3
                            } else {
                                2
                            };
                            if points.len() < min || points.len() > 128 {
                                return Err(limit("Invalid drawing point count"));
                            }
                            for p in points {
                                point(p.x, p.y)?;
                            }
                        }
                        DrawingPrimitive::Rectangle {
                            x,
                            y,
                            width: w,
                            height: h,
                        }
                        | DrawingPrimitive::Ellipse {
                            x,
                            y,
                            width: w,
                            height: h,
                        } => {
                            point(*x, *y)?;
                            finite(&[*w, *h])?;
                            if *w < 0.0 || *h < 0.0 {
                                return Err(invalid("Invalid drawing shape"));
                            }
                            point(x + w, y + h)?;
                        }
                        DrawingPrimitive::Dot { x, y, size } => {
                            point(*x, *y)?;
                            finite(&[*size])?;
                            if !(1.0..=24.0).contains(size) {
                                return Err(invalid("Invalid dot size"));
                            }
                        }
                        DrawingPrimitive::Label { x, y, text, size } => {
                            point(*x, *y)?;
                            bounded(text, 256, false)?;
                            finite(&[*size])?;
                            if !(10.0..=40.0).contains(size) {
                                return Err(invalid("Invalid label size"));
                            }
                        }
                    }
                }
            }
        }
    }
    Ok(())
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
                if let CompanionBody::Anchor { target } = &mut item.body
                    && let Some(value) = values.iter().find(|v| v.id == item.id)
                {
                    *target = value.target.clone();
                }
            },
        );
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
            let current = self.companion_items.iter().position(|v| v.id == m.id);
            let old = if let Some(index) = current {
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
            self.check_companion_reference(&m.body, &m.id, op, deps)?;
            let value = CompanionItemView {
                id: m.id.clone(),
                author_id: old.author_id.clone(),
                head: head(op),
                tombstone: m.tombstone,
                body: m.body.clone(),
            };
            if let Some(index) = current {
                Arc::make_mut(&mut self.companion_items)[index] = value.clone();
            } else {
                Arc::make_mut(&mut self.companion_items).push(value.clone());
            }
            before.push(old);
            after.push(value);
        }
        let history = self.histories.entry(author.clone()).or_default();
        let expected = Arc::make_mut(&mut history.expected);
        for value in &after {
            expected.insert((&value.id).into(), op.clone());
        }
        history.undo.push(Arc::new(Action {
            operation: op.clone(),
            before: Side {
                companion: before,
                ..Side::default()
            },
            after: Side {
                companion: after,
                ..Side::default()
            },
        }));
        history.redo.clear();
        Ok(())
    }
    fn check_companion_reference(
        &self,
        body: &CompanionBody,
        item_id: &MarkId,
        op: &OperationId,
        deps: &HashSet<&OperationId>,
    ) -> CoreResult<()> {
        match body {
            CompanionBody::Anchor { target } => match target {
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
                    require(deps, &block.head.operation_id)?;
                    if *end as usize > block.text.len()
                        || !block.text.is_char_boundary(*start as usize)
                        || !block.text.is_char_boundary(*end as usize)
                        || (!detached && start == end)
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
            | CompanionBody::Drawing { anchor_id, .. }
            | CompanionBody::Picture { anchor_id, .. } => {
                let anchor = self
                    .companion_items
                    .iter()
                    .find(|v| {
                        v.id == *anchor_id
                            && !v.tombstone
                            && matches!(v.body, CompanionBody::Anchor { .. })
                    })
                    .ok_or_else(missing)?;
                if anchor.head.operation_id != *op {
                    require(deps, &anchor.head.operation_id)?;
                }
            }
            CompanionBody::ThreadMessage {
                margin_id, order, ..
            } => {
                let margin = self
                    .companion_items
                    .iter()
                    .find(|v| {
                        v.id == *margin_id
                            && !v.tombstone
                            && matches!(v.body, CompanionBody::MarginNote { .. })
                    })
                    .ok_or_else(missing)?;
                if margin.head.operation_id != *op {
                    require(deps, &margin.head.operation_id)?;
                }
                if self.companion_items.iter().any(|v| v.id != *item_id && !v.tombstone && matches!(&v.body, CompanionBody::ThreadMessage { margin_id: id, order: n, .. } if id == margin_id && n == order)) { return Err(invalid("Thread order must be unique")); }
            }
        }
        Ok(())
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
            } = &mut value.body
            else {
                return;
            };
            if block_id != block {
                return;
            }
            let cut_end = offset + delete;
            let map = |p: u32, right: bool| {
                if p < offset || (p == offset && !right) {
                    p
                } else if p >= cut_end {
                    p - delete + insert
                } else {
                    offset + if right { insert } else { 0 }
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
        self.edit_items(
            |v| {
                matches!(&v.body, CompanionBody::Anchor { target: AnchorTarget::Text { block_id, .. } }
                    if block_id == block)
            },
            |v| move_item(v, block, offset, delete, insert),
        );
    }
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
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct DrawingPoint {
    pub x: f64,
    pub y: f64,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum DrawingPrimitive {
    Line {
        from: DrawingPoint,
        to: DrawingPoint,
    },
    Polyline {
        points: Vec<DrawingPoint>,
    },
    Arrow {
        from: DrawingPoint,
        to: DrawingPoint,
    },
    Rectangle {
        x: f64,
        y: f64,
        width: f64,
        height: f64,
    },
    Ellipse {
        x: f64,
        y: f64,
        width: f64,
        height: f64,
    },
    Dot {
        x: f64,
        y: f64,
        size: f64,
    },
    ShadedRegion {
        points: Vec<DrawingPoint>,
    },
    Label {
        x: f64,
        y: f64,
        text: String,
        size: f64,
    },
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct CompanionDrawingStep {
    pub caption: String,
    pub primitives: Vec<DrawingPrimitive>,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum CompanionBody {
    Anchor {
        target: AnchorTarget,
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
    Picture {
        anchor_id: MarkId,
        title: String,
        svg: String,
    },
    Drawing {
        anchor_id: MarkId,
        title: String,
        width: f64,
        height: f64,
        steps: Vec<CompanionDrawingStep>,
    },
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
