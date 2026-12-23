//! In-memory candidate projection; it is installed only by the same transaction as the log.
use crate::{
    error::{collision, dependency, missing, stale},
    ids::TargetKey,
    model::text::{Splices, TextEdit, TextEffect},
    pages::{CanvasStyle, Headed, PageEdit, install_page_edit},
    *,
};
use serde::{Deserialize, Serialize};
use std::{
    borrow::Cow,
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    sync::Arc,
};

#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct Sheet {
    pub id: SheetId,
    pub creation: OperationId,
    // A Note's sheet is a page; a Canvas's one sheet leaves these unset.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub page_width: f32,
    #[serde(default, skip_serializing_if = "is_zero")]
    pub page_height: f32,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub auto_height: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub tombstone: bool,
    // None until a page command changes it: the creation head.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub page_head: Option<EntityHead>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub style: Option<Headed<PageStyle>>,
}
fn is_zero(value: &f32) -> bool {
    *value == 0.0
}
impl Sheet {
    pub fn new(id: SheetId, creation: OperationId) -> Self {
        Self {
            id,
            creation,
            page_width: 0.0,
            page_height: 0.0,
            auto_height: false,
            tombstone: false,
            page_head: None,
            style: None,
        }
    }
}
/// What one direction of an action puts back, per kind of entity.
#[derive(Clone, Default)]
pub(crate) struct Side {
    pub strokes: Vec<StrokeView>,
    pub texts: Vec<TextEdit>,
    pub companion: Vec<CompanionItemView>,
    pub images: Vec<ImageMarkView>,
    pub pages: Vec<PageEdit>,
}
impl Side {
    /// The entities it puts back. Marks and page sheets share the keys of [`History::expected`].
    fn keys(&self) -> impl Iterator<Item = TargetKey> + '_ {
        (self.strokes.iter().map(|v| (&v.id).into()))
            .chain(self.texts.iter().map(|v| (&v.mark_id).into()))
            .chain(self.companion.iter().map(|v| (&v.id).into()))
            .chain(self.images.iter().map(|v| (&v.id).into()))
            .chain(self.pages.iter().map(|v| (&v.sheet_id).into()))
    }
}
/// One undo step: what undo (`before`) and redo (`after`) put back.
#[derive(Clone, Deserialize)]
#[serde(from = "StoredAction<'static>")]
pub(crate) struct Action {
    pub operation: OperationId,
    pub before: Side,
    pub after: Side,
}
/// An action as the stored projection spells it, each side of each kind under its own key. The keys and their order are
/// stored data. Borrowed to write, owned when read.
#[derive(Serialize, Deserialize)]
struct StoredAction<'a> {
    operation: Cow<'a, OperationId>,
    before: Cow<'a, [StrokeView]>,
    after: Cow<'a, [StrokeView]>,
    #[serde(default, skip_serializing_if = "none")]
    text_before: Cow<'a, [TextEdit]>,
    #[serde(default, skip_serializing_if = "none")]
    text_after: Cow<'a, [TextEdit]>,
    #[serde(default, skip_serializing_if = "none")]
    companion_before: Cow<'a, [CompanionItemView]>,
    #[serde(default, skip_serializing_if = "none")]
    companion_after: Cow<'a, [CompanionItemView]>,
    #[serde(default, skip_serializing_if = "none")]
    image_before: Cow<'a, [ImageMarkView]>,
    #[serde(default, skip_serializing_if = "none")]
    image_after: Cow<'a, [ImageMarkView]>,
    #[serde(default, skip_serializing_if = "none")]
    page_before: Cow<'a, [PageEdit]>,
    #[serde(default, skip_serializing_if = "none")]
    page_after: Cow<'a, [PageEdit]>,
}
fn none<T>(list: &[T]) -> bool {
    list.is_empty()
}
impl Serialize for Action {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let (before, after) = (&self.before, &self.after);
        StoredAction {
            operation: Cow::Borrowed(&self.operation),
            before: Cow::Borrowed(&before.strokes),
            after: Cow::Borrowed(&after.strokes),
            text_before: Cow::Borrowed(&before.texts),
            text_after: Cow::Borrowed(&after.texts),
            companion_before: Cow::Borrowed(&before.companion),
            companion_after: Cow::Borrowed(&after.companion),
            image_before: Cow::Borrowed(&before.images),
            image_after: Cow::Borrowed(&after.images),
            page_before: Cow::Borrowed(&before.pages),
            page_after: Cow::Borrowed(&after.pages),
        }
        .serialize(serializer)
    }
}
impl From<StoredAction<'_>> for Action {
    fn from(stored: StoredAction<'_>) -> Self {
        Self {
            operation: stored.operation.into_owned(),
            before: Side {
                strokes: stored.before.into_owned(),
                texts: stored.text_before.into_owned(),
                companion: stored.companion_before.into_owned(),
                images: stored.image_before.into_owned(),
                pages: stored.page_before.into_owned(),
            },
            after: Side {
                strokes: stored.after.into_owned(),
                texts: stored.text_after.into_owned(),
                companion: stored.companion_after.into_owned(),
                images: stored.image_after.into_owned(),
                pages: stored.page_after.into_owned(),
            },
        }
    }
}
#[derive(Clone, Default, Serialize, Deserialize)]
pub(crate) struct History {
    // Shared, like the entity lists of `State`: every commit works on a clone of the state, which then copies only what
    // the command writes.
    pub undo: Vec<Arc<Action>>,
    pub redo: Vec<Arc<Action>>,
    pub expected: Arc<BTreeMap<TargetKey, OperationId>>,
}
/// Undo and redo may replace entity `id` only while it still has the head its history last
/// gave it (`History::expected`), and the command must depend on that head.
pub(crate) fn check_history_head(
    expected: &BTreeMap<TargetKey, OperationId>,
    key: TargetKey,
    current: &EntityHead,
    deps: &HashSet<&OperationId>,
) -> CoreResult<()> {
    if expected.get(&key) != Some(&current.operation_id) {
        return Err(stale());
    }
    require(deps, &current.operation_id)
}
#[derive(Serialize, Deserialize)]
pub(crate) struct MarkEffect {
    pub mark_id: MarkId,
    pub before: Option<StrokeView>,
    pub after: StrokeView,
}
#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct State {
    pub note_id: NoteId,
    pub title: String,
    #[serde(default)]
    pub notebook: Option<String>,
    pub archived: bool,
    pub creation: OperationId,
    pub metadata_head: EntityHead,
    pub sheets: Vec<Sheet>,
    // `pages` is a Note's page order; a Canvas has none.
    #[serde(default, skip_serializing_if = "is_note")]
    pub kind: NoteKind,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub pages: Vec<SheetId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub page_style: Option<Headed<PageStyle>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub canvas_style: Option<Headed<CanvasStyle>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waypoint_list: Option<Headed<Vec<Waypoint>>>,
    // The entity lists are shared between a state and its clone until one is written (`Arc::make_mut`).
    pub strokes: Arc<Vec<StrokeView>>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub text_blocks: Arc<Vec<TextBlockView>>,
    // Candidate-only effects; persisted separately in the commit transaction.
    #[serde(skip)]
    pub text_effects: Vec<TextEffect>,
    // For the command being applied: how the text its anchors name changed since they were made (`store::missed_text`).
    #[serde(skip)]
    pub text_missed: Vec<(MarkId, Splices)>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub companion_items: Arc<Vec<CompanionItemView>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub companion_settings: Option<CompanionSettingsView>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub images: Arc<Vec<ImageMarkView>>,
    pub sequence: u64,
    pub histories: BTreeMap<AuthorId, History>,
}
fn is_note(kind: &NoteKind) -> bool {
    *kind == NoteKind::Note
}
pub(crate) const IDENTITY: Affine = Affine {
    a: 1.0,
    b: 0.0,
    c: 0.0,
    d: 1.0,
    tx: 0.0,
    ty: 0.0,
};

