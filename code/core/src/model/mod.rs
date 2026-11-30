//! The note model: canonical operation bytes, admission checks, the reducer and text edits.
pub(crate) mod canonical;
#[cfg(test)]
mod dependency_tests;
pub(crate) mod reducer;
pub(crate) mod text;
#[cfg(test)]
mod text_tests;
pub(crate) mod validation;
