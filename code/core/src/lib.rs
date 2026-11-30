//! Syncr core: transactional offline notes behind a UniFFI boundary. Nothing here
//! fabricates sequencer-confirmed state. See README.md for the module map.
mod companion;
mod editor_rules;
mod error;
mod fault;
mod files;
mod highlight;
#[cfg(test)]
mod highlight_tests;
mod ids;
mod image;
mod ink;
mod layout;
mod library;
mod link;
mod model;
mod pages;
mod panic_log;
mod picture;
mod store;
#[cfg(test)]
mod test_support;
mod types;

pub use companion::{
    AnchorTarget, CompanionBody, CompanionDrawingStep, CompanionItemView, CompanionMode,
    CompanionMutation, CompanionSettings, CompanionSettingsView, CompanionSource, DrawingPoint,
    DrawingPrimitive, MarginKind, MarginState, MessageWho,
};
pub use editor_rules::{SlashCommandRow, TypingThrottleNumbers, slash_commands, typing_throttle};
pub use error::{CoreError, CoreResult};
pub use highlight::{CodeSpan, CodeToken, highlight_code, highlight_languages};
pub use ids::{AuthorId, MarkId, NoteId, OperationId, SheetId, StreamId};
pub use image::{ImageMarkView, ImageMediaType, ImageMutation, ImagePlacement};
pub use ink::commit::{StrokeCommit, encode_stroke_commit};
pub use ink::ink_compact::{BluetoothInkFrames, decode_bluetooth_ink, encode_bluetooth_ink};
pub use ink::ink_in::{InkEvent, InkIn, InkPath, WetUpdate, WetView};
pub use ink::ink_out::{InkOut, InkSend, InkStroke, StrokeFinish};
pub use ink::mesh::{
    InkNumbers, MAX_MESH_VERTICES, MESH_RENDERER_VERSION, StrokeMesh, StrokeStyle,
    default_stroke_style, ink_numbers, mesh_renderer_version, stroke_style_min_size,
    tessellate_stroke,
};
pub use ink::oklch::{
    ResolvedInk, oklch_gamut_map, oklch_max_chroma, oklch_to_srgb, oklch_uses_theme_ink,
    resolve_custom_ink,
};
pub use ink::preview::{
    CoordinateSpace, PreviewBody, PreviewDropReason, PreviewFrame, decode_preview_frame,
    encode_preview_frame,
};
pub use ink::samples::{decode_samples, encode_samples};
pub use layout::*;
pub use library::{Note, SyncrLibrary, open_library};
pub use link::link_policy::{
    LinkRole, LinkTimings, LinkWatch, WatchAction, WatchClose, WatchPass, link_timings,
};
pub use link::outbox::{
    KeptStroke, OutboxCounts, OutboxReport, PersistReport, StrokeOutbox, StrokeVerdict,
};
pub use link::sync_plan::{
    ApplyResult, ExportResult, OwnDigest, PushOutcome, SyncAction, SyncMemory, SyncPlan,
};
pub use link::types::*;
pub use link::wire::{
    DecodedMessage, FileOffer, InkTool, LinkMessage, NoteEntry, PadPath, PadPathKind, PadPathPhase,
    PadPathSpace, PadTool, PadToolMessage, TargetInfo, WireLimits, WireRect, decode_link_message,
    encode_link_message, encode_link_message_framed, wire_limits,
};
pub use pages::plan::*;
pub use pages::{
    CanvasBackgroundView, DEFAULT_CANVAS_PATTERN_COLOUR, DEFAULT_PAGE_GAP,
    DEFAULT_PAGE_PATTERN_COLOUR, DEFAULT_PAGE_SPACING, LEGACY_PAGE_MIN_HEIGHT, LEGACY_PAGE_PADDING,
    LEGACY_PAGE_WIDTH, MAX_PAGES, MAX_PATTERN_SPACING, MAX_WAYPOINT_NAME_CHARS, MAX_WAYPOINTS,
    MIN_PATTERN_SPACING, NoteKind, PAGE_MAX_SIDE, PAGE_MIN_SIDE, PagePattern, PageSize, PageStyle,
    PageStyleView, PageView, ResolvedPageStyle, Rgba, UNITS_PER_MM, Waypoint, WaypointsView,
    default_page_gap, match_size, page_sizes, resolve_page_style,
};
pub use picture::{
    PictureBounds, PictureDisplayList, PictureError, PictureItem, PicturePoint, PictureStep,
};
pub use picture::{filter_picture, picture_display_list};
pub use types::*;

uniffi::setup_scaffolding!("syncr_core");

/// Locks state that is plain data: a poisoned lock only means another thread panicked
/// mid-update. `library` has its own, which first repairs what the lock guards.
pub(crate) fn lock<T>(m: &std::sync::Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// A new ID, for whatever kind the caller is making.
#[uniffi::export]
pub fn new_id() -> String {
    ulid::Ulid::generate().to_string()
}

/// The file extension (no dot) a new document of `kind` is stored under.
#[uniffi::export]
pub fn document_extension(kind: NoteKind) -> String {
    files::extension_for(kind).into()
}

/// The file name for sharing or exporting a document: its title cleaned of path separators
/// and control characters, at most 80 characters, `Untitled` if empty, then the kind's
/// extension.
#[uniffi::export]
pub fn document_file_name(title: String, kind: NoteKind) -> String {
    files::document_name(&title, kind)
}

/// The canvas every note uses: 4800 units wide, a 4800 x 3000 Mac window, a 1600-unit
/// phone column.
#[uniffi::export]
pub fn canvas_size() -> CanvasSize {
    CanvasSize {
        width: CANVAS_WIDTH,
        view_height: CANVAS_VIEW_HEIGHT,
        phone_column: CANVAS_PHONE_COLUMN,
    }
}
