//! What an arriving item says it is, read before it is whole: its `frame`, then the names inside its `skeleton`. Each
//! byte is looked at once, and only a name whose closing quote has arrived is ever shown.
use super::{
    SketchEvent,
    json_scan::{JsonByte, JsonScan},
    reader::{MAX_NODES, clean_label},
};
use std::collections::BTreeMap;

#[derive(Default)]
pub(super) struct HeaderScan {
    scan: JsonScan,
    /// The `{` and `[` still open.
    open: Vec<u8>,
    /// A `:` was passed and its value has not ended or opened.
    value: bool,
    value_from: usize,
    /// The last key of the item and of the skeleton.
    keys: [Vec<u8>; 2],
    frame: Option<String>,
    /// Each skeleton key's values, at most the node cap: kept whatever the frame, which may arrive after them.
    skeleton: BTreeMap<Vec<u8>, Vec<String>>,
    skeleton_closed: bool,
    sent: Option<SketchEvent>,
    done: bool,
}

impl HeaderScan {
    /// Reads what has arrived since the last call. A header only when it says something the last one did not.
    pub fn read(&mut self, bytes: &[u8]) -> Option<SketchEvent> {
        if self.done {
            return None;
        }
        while !self.done {
            let Some(token) = self.scan.next(bytes, !self.open.is_empty()) else {
                break;
            };
            match token {
                JsonByte::String(from, to) => self.string(&bytes[from..=to]),
                JsonByte::Open(_, b) => {
                    self.open.push(b);
                    self.value = false;
                }
                JsonByte::Colon(i) => (self.value, self.value_from) = (true, i + 1),
                JsonByte::Comma(i) => self.end_value(bytes, i),
                JsonByte::Close(i, b) => {
                    self.end_value(bytes, i);
                    self.open.pop();
                    if b == b'}' && self.open.len() == 1 && self.keys[0] == b"skeleton" {
                        self.skeleton_closed = true;
                        self.done = self.frame.is_some();
                    }
                }
            }
        }
        let header = self.header()?;
        (self.sent.as_ref() != Some(&header)).then(|| {
            self.sent = Some(header.clone());
            header
        })
    }

    /// A value still open at `,`, `}` or `]` is a number or a word, such as `cols`.
    fn end_value(&mut self, bytes: &[u8], i: usize) {
        if self.value && self.open.len() == 2 && self.in_skeleton() {
            let text = String::from_utf8_lossy(&bytes[self.value_from..i]);
            self.keep(text.trim().to_owned());
        }
        self.value = false;
    }

    fn in_skeleton(&self) -> bool {
        self.open.starts_with(b"{{") && self.keys[0] == b"skeleton"
    }

    fn keep(&mut self, text: String) {
        let values = self.skeleton.entry(self.keys[1].clone()).or_default();
        if values.len() < MAX_NODES {
            values.push(text);
        }
    }

    /// A string has closed, `quoted` with both its quotes.
    fn string(&mut self, quoted: &[u8]) {
        let (depth, inside) = (self.open.len(), self.open.last().copied());
        if inside == Some(b'{') && !self.value && depth <= 2 {
            self.keys[depth - 1] = quoted[1..quoted.len() - 1].to_vec();
            if depth == 2 && self.in_skeleton() {
                self.skeleton.entry(self.keys[1].clone()).or_default();
            }
            return;
        }
        let text = || serde_json::from_slice::<String>(quoted).unwrap_or_default();
        if depth == 1 && self.value && self.keys[0] == b"frame" {
            let frame = text();
            // Any other frame draws nothing this can name.
            if ["graph", "grid", "axes", "freehand", "canvas_anchor"].contains(&frame.as_str()) {
                self.frame = Some(frame);
                self.done = self.skeleton_closed;
            } else {
                self.done = true;
            }
        } else if self.in_skeleton() && (depth == 2 || depth == 3 && inside == Some(b'[')) {
            self.keep(text());
        }
        self.value = false;
    }

    fn header(&self) -> Option<SketchEvent> {
        let frame = self.frame.as_deref()?;
        let list = |key: &str| {
            self.skeleton
                .get(key.as_bytes())
                .map_or(&[][..], Vec::as_slice)
        };
        let first = |key: &str| list(key).first().map_or("", String::as_str);
        let has = |key: &str| self.skeleton.contains_key(key.as_bytes());
        let (label, names): (&str, Vec<&str>) = match frame {
            "graph" => (
                match first("shape") {
                    "layers" | "chain" => "Flow diagram",
                    "tree" => "Tree",
                    "ring" => "Cycle",
                    _ => "Diagram",
                },
                list("nodes").iter().map(String::as_str).collect(),
            ),
            "grid" if has("lanes") => (
                "Sequence",
                list("lanes").iter().map(String::as_str).collect(),
            ),
            "grid" if has("cells") => {
                let cols = first("cols").parse().unwrap_or(0);
                let row = list("cells").iter().take(cols);
                ("Table", row.map(String::as_str).collect())
            }
            "grid" => ("Diagram", vec![]),
            "axes" => ("Plot", vec![first("x"), first("y")]),
            "freehand" => (
                "Freehand sketch",
                list("parts").iter().map(String::as_str).collect(),
            ),
            _ => ("Marks on your writing", vec![]),
        };
        Some(SketchEvent::Header {
            frame: frame.to_owned(),
            label: label.to_owned(),
            parts: names
                .into_iter()
                .map(clean_label)
                .filter(|name| !name.is_empty())
                .collect(),
        })
    }
}
