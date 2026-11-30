//! IDs, and the hex text that pinned bytes are written in.

/// A fixed ID for a number: 26 digits, so it is a valid ULID that reads as the number.
pub(crate) fn id<T: From<String>>(n: u32) -> T {
    T::from(format!("{n:026}"))
}
pub(crate) fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|v| format!("{v:02x}")).collect()
}
pub(crate) fn unhex(value: &str) -> Vec<u8> {
    assert!(value.len().is_multiple_of(2), "odd hex");
    (0..value.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&value[i..i + 2], 16).unwrap())
        .collect()
}
