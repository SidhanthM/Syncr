//! Fixtures the in-crate tests share: [`ids`], [`notes`] and [`ink`]. What tells one file's tests from another's (the
//! geometry of its strokes, its command shapes) stays beside them. `tests/common` is the same for tests of the exported
//! surface.
//!
//! `ids` and `notes` are re-exported here. `ink` is imported by name: its `frame`, `begin` and `end` are too short to
//! mix with the rest.
mod ids;
pub(crate) mod ink;
mod notes;

pub(crate) use ids::*;
pub(crate) use notes::*;

/// The error kind the codec tests ask for.
pub(crate) fn is_invalid(e: &crate::CoreError) -> bool {
    matches!(e, crate::CoreError::InvalidInput { .. })
}
