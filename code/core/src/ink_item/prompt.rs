//! The one prompt and schema both apps send for an ink item (companion ink v1 K9). The bytes are frozen so a
//! provider's prompt cache hits on every call: change either file only together with its version (a test pins both).
//! The schema is sent as these bytes, never re-encoded, so its keys stay in the item's order.

/// Frozen text and its version.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FrozenInk {
    pub version: u32,
    pub bytes: Vec<u8>,
}

const PROMPT: (u32, &[u8]) = (2, include_bytes!("ink_prompt.txt"));
const SCHEMA: (u32, &[u8]) = (2, include_bytes!("ink_schema.json"));

fn frozen((version, bytes): (u32, &[u8])) -> FrozenInk {
    FrozenInk {
        version,
        bytes: bytes.to_vec(),
    }
}

/// The system prompt, over the 1,024 tokens a provider needs before it caches a prefix.
#[uniffi::export]
pub fn ink_prompt() -> FrozenInk {
    frozen(PROMPT)
}

/// The ink item as JSON Schema, for constrained output: the four frames and seven callouts. It carries the count
/// budgets; the lengths, and that a skeleton fits its frame, are the reader's.
#[uniffi::export]
pub fn ink_schema() -> FrozenInk {
    frozen(SCHEMA)
}