pub(crate) fn head(operation: &OperationId) -> EntityHead {
    EntityHead {
        operation_id: operation.clone(),
        confirmed_revision: None,
    }
}
impl State {
    pub fn new(r: &CreateNoteRequest) -> Self {
        let mut first = Sheet::new(r.first_sheet_id.clone(), r.operation_id.clone());
        let mut pages = vec![];
        // A new Note has one page, which grows with its content.
        if r.kind == NoteKind::Note {
            first.page_width = AUTO_PAGE_WIDTH;
            first.page_height = AUTO_PAGE_MIN_HEIGHT;
            first.auto_height = true;
            pages.push(first.id.clone());
        }
        Self {
            note_id: r.note_id.clone(),
            title: r.title.clone(),
            notebook: r.notebook.clone(),
            archived: false,
            creation: r.operation_id.clone(),
            metadata_head: head(&r.operation_id),
            sheets: vec![first],
            kind: r.kind,
            pages,
            page_style: None,
            canvas_style: None,
            waypoint_list: None,
            strokes: Arc::default(),
            text_blocks: Arc::default(),
            text_effects: vec![],
            text_missed: vec![],
            companion_items: Arc::default(),
            companion_settings: None,
            images: Arc::default(),
            sequence: 1,
            histories: BTreeMap::new(),
        }
    }
    /// `content_bottom` is the lowest content on the auto-height page (see
    /// `content_bottom()`); it is only read when the note has such a page.
    pub fn snapshot(
        &self,
        author: &AuthorId,
        cursor: EventCursor,
        content_bottom: f32,
    ) -> NoteSnapshot {
        let reach = |stack: fn(&History) -> &Vec<Arc<Action>>| {
            let history = self.histories.get(author)?;
            let (at, dependencies) = self.reachable(stack(history), &history.expected)?;
            Some((stack(history)[at].operation.clone(), dependencies))
        };
        let (undo_target, undo_dependencies) = reach(|h| &h.undo).unzip();
        let (redo_target, redo_dependencies) = reach(|h| &h.redo).unzip();
        NoteSnapshot {
            note_id: self.note_id.clone(),
            title: self.title.clone(),
            notebook: self.notebook.clone(),
            metadata_head: self.metadata_head.clone(),
            sheets: self.sheet_views(),
            strokes: self.strokes.to_vec(),
            local_sequence: self.sequence,
            cursor,
            undo_target,
            redo_target,
            undo_dependencies: undo_dependencies.unwrap_or_default(),
            redo_dependencies: redo_dependencies.unwrap_or_default(),
            archived: self.archived,
            text_blocks: self.text_blocks.to_vec(),
            companion_items: self.companion_items.to_vec(),
            companion_settings: self.companion_settings.clone(),
            images: self.images.to_vec(),
            kind: self.kind,
            pages: self.page_views(content_bottom),
            page_style: self.page_style_view(),
            canvas_background: self.canvas_background_view(),
            waypoints: self.waypoints_view(),
        }
    }
    pub(crate) fn sheet_views(&self) -> Vec<SheetView> {
        self.sheets
            .iter()
            .map(|s| SheetView {
                id: s.id.clone(),
                creation_operation_id: s.creation.clone(),
            })
            .collect()
    }
    /// The current heads of the entities `action` changed (at most 1,024, tombstones included), by ID. A list each: a mark and a page may
    /// be spelled alike.
    fn heads_of(&self, action: &Action) -> BTreeMap<TargetKey, Vec<OperationId>> {
        let mut heads: BTreeMap<TargetKey, Vec<OperationId>> =
            action.after.keys().map(|key| (key, vec![])).collect();
        let mut add = |id: &str, head: &EntityHead| {
            if let Some(found) = heads.get_mut(id) {
                found.push(head.operation_id.clone());
            }
        };
        (self.strokes.iter()).for_each(|v| add(v.id.as_str(), &v.head));
        (self.text_blocks.iter()).for_each(|v| add(v.id.as_str(), &v.head));
        (self.companion_items.iter()).for_each(|v| add(v.id.as_str(), &v.head));
        (self.images.iter()).for_each(|v| add(v.id.as_str(), &v.head));
        (self.sheets.iter()).for_each(|s| add(s.id.as_str(), &s.page_head()));
        heads
    }
    /// Where the newest step of `stack` is that can still be taken back, and what a command that does it depends on. Every entity the
    /// step changed must have the head this history last gave it: a step another author has changed something of since can never be
    /// taken back, so it is passed over instead of blocking the ones below it.
    fn reachable(
        &self,
        stack: &[Arc<Action>],
        expected: &BTreeMap<TargetKey, OperationId>,
    ) -> Option<(usize, Vec<OperationId>)> {
        stack.iter().enumerate().rev().find_map(|(at, action)| {
            let heads = self.heads_of(action);
            let ours = (heads.iter())
                .all(|(key, now)| expected.get(key).is_some_and(|last| now.contains(last)));
            ours.then(|| {
                let dependencies: BTreeSet<_> = heads.into_values().flatten().collect();
                (at, dependencies.into_iter().collect())
            })
        })
    }
    /// The strokes that differ from `previous`, in this state's order, each with its state before (None for a new stroke) and after.
    /// The previous strokes are indexed by ID once, so the cost is linear in the note, not quadratic (the first match wins, as a search would).
    pub fn mark_effects_since(&self, previous: &Self) -> Vec<MarkEffect> {
        // Still shared: the command wrote no stroke, and there is nothing to index.
        if Arc::ptr_eq(&self.strokes, &previous.strokes) {
            return vec![];
        }
        let mut before: HashMap<&str, &StrokeView> = HashMap::with_capacity(previous.strokes.len());
        for stroke in previous.strokes.iter() {
            before.entry(stroke.id.as_str()).or_insert(stroke);
        }
        self.strokes
            .iter()
            .filter_map(|after| {
                let was = before.get(after.id.as_str()).copied();
                (was != Some(after)).then(|| MarkEffect {
                    mark_id: after.id.clone(),
                    before: was.cloned(),
                    after: after.clone(),
                })
            })
            .collect()
    }
    /// A new command, with the checks asked on admission only.
    pub fn apply(&mut self, c: &Command, author: &AuthorId) -> CoreResult<ChangeKind> {
        if self.crosses_ids(&c.body) {
            return Err(collision());
        }
        self.apply_logged(c, author)
    }
    /// Whether a command would spell a new page as a mark, or a new mark as a sheet: sheets and marks share the keys
    /// of `History::expected`. The first sheet is left out of the second question (`pinned.txt` holds a text block
    /// spelled as it).
    fn crosses_ids(&self, body: &CommandBody) -> bool {
        let sheet = |id: &MarkId| {
            self.sheets
                .iter()
                .skip(1)
                .any(|s| s.id.as_str() == id.as_str())
        };
        match body {
            CommandBody::Marks { mutations } => mutations.iter().any(|m| match m {
                MarkMutation::AddStroke { mark_id, .. } | MarkMutation::AddText { mark_id, .. } => {
                    sheet(mark_id)
                }
                MarkMutation::AddPage { sheet_id, .. } => {
                    self.mark_id_taken(&sheet_id.as_str().into())
                }
                MarkMutation::SetCompanionItem { mutation } => {
                    matches!(mutation.base, Base::Absent) && sheet(&mutation.id)
                }
                _ => false,
            }),
            CommandBody::CompanionMarks { mutations } => mutations
                .iter()
                .any(|m| matches!(m.base, Base::Absent) && sheet(&m.id)),
            CommandBody::ImageMarks { mutations } => mutations
                .iter()
                .any(|m| matches!(m, ImageMutation::Add { image_id, .. } if sheet(image_id))),
            _ => false,
        }
    }
    /// Applies a command that was already admitted. Replay uses it directly.
    pub fn apply_logged(&mut self, c: &Command, author: &AuthorId) -> CoreResult<ChangeKind> {
        self.text_effects.clear();
        let deps: HashSet<&OperationId> = c.dependencies.iter().collect();
        let op = &c.operation_id;
        match &c.body {
            CommandBody::ImageMarks { mutations } => {
                self.apply_images(mutations, op, author, &deps)?;
                Ok(ChangeKind::MarksChanged)
            }
            CommandBody::CompanionMarks { mutations } => {
                self.apply_companion(mutations, op, author, &deps)?;
                Ok(ChangeKind::MarksChanged)
            }
            CommandBody::SetCompanionSettings { settings, base } => {
                let initial = head(&self.creation);
                let current = self
                    .companion_settings
                    .as_ref()
                    .map(|v| &v.head)
                    .unwrap_or(&initial);
                check_base(base, current, &deps)?;
                self.companion_settings = Some(CompanionSettingsView {
                    head: head(op),
                    settings: settings.clone(),
                });
                Ok(ChangeKind::MetadataChanged)
            }
            CommandBody::Marks { mutations } => {
                self.apply_marks(mutations, op, author, &deps)?;
                Ok(ChangeKind::MarksChanged)
            }
            CommandBody::SetPageStyle {
                sheet_id,
                template,
                paper,
                pattern_colour,
                spacing,
                base,
            } => {
                let style = PageStyle {
                    template: *template,
                    paper: *paper,
                    pattern_colour: *pattern_colour,
                    spacing: *spacing,
                };
                self.set_page_style(sheet_id, style, base, op, &deps)?;
                Ok(ChangeKind::MetadataChanged)
            }
            CommandBody::SetCanvasBackground {
                pattern,
                pattern_colour,
                spacing,
                paper,
                base,
            } => {
                let value = CanvasStyle {
                    pattern: *pattern,
                    pattern_colour: *pattern_colour,
                    spacing: *spacing,
                    paper: *paper,
                };
                self.set_canvas_background(value, base, op, &deps)?;
                Ok(ChangeKind::MetadataChanged)
            }
            CommandBody::SetWaypoints { waypoints, base } => {
                self.set_waypoints(waypoints, base, op, &deps)?;
                Ok(ChangeKind::MetadataChanged)
            }
            CommandBody::RenameNote { title, base } => {
                self.set_metadata(base, op, &deps, |s| s.title = title.clone())
            }
            CommandBody::SetNotebook { notebook, base } => {
                self.set_metadata(base, op, &deps, |s| s.notebook = notebook.clone())
            }
            CommandBody::SetArchived { archived, base } => {
                self.set_metadata(base, op, &deps, |s| s.archived = *archived)
            }
            CommandBody::Undo {
                target_operation_id,
            } => self.apply_history(target_operation_id, false, op, author, &deps),
            CommandBody::Redo {
                target_operation_id,
            } => self.apply_history(target_operation_id, true, op, author, &deps),
        }
    }

