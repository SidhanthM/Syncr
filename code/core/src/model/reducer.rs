//! In-memory candidate projection; it is installed only by the same transaction as the log.
use crate::{
    error::{collision, dependency, missing, stale},
    ids::TargetKey,
    model::text::{MissedEdit, TextEdit, TextEffect},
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
    /// Monotonic 1-based creation order within its [`History`], independent of wall clocks or ULIDs.
    pub order: u64,
    pub before: Side,
    pub after: Side,
}
/// An action as the stored projection spells it, each side of each kind under its own key. The keys and their order are
/// stored data. Borrowed to write, owned when read.
#[derive(Serialize, Deserialize)]
struct StoredAction<'a> {
    operation: Cow<'a, OperationId>,
    #[serde(default, skip_serializing_if = "no_step")]
    order: u64,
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
fn no_step(n: &u64) -> bool {
    *n == 0
}
impl Serialize for Action {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let (before, after) = (&self.before, &self.after);
        StoredAction {
            operation: Cow::Borrowed(&self.operation),
            order: self.order,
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
            order: stored.order,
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
    /// Steps ever pushed onto this history; the next pushed step takes `steps + 1`.
    #[serde(default, skip_serializing_if = "no_step")]
    pub steps: u64,
    /// Steps up to this were made before this library was opened, a session that has ended: undo and redo do not offer them. Never stored.
    #[serde(skip)]
    pub closed: u64,
    /// The author's first step order after another author last changed an entity. Their older steps there can never be taken back, not even once
    /// this one is: they would take the other's change with them.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub since: BTreeMap<TargetKey, u64>,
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
    /// Whether [`History::since`] was kept from the first operation on: not in a projection from a build that did not know it.
    #[serde(default)]
    pub knows_since: bool,
    // The entity lists are shared between a state and its clone until one is written (`Arc::make_mut`).
    pub strokes: Arc<Vec<StrokeView>>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub text_blocks: Arc<Vec<TextBlockView>>,
    // Candidate-only effects; persisted separately in the commit transaction.
    #[serde(skip)]
    pub text_effects: Vec<TextEffect>,
    // For the command being applied: how the text its anchors name changed since they were made (`store::missed_text`).
    #[serde(skip)]
    pub text_missed: Vec<(MarkId, Vec<MissedEdit>)>,
    // For the command being applied: made on this device now, so what it hangs from must still be there. Not set for a merge or a replay,
    // where the other device may have removed it meanwhile: refusing there would leave the two devices different for good.
    #[serde(skip)]
    pub made_here: bool,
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
            knows_since: true,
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
            made_here: false,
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
        let (undo_target, undo_dependencies) = self.reachable(author, false).unzip();
        let (redo_target, redo_dependencies) = self.reachable(author, true).unzip();
        let (companion_items, images) = self.shown_companion();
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
            companion_items,
            companion_settings: self.companion_settings.clone(),
            images,
            kind: self.kind,
            pages: self.page_views(content_bottom),
            page_style: self.page_style_view(),
            canvas_background: self.canvas_background_view(),
            waypoints: self.waypoints_view(),
        }
    }
    /// Companion items and images as a screen shows them: what hangs from a removed item reads as removed too. A merge keeps a note, reply,
    /// sketch or image the other device added under something removed here (refusing it would leave the two different for good), and no
    /// screen may show it. Undoing the removal brings it back.
    fn shown_companion(&self) -> (Vec<CompanionItemView>, Vec<ImageMarkView>) {
        let items = &self.companion_items;
        let mut gone: HashSet<&MarkId> = (items.iter().filter(|v| v.tombstone))
            .map(|v| &v.id)
            .collect();
        // What hangs from an anchor first: a message hangs from one of those.
        for messages in [false, true] {
            for v in items.iter() {
                let parent = match &v.body {
                    CompanionBody::Anchor { .. } => continue,
                    CompanionBody::ThreadMessage { margin_id, .. } if messages => margin_id,
                    CompanionBody::MarginNote { anchor_id, .. }
                    | CompanionBody::Picture { anchor_id, .. }
                    | CompanionBody::OldSketch { anchor_id, .. }
                    | CompanionBody::Sketch { anchor_id, .. }
                    | CompanionBody::Stand { anchor_id, .. }
                    | CompanionBody::Ink { anchor_id, .. }
                        if !messages =>
                    {
                        anchor_id
                    }
                    _ => continue,
                };
                if gone.contains(parent) {
                    gone.insert(&v.id);
                }
            }
        }
        let shown = items.iter().map(|v| CompanionItemView {
            tombstone: gone.contains(&v.id),
            ..v.clone()
        });
        let images = self.images.iter().map(|v| ImageMarkView {
            tombstone: v.tombstone
                || matches!(&v.placement, ImagePlacement::Text { anchor_id, .. } if gone.contains(anchor_id)),
            ..v.clone()
        });
        (shown.collect(), images.collect())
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
    /// The current heads of the entities `keys` name (a step's: at most 1,024, tombstones included). A list each: a mark and a page may be
    /// spelled alike.
    fn heads_of(
        &self,
        keys: impl IntoIterator<Item = TargetKey>,
    ) -> BTreeMap<TargetKey, Vec<OperationId>> {
        let mut heads: BTreeMap<TargetKey, Vec<OperationId>> =
            keys.into_iter().map(|key| (key, vec![])).collect();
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
    /// The newest step of the author's that undo (or redo) can still take back, and what a command that does it depends on. Every entity
    /// the step changed must have the head this history last gave it, with no other author's change between: a step another author has
    /// changed something of since can never be taken back, so it is passed over instead of blocking the ones below it. Only those that
    /// share an entity with it are blocked: it was made on top of what they left.
    fn reachable(&self, author: &AuthorId, redo: bool) -> Option<(OperationId, Vec<OperationId>)> {
        let history = self.histories.get(author)?;
        let stack = if redo { &history.redo } else { &history.undo };
        let mut passed: BTreeSet<TargetKey> = BTreeSet::new();
        stack.iter().rev().find_map(|action| {
            if history.closed > 0 && action.order <= history.closed {
                return None;
            }
            let ours = |(key, now): (&TargetKey, &Vec<OperationId>)| {
                (history.expected.get(key)).is_some_and(|last| now.contains(last))
                    && (history.since.get(key)).is_none_or(|first| action.order >= *first)
            };
            let free = !action.after.keys().any(|key| passed.contains(&key));
            let heads = free.then(|| self.heads_of(action.after.keys()));
            let Some(heads) = heads.filter(|heads| heads.iter().all(ours)) else {
                passed.extend(action.after.keys());
                return None;
            };
            let dependencies: BTreeSet<_> = heads.into_values().flatten().collect();
            Some((action.operation.clone(), dependencies.into_iter().collect()))
        })
    }
    /// An undo or redo made here must take back the step this author is offered. One from another copy or the log was, where it was made.
    pub(crate) fn check_offered(&self, body: &CommandBody, author: &AuthorId) -> CoreResult<()> {
        let (target, redo) = match body {
            CommandBody::Undo {
                target_operation_id,
            } => (target_operation_id, false),
            CommandBody::Redo {
                target_operation_id,
            } => (target_operation_id, true),
            _ => return Ok(()),
        };
        match self.reachable(author, redo) {
            Some((offered, _)) if offered == *target => Ok(()),
            _ => Err(stale()),
        }
    }
    /// Before the author's `op` changes what another author has changed since the author's last step there ([`History::since`]).
    fn part_from_older(&mut self, body: &CommandBody, op: &OperationId, author: &AuthorId) {
        let Some(history) = self.histories.get(author) else {
            return;
        };
        let next = history.steps + 1;
        let mut parted = vec![];
        for (key, base) in edited(body) {
            // Almost every change is made on the author's own last one. The rest are looked up: a mark and a page may share a key.
            if let (Base::Operation { operation_id }, Some(last)) =
                (base, history.expected.get(&key))
                && operation_id != last
                && operation_id != op
                && !self.heads_of([key.clone()])[&key].contains(last)
            {
                parted.push((key, next));
            }
        }
        if let Some(history) = self.histories.get_mut(author) {
            history.since.extend(parted);
        }
    }
    /// A projection that does not know [`History::since`]: on an entity that another author changed too, that change may have come between any
    /// two of an author's steps. So only the newest can still be undone, or the ones undone last be redone: those were undone in one go.
    pub(crate) fn part_unknown_steps(&mut self) {
        if std::mem::replace(&mut self.knows_since, true) {
            return;
        }
        let changed: Vec<_> = (self.histories.iter())
            .map(|(author, history)| (author.clone(), history.expected.clone()))
            .collect();
        for (author, history) in &mut self.histories {
            let mut next = 0u64;
            for step in history.undo.iter_mut().chain(history.redo.iter_mut().rev()) {
                next += 1;
                Arc::make_mut(step).order = next;
            }
            history.steps = next;
            let shared = |key: &TargetKey| {
                (changed.iter()).any(|(other, keys)| other != author && keys.contains_key(key))
            };
            for step in history.redo.iter().rev().chain(history.undo.iter().rev()) {
                for key in step.after.keys().filter(shared) {
                    (history.since.entry(key)).or_insert(step.order);
                }
            }
        }
    }
    /// Puts the author's new step on their undo stack: what it changed has its head, and there is nothing left to redo.
    pub(crate) fn push_step(
        &mut self,
        op: &OperationId,
        author: &AuthorId,
        before: Side,
        after: Side,
    ) {
        let history = self.histories.entry(author.clone()).or_default();
        history.steps += 1;
        let order = history.steps;
        let expected = Arc::make_mut(&mut history.expected);
        expected.extend(after.keys().map(|key| (key, op.clone())));
        history.undo.push(Arc::new(Action {
            operation: op.clone(),
            order,
            before,
            after,
        }));
        history.redo.clear();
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
        self.part_from_older(&c.body, op, author);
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
        self.push_step(op, author, before, after);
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

    /// Undo or redo one of the author's steps ([`Self::check_offered`] says which may be asked for here). Every affected entity must still
    /// carry the head this history last gave it; the whole inverse is checked before any of it is installed.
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
        let at = (stack.iter())
            .rposition(|step| step.operation == *target)
            .ok_or_else(stale)?;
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
/// What `body` changes that was there before it, each with the head it is changed on.
fn edited(body: &CommandBody) -> Vec<(TargetKey, &Base)> {
    fn mark(mutation: &MarkMutation) -> Option<(TargetKey, &Base)> {
        Some(match mutation {
            MarkMutation::AddStroke { .. }
            | MarkMutation::AddText { .. }
            | MarkMutation::AddPage { .. } => return None,
            MarkMutation::DeleteStroke { mark_id, base }
            | MarkMutation::RestoreStroke { mark_id, base }
            | MarkMutation::TransformStroke { mark_id, base, .. }
            | MarkMutation::RestyleStroke { mark_id, base, .. }
            | MarkMutation::SpliceText { mark_id, base, .. }
            | MarkMutation::SetTextWidth { mark_id, base, .. }
            | MarkMutation::DeleteText { mark_id, base }
            | MarkMutation::RestoreText { mark_id, base }
            | MarkMutation::TransformText { mark_id, base, .. }
            | MarkMutation::RestyleText { mark_id, base, .. } => (mark_id.into(), base),
            MarkMutation::ResizePage { sheet_id, base, .. }
            | MarkMutation::MovePage { sheet_id, base, .. }
            | MarkMutation::DeletePage { sheet_id, base }
            | MarkMutation::RestorePage { sheet_id, base } => (sheet_id.into(), base),
            MarkMutation::SetCompanionItem { mutation } => ((&mutation.id).into(), &mutation.base),
        })
    }
    match body {
        CommandBody::Marks { mutations } => mutations.iter().filter_map(mark).collect(),
        CommandBody::CompanionMarks { mutations } => mutations
            .iter()
            .map(|m| ((&m.id).into(), &m.base))
            .collect(),
        CommandBody::ImageMarks { mutations } => mutations
            .iter()
            .filter_map(|m| match m {
                ImageMutation::Delete { image_id, base }
                | ImageMutation::Restore { image_id, base }
                | ImageMutation::Move { image_id, base, .. } => Some((image_id.into(), base)),
                ImageMutation::Add { .. } | ImageMutation::MarkSeen { .. } => None,
            })
            .collect(),
        _ => vec![],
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
