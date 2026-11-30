//! The Wi-Fi link: message codec, timings and watch, what a connection carries, sync plan with incoming files, the stroke
//! outbox and the pairing link.
pub(crate) mod incoming;
#[cfg(test)]
mod incoming_tests;
pub(crate) mod link_policy;
#[cfg(test)]
mod link_policy_tests;
pub(crate) mod negotiate;
#[cfg(test)]
mod negotiate_tests;
pub(crate) mod outbox;
#[cfg(test)]
mod outbox_tests;
pub(crate) mod pair_link;
#[cfg(test)]
mod pair_link_tests;
pub(crate) mod sync_plan;
#[cfg(test)]
mod sync_plan_tests;
pub(crate) mod types;
pub(crate) mod wire;
#[cfg(test)]
mod wire_corpus_tests;
#[cfg(test)]
mod wire_tests;