    /// Applies one gesture as a unit and pushes it onto the author's undo stack. The
    /// caller discards the whole state on error, so a failing mutation leaves nothing.
    fn apply_marks(
        &mut self,
        mutations: &[MarkMutation],
        op: &OperationId,
        author: &AuthorId,
        deps: &HashSet<&OperationId>,
    ) -> CoreResult<()> {
        let mut before = Side::default();
        let mut after = Side::default();
        for m in mutations {
            let (old, new) = match m {
                MarkMutation::SetCompanionItem { mutation } => {
                    let (old, new) = self.apply_companion_item(mutation, op, author, deps)?;
                    before.companion.push(old);
                    after.companion.push(new);
                    continue;
                }
                MarkMutation::AddStroke {
                    mark_id,
                    sheet_id,
                    brush,
                    ..
                } => self.add_stroke(mark_id, sheet_id, brush, op, author, deps)?,
                MarkMutation::DeleteStroke { mark_id, base } => {
                    self.edit_stroke(mark_id, base, op, deps, |s| s.tombstone = true)?
                }
                MarkMutation::RestoreStroke { mark_id, base } => {
                    self.edit_stroke(mark_id, base, op, deps, |s| s.tombstone = false)?
                }
                MarkMutation::TransformStroke {
                    mark_id,
                    base,
                    transform,
                } => {
                    self.edit_stroke(mark_id, base, op, deps, |s| s.transform = transform.clone())?
                }
                MarkMutation::RestyleStroke {
                    mark_id,
                    base,
                    brush,
                } => self.edit_stroke(mark_id, base, op, deps, |s| s.brush = brush.clone())?,
                MarkMutation::AddPage { .. }
                | MarkMutation::ResizePage { .. }
                | MarkMutation::MovePage { .. }
                | MarkMutation::DeletePage { .. }
                | MarkMutation::RestorePage { .. } => {
                    let (old, new) = self.apply_page_mutation(m, op, deps)?;
                    before.pages.push(old);
                    after.pages.push(new);
                    continue;
                }
                MarkMutation::AddText { .. }
                | MarkMutation::SpliceText { .. }
                | MarkMutation::SetTextWidth { .. }
                | MarkMutation::DeleteText { .. }
                | MarkMutation::RestoreText { .. }
                | MarkMutation::TransformText { .. }
                | MarkMutation::RestyleText { .. } => {
                    let (old, new) = self.apply_text_mutation(m, op, author, deps)?;
                    before.texts.push(old);
                    after.texts.push(new);
                    continue;
                }
            };
            before.strokes.push(old);
            after.strokes.push(new);
        }
        self.check_document_text()?;
        let history = self.histories.entry(author.clone()).or_default();
        let expected = Arc::make_mut(&mut history.expected);
        for edit in &after.texts {
            expected.insert((&edit.mark_id).into(), op.clone());
        }
        for s in &after.strokes {
            expected.insert((&s.id).into(), op.clone());
        }
        for e in &after.pages {
            expected.insert((&e.sheet_id).into(), op.clone());
        }
        for v in &after.companion {
            expected.insert((&v.id).into(), op.clone());
        }
        history.undo.push(Arc::new(Action {
            operation: op.clone(),
            before,
            after,
        }));
        history.redo.clear();
        Ok(())
    }

