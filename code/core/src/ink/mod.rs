//! Ink: brushes, stroke samples, meshes, colour, and the live-ink codecs and state machines.
#[cfg(test)]
mod bound_tests;
pub(crate) mod brush;
pub(crate) mod commit;
#[cfg(test)]
mod commit_tests;
pub(crate) mod ink_compact;
#[cfg(test)]
mod ink_compact_tests;
pub(crate) mod ink_in;
#[cfg(test)]
mod ink_in_tests;
pub(crate) mod ink_out;
#[cfg(test)]
mod ink_out_tests;
pub(crate) mod lasso;
pub(crate) mod mesh;
pub(crate) mod oklch;
pub(crate) mod preview;
#[cfg(test)]
mod preview_tests;
pub(crate) mod samples;
