//! The FFI records and enums, first fixed by offline-api.md and extended since. IDs are
//! canonical uppercase ULID strings, one type per kind (`ids.rs`).

use crate::{
    AuthorId, CompanionItemView, CompanionMutation, CompanionSettings, CompanionSettingsView,
    MarkId, NoteId, OperationId, SheetId, StreamId,
};

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum BrushFamily {
    Pen,
    Highlighter,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum BrushSize {
    Small,
    Medium,
    Large,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum InkColour {
    Ink,
    Red,
    Green,
    Blue,
    Orange,
}
/// How a Pen stroke is drawn, stored with the stroke so a later choice of pen never restyles it.
/// A stroke without a look is a Fountain stroke. The highlighter has no look.
#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum PenLook {
    Fountain,
    Ballpoint,
    Fineliner,
}
/// A custom ink exactly as the writer chose it: OKLCH lightness 0..1, chroma 0..0.37, hue in
/// degrees 0..360. Never a converted RGB; see `ink/oklch.rs` for the one conversion.
#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct Oklch {
    pub l: f32,
    pub c: f32,
    pub h: f32,
}
/// The device feel a stroke was drawn with, resolved at draw time and stored so changing a
/// setting later cannot change an existing stroke. Pressure response and smoothing are whole
/// percents of the 0..1 setting (50 is the tuned default); taper switches both tapers.
#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct PenFeel {
    pub pressure: u8,
    pub smoothing: u8,
    pub taper: bool,
}
/// A note is one canvas, `width` note units wide, growing downward without pages.
/// `view_height` is the Mac's 16:10 window over the full width; `phone_column` is the
/// part of the width an upright phone shows at its default zoom.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct CanvasSize {
    pub width: f32,
    pub view_height: f32,
    pub phone_column: f32,
}
pub const CANVAS_WIDTH: f32 = 4800.0;
pub const CANVAS_VIEW_HEIGHT: f32 = 3000.0;
pub const CANVAS_PHONE_COLUMN: f32 = 1600.0;
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct NotebookSummary {
    pub name: String,
    pub note_count: u64,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct Brush {
    pub family: BrushFamily,
    pub size: BrushSize,
    /// The named ink. When `custom_ink` is set this is only a fallback: it is not part of the
    /// canonical bytes or the wire, which carry the custom ink alone (set it to Ink).
    pub colour: InkColour,
    /// None = Fountain. Only Pen strokes may carry another look.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[uniffi(default = None)]
    pub look: Option<PenLook>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[uniffi(default = None)]
    pub custom_ink: Option<Oklch>,
    /// None = the feel the Mac has always drawn with (see `ink/mesh.rs`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[uniffi(default = None)]
    pub feel: Option<PenFeel>,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct Affine {
    pub a: f64,
    pub b: f64,
    pub c: f64,
    pub d: f64,
    pub tx: f64,
    pub ty: f64,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum Base {
    Absent,
    Operation { operation_id: OperationId },
    Confirmed { revision: u64 },
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct EntityHead {
    pub operation_id: OperationId,
    pub confirmed_revision: Option<u64>,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct EventCursor {
    pub stream_id: StreamId,
    pub sequence: u64,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct SheetView {
    pub id: SheetId,
    pub creation_operation_id: OperationId,
    /// Fixed place of this sheet on the canvas. A stroke's canvas position is this origin
    /// plus its transform applied to its (sheet-local) samples. Sheets of notes written
    /// before the canvas amendment sit at (0, index x old page height), no gap; the first
    /// sheet, and the only sheet of a newer note, is at (0, 0).
    pub origin_x: f32,
    pub origin_y: f32,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct StrokeView {
    pub id: MarkId,
    pub sheet_id: SheetId,
    pub author_id: AuthorId,
    pub head: EntityHead,
    pub transform: Affine,
    pub brush: Brush,
    pub tombstone: bool,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum TextRole {
    Document,
    Free,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct TextStyle {
    pub size: BrushSize,
    pub colour: InkColour,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct TextBlockView {
    pub id: MarkId,
    pub sheet_id: SheetId,
    pub author_id: AuthorId,
    pub head: EntityHead,
    pub role: TextRole,
    pub origin_x: f32,
    pub origin_y: f32,
    pub transform: Affine,
    pub width: f32,
    pub text: String,
    pub style: TextStyle,
    pub tombstone: bool,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct NoteSummary {
    pub id: NoteId,
    pub title: String,
    pub local_sequence: u64,
    /// None = Inbox.
    pub notebook: Option<String>,
    /// Wall-clock display times (Unix ms). Not part of identity or idempotency.
    pub created_at_ms: i64,
    pub modified_at_ms: i64,
    /// Archived notes stay in the library but are hidden from normal views. Note metadata,
    /// like `notebook`. Trailing with a default so existing positional constructors compile.
    #[uniffi(default = false)]
    pub archived: bool,
    /// Fixed at creation.
    #[serde(default)]
    pub kind: crate::NoteKind,
}
/// A note in Recently deleted (`<root>/.trash/`). Not openable until restored.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct DeletedNoteSummary {
    pub id: NoteId,
    pub title: String,
    /// None = Inbox.
    pub notebook: Option<String>,
    /// Wall-clock Unix ms of the deletion, recorded in the trash file name.
    pub deleted_at_ms: i64,
    pub created_at_ms: i64,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct NoteSnapshot {
    pub note_id: NoteId,
    pub title: String,
    pub notebook: Option<String>,
    pub metadata_head: EntityHead,
    pub structure_head: EntityHead,
    pub sheets: Vec<SheetView>,
    pub strokes: Vec<StrokeView>,
    pub local_sequence: u64,
    pub cursor: EventCursor,
    pub undo_target: Option<OperationId>,
    pub redo_target: Option<OperationId>,
    pub undo_dependencies: Vec<OperationId>,
    pub redo_dependencies: Vec<OperationId>,
    /// Metadata, like `notebook`; changed by SetArchived. Trailing with a default.
    #[uniffi(default = false)]
    pub archived: bool,
    #[serde(default)]
    #[uniffi(default = [])]
    pub text_blocks: Vec<TextBlockView>,
    #[serde(default)]
    #[uniffi(default = [])]
    pub companion_items: Vec<CompanionItemView>,
    #[serde(default)]
    #[uniffi(default = None)]
    pub companion_settings: Option<CompanionSettingsView>,
    #[serde(default)]
    #[uniffi(default = [])]
    pub images: Vec<crate::ImageMarkView>,
    // The fields below have defaults, except `kind`.
    /// A Note's pages in order, tombstoned ones included (`layout_pages` skips them). A note
    /// written before pages reports one auto-height page, 4800 wide. Empty for a Canvas.
    #[serde(default)]
    #[uniffi(default = [])]
    pub pages: Vec<crate::PageView>,
    /// Some for a Note.
    #[serde(default)]
    #[uniffi(default = None)]
    pub page_style: Option<crate::PageStyleView>,
    /// Some for a Canvas.
    #[serde(default)]
    #[uniffi(default = None)]
    pub canvas_background: Option<crate::CanvasBackgroundView>,
    /// Some for a Canvas.
    #[serde(default)]
    #[uniffi(default = None)]
    pub waypoints: Option<crate::WaypointsView>,
    /// Fixed at creation. Required (UniFFI cannot default an enum), so it comes last.
    #[serde(default)]
    pub kind: crate::NoteKind,
}
/// What saving one stroke needs to know about a note (`Note::stroke_target`).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct StrokeTarget {
    /// The stroke is in the note already, deleted or not.
    pub known: bool,
    pub sheets: Vec<SheetView>,
    pub kind: crate::NoteKind,
    /// As in the snapshot; empty unless asked for.
    pub pages: Vec<crate::PageView>,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct SampleChannels {
    pub x: Vec<f32>,
    pub y: Vec<f32>,
    pub pressure: Vec<f32>,
    pub elapsed_ms: Vec<u32>,
    pub tilt: Option<Vec<f32>>,
    pub orientation: Option<Vec<f32>>,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct CreateNoteRequest {
    pub operation_id: OperationId,
    pub note_id: NoteId,
    pub first_sheet_id: SheetId,
    pub title: String,
    // Default only applies to internal JSON (fixtures, stored payloads), not the FFI.
    // Stored pre-canvas creation payloads also carry `page_format`; it is ignored here
    // (see reducer::LegacyPageFormat).
    #[serde(default)]
    pub notebook: Option<String>,
    /// Note or Canvas. A Note is created with creation tag 3, a Canvas with tag 4. UniFFI cannot
    /// default an enum, so every constructor names it (serde defaults it to Note for stored JSON).
    #[serde(default)]
    pub kind: crate::NoteKind,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum MarkMutation {
    AddStroke {
        mark_id: MarkId,
        sheet_id: SheetId,
        // Left out of the payload JSON a commit logs: the bytes are in the `samples` table and in the canonical bytes, and
        // whoever needs the command whole puts them back (`library/sync.rs` `fill_bytes`). A payload written by an earlier
        // core still holds them and reads as it is.
        #[serde(default, skip_serializing)]
        samples: Vec<u8>,
        brush: Brush,
    },
    DeleteStroke {
        mark_id: MarkId,
        base: Base,
    },
    RestoreStroke {
        mark_id: MarkId,
        base: Base,
    },
    TransformStroke {
        mark_id: MarkId,
        base: Base,
        transform: Affine,
    },
    RestyleStroke {
        mark_id: MarkId,
        base: Base,
        brush: Brush,
    },
    AddText {
        mark_id: MarkId,
        sheet_id: SheetId,
        role: TextRole,
        origin_x: f32,
        origin_y: f32,
        width: f32,
        text: String,
        style: TextStyle,
    },
    SpliceText {
        mark_id: MarkId,
        base: Base,
        offset: u32,
        delete: u32,
        insert: String,
    },
    SetTextWidth {
        mark_id: MarkId,
        base: Base,
        width: f32,
    },
    DeleteText {
        mark_id: MarkId,
        base: Base,
    },
    RestoreText {
        mark_id: MarkId,
        base: Base,
    },
    TransformText {
        mark_id: MarkId,
        base: Base,
        transform: Affine,
    },
    RestyleText {
        mark_id: MarkId,
        base: Base,
        style: TextStyle,
    },
    /// Pages (Note only). `after` None = first. Each side 76..15238 units.
    AddPage {
        sheet_id: SheetId,
        after: Option<SheetId>,
        width: f32,
        height: f32,
    },
    ResizePage {
        sheet_id: SheetId,
        base: Base,
        width: f32,
        height: f32,
    },
    MovePage {
        sheet_id: SheetId,
        base: Base,
        after: Option<SheetId>,
    },
    /// Refused when it would leave no live page.
    DeletePage {
        sheet_id: SheetId,
        base: Base,
    },
    RestorePage {
        sheet_id: SheetId,
        base: Base,
    },
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum CommandBody {
    ImageMarks {
        mutations: Vec<crate::ImageMutation>,
    },
    Marks {
        mutations: Vec<MarkMutation>,
    },
    AddSheet {
        sheet_id: SheetId,
        base: Base,
    },
    ReorderSheets {
        sheet_ids: Vec<SheetId>,
        base: Base,
    },
    RenameNote {
        title: String,
        base: Base,
    },
    /// Moves the note to a notebook (None = Inbox). Metadata head/base, like RenameNote.
    SetNotebook {
        notebook: Option<String>,
        base: Base,
    },
    /// Archives or unarchives the note. Metadata head/base, like SetNotebook; never ink undo.
    SetArchived {
        archived: bool,
        base: Base,
    },
    Undo {
        target_operation_id: OperationId,
    },
    Redo {
        target_operation_id: OperationId,
    },
    CompanionMarks {
        mutations: Vec<CompanionMutation>,
    },
    SetCompanionSettings {
        settings: CompanionSettings,
        base: Base,
    },
    /// A Note's page style: the note-wide one, or with `sheet_id` that page's own override.
    /// Base: `PageStyleView.head`, or that page's `style_head`. Not undoable.
    SetPageStyle {
        sheet_id: Option<SheetId>,
        template: crate::PagePattern,
        paper: Option<crate::Rgba>,
        pattern_colour: Option<crate::Rgba>,
        spacing: Option<f32>,
        base: Base,
    },
    /// A Canvas's background. Base: `CanvasBackgroundView.head`. Not undoable.
    SetCanvasBackground {
        pattern: crate::PagePattern,
        pattern_colour: Option<crate::Rgba>,
        spacing: Option<f32>,
        paper: Option<crate::Rgba>,
        base: Base,
    },
    /// A Canvas's whole waypoint list. Base: `WaypointsView.head`. Not undoable.
    SetWaypoints {
        waypoints: Vec<crate::Waypoint>,
        base: Base,
    },
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct Command {
    pub operation_id: OperationId,
    pub dependencies: Vec<OperationId>,
    pub body: CommandBody,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct Receipt {
    pub operation_id: OperationId,
    pub local_sequence: u64,
    pub cursor: EventCursor,
    pub duplicate: bool,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum OperationLookup {
    NotRecorded,
    Committed { receipt: Receipt },
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum ChangeKind {
    NoteCreated,
    MarksChanged,
    StructureChanged,
    MetadataChanged,
    HistoryChanged,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct ChangeEvent {
    pub cursor: EventCursor,
    pub operation_id: OperationId,
    pub kind: ChangeKind,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
pub enum ChangePage {
    Events {
        items: Vec<ChangeEvent>,
        next_cursor: EventCursor,
        has_more: bool,
    },
    ResyncRequired,
}
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct ExportReceipt {
    pub note_id: NoteId,
    pub exported_local_sequence: u64,
}
