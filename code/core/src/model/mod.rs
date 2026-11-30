//! The note model: canonical operation bytes, admission checks, the reducer and text edits.
pub(crate) mod canonical;
#[cfg(test)]
mod dependency_tests;
#[cfg(test)]
mod effects_tests;
#[cfg(test)]
mod history_error_tests;
#[cfg(test)]
mod pinned_tests;
pub(crate) mod reducer;
pub(crate) mod text;
#[cfg(test)]
mod text_tests;
pub(crate) mod validation;
