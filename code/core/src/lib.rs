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
mod ink_item;
mod ink_sign;
mod layout;
mod library;
mod link;
mod model;
mod pages;
mod panic_log;
mod store;
#[cfg(test)]
mod store_tests;
#[cfg(test)]
mod test_support;
mod theme;
mod types;

pub use companion::{
    AnchorTarget, AnswerView, AsideSide, AskThreadInput, Began, CompanionBody, CompanionItemView,
    CompanionMode, CompanionMutation, CompanionSettings, CompanionSettingsView, CompanionSource,
    CompanionWords, MarginKind, MarginState, MessageWho, SketchEdit, SketchPart, StandTo,
    StandWords, Standing, ThreadMessageRow, ThreadView, ask_thread_command, clip_ask_text,
    companion_answers, companion_threads, companion_words, margin_state_command, stand_command,
};
pub use editor_rules::{SlashCommandRow, TypingThrottleNumbers, slash_commands, typing_throttle};
pub use error::{CoreError, CoreResult};
pub use highlight::{CodeSpan, CodeToken, highlight_code};
pub use ids::{AuthorId, MarkId, NoteId, OperationId, SheetId, StreamId};
pub use image::{ImageMarkView, ImageMediaType, ImageMutation, ImagePlacement};
pub use ink::commit::{StrokeCommit, encode_stroke_commit};
pub use ink::ink_compact::{
    BluetoothInkFrames, BluetoothInkLayout, bluetooth_ink_layout, decode_bluetooth_ink,
    encode_bluetooth_ink,
};
pub use ink::ink_in::{InkEvent, InkIn, InkPath, WetTip, WetUpdate};
pub use ink::ink_out::{InkOut, InkSend, InkStroke, StrokeFinish};
pub use ink::lasso::{LassoStroke, lasso_takes};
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
    PreviewBody, PreviewDropReason, PreviewFrame, decode_preview_frame, encode_preview_frame,
};
pub use ink::samples::{decode_samples, encode_samples};
pub use ink_item::{
    ClusterStroke, InkSketcher, SketchBeat, SketchChange, SketchEvent, SketchQuery,
    SketchQueryInput, SketchRect, SketchRequest, SketchStroke, SketchWaitInput, SketchWaitView,
    StrokeCluster, SynthesizedSketch, WaitFrame, WaitInput, WaitPenInput, WaitPencil, WaitPoint,
    WaitStroke, WaitWords, build_sketch_prompt_text, build_sketch_query, earlier_sketch,
    edit_sketch, ink_pause_ms, ink_prompt, sketch_pens, sketch_starts, sketch_wait_view,
    stroke_clusters, synthesize_sketch, wait_hop_ms, wait_pen, wait_words,
};
pub use ink_sign::{WrittenSign, written_sign};
pub use layout::*;
pub use library::{Note, SyncrLibrary, open_library};
pub use link::link_policy::{
    LinkRole, LinkTimings, LinkWatch, WatchAction, WatchClose, WatchPass, link_timings,
};
pub use link::outbox::{OutboxCounts, OutboxReport, PersistReport, StrokeOutbox, StrokeVerdict};
pub use link::pair_link::{PairingCode, pair_host_allowed, pair_link_url, parse_pair_link};
pub use link::sync_plan::{
    ApplyResult, ExportResult, IncomingStep, OwnDigest, PushOutcome, SyncAction, SyncMemory,
    SyncPlan,
};
pub use link::types::*;
pub use link::wire::{
    DecodedMessage, FileOffer, InkTool, LinkMessage, NoteEntry, PadPath, PadPathKind, PadPathPhase,
    PadTool, PadToolMessage, TargetInfo, WireLimits, WireRect, decode_link_message,
    encode_link_message, encode_link_message_framed, wire_limits,
};
pub use pages::{
    AUTO_PAGE_MIN_HEIGHT, AUTO_PAGE_PADDING, AUTO_PAGE_WIDTH, CanvasBackgroundView,
    DEFAULT_CANVAS_PATTERN_COLOUR, DEFAULT_PAGE_GAP, DEFAULT_PAGE_SPACING, MAX_PAGES,
    MAX_PATTERN_SPACING, MAX_WAYPOINT_NAME_CHARS, MAX_WAYPOINTS, MIN_PATTERN_SPACING, NoteKind,
    PAGE_MAX_SIDE, PAGE_MIN_SIDE, PagePattern, PageStyle, PageStyleView, PageView, Rgba,
    UNITS_PER_MM, Waypoint, WaypointsView,
};
pub use theme::{
    Theme, ThemeColour, ThemeColourRow, ThemeColours, ThemePalette, ThemeWarning, clean_theme_name,
    colour_hex, parse_colour_hex, preset_themes, theme_colour, theme_colour_rows, theme_from_text,
    theme_palette, theme_to_text, theme_warnings, theme_with_colour,
};
pub use types::*;

