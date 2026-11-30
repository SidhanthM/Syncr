//! The Wi-Fi link: message codec, timings and watch, sync plan and the stroke outbox.
pub(crate) mod link_policy;
#[cfg(test)]
mod link_policy_tests;
pub(crate) mod outbox;
#[cfg(test)]
mod outbox_tests;
pub(crate) mod sync_plan;
#[cfg(test)]
mod sync_plan_tests;
pub(crate) mod types;
pub(crate) mod wire;
#[cfg(test)]
mod wire_corpus_tests;
#[cfg(test)]
mod wire_tests;
