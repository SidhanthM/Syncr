//! Shared incremental byte-level JSON scanner used by both `header::HeaderScan` and `freehand::Scan`.
//! Walks each byte of a growing buffer once, tracking string quotes and backslash escapes across arbitrary chunk splits.

#[derive(Default)]
pub(super) struct JsonScan {
    at: usize,
    quote: Option<usize>,
    escaped: bool,
}

pub(super) enum JsonByte {
    /// A complete quoted string, inclusive of both `"` bytes (`start..=end`).
    String(usize, usize),
    /// `{` or `[` at byte index `usize`.
    Open(usize, u8),
    /// `}` or `]` at byte index `usize`.
    Close(usize, u8),
    /// `:` at byte index `usize`.
    Colon(usize),
    /// `,` at byte index `usize`.
    Comma(usize),
}

impl JsonScan {
    /// Advances through `bytes` until the next structural token or complete string, or `None` if more bytes are needed.
    /// When `accept_string` is false, `"` is ignored (used before the root object opens).
    pub fn next(&mut self, bytes: &[u8], accept_string: bool) -> Option<JsonByte> {
        while self.at < bytes.len() {
            let (i, b) = (self.at, bytes[self.at]);
            self.at += 1;
            if let Some(quote) = self.quote {
                if self.escaped {
                    self.escaped = false;
                } else if b == b'\\' {
                    self.escaped = true;
                } else if b == b'"' {
                    self.quote = None;
                    return Some(JsonByte::String(quote, i));
                }
                continue;
            }
            match b {
                b'"' if accept_string => self.quote = Some(i),
                b'{' | b'[' => return Some(JsonByte::Open(i, b)),
                b'}' | b']' => return Some(JsonByte::Close(i, b)),
                b':' => return Some(JsonByte::Colon(i)),
                b',' => return Some(JsonByte::Comma(i)),
                _ => {}
            }
        }
        None
    }
}
