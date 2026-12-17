//! Lean split prompts and JSON schemas for companion ink items (v3).
//!
//! Diagram sketches (`graph`, `grid`, `axes`) use `ink_prompt()` / `ink_schema()`.
//! Handwriting annotations (`canvas_anchor`) use `ink_marks_prompt()` / `ink_marks_schema()`.

/// Frozen text and its version.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FrozenInk {
    pub version: u32,
    pub bytes: Vec<u8>,
}

const PROMPT: (u32, &[u8]) = (3, include_bytes!("ink_prompt.txt"));
const SCHEMA: (u32, &[u8]) = (3, include_bytes!("ink_schema.json"));
const MARKS_PROMPT: (u32, &[u8]) = (3, include_bytes!("ink_marks_prompt.txt"));
const MARKS_SCHEMA: (u32, &[u8]) = (3, include_bytes!("ink_marks_schema.json"));

fn frozen((version, bytes): (u32, &[u8])) -> FrozenInk {
    FrozenInk {
        version,
        bytes: bytes.to_vec(),
    }
}

/// Lean system prompt for diagram sketches (`graph`, `grid`, `axes`).
#[uniffi::export]
pub fn ink_prompt() -> FrozenInk {
    frozen(PROMPT)
}

/// JSON Schema for diagram sketches (`graph`, `grid`, `axes`, or `none`).
#[uniffi::export]
pub fn ink_schema() -> FrozenInk {
    frozen(SCHEMA)
}

/// Lean system prompt for handwriting annotations (`canvas_anchor`).
#[uniffi::export]
pub fn ink_marks_prompt() -> FrozenInk {
    frozen(MARKS_PROMPT)
}

/// JSON Schema for handwriting annotations (`canvas_anchor`, or `none`).
#[uniffi::export]
pub fn ink_marks_schema() -> FrozenInk {
    frozen(MARKS_SCHEMA)
}
