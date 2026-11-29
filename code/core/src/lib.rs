//! Syncr core: transactional offline notes behind a UniFFI boundary. Nothing here
//! fabricates sequencer-confirmed state. See README.md for the module map.
mod brush;
mod canonical;
#[cfg(test)]
mod canvas_tests;
mod commit;
mod companion;
#[cfg(test)]
mod companion_golden_tests;
#[cfg(test)]
mod companion_tests;
mod companion_types;
#[cfg(test)]
mod dependency_tests;
mod editor_rules;
mod error;
#[cfg(test)]
mod failure_tests;
mod fault;
mod files;
mod highlight;
#[cfg(test)]
mod highlight_tests;
mod image;
#[cfg(test)]
mod image_tests;
mod image_types;
mod ink_compact;
#[cfg(test)]
mod ink_fixtures;
mod ink_in;
#[cfg(test)]
mod ink_tests;
mod ink_out;
mod layout;
mod library;
mod link_policy;
#[cfg(test)]
mod link_policy_tests;
mod mesh;
mod oklch;
mod outbox;
#[cfg(test)]
mod outbox_tests;
mod page_plan;
#[cfg(test)]
mod page_plan_tests;
mod pages;
#[cfg(test)]
mod pages_tests;
mod pages_types;
mod panic_log;
mod picture;
mod picture_display;
mod picture_path;
#[cfg(test)]
mod picture_tests;
mod picture_types;
mod preview;
#[cfg(test)]
mod preview_tests;
mod reducer;
mod samples;
mod store;
mod sync_plan;
#[cfg(test)]
mod sync_plan_tests;
#[cfg(test)]
mod sync_tests;
mod sync_types;
#[cfg(test)]
mod test_support;
mod text;
#[cfg(test)]
mod text_tests;
mod types;
mod validation;
mod wire;
#[cfg(test)]
mod wire_tests;

pub use commit::{StrokeCommit, encode_stroke_commit};
pub use companion_types::*;
pub use editor_rules::{SlashCommandRow, TypingThrottleNumbers, slash_commands, typing_throttle};
pub use error::{CoreError, CoreResult};
pub use highlight::{CodeSpan, CodeToken, highlight_code, highlight_languages};
pub use image_types::*;
pub use ink_compact::{BluetoothInkFrames, decode_bluetooth_ink, encode_bluetooth_ink};
pub use ink_in::{InkEvent, InkIn, InkPath, WetUpdate, WetView};
pub use ink_out::{InkOut, InkSend, InkStroke, StrokeFinish};
pub use layout::*;
pub use library::{Note, SyncrLibrary, open_library};
pub use link_policy::{LinkRole, LinkTimings, LinkWatch, WatchAction, WatchClose, WatchPass, link_timings};
pub use mesh::{
    InkNumbers, MAX_MESH_VERTICES, MESH_RENDERER_VERSION, StrokeMesh, StrokeStyle, default_stroke_style,
    ink_numbers, mesh_renderer_version, stroke_style_min_size, tessellate_stroke,
};
pub use oklch::{
    ResolvedInk, oklch_gamut_map, oklch_max_chroma, oklch_to_srgb, oklch_uses_theme_ink,
    resolve_custom_ink,
};
pub use outbox::{KeptStroke, OutboxCounts, OutboxReport, PersistReport, StrokeOutbox, StrokeVerdict};
pub use page_plan::*;
pub use pages_types::*;
pub use picture::{filter_picture, picture_display_list};
pub use picture_types::*;
pub use preview::{
    CoordinateSpace, PreviewBody, PreviewDropReason, PreviewFrame, decode_preview_frame,
    encode_preview_frame,
};
pub use samples::{decode_samples, encode_samples};
pub use sync_plan::{ApplyResult, ExportResult, OwnDigest, PushOutcome, SyncAction, SyncMemory, SyncPlan};
pub use sync_types::*;
pub use types::*;
pub use wire::{
    DecodedMessage, FileOffer, LinkMessage, NoteEntry, PadPath, PadToolMessage, TargetInfo, WireLimits, WireRect, decode_link_message,
    encode_link_message, encode_link_message_framed, wire_limits,
};

uniffi::setup_scaffolding!("syncr_core");

/// Locks state that is plain data: a poisoned lock only means another thread panicked
/// mid-update. `library` has its own, which first repairs what the lock guards.
pub(crate) fn lock<T>(m: &std::sync::Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

#[uniffi::export]
pub fn new_id() -> Id {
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