    /// Whether a stroke, text block, companion item or picture already has this ID.
    pub(crate) fn mark_id_taken(&self, id: &MarkId) -> bool {
        self.strokes.iter().any(|v| v.id == *id)
            || self.text_blocks.iter().any(|v| v.id == *id)
            || self.companion_items.iter().any(|v| v.id == *id)
            || self.images.iter().any(|v| v.id == *id)
    }

    /// Adds a stroke; returns (inverse, added). The inverse of an add is its tombstone.
    fn add_stroke(
        &mut self,
        mark_id: &MarkId,
        sheet_id: &SheetId,
        brush: &Brush,
        op: &OperationId,
        author: &AuthorId,
        deps: &HashSet<&OperationId>,
    ) -> CoreResult<(StrokeView, StrokeView)> {
        if self.mark_id_taken(mark_id) {
            return Err(collision());
        }
        let sheet = self
            .sheets
            .iter()
            .find(|s| s.id == *sheet_id)
            .ok_or_else(missing)?;
        require(deps, &sheet.creation)?;
        let stroke = StrokeView {
            id: mark_id.clone(),
            sheet_id: sheet_id.clone(),
            author_id: author.clone(),
            head: head(op),
            transform: IDENTITY,
            brush: brush.clone(),
            tombstone: false,
        };
        let inverse = StrokeView {
            tombstone: true,
            ..stroke.clone()
        };
        Arc::make_mut(&mut self.strokes).push(stroke.clone());
        Ok((inverse, stroke))
    }