uniffi::setup_scaffolding!("syncr_core");

/// Locks state that is plain data: a poisoned lock only means another thread panicked
/// mid-update. `library` has its own, which first repairs what the lock guards.
pub(crate) fn lock<T>(m: &std::sync::Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// A count or length that is stored or sent. One that does not fit is refused: cut short, it would read as another.
pub(crate) fn serialised_u32(n: usize, too_large: &str) -> CoreResult<u32> {
    u32::try_from(n).map_err(|_| error::limit(too_large))
}

/// A count that is only shown or logged: it stops at `u32::MAX`.
pub(crate) fn shown_u32(n: usize) -> u32 {
    u32::try_from(n).unwrap_or(u32::MAX)
}

/// A new ID, for whatever kind the caller is making. Each is greater than every one this process made before: delta sync
/// takes an author's newest operation ID as "has everything up to here", and the phone makes IDs ahead in bursts that fall
/// within one millisecond, where plain ULIDs sort at random (erase-gaps-v1 E1).
#[uniffi::export]
pub fn new_id() -> String {
    let mut generator = generator();
    match generator.generate() {
        Ok(id) => id,
        // 2^80 IDs in one millisecond: carry into the next one.
        Err(overflow) => overflow.commit_overflow_increment(),
    }
    .to_string()
}
fn generator() -> std::sync::MutexGuard<'static, ulid::Generator> {
    static GENERATOR: std::sync::Mutex<ulid::Generator> =
        std::sync::Mutex::new(ulid::Generator::new());
    GENERATOR
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}
/// IDs made from now on are greater than `id`, which this author has just stored: the Mac stores a pad stroke under the ID the phone made for
/// it, and the phone's clock may run ahead. By more than an hour it is wrong, and must not date what is made here.
pub(crate) fn ids_follow(id: &OperationId) {
    const HOUR_MS: u64 = 3_600_000;
    let Ok(id) = id.as_str().parse::<ulid::Ulid>() else {
        return;
    };
    let ahead = id
        .timestamp_ms()
        .saturating_sub(ulid::Ulid::generate().timestamp_ms());
    if (1..HOUR_MS).contains(&ahead) {
        let after = id.datetime() + std::time::Duration::from_millis(1);
        let _ = generator().generate_from_datetime(after);
    }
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

#[cfg(test)]
mod count_tests {
    use super::*;

    /// The two ways a `usize` becomes a `u32`, at the last value that fits and the first that does not.
    #[test]
    fn a_stored_length_past_u32_is_refused_and_a_shown_count_stops_there() {
        let most = u32::MAX as usize;
        assert_eq!(serialised_u32(most, "over").unwrap(), u32::MAX);
        assert!(matches!(
            serialised_u32(most + 1, "over"),
            Err(CoreError::ResourceLimit { detail, retryable: false }) if detail == "over"
        ));
        assert_eq!((shown_u32(most), shown_u32(most + 1)), (u32::MAX, u32::MAX));
        assert_eq!(shown_u32(most - 1), u32::MAX - 1);
    }
}
