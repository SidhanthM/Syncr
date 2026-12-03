//! In-memory candidate projection; it is installed only by the same transaction as the log.
use crate::{
    error::{collision, dependency, invalid, missing, stale},
    ids::TargetKey,
    model::text::{TextEdit, TextEffect},
    pages::{CanvasStyle, Headed, PageEdit, install_page_edit},
    *,
};
use serde::{Deserialize, Serialize};
use std::{
    borrow::Cow,
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    sync::Arc,
};

/// Page format of a note written before the canvas amendment (note schema v1/v2). Only
/// read from stored state and creation payloads to place old sheets; never produced.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub(crate) enum LegacyPageFormat {
    /// Portrait phone page, 1600 x 3200 note units.
    Phone,
    /// 16:10 sheet, 1600 x 1000 note units (also every note created before formats).
    Sheet16x10,
}
impl LegacyPageFormat {
    pub fn page_height(format: Option<Self>) -> f32 {
        match format.unwrap_or(LegacyPageFormat::Sheet16x10) {
            LegacyPageFormat::Phone => 3200.0,
            LegacyPageFormat::Sheet16x10 => 1000.0,
        }
    }
}
#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct Sheet {
    pub id: SheetId,
    pub creation: OperationId,
    // Absent in state written before the canvas amendment; set by the v3 upgrade.
    #[serde(default)]
    pub origin_x: f32,
    #[serde(default)]
    pub origin_y: f32,
    // Page state (notes and canvases v1). Only meaningful for a sheet in `State::pages`.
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
            origin_x: 0.0,
            origin_y: 0.0,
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
    // Pre-canvas state (schema v1/v2) only: read to place old sheets, never written
    // again. Absent before page formats existed (Sheet16x10) and in canvas state.
    #[serde(rename = "page_format", default, skip_serializing)]
    pub legacy_page_format: Option<LegacyPageFormat>,
    #[serde(default)]
    pub notebook: Option<String>,
    // Absent in note state written before archiving existed: not archived.
    #[serde(default)]
    pub archived: bool,
    pub creation: OperationId,
    pub metadata_head: EntityHead,
    pub structure_head: EntityHead,
    pub sheets: Vec<Sheet>,
    // Notes and canvases v1. A note written before has none of these: a Note, no page list
    // (its first sheet is its one page), no styles.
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
        Self {
            note_id: r.note_id.clone(),
            title: r.title.clone(),
            legacy_page_format: None,
            notebook: r.notebook.clone(),
            archived: false,
            creation: r.operation_id.clone(),
            metadata_head: head(&r.operation_id),
            structure_head: head(&r.operation_id),
            sheets: vec![Sheet::new(r.first_sheet_id.clone(), r.operation_id.clone())],
            kind: r.kind,
            pages: vec![],
            page_style: None,
            canvas_style: None,
            waypoint_list: None,
            strokes: Arc::default(),
            text_blocks: Arc::default(),
            text_effects: vec![],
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
        let history = self.histories.get(author);
        let undo = history.and_then(|h| h.undo.last());
        let redo = history.and_then(|h| h.redo.last());
        NoteSnapshot {
            note_id: self.note_id.clone(),
            title: self.title.clone(),
            notebook: self.notebook.clone(),
            metadata_head: self.metadata_head.clone(),
            structure_head: self.structure_head.clone(),
            sheets: self.sheet_views(),
            strokes: self.strokes.to_vec(),
            local_sequence: self.sequence,
            cursor,
            undo_target: undo.map(|a| a.operation.clone()),
            redo_target: redo.map(|a| a.operation.clone()),
            undo_dependencies: self.action_dependencies(undo.map(|a| &**a)),
            redo_dependencies: self.action_dependencies(redo.map(|a| &**a)),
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
                origin_x: s.origin_x,
                origin_y: s.origin_y,
            })
            .collect()
    }
    fn action_dependencies(&self, action: Option<&Action>) -> Vec<OperationId> {
        let Some(action) = action else {
            return vec![];
        };
        // Both inverse directions affect the same <=1024 marks, including tombstones.
        // Read current heads, not the original action heads or History.expected:
        // submission still checks expected heads transactionally in apply().
        // Marks and page sheets in one set, as in `History::expected`: so, as text.
        let after = &action.after;
        let affected: HashSet<&str> = after
            .strokes
            .iter()
            .map(|s| s.id.as_str())
            .chain(after.texts.iter().map(|e| e.mark_id.as_str()))
            .chain(after.companion.iter().map(|e| e.id.as_str()))
            .chain(after.images.iter().map(|e| e.id.as_str()))
            .chain(after.pages.iter().map(|e| e.sheet_id.as_str()))
            .collect();
        self.strokes
            .iter()
            .filter(|s| affected.contains(s.id.as_str()))
            .map(|s| s.head.operation_id.clone())
            .chain(
                self.text_blocks
                    .iter()
                    .filter(|b| affected.contains(b.id.as_str()))
                    .map(|b| b.head.operation_id.clone()),
            )
            .chain(
                self.companion_items
                    .iter()
                    .filter(|v| affected.contains(v.id.as_str()))
                    .map(|v| v.head.operation_id.clone()),
            )
            .chain(
                self.images
                    .iter()
                    .filter(|v| affected.contains(v.id.as_str()))
                    .map(|v| v.head.operation_id.clone()),
            )
            .chain(
                self.sheets
                    .iter()
                    .filter(|s| affected.contains(s.id.as_str()))
                    .map(|s| s.page_head().operation_id),
            )
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect()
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
    /// Fixes every sheet's canvas origin from its current order: sheet i at
    /// (0, i x the old page height), no gap. Run once when a note becomes a canvas
    /// (schema v3) and by a replay of the log; the order can never change afterwards.
    pub fn place_sheets(&mut self, format: Option<LegacyPageFormat>) {
        let height = LegacyPageFormat::page_height(format);
        for (index, sheet) in self.sheets.iter_mut().enumerate() {
            sheet.origin_x = 0.0;
            sheet.origin_y = index as f32 * height;
        }
    }
    /// A new command. Sheets can no longer be added or reordered: the order fixes every
    /// sheet's origin on the canvas.
    pub fn apply(&mut self, c: &Command, author: &AuthorId) -> CoreResult<ChangeKind> {
        if matches!(
            c.body,
            CommandBody::AddSheet { .. } | CommandBody::ReorderSheets { .. }
        ) {
            return Err(sheets_fixed());
        }
        if self.crosses_ids(&c.body) {
            return Err(collision());
        }
        self.apply_logged(c, author)
    }
    /// Whether a command would spell a new page as a mark, or a new mark as a sheet: sheets and marks share the keys
    /// of `History::expected`. Asked on admission only: a log written before may hold either, and replays as it is.
    /// The first sheet is left out of the second question, as stored notes hold a text block spelled as it
    /// (`pinned.txt`).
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
    /// Applies a command exactly as it was admitted when committed, including AddSheet and
    /// ReorderSheets from logs written before the canvas amendment. Used only by replay.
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
            CommandBody::AddSheet { sheet_id, base } => {
                check_base(base, &self.structure_head, &deps)?;
                if self.sheets.iter().any(|s| s.id == *sheet_id) {
                    return Err(collision());
                }
                // Origins are placed after replay; a canvas note never reaches this.
                self.sheets.push(Sheet::new(sheet_id.clone(), op.clone()));
                self.structure_head = head(op);
                Ok(ChangeKind::StructureChanged)
            }
            CommandBody::ReorderSheets { sheet_ids, base } => {
                check_base(base, &self.structure_head, &deps)?;
                if sheet_ids.len() != self.sheets.len()
                    || sheet_ids
                        .iter()
                        .any(|id| !self.sheets.iter().any(|s| s.id == *id))
                {
                    return Err(invalid("Sheet order must be an exact permutation"));
                }
                let old = std::mem::take(&mut self.sheets);
                self.sheets = sheet_ids
                    .iter()
                    .map(|id| {
                        old.iter()
                            .find(|s| s.id == *id)
                            .expect("permutation checked")
                            .clone()
                    })
                    .collect();
                self.structure_head = head(op);
                Ok(ChangeKind::StructureChanged)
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

    /// Undo or redo the author's top action, which must be the target. Every affected entity must still carry the
    /// head this history last gave it; the whole inverse is checked before any of it is installed.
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
        let action = stack.last().ok_or_else(stale)?;
        if action.operation != *target {
            return Err(stale());
        }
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
pub(crate) fn sheets_fixed() -> CoreError {
    invalid("A note is one canvas: sheets can no longer be added or reordered")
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