    /// Edits an existing stroke whose head matches `base`; returns (before, after).
    fn edit_stroke(
        &mut self,
        mark_id: &MarkId,
        base: &Base,
        op: &OperationId,
        deps: &HashSet<&OperationId>,
        edit: impl FnOnce(&mut StrokeView),
    ) -> CoreResult<(StrokeView, StrokeView)> {
        let at = self
            .strokes
            .iter()
            .position(|s| s.id == *mark_id)
            .ok_or_else(missing)?;
        check_base(base, &self.strokes[at].head, deps)?;
        let stroke = &mut Arc::make_mut(&mut self.strokes)[at];
        let before = stroke.clone();
        edit(stroke);
        stroke.head = head(op);
        Ok((before, stroke.clone()))
    }

    /// Title, notebook and archive share the metadata head.
    fn set_metadata(
        &mut self,
        base: &Base,
        op: &OperationId,
        deps: &HashSet<&OperationId>,
        set: impl FnOnce(&mut Self),
    ) -> CoreResult<ChangeKind> {
        check_base(base, &self.metadata_head, deps)?;
        set(self);
        self.metadata_head = head(op);
        Ok(ChangeKind::MetadataChanged)
    }

    /// Undo or redo the author's top action, or the one below it that is [`Self::reachable`], which must be the target. Every
    /// affected entity must still carry the head this history last gave it; the whole inverse is checked before any of it is installed.
    fn apply_history(
        &mut self,
        target: &OperationId,
        redo: bool,
        op: &OperationId,
        author: &AuthorId,
        deps: &HashSet<&OperationId>,
    ) -> CoreResult<ChangeKind> {
        let history = self.histories.get(author).ok_or_else(stale)?;
        let stack = if redo { &history.redo } else { &history.undo };
        let top = stack.last().ok_or_else(stale)?;
        let at = if top.operation == *target {
            stack.len() - 1
        } else {
            self.reachable(stack, &history.expected)
                .map(|(at, _)| at)
                .filter(|&at| stack[at].operation == *target)
                .ok_or_else(stale)?
        };
        let action = &stack[at];
        let desired = if redo { &action.after } else { &action.before };
        self.check_companion_history(&desired.companion, author, deps)?;
        self.check_image_history(&desired.images, author, deps)?;
        self.check_page_history(&desired.pages, author, deps)?;
        for s in &desired.strokes {
            let current = self
                .strokes
                .iter()
                .find(|v| v.id == s.id)
                .ok_or_else(stale)?;
            check_history_head(&history.expected, (&s.id).into(), &current.head, deps)?;
        }
        for edit in &desired.texts {
            let current = self
                .text_blocks
                .iter()
                .find(|b| b.id == edit.mark_id)
                .ok_or_else(stale)?;
            check_history_head(
                &history.expected,
                (&edit.mark_id).into(),
                &current.head,
                deps,
            )?;
        }
        let Side {
            strokes,
            texts,
            companion,
            images,
            pages,
        } = desired.clone();
        let history = self.histories.get_mut(author).ok_or_else(stale)?;
        let (from, to) = if redo {
            (&mut history.redo, &mut history.undo)
        } else {
            (&mut history.undo, &mut history.redo)
        };
        // The steps passed over can never be taken back.
        from.truncate(at + 1);
        to.push(from.pop().ok_or_else(stale)?);
        let expected = Arc::make_mut(&mut history.expected);
        for mut value in strokes {
            let current = Arc::make_mut(&mut self.strokes)
                .iter_mut()
                .find(|v| v.id == value.id)
                .ok_or_else(stale)?;
            expected.insert((&value.id).into(), op.clone());
            value.head = head(op);
            *current = value;
        }
        for edit in &texts {
            expected.insert((&edit.mark_id).into(), op.clone());
        }
        for mut value in companion {
            let current = Arc::make_mut(&mut self.companion_items)
                .iter_mut()
                .find(|v| v.id == value.id)
                .ok_or_else(stale)?;
            expected.insert((&value.id).into(), op.clone());
            value.head = head(op);
            *current = value;
        }
        for mut value in images {
            let current = Arc::make_mut(&mut self.images)
                .iter_mut()
                .find(|v| v.id == value.id)
                .ok_or_else(stale)?;
            expected.insert((&value.id).into(), op.clone());
            value.seen_by_companion |= current.seen_by_companion;
            value.head = head(op);
            *current = value;
        }
        for edit in &pages {
            expected.insert((&edit.sheet_id).into(), op.clone());
            install_page_edit(&mut self.sheets, &mut self.pages, edit, op)?;
        }
        for edit in &texts {
            self.apply_text_edit(edit, op)?;
        }
        self.check_document_text()?;
        Ok(ChangeKind::HistoryChanged)
    }
}
pub(crate) fn require(deps: &HashSet<&OperationId>, operation: &OperationId) -> CoreResult<()> {
    if !deps.contains(operation) {
        return Err(dependency());
    }
    Ok(())
}
pub(crate) fn check_base(
    base: &Base,
    current: &EntityHead,
    deps: &HashSet<&OperationId>,
) -> CoreResult<()> {
    match base {
        Base::Operation { operation_id } if *operation_id == current.operation_id => {
            require(deps, operation_id)
        }
        _ => Err(stale()),
    }
}
