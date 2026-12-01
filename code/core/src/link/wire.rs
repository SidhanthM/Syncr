//! The link's control messages (`0x4A` + JSON) in one place: the message type, the writer, the reader and the limits both
//! sides use (deepen-link C). Before this each side defined, wrote and parsed every message itself.
//!
//! Writing: key order as the phone always wrote it, so a vector's `framed_hex` is reproduced byte for byte; capabilities only
//! when true; rects, `frame`, `scroll.dx/dy` and the page height rounded to 0.1. Reading treats its input as hostile: depth,
//! node count, list sizes and string lengths are bounded; the rules for bad input are the table in the contract (C.2):
//! an unknown `t` is ignored, a required field of a known message that is missing or wrong is an error, an optional one that is
//! malformed is treated as absent, and one malformed entry of `notes`, `want.ids` or `trash` is skipped and counted.
//!
//! What stays native on each side: the 4-byte length framing on the stream, the file chunk header and the
//! datagram layout (they sit on bulk and live paths; their constants come from `wire_limits()`).
#![deny(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    clippy::cast_possible_wrap
)]
use crate::{BrushSize, CoreResult, PenLook, error::invalid};
use serde_json::{Map, Value};
use std::collections::HashMap;

/// First byte of a control message.
pub const KIND_CONTROL: u8 = 0x4A;

const MAX_MESSAGE: usize = 65_536;
pub(crate) const MAX_FILE_CHUNK_DATA: u32 = 65_000;
const FILE_HEADER: u32 = 9;
pub(crate) const MAX_FILE_BYTES: u64 = 256 * 1024 * 1024;
pub(crate) const MAX_DATAGRAM: u32 = 1400;
pub(crate) const NOTES_PER_MESSAGE: u32 = 80;
pub(crate) const NOTES_BATCH_BYTES: u32 = 48_000;
pub(crate) const MAX_NOTE_TITLE: u32 = 200;
pub(crate) const MAX_TRASH_SENT: u32 = 1_500;
const MAX_LIST: usize = 5_000;
/// The Mac's text layout (`layout`): text blocks, visual lines over all of them, and cards in one message. The worst message these
/// allow is about 43 KB (the test `the_largest_layout_fits_the_message_limit` builds and measures it), inside the 64 KiB message limit.
pub(crate) const MAX_LAYOUT_BLOCKS: usize = 24;
pub(crate) const MAX_LAYOUT_LINES: usize = 1_500;
pub(crate) const MAX_LAYOUT_CARDS: usize = 200;
/// A line starts within a block of at most this many UTF-16 units (a text block is at most 1 MiB), and tops are in tenths of a unit.
const MAX_LAYOUT_UNITS: i64 = 1 << 21;
/// A line's top moves by at most this many tenths either way: across the whole range of `RECT_BOUND`.
const MAX_LAYOUT_TOP_STEP: i64 = RECT_BOUND_UNITS * 20;
const MAX_AUTHORS: usize = 64;
const MAX_PATH_NUMBERS: usize = 4_096;
const MAX_DEPTH: usize = 8;
const MAX_NODES: usize = 20_000;
const MAX_STRING: usize = 1024;
const MAX_DEVICE: usize = 256;
const MAX_CODE: usize = 16;
const MAX_TOKEN: usize = 128;
const MAX_ID: usize = 64;
const POINTER_BOUND: f64 = 2048.0;
const REFERENCE_WIDTH: f64 = 4800.0;
const REFERENCE_HEIGHT: f64 = 3000.0;
const RECT_BOUND_UNITS: i64 = 10_000_000;
const RECT_BOUND: f64 = RECT_BOUND_UNITS as f64;

/// Gives a closed set of names its wire spelling in one table: `name()` for the writer and `from_name()` for the reader.
macro_rules! wire_names {
    ($ty:ty { $($variant:ident => $name:literal),+ $(,)? }) => {
        impl $ty {
            pub(crate) fn name(&self) -> &'static str {
                match self {
                    $(Self::$variant => $name),+
                }
            }

            pub(crate) fn from_name(s: &str) -> Option<Self> {
                match s {
                    $($name => Some(Self::$variant),)+
                    _ => None,
                }
            }
        }
    };
}

/// A tool the pad can hold, as the `tool` message names it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum PadTool {
    Pen,
    Highlighter,
    Eraser,
    Lasso,
    Typing,
}
wire_names!(PadTool {
    Pen => "pen",
    Highlighter => "highlighter",
    Eraser => "eraser",
    Lasso => "lasso",
    Typing => "typing",
});

/// A drawing tool that keeps its own size and ink: the key of a `tool` message's `sizes` and `inks`. Written in this order.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum InkTool {
    Fountain,
    Ballpoint,
    Fineliner,
    Highlighter,
}
wire_names!(InkTool {
    Fountain => "fountain",
    Ballpoint => "ballpoint",
    Fineliner => "fineliner",
    Highlighter => "highlighter",
});

impl InkTool {
    const ORDER: [InkTool; 4] = [
        InkTool::Fountain,
        InkTool::Ballpoint,
        InkTool::Fineliner,
        InkTool::Highlighter,
    ];
}

// The pen head and the size are the core's own `PenLook` and `BrushSize`: the same sets, the same meaning.
wire_names!(PenLook {
    Fountain => "fountain",
    Ballpoint => "ballpoint",
    Fineliner => "fineliner",
});
wire_names!(BrushSize {
    Small => "small",
    Medium => "medium",
    Large => "large",
});

/// What a pad `path` is for.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum PadPathKind {
    Erase,
    Select,
    Tap,
}
wire_names!(PadPathKind {
    Erase => "erase",
    Select => "select",
    Tap => "tap",
});

/// The space a pad `path`'s points are in.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum PadPathSpace {
    Canvas,
    View,
}
wire_names!(PadPathSpace {
    Canvas => "canvas",
    View => "view",
});

/// Where a pad `path` is in its gesture.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum PadPathPhase {
    Begin,
    Move,
    End,
    Cancel,
}
wire_names!(PadPathPhase {
    Begin => "begin",
    Move => "move",
    End => "end",
    Cancel => "cancel",
});

/// Every limit both sides use. Each platform reads it once and keeps it.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct WireLimits {
    /// Largest message after its 4-byte length prefix.
    pub max_message: u32,
    /// Data bytes in a file chunk.
    pub file_chunk_data: u32,
    /// Bytes before the data in a file chunk (kind, transfer, index).
    pub file_header: u32,
    pub max_file_bytes: u64,
    /// Largest datagram of the second path: below the usual Wi-Fi MTU.
    pub max_datagram: u32,
    /// Entries the Mac puts in one `notes` message.
    pub notes_per_message: u32,
    /// Bytes of entries the phone puts in one `notes` message.
    pub notes_batch_bytes: u32,
    /// Characters of a title the phone announces.
    pub max_note_title: u32,
    /// Trash IDs the phone announces.
    pub max_trash: u32,
    /// Entries in any list a message carries.
    pub max_list_entries: u32,
    /// Authors in one heads map.
    pub max_authors: u32,
    /// Numbers in a `path` message.
    pub max_path_numbers: u32,
    pub max_json_depth: u32,
    pub max_json_nodes: u32,
    pub max_string: u32,
    pub max_device: u32,
    pub max_code: u32,
    pub max_token: u32,
    pub max_id: u32,
    /// What one `layout` message holds: text blocks, lines over all blocks, cards.
    pub max_layout_blocks: u32,
    pub max_layout_lines: u32,
    pub max_layout_cards: u32,
    /// Pointer dx, dy, sx, sy stay within plus or minus this.
    pub pointer_bound: f64,
    /// The Stream reference: view-relative units across and down, and the canvas width.
    pub reference_width: f64,
    pub reference_height: f64,
}

/// A limit as `wire_limits()` publishes it. Every call is in a `const` block, so a limit that does not fit stops the build.
const fn published(limit: usize) -> u32 {
    assert!(limit <= u32::MAX as usize);
    #[expect(
        clippy::cast_possible_truncation,
        reason = "limit <= u32::MAX: published() asserts it, at compile time in every const block that calls it"
    )]
    let value = limit as u32;
    value
}

#[uniffi::export]
pub fn wire_limits() -> WireLimits {
    WireLimits {
        max_message: const { published(MAX_MESSAGE) },
        file_chunk_data: MAX_FILE_CHUNK_DATA,
        file_header: FILE_HEADER,
        max_file_bytes: MAX_FILE_BYTES,
        max_datagram: MAX_DATAGRAM,
        notes_per_message: NOTES_PER_MESSAGE,
        notes_batch_bytes: NOTES_BATCH_BYTES,
        max_note_title: MAX_NOTE_TITLE,
        max_trash: MAX_TRASH_SENT,
        max_list_entries: const { published(MAX_LIST) },
        max_authors: const { published(MAX_AUTHORS) },
        max_path_numbers: const { published(MAX_PATH_NUMBERS) },
        max_json_depth: const { published(MAX_DEPTH) },
        max_json_nodes: const { published(MAX_NODES) },
        max_string: const { published(MAX_STRING) },
        max_device: const { published(MAX_DEVICE) },
        max_code: const { published(MAX_CODE) },
        max_token: const { published(MAX_TOKEN) },
        max_id: const { published(MAX_ID) },
        max_layout_blocks: const { published(MAX_LAYOUT_BLOCKS) },
        max_layout_lines: const { published(MAX_LAYOUT_LINES) },
        max_layout_cards: const { published(MAX_LAYOUT_CARDS) },
        pointer_bound: POINTER_BOUND,
        reference_width: REFERENCE_WIDTH,
        reference_height: REFERENCE_HEIGHT,
    }
}

/// A rectangle in canvas units.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct WireRect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

/// One note in a manifest. `digest` (SHA-256 hex over the note's sorted operation IDs) and `ops` are link v1; a note announced
/// without them is wanted by sequence only.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct NoteEntry {
    pub id: String,
    pub seq: i64,
    pub title: String,
    #[uniffi(default = None)]
    pub digest: Option<String>,
    #[uniffi(default = None)]
    pub ops: Option<i64>,
}

/// A file transfer's offer. `delta`: the file holds only operations, not a whole note. `heads`: the newest operation per author
/// the sender held when it made the file (an optional addition).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FileOffer {
    pub xfer: i64,
    pub id: String,
    pub seq: i64,
    pub size: i64,
    pub sha256: String,
    pub chunks: i64,
    #[uniffi(default = false)]
    pub delta: bool,
    #[uniffi(default = None)]
    pub heads: Option<HashMap<String, String>>,
}

/// The Mac's active note. `frame`, `view`, `page_height` and `paper` are the pad additions (`paper`: the note's pages' bounds in
/// canvas units, which the pen frame stays inside; none for a canvas); `vp` is the Mac's viewport for `rev` (left, top, zoom,
/// unbounded as 0 or 1), opaque to the phone: it comes back in `stroke_rev`.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct TargetInfo {
    pub note: String,
    pub sheet: String,
    pub writable: bool,
    pub rev: i64,
    #[uniffi(default = None)]
    pub frame: Option<WireRect>,
    #[uniffi(default = None)]
    pub view: Option<WireRect>,
    #[uniffi(default = None)]
    pub page_height: Option<f64>,
    #[uniffi(default = None)]
    pub vp: Option<Vec<f64>>,
    #[uniffi(default = None)]
    pub paper: Option<WireRect>,
}

/// One text block as the Mac laid it out (`layout`): where each visual line starts and where it sits. `stamp` is [`layout_text_stamp`] of
/// the block's text when it was laid out, so the phone can tell whether its own copy of the text is the one these lines describe.
/// `starts` are UTF-16 offsets into the block's text, strictly increasing; line `i` runs to `starts[i + 1]` (the last, to the end).
/// `tops` are each line's fragment top in canvas units; `x` is where the first glyph of every line sits and `w` the width of the column.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct LayoutBlock {
    pub id: String,
    pub stamp: String,
    pub x: f64,
    pub w: f64,
    pub starts: Vec<u32>,
    pub tops: Vec<f64>,
}

/// A card (margin note, answer card, picture card) as the Mac placed it, in canvas units.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct LayoutCard {
    pub id: String,
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

/// Either direction: the whole tool state. `pen` is the pen head, `sizes` and `inks` are per drawing tool (an ink is
/// `named:INK` or `oklch:l,c,h`), `n` rises per change on the sender and `ack` is the newest `n` it had taken from the other
/// side.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PadToolMessage {
    pub tool: PadTool,
    pub pen: PenLook,
    pub sizes: HashMap<InkTool, BrushSize>,
    pub inks: HashMap<InkTool, String>,
    pub lasso_box: bool,
    pub n: i64,
    #[uniffi(default = None)]
    pub ack: Option<i64>,
}

/// Phone to Mac: what the pen does on the pad under Eraser, Lasso or Typing. `rev` is the target revision the points were
/// taken at when `space` is `View`; `pts` is x0, y0, x1, y1, ...
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PadPath {
    pub kind: PadPathKind,
    pub id: String,
    pub note: String,
    pub sheet: String,
    pub space: PadPathSpace,
    pub rev: Option<i64>,
    pub pts: Vec<f64>,
    pub phase: PadPathPhase,
}

/// A control message either side sends. Absent optional fields and false capabilities are written as nothing.
#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum LinkMessage {
    /// `delta`/`push`/`keep`/`ptime`/`tools`: capabilities, written only when true.
    Hello {
        device: String,
        phone_id: String,
        token: Option<String>,
        v: i32,
        #[uniffi(default = false)]
        delta: bool,
        #[uniffi(default = false)]
        push: bool,
        #[uniffi(default = false)]
        keep: bool,
        #[uniffi(default = false)]
        ptime: bool,
        #[uniffi(default = false)]
        tools: bool,
    },
    Welcome {
        v: i32,
        mac: String,
        mac_id: String,
        epoch: i64,
        #[uniffi(default = false)]
        delta: bool,
        #[uniffi(default = false)]
        push: bool,
        #[uniffi(default = false)]
        keep: bool,
        #[uniffi(default = false)]
        ptime: bool,
        #[uniffi(default = false)]
        tools: bool,
    },
    PairRequest,
    Code {
        code: String,
    },
    Paired {
        token: String,
    },
    Denied {
        left: i32,
    },
    Bye {
        reason: String,
    },
    Ping {
        id: i64,
        at: i64,
    },
    /// `got_us`/`now_us` (optional, the phone since deepen link v2): the answerer's clock in microseconds when the ping was read and
    /// when this pong was written. With both, the asker takes out the time the answer was held and the whole-ms rounding of `now`;
    /// an older asker ignores them, an older answerer leaves them out.
    Pong {
        id: i64,
        at: i64,
        now: i64,
        #[uniffi(default = None)]
        got_us: Option<i64>,
        #[uniffi(default = None)]
        now_us: Option<i64>,
    },
    /// `trash` (phone to Mac): IDs in the phone's Recently deleted.
    Notes {
        notes: Vec<NoteEntry>,
        #[uniffi(default = None)]
        trash: Option<Vec<String>>,
    },
    /// `base` (delta peers): per wanted note, the newest operation ID the asker holds from each author.
    Want {
        ids: Vec<String>,
        #[uniffi(default = None)]
        base: Option<HashMap<String, HashMap<String, String>>>,
    },
    File {
        offer: FileOffer,
    },
    FileEnd {
        xfer: i64,
    },
    Have {
        id: String,
        seq: i64,
        #[uniffi(default = None)]
        digest: Option<String>,
        #[uniffi(default = None)]
        ops: Option<i64>,
    },
    FileError {
        xfer: i64,
        id: String,
        reason: String,
    },
    Viewing {
        id: Option<String>,
    },
    Pad {
        on: bool,
    },
    /// None: the Mac has no active note.
    Target {
        info: Option<TargetInfo>,
    },
    /// Mac (native pad v1 N.3): where the Mac put the text lines and cards of the sheet it shows, in canvas units, so the pad places the
    /// phone's own text and cards by them. `scale` is the Mac's text size (1.0 is 100 %). A message that does not read is ignored.
    Layout {
        note: String,
        sheet: String,
        scale: f64,
        blocks: Vec<LayoutBlock>,
        cards: Vec<LayoutCard>,
    },
    /// Phone: how the pad maps (`local`: onto the pen frame), its width over height, and Read mode. The message once carried
    /// `pics` (whether the pad wants the Mac's picture of it; the picture was removed in native pad v1 N.5): an older build's is
    /// read and ignored, and the writer still sends `"pics":false` so an older Mac, which requires the field, sends no picture.
    PadMode {
        local: bool,
        aspect: f64,
        #[uniffi(default = false)]
        read: bool,
    },
    /// Phone, Read on the pad: move the Mac's view by `dx`, `dy` canvas units and multiply its zoom by `zoom`.
    Scroll {
        dx: f64,
        dy: f64,
        zoom: f64,
    },
    /// Phone: asks for this pen frame. The Mac clamps it and answers with `target`.
    Frame {
        rect: WireRect,
    },
    /// Mac: preview frames may also go as datagrams to `port`, each starting with `key` (16 hex characters).
    Udp {
        port: i32,
        key: String,
    },
    /// Mac (Bluetooth ink v1): preview frames may also go by Bluetooth LE. The Mac advertises `service`, a UUID made for this
    /// connection (lowercase, never the pairing token), and takes payloads in the datagram layout starting with `key`
    /// (16 hex characters).
    Bluetooth {
        service: String,
        key: String,
    },
    PointerMode {
        v: i32,
        on: bool,
    },
    PointerState {
        v: i32,
        ready: bool,
        message: String,
    },
    /// `scroll_end` closes a two-finger scroll; `ts` is the phone's clock when the packet was made (only once the Mac said `ptime`).
    Pointer {
        seq: i64,
        dx: f64,
        dy: f64,
        sx: f64,
        sy: f64,
        buttons: i32,
        click: i32,
        #[uniffi(default = false)]
        scroll_end: bool,
        #[uniffi(default = None)]
        ts: Option<i64>,
    },
    /// Mac: the stroke `id` is in the note (`ok`), or it is not and `why` says what the phone should do.
    StrokeAck {
        id: String,
        ok: bool,
        #[uniffi(default = None)]
        why: Option<String>,
    },
    /// Phone: the stroke about to be sent again was begun at target revision `rev`; `vp` is the placement the Mac echoed.
    StrokeRev {
        id: String,
        rev: i64,
        #[uniffi(default = None)]
        vp: Option<Vec<f64>>,
    },
    Tool {
        tool: PadToolMessage,
    },
    Path {
        path: PadPath,
    },
    History {
        redo: bool,
    },
}

/// What `decode_link_message` found. `message` is None when the message is to be ignored: `ignored` then holds its `t`
/// (a type this build does not know, or a tool, path or history message that does not read). `skipped` counts list entries
/// dropped as malformed, for one log line.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct DecodedMessage {
    pub message: Option<LinkMessage>,
    pub ignored: Option<String>,
    pub skipped: u32,
}

/// Why a message was refused. Fixed text only: nothing from the message itself.
#[derive(Debug)]
struct Bad(&'static str);

type R<T> = Result<T, Bad>;

fn bad<T>(why: &'static str) -> R<T> {
    Err(Bad(why))
}

fn refuse(why: Bad) -> crate::CoreError {
    invalid(why.0)
}

// ---------------------------------------------------------------------------------------------------------------------------
// Writing
// ---------------------------------------------------------------------------------------------------------------------------

struct Writer {
    out: Vec<u8>,
    ok: bool,
    why: &'static str,
}

impl Writer {
    fn begin(prefix: bool, t: &str) -> Writer {
        let mut out = Vec::with_capacity(256);
        if prefix {
            out.extend_from_slice(&[0, 0, 0, 0]);
        }
        out.push(KIND_CONTROL);
        out.extend_from_slice(b"{\"t\":\"");
        out.extend_from_slice(t.as_bytes());
        out.push(b'"');
        Writer {
            out,
            ok: true,
            why: "a number is not finite",
        }
    }

    fn key(&mut self, key: &str) {
        self.out.extend_from_slice(b",\"");
        self.out.extend_from_slice(key.as_bytes());
        self.out.extend_from_slice(b"\":");
    }

    fn string_value(&mut self, s: &str) {
        // serde_json escapes quotes, backslashes and control characters and writes everything else as UTF-8.
        let _ = serde_json::to_writer(&mut self.out, s);
    }

    fn float_value(&mut self, v: f64) {
        if v.is_finite() {
            let _ = serde_json::to_writer(&mut self.out, &v);
        } else {
            self.ok = false;
            self.out.extend_from_slice(b"0");
        }
    }

    fn str(&mut self, key: &str, v: &str) -> &mut Self {
        self.key(key);
        self.string_value(v);
        self
    }

    fn opt_str(&mut self, key: &str, v: &Option<String>) -> &mut Self {
        self.key(key);
        match v {
            Some(s) => self.string_value(s),
            None => self.out.extend_from_slice(b"null"),
        }
        self
    }

    fn int(&mut self, key: &str, v: i64) -> &mut Self {
        self.key(key);
        self.out.extend_from_slice(v.to_string().as_bytes());
        self
    }

    fn bool(&mut self, key: &str, v: bool) -> &mut Self {
        self.key(key);
        self.out
            .extend_from_slice(if v { b"true" } else { b"false" });
        self
    }

    /// Only when true: a capability an older peer has never seen.
    fn flag(&mut self, key: &str, v: bool) -> &mut Self {
        if v {
            self.bool(key, true);
        }
        self
    }

    fn float(&mut self, key: &str, v: f64) -> &mut Self {
        self.key(key);
        self.float_value(v);
        self
    }

    fn opt_int(&mut self, key: &str, v: Option<i64>) -> &mut Self {
        if let Some(v) = v {
            self.int(key, v);
        }
        self
    }

    fn floats(&mut self, key: &str, v: &[f64]) -> &mut Self {
        self.key(key);
        self.out.push(b'[');
        for (i, f) in v.iter().enumerate() {
            if i > 0 {
                self.out.push(b',');
            }
            self.float_value(*f);
        }
        self.out.push(b']');
        self
    }

    fn strings(&mut self, key: &str, v: &[String]) -> &mut Self {
        self.key(key);
        self.out.push(b'[');
        for (i, s) in v.iter().enumerate() {
            if i > 0 {
                self.out.push(b',');
            }
            self.string_value(s);
        }
        self.out.push(b']');
        self
    }

    /// A string-to-string map, keys sorted (the order of a hash map is not stable). `first` names keys that come first, in order.
    fn string_map(
        &mut self,
        key: &str,
        map: &HashMap<String, String>,
        first: &[&str],
    ) -> &mut Self {
        self.key(key);
        self.map_body(map, first);
        self
    }

    /// A map keyed by drawing tool, in the order of `InkTool::ORDER` (the order of a hash map is not stable).
    fn tool_map<V>(
        &mut self,
        key: &str,
        map: &HashMap<InkTool, V>,
        value: impl Fn(&V) -> &str,
    ) -> &mut Self {
        self.key(key);
        self.out.push(b'{');
        let mut first = true;
        for tool in InkTool::ORDER {
            let Some(v) = map.get(&tool) else { continue };
            if !first {
                self.out.push(b',');
            }
            first = false;
            self.string_value(tool.name());
            self.out.push(b':');
            self.string_value(value(v));
        }
        self.out.push(b'}');
        self
    }

    fn map_body(&mut self, map: &HashMap<String, String>, first: &[&str]) {
        let mut keys: Vec<&String> = map.keys().collect();
        keys.sort_by(|a, b| {
            let rank = |k: &String| {
                first
                    .iter()
                    .position(|f| *f == k.as_str())
                    .unwrap_or(first.len())
            };
            rank(a).cmp(&rank(b)).then_with(|| a.cmp(b))
        });
        self.out.push(b'{');
        for (i, k) in keys.into_iter().enumerate() {
            if i > 0 {
                self.out.push(b',');
            }
            self.string_value(k);
            self.out.push(b':');
            self.string_value(&map[k]);
        }
        self.out.push(b'}');
    }

    fn rect(&mut self, key: &str, r: &WireRect) -> &mut Self {
        self.key(key);
        self.out.extend_from_slice(b"{\"x\":");
        self.float_value(tenth(r.x));
        self.out.extend_from_slice(b",\"y\":");
        self.float_value(tenth(r.y));
        self.out.extend_from_slice(b",\"w\":");
        self.float_value(tenth(r.w));
        self.out.extend_from_slice(b",\"h\":");
        self.float_value(tenth(r.h));
        self.out.push(b'}');
        self
    }

    fn finish(mut self, prefix: bool) -> CoreResult<Vec<u8>> {
        if !self.ok {
            return Err(invalid(&format!("link message: {}", self.why)));
        }
        self.out.push(b'}');
        let body = self.out.len() - if prefix { 4 } else { 0 };
        let length = u32::try_from(body)
            .ok()
            .filter(|_| body <= MAX_MESSAGE)
            .ok_or_else(|| invalid("link message: larger than the 64 KiB message limit"))?;
        if prefix {
            self.out[..4].copy_from_slice(&length.to_be_bytes());
        }
        Ok(self.out)
    }
}

fn tenth(v: f64) -> f64 {
    (v * 10.0).round() / 10.0
}

fn write_message(message: &LinkMessage, prefix: bool) -> CoreResult<Vec<u8>> {
    use LinkMessage as M;
    let mut w;
    match message {
        M::Hello {
            device,
            phone_id,
            token,
            v,
            delta,
            push,
            keep,
            ptime,
            tools,
        } => {
            w = Writer::begin(prefix, "hello");
            w.int("v", *v as i64)
                .str("device", device)
                .str("phone_id", phone_id)
                .opt_str("token", token);
            w.flag("delta", *delta)
                .flag("push", *push)
                .flag("keep", *keep)
                .flag("ptime", *ptime)
                .flag("tools", *tools);
        }
        M::Welcome {
            v,
            mac,
            mac_id,
            epoch,
            delta,
            push,
            keep,
            ptime,
            tools,
        } => {
            w = Writer::begin(prefix, "welcome");
            w.int("v", *v as i64)
                .str("mac", mac)
                .str("mac_id", mac_id)
                .int("epoch", *epoch);
            w.flag("delta", *delta)
                .flag("push", *push)
                .flag("keep", *keep)
                .flag("ptime", *ptime)
                .flag("tools", *tools);
        }
        M::PairRequest => w = Writer::begin(prefix, "pair"),
        M::Code { code } => {
            w = Writer::begin(prefix, "code");
            w.str("code", code);
        }
        M::Paired { token } => {
            w = Writer::begin(prefix, "paired");
            w.str("token", token);
        }
        M::Denied { left } => {
            w = Writer::begin(prefix, "denied");
            w.int("left", *left as i64);
        }
        M::Bye { reason } => {
            w = Writer::begin(prefix, "bye");
            w.str("reason", reason);
        }
        M::Ping { id, at } => {
            w = Writer::begin(prefix, "ping");
            w.int("id", *id).int("at", *at);
        }
        M::Pong {
            id,
            at,
            now,
            got_us,
            now_us,
        } => {
            w = Writer::begin(prefix, "pong");
            w.int("id", *id)
                .int("at", *at)
                .int("now", *now)
                .opt_int("got_us", *got_us)
                .opt_int("now_us", *now_us);
        }
        M::Notes { notes, trash } => {
            w = Writer::begin(prefix, "notes");
            w.key("notes");
            w.out.push(b'[');
            for (i, n) in notes.iter().enumerate() {
                if i > 0 {
                    w.out.push(b',');
                }
                w.out.extend_from_slice(b"{\"id\":");
                w.string_value(&n.id);
                w.out.extend_from_slice(b",\"seq\":");
                w.out.extend_from_slice(n.seq.to_string().as_bytes());
                w.out.extend_from_slice(b",\"title\":");
                w.string_value(&n.title);
                if let Some(d) = &n.digest {
                    w.out.extend_from_slice(b",\"digest\":");
                    w.string_value(d);
                }
                if let Some(o) = n.ops {
                    w.out.extend_from_slice(b",\"ops\":");
                    w.out.extend_from_slice(o.to_string().as_bytes());
                }
                w.out.push(b'}');
            }
            w.out.push(b']');
            if let Some(t) = trash {
                w.strings("trash", t);
            }
        }
        M::Want { ids, base } => {
            w = Writer::begin(prefix, "want");
            w.strings("ids", ids);
            if let Some(base) = base.as_ref().filter(|b| !b.is_empty()) {
                w.key("base");
                let mut notes: Vec<&String> = base.keys().collect();
                notes.sort();
                w.out.push(b'{');
                for (i, note) in notes.into_iter().enumerate() {
                    if i > 0 {
                        w.out.push(b',');
                    }
                    w.string_value(note);
                    w.out.push(b':');
                    w.map_body(&base[note], &[]);
                }
                w.out.push(b'}');
            }
        }
        M::File { offer } => {
            w = Writer::begin(prefix, "file");
            w.int("xfer", offer.xfer)
                .str("id", &offer.id)
                .int("seq", offer.seq)
                .int("size", offer.size)
                .str("sha256", &offer.sha256)
                .int("chunks", offer.chunks);
            w.flag("delta", offer.delta);
            if let Some(h) = offer.heads.as_ref().filter(|h| !h.is_empty()) {
                w.string_map("heads", h, &[]);
            }
        }
        M::FileEnd { xfer } => {
            w = Writer::begin(prefix, "file_end");
            w.int("xfer", *xfer);
        }
        M::Have {
            id,
            seq,
            digest,
            ops,
        } => {
            w = Writer::begin(prefix, "have");
            w.str("id", id).int("seq", *seq);
            if let Some(d) = digest {
                w.str("digest", d);
            }
            w.opt_int("ops", *ops);
        }
        M::FileError { xfer, id, reason } => {
            w = Writer::begin(prefix, "file_error");
            w.int("xfer", *xfer).str("id", id).str("reason", reason);
        }
        M::Viewing { id } => {
            w = Writer::begin(prefix, "viewing");
            w.opt_str("id", id);
        }
        M::Pad { on } => {
            w = Writer::begin(prefix, "pad");
            w.bool("on", *on);
        }
        M::Target { info } => {
            w = Writer::begin(prefix, "target");
            match info {
                None => {
                    w.key("note");
                    w.out.extend_from_slice(b"null");
                }
                Some(i) => {
                    w.str("note", &i.note)
                        .str("sheet", &i.sheet)
                        .bool("writable", i.writable)
                        .int("rev", i.rev);
                    if let Some(r) = &i.frame {
                        w.rect("frame", r);
                    }
                    if let Some(r) = &i.view {
                        w.rect("view", r);
                    }
                    if let Some(h) = i.page_height {
                        w.key("page");
                        w.out.extend_from_slice(b"{\"w\":4800,\"h\":");
                        w.float_value(tenth(h));
                        w.out.push(b'}');
                    }
                    if let Some(vp) = &i.vp {
                        w.floats("vp", vp);
                    }
                    if let Some(r) = &i.paper {
                        w.rect("paper", r);
                    }
                }
            }
        }
        M::Layout {
            note,
            sheet,
            scale,
            blocks,
            cards,
        } => {
            w = Writer::begin(prefix, "layout");
            w.str("note", note).str("sheet", sheet);
            w.key("scale");
            w.float_value((scale * 1000.0).round() / 1000.0);
            write_layout(&mut w, blocks, cards);
        }
        M::PadMode {
            local,
            aspect,
            read,
        } => {
            w = Writer::begin(prefix, "padmode");
            w.bool("local", *local)
                .bool("pics", false)
                .float("aspect", *aspect)
                .str("mode", if *read { "read" } else { "edit" });
        }
        M::Scroll { dx, dy, zoom } => {
            w = Writer::begin(prefix, "scroll");
            w.float("dx", tenth(*dx))
                .float("dy", tenth(*dy))
                .float("zoom", *zoom);
        }
        M::Frame { rect } => {
            w = Writer::begin(prefix, "frame");
            w.float("x", tenth(rect.x))
                .float("y", tenth(rect.y))
                .float("w", tenth(rect.w))
                .float("h", tenth(rect.h));
        }
        M::Udp { port, key } => {
            w = Writer::begin(prefix, "udp");
            w.int("port", *port as i64).str("key", key);
        }
        M::Bluetooth { service, key } => {
            w = Writer::begin(prefix, "bluetooth");
            w.str("service", service).str("key", key);
        }
        M::PointerMode { v, on } => {
            w = Writer::begin(prefix, "pointermode");
            w.int("v", *v as i64).bool("on", *on);
        }
        M::PointerState { v, ready, message } => {
            w = Writer::begin(prefix, "pointerstate");
            w.int("v", *v as i64)
                .bool("ready", *ready)
                .str("message", message);
        }
        M::Pointer {
            seq,
            dx,
            dy,
            sx,
            sy,
            buttons,
            click,
            scroll_end,
            ts,
        } => {
            w = Writer::begin(prefix, "pointer");
            w.int("v", 1)
                .int("seq", *seq)
                .float("dx", *dx)
                .float("dy", *dy)
                .float("sx", *sx)
                .float("sy", *sy);
            w.int("buttons", *buttons as i64)
                .int("click", *click as i64)
                .flag("se", *scroll_end)
                .opt_int("ts", *ts);
        }
        M::StrokeAck { id, ok, why } => {
            w = Writer::begin(prefix, "stroke_ack");
            w.str("id", id).bool("ok", *ok);
            if let Some(why) = why {
                w.str("why", why);
            }
        }
        M::StrokeRev { id, rev, vp } => {
            w = Writer::begin(prefix, "stroke_rev");
            w.str("id", id).int("rev", *rev);
            if let Some(vp) = vp {
                w.floats("vp", vp);
            }
        }
        M::Tool { tool: t } => {
            w = Writer::begin(prefix, "tool");
            w.str("tool", t.tool.name()).str("pen", t.pen.name());
            w.tool_map("sizes", &t.sizes, |size| size.name())
                .tool_map("inks", &t.inks, |ink| ink.as_str());
            w.bool("lassoBox", t.lasso_box)
                .int("n", t.n)
                .opt_int("ack", t.ack);
        }
        M::Path { path: p } => {
            w = Writer::begin(prefix, "path");
            w.str("kind", p.kind.name())
                .str("id", &p.id)
                .str("note", &p.note)
                .str("sheet", &p.sheet)
                .str("space", p.space.name());
            w.opt_int("rev", p.rev);
            w.floats("pts", &p.pts).str("phase", p.phase.name());
        }
        M::History { redo } => {
            w = Writer::begin(prefix, "history");
            w.bool("redo", *redo);
        }
    }
    w.finish(prefix)
}

/// The blocks and cards of a `layout`. Lines go as pairs (start, top) of whole numbers, each a difference from the line before (the
/// first from zero), the top in tenths of a unit: a typical line is about seven bytes. A block that cannot be written (starts that do not
/// rise, tops that fall, a count over its limit) makes the whole message an error rather than a wrong one.
fn write_layout(w: &mut Writer, blocks: &[LayoutBlock], cards: &[LayoutCard]) {
    let lines: usize = blocks.iter().map(|b| b.starts.len()).sum();
    if blocks.len() > MAX_LAYOUT_BLOCKS
        || lines > MAX_LAYOUT_LINES
        || cards.len() > MAX_LAYOUT_CARDS
    {
        w.ok = false;
        w.why = "a layout is over its limits";
        return;
    }
    w.key("blocks");
    w.out.push(b'[');
    for (n, b) in blocks.iter().enumerate() {
        if n > 0 {
            w.out.push(b',');
        }
        let rising = b.starts.windows(2).all(|p| p[0] < p[1]);
        let level = b.tops.windows(2).all(|p| tenths(p[0]) <= tenths(p[1]));
        if !valid_id(&b.id)
            || !valid_hex(&b.stamp, 16)
            || b.starts.len() != b.tops.len()
            || !rising
            || !level
            || b.starts.iter().any(|s| *s as i64 > MAX_LAYOUT_UNITS)
            || b.tops
                .iter()
                .any(|t| !t.is_finite() || t.abs() > RECT_BOUND)
        {
            w.ok = false;
            w.why = "a layout block is not valid";
            return;
        }
        w.out.extend_from_slice(b"{\"id\":");
        w.string_value(&b.id);
        w.out.extend_from_slice(b",\"stamp\":");
        w.string_value(&b.stamp.to_ascii_lowercase());
        w.out.extend_from_slice(b",\"x\":");
        w.float_value(tenth(b.x));
        w.out.extend_from_slice(b",\"w\":");
        w.float_value(tenth(b.w));
        w.out.extend_from_slice(b",\"l\":[");
        let (mut start, mut top) = (0i64, 0i64);
        for (i, (s, t)) in b.starts.iter().zip(&b.tops).enumerate() {
            if i > 0 {
                w.out.push(b',');
            }
            let (s, t) = (*s as i64, tenths(*t));
            w.out
                .extend_from_slice(format!("{},{}", s - start, t - top).as_bytes());
            (start, top) = (s, t);
        }
        w.out.extend_from_slice(b"]}");
    }
    w.out.push(b']');
    if cards.is_empty() {
        return;
    }
    w.key("cards");
    w.out.push(b'[');
    for (n, c) in cards.iter().enumerate() {
        if n > 0 {
            w.out.push(b',');
        }
        if !valid_id(&c.id)
            || c.w <= 0.0
            || c.h <= 0.0
            || [c.x, c.y, c.w, c.h]
                .iter()
                .any(|v| !v.is_finite() || v.abs() > RECT_BOUND)
        {
            w.ok = false;
            w.why = "a layout card is not valid";
            return;
        }
        w.out.push(b'[');
        w.string_value(&c.id);
        for v in [c.x, c.y, c.w, c.h] {
            w.out.push(b',');
            w.float_value(tenth(v));
        }
        w.out.push(b']');
    }
    w.out.push(b']');
}

/// In whole tenths of a unit. A float cast saturates at the ends of `i64` and gives 0 for NaN: `write_layout` compares
/// tops through this before it has checked them, then refuses the block unless each is finite and within `RECT_BOUND`.
fn tenths(v: f64) -> i64 {
    #[expect(
        clippy::cast_possible_truncation,
        reason = "write_layout writes a tenth only of a top it found finite and within RECT_BOUND, at most 1e8"
    )]
    let whole = (v * 10.0).round() as i64;
    whole
}

/// A short stamp of a text block's words (16 lowercase hex digits): FNV-1a over its UTF-16 code units, then its length. The Mac stamps
/// the text it laid out and the phone stamps its own copy of the block's text; the lines apply only where the two are equal.
#[uniffi::export]
pub fn layout_text_stamp(text: String) -> String {
    const PRIME: u64 = 0x0000_0100_0000_01b3;
    let (mut h, mut n) = (0xcbf2_9ce4_8422_2325u64, 0u64);
    for unit in text.encode_utf16() {
        h = (h ^ unit as u64).wrapping_mul(PRIME);
        n += 1;
    }
    format!("{:016x}", (h ^ n).wrapping_mul(PRIME))
}

/// The message as bytes for a stream that does its own framing: the kind byte `0x4A`, then the JSON.
#[uniffi::export]
pub fn encode_link_message(message: LinkMessage) -> CoreResult<Vec<u8>> {
    write_message(&message, false)
}

/// The message with its 4-byte big-endian length in front, ready for the socket (one allocation, no copy after).
#[uniffi::export]
pub fn encode_link_message_framed(message: LinkMessage) -> CoreResult<Vec<u8>> {
    write_message(&message, true)
}

// ---------------------------------------------------------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------------------------------------------------------

/// Reads a control message: `bytes` is the whole message after the length prefix, starting with the kind byte `0x4A`.
#[uniffi::export]
pub fn decode_link_message(bytes: Vec<u8>) -> CoreResult<DecodedMessage> {
    read_message(&bytes).map_err(refuse)
}

fn read_message(bytes: &[u8]) -> R<DecodedMessage> {
    if bytes.first() != Some(&KIND_CONTROL) {
        return bad("not a control message");
    }
    if bytes.len() > MAX_MESSAGE {
        return bad("message too large");
    }
    let root: Value = match serde_json::from_slice(&bytes[1..]) {
        Ok(v) => v,
        Err(_) => return bad("not JSON"),
    };
    let mut nodes = 0usize;
    within_limits(&root, 0, &mut nodes)?;
    let Value::Object(map) = &root else {
        return bad("not an object");
    };
    let Some(Value::String(t)) = map.get("t") else {
        return bad("t is not a string");
    };
    let mut skipped = 0u32;
    let message = read_typed(t, &Obj(map), &mut skipped)?;
    let ignored = if message.is_none() {
        Some(t.clone())
    } else {
        None
    };
    Ok(DecodedMessage {
        message,
        ignored,
        skipped,
    })
}

fn within_limits(v: &Value, depth: usize, nodes: &mut usize) -> R<()> {
    if depth > MAX_DEPTH {
        return bad("nested too deep");
    }
    *nodes += 1;
    if *nodes > MAX_NODES {
        return bad("too many values");
    }
    match v {
        Value::Array(a) => a
            .iter()
            .try_for_each(|e| within_limits(e, depth + 1, nodes)),
        Value::Object(o) => o
            .values()
            .try_for_each(|e| within_limits(e, depth + 1, nodes)),
        _ => Ok(()),
    }
}

/// A JSON object with the typed reads the rules need.
struct Obj<'a>(&'a Map<String, Value>);

fn int_of(v: &Value) -> Option<i64> {
    let Value::Number(n) = v else { return None };
    if let Some(i) = n.as_i64() {
        return Some(i);
    }
    if n.is_u64() {
        return None; // above i64::MAX
    }
    // A whole float such as 1e3 is an integer.
    let f = n.as_f64()?;
    #[expect(
        clippy::cast_possible_truncation,
        reason = "int_of keeps it only when f is finite, whole and under 9.2e18 in size, inside i64"
    )]
    let whole = f as i64;
    (f.is_finite() && f.fract() == 0.0 && f.abs() < 9.2e18).then_some(whole)
}

fn uint_of(v: &Value) -> Option<i64> {
    int_of(v).filter(|i| *i >= 0)
}

fn float_of(v: &Value) -> Option<f64> {
    match v {
        Value::Number(n) => n.as_f64().filter(|f| f.is_finite()),
        _ => None,
    }
}

pub(crate) fn valid_id(s: &str) -> bool {
    (1..=MAX_ID).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

pub(crate) fn valid_hex(s: &str, len: usize) -> bool {
    s.len() == len && s.bytes().all(|b| b.is_ascii_hexdigit())
}

impl Obj<'_> {
    fn get(&self, key: &str) -> Option<&Value> {
        self.0.get(key)
    }

    /// Present and not null.
    fn some(&self, key: &str) -> Option<&Value> {
        self.0.get(key).filter(|v| !v.is_null())
    }

    fn string(&self, key: &str, max: usize) -> R<String> {
        match self.get(key) {
            Some(Value::String(s)) if s.chars().count() <= max => Ok(s.clone()),
            Some(Value::String(_)) => bad("a string is over its limit"),
            _ => bad("a required string is missing"),
        }
    }

    /// A string that may be missing (then empty).
    fn string_or_empty(&self, key: &str, max: usize) -> R<String> {
        match self.get(key) {
            None | Some(Value::Null) => Ok(String::new()),
            _ => self.string(key, max),
        }
    }

    fn opt_string(&self, key: &str, max: usize) -> R<Option<String>> {
        match self.some(key) {
            None => Ok(None),
            Some(_) => self.string(key, max).map(Some),
        }
    }

    fn id(&self, key: &str) -> R<String> {
        match self.get(key) {
            Some(Value::String(s)) if valid_id(s) => Ok(s.clone()),
            _ => bad("an ID is missing or malformed"),
        }
    }

    fn opt_id(&self, key: &str) -> R<Option<String>> {
        match self.some(key) {
            None => Ok(None),
            Some(_) => self.id(key).map(Some),
        }
    }

    fn uint(&self, key: &str) -> R<i64> {
        match self.get(key).and_then(uint_of) {
            Some(v) => Ok(v),
            None => bad("a required integer is missing or out of range"),
        }
    }

    fn u32(&self, key: &str) -> R<i64> {
        let v = self.uint(key)?;
        if v > u32::MAX as i64 {
            bad("an integer is out of range")
        } else {
            Ok(v)
        }
    }

    fn small(&self, key: &str, max: i32) -> R<i32> {
        match i32::try_from(self.uint(key)?) {
            Ok(v) if v <= max => Ok(v),
            _ => bad("an integer is out of range"),
        }
    }

    fn opt_uint(&self, key: &str) -> Option<i64> {
        self.get(key).and_then(uint_of)
    }

    fn opt_u32(&self, key: &str) -> Option<i64> {
        self.opt_uint(key).filter(|v| *v <= u32::MAX as i64)
    }

    fn num(&self, key: &str) -> R<f64> {
        match self.get(key).and_then(float_of) {
            Some(v) => Ok(v),
            None => bad("a required number is missing or not finite"),
        }
    }

    fn boolean(&self, key: &str) -> R<bool> {
        match self.get(key) {
            Some(Value::Bool(b)) => Ok(*b),
            _ => bad("a required boolean is missing"),
        }
    }

    /// A capability: true only when the field is the boolean true.
    fn flag(&self, key: &str) -> bool {
        matches!(self.get(key), Some(Value::Bool(true)))
    }

    /// A hex string of `len` characters in either case, kept lowercase; malformed is absent.
    fn opt_hex(&self, key: &str, len: usize) -> Option<String> {
        match self.get(key) {
            Some(Value::String(s)) if valid_hex(s, len) => Some(s.to_ascii_lowercase()),
            _ => None,
        }
    }

    fn hex(&self, key: &str, len: usize) -> R<String> {
        match self.opt_hex(key, len) {
            Some(h) => Ok(h),
            None => bad("a hex field is missing or malformed"),
        }
    }

    /// A UUID (8-4-4-4-12 hex digits) in either case, kept lowercase.
    fn uuid(&self, key: &str) -> R<String> {
        match self.get(key) {
            Some(Value::String(s))
                if s.len() == 36
                    && s.char_indices().all(|(i, c)| {
                        if [8, 13, 18, 23].contains(&i) {
                            c == '-'
                        } else {
                            c.is_ascii_hexdigit()
                        }
                    }) =>
            {
                Ok(s.to_ascii_lowercase())
            }
            _ => bad("a UUID field is missing or malformed"),
        }
    }

    /// A string field that is one of a closed set's names (`from_name` reads it).
    fn one_of<T>(&self, key: &str, from_name: fn(&str) -> Option<T>) -> R<T> {
        match self.get(key) {
            Some(Value::String(s)) => from_name(s),
            _ => None,
        }
        .map_or_else(|| bad("a field is not one of its allowed values"), Ok)
    }

    fn list(&self, key: &str) -> R<&Vec<Value>> {
        match self.get(key) {
            Some(Value::Array(a)) if a.len() <= MAX_LIST => Ok(a),
            Some(Value::Array(_)) => bad("a list has too many entries"),
            _ => bad("a required list is missing"),
        }
    }

    fn object(&self, key: &str) -> Option<Obj<'_>> {
        match self.get(key) {
            Some(Value::Object(m)) => Some(Obj(m)),
            _ => None,
        }
    }

    /// Four finite numbers (left, top, zoom, unbounded), else absent: a placement is a hint, never a reason to refuse.
    fn placement(&self, key: &str) -> Option<Vec<f64>> {
        let Some(Value::Array(a)) = self.get(key) else {
            return None;
        };
        if a.len() != 4 {
            return None;
        }
        a.iter().map(float_of).collect()
    }

    /// x, y, w, h of this object: a positive size and values a canvas could hold.
    fn rect(&self) -> R<WireRect> {
        let r = WireRect {
            x: self.num("x")?,
            y: self.num("y")?,
            w: self.num("w")?,
            h: self.num("h")?,
        };
        if r.w <= 0.0 || r.h <= 0.0 || [r.x, r.y, r.w, r.h].iter().any(|v| v.abs() > RECT_BOUND) {
            return bad("a rectangle is out of range");
        }
        Ok(r)
    }

    fn opt_rect(&self, key: &str) -> Option<WireRect> {
        self.object(key).and_then(|o| o.rect().ok())
    }
}

/// One author-to-newest-operation map; a malformed one is dropped whole, never fatal.
fn heads_of(v: &Value) -> Option<HashMap<String, String>> {
    let Value::Object(m) = v else { return None };
    if m.len() > MAX_AUTHORS {
        return None;
    }
    let mut out = HashMap::new();
    for (author, newest) in m {
        match newest {
            Value::String(n) if author.chars().count() <= MAX_ID && n.chars().count() <= MAX_ID => {
                out.insert(author.clone(), n.clone())
            }
            _ => return None,
        };
    }
    (!out.is_empty()).then_some(out)
}

fn base_of(v: &Value) -> Option<HashMap<String, HashMap<String, String>>> {
    let Value::Object(m) = v else { return None };
    let mut out = HashMap::new();
    for (note, heads) in m.iter().take(MAX_LIST) {
        if !valid_id(note) {
            continue;
        }
        if let Some(h) = heads_of(heads) {
            out.insert(note.clone(), h);
        }
    }
    (!out.is_empty()).then_some(out)
}

/// A list of IDs where each malformed entry is skipped and counted.
fn id_list(items: &[Value], skipped: &mut u32) -> Vec<String> {
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        match item {
            Value::String(s) if valid_id(s) => out.push(s.clone()),
            _ => *skipped += 1,
        }
    }
    out
}

fn note_entry(item: &Value) -> Option<NoteEntry> {
    let Value::Object(m) = item else { return None };
    let e = Obj(m);
    Some(NoteEntry {
        id: e.id("id").ok()?,
        seq: e.uint("seq").ok()?,
        title: e.string_or_empty("title", MAX_STRING).ok()?,
        digest: e.opt_hex("digest", 64),
        ops: e.opt_uint("ops"),
    })
}

fn read_typed(t: &str, m: &Obj, skipped: &mut u32) -> R<Option<LinkMessage>> {
    use LinkMessage as M;
    Ok(Some(match t {
        "hello" => M::Hello {
            v: m.small("v", i32::MAX)?,
            device: m.string_or_empty("device", MAX_DEVICE)?,
            phone_id: m.hex("phone_id", 32)?,
            token: m.opt_string("token", MAX_TOKEN)?,
            delta: m.flag("delta"),
            push: m.flag("push"),
            keep: m.flag("keep"),
            ptime: m.flag("ptime"),
            tools: m.flag("tools"),
        },
        "welcome" => M::Welcome {
            v: m.opt_uint("v")
                .and_then(|v| i32::try_from(v).ok())
                .unwrap_or(0),
            mac: m.string("mac", MAX_DEVICE)?,
            mac_id: m.id("mac_id")?,
            epoch: m.u32("epoch")?,
            delta: m.flag("delta"),
            push: m.flag("push"),
            keep: m.flag("keep"),
            ptime: m.flag("ptime"),
            tools: m.flag("tools"),
        },
        "pair" => M::PairRequest,
        "code" => M::Code {
            code: m.string("code", MAX_CODE)?,
        },
        "paired" => M::Paired {
            token: m.string("token", MAX_TOKEN)?,
        },
        "denied" => M::Denied {
            left: m.small("left", i32::MAX)?,
        },
        "bye" => M::Bye {
            reason: m.string_or_empty("reason", MAX_STRING)?,
        },
        "ping" => M::Ping {
            id: m.uint("id")?,
            at: m.uint("at")?,
        },
        "pong" => M::Pong {
            id: m.uint("id")?,
            at: m.uint("at")?,
            now: m.uint("now")?,
            got_us: m.opt_uint("got_us"),
            now_us: m.opt_uint("now_us"),
        },
        "notes" => {
            let list = m.list("notes")?;
            let mut notes = Vec::with_capacity(list.len());
            for item in list {
                match note_entry(item) {
                    Some(n) => notes.push(n),
                    None => *skipped += 1,
                }
            }
            let trash = match m.get("trash") {
                Some(Value::Array(a)) if a.len() <= MAX_LIST => Some(id_list(a, skipped)),
                _ => None,
            };
            M::Notes { notes, trash }
        }
        "want" => M::Want {
            ids: id_list(m.list("ids")?, skipped),
            base: m.get("base").and_then(base_of),
        },
        "file" => M::File {
            offer: FileOffer {
                xfer: m.u32("xfer")?,
                id: m.id("id")?,
                seq: m.uint("seq")?,
                size: m.uint("size")?,
                sha256: m.hex("sha256", 64)?,
                chunks: m.u32("chunks")?,
                delta: m.flag("delta"),
                heads: m.get("heads").and_then(heads_of),
            },
        },
        "file_end" => M::FileEnd {
            xfer: m.u32("xfer")?,
        },
        "have" => M::Have {
            id: m.id("id")?,
            seq: m.uint("seq")?,
            digest: m.opt_hex("digest", 64),
            ops: m.opt_uint("ops"),
        },
        "file_error" => M::FileError {
            xfer: m.u32("xfer")?,
            id: m.id("id")?,
            reason: m.string("reason", MAX_STRING)?,
        },
        "viewing" => M::Viewing {
            id: m.opt_id("id")?,
        },
        "pad" => M::Pad {
            on: m.boolean("on")?,
        },
        "target" => match m.opt_id("note")? {
            None => M::Target { info: None },
            Some(note) => M::Target {
                info: Some(TargetInfo {
                    note,
                    sheet: m.id("sheet")?,
                    writable: m.boolean("writable")?,
                    rev: m.u32("rev")?,
                    frame: m.opt_rect("frame"),
                    view: m.opt_rect("view"),
                    page_height: m.object("page").and_then(|p| p.get("h").and_then(float_of)),
                    vp: m.placement("vp"),
                    paper: m.opt_rect("paper"),
                }),
            },
        },
        "padmode" => {
            let aspect = m.num("aspect")?;
            if aspect <= 0.0 {
                return bad("aspect is not positive");
            }
            M::PadMode {
                local: m.boolean("local")?,
                aspect,
                read: matches!(m.get("mode"), Some(Value::String(s)) if s == "read"),
            }
        }
        "scroll" => {
            let (dx, dy) = (m.num("dx")?, m.num("dy")?);
            if dx.abs() > 1e6 || dy.abs() > 1e6 {
                return bad("scroll is out of range");
            }
            let zoom = if m.some("zoom").is_none() {
                1.0
            } else {
                m.num("zoom")?
            };
            if !(0.1..=10.0).contains(&zoom) {
                return bad("zoom is out of range");
            }
            M::Scroll { dx, dy, zoom }
        }
        "frame" => M::Frame { rect: m.rect()? },
        "udp" => {
            let port = match i32::try_from(m.uint("port")?) {
                Ok(port) if (1..=65_535).contains(&port) => port,
                _ => return bad("udp port is out of range"),
            };
            M::Udp {
                port,
                key: m.hex("key", 16)?,
            }
        }
        "bluetooth" => M::Bluetooth {
            service: m.uuid("service")?,
            key: m.hex("key", 16)?,
        },
        "pointermode" => M::PointerMode {
            v: m.small("v", 100)?,
            on: m.boolean("on")?,
        },
        "pointerstate" => M::PointerState {
            v: m.small("v", 100)?,
            ready: m.boolean("ready")?,
            message: m.string("message", MAX_STRING)?,
        },
        "pointer" => {
            if int_of(m.get("v").unwrap_or(&Value::Null)) != Some(1) {
                return bad("pointer version");
            }
            let seq = m.uint("seq")?;
            let (dx, dy, sx, sy) = (m.num("dx")?, m.num("dy")?, m.num("sx")?, m.num("sy")?);
            let buttons = m.uint("buttons")?;
            let click = m.uint("click")?;
            if seq < 1
                || ![dx, dy, sx, sy].iter().all(|v| v.abs() <= POINTER_BOUND)
                || buttons > 1
                || click > 3
            {
                return bad("pointer values are out of range");
            }
            let (Ok(buttons), Ok(click)) = (i32::try_from(buttons), i32::try_from(click)) else {
                return bad("pointer values are out of range");
            };
            M::Pointer {
                seq,
                dx,
                dy,
                sx,
                sy,
                buttons,
                click,
                scroll_end: m.flag("se"),
                ts: m.opt_uint("ts"),
            }
        }
        "stroke_ack" => M::StrokeAck {
            id: m.id("id")?,
            ok: m.boolean("ok")?,
            why: match m.get("why") {
                Some(Value::String(s)) if s.chars().count() <= 16 => Some(s.clone()),
                _ => None,
            },
        },
        "stroke_rev" => M::StrokeRev {
            id: m.id("id")?,
            rev: m.u32("rev")?,
            vp: m.placement("vp"),
        },
        // An addition is never worth closing the link for: one of these that does not read is ignored.
        "layout" => return Ok(read_layout(m)),
        "tool" => return Ok(read_tool(m).map(|tool| M::Tool { tool })),
        "path" => return Ok(read_path(m).map(|path| M::Path { path })),
        "history" => return Ok(m.boolean("redo").ok().map(|redo| M::History { redo })),
        _ => return Ok(None),
    }))
}

/// A `layout` that reads whole, else none: it is an addition, so one that does not read is ignored and the phone keeps its own layout.
fn read_layout(m: &Obj) -> Option<LinkMessage> {
    let note = m.id("note").ok()?;
    let sheet = m.id("sheet").ok()?;
    let scale = match m.some("scale") {
        None => 1.0,
        Some(v) => float_of(v).filter(|s| (0.25..=4.0).contains(s))?,
    };
    let Value::Array(raw) = m.get("blocks")? else {
        return None;
    };
    if raw.len() > MAX_LAYOUT_BLOCKS {
        return None;
    }
    let mut lines = 0usize;
    let mut blocks = Vec::with_capacity(raw.len());
    for item in raw {
        let Value::Object(o) = item else { return None };
        let b = Obj(o);
        let Value::Array(l) = b.get("l")? else {
            return None;
        };
        lines += l.len() / 2;
        if l.len() % 2 != 0 || lines > MAX_LAYOUT_LINES {
            return None;
        }
        let (mut start, mut top) = (0i64, 0i64);
        let (mut starts, mut tops) = (
            Vec::with_capacity(l.len() / 2),
            Vec::with_capacity(l.len() / 2),
        );
        for (i, pair) in l.chunks(2).enumerate() {
            let (ds, dt) = (int_of(&pair[0])?, int_of(&pair[1])?);
            // Lines rise: each start is past the one before, each top at or below it; the first may sit anywhere in the block.
            if ds < 0
                || (i > 0 && (ds == 0 || dt < 0))
                || ds > MAX_LAYOUT_UNITS
                // A range, not `abs()`: the first line's step may be any `i64`, and `i64::MIN` has no absolute value.
                || !(-MAX_LAYOUT_TOP_STEP..=MAX_LAYOUT_TOP_STEP).contains(&dt)
            {
                return None;
            }
            start += ds;
            top += dt;
            if start > MAX_LAYOUT_UNITS || (top as f64 / 10.0).abs() > RECT_BOUND {
                return None;
            }
            starts.push(u32::try_from(start).ok()?);
            tops.push(top as f64 / 10.0);
        }
        let (x, w) = (b.num("x").ok()?, b.num("w").ok()?);
        if w <= 0.0 || x.abs() > RECT_BOUND || w > RECT_BOUND {
            return None;
        }
        blocks.push(LayoutBlock {
            id: b.id("id").ok()?,
            stamp: b.hex("stamp", 16).ok()?,
            x,
            w,
            starts,
            tops,
        });
    }
    let mut cards = Vec::new();
    match m.get("cards") {
        None | Some(Value::Null) => {}
        Some(Value::Array(a)) if a.len() <= MAX_LAYOUT_CARDS => {
            for item in a {
                let Value::Array(c) = item else { return None };
                let [Value::String(id), x, y, w, h] = c.as_slice() else {
                    return None;
                };
                let n = [float_of(x)?, float_of(y)?, float_of(w)?, float_of(h)?];
                if !valid_id(id)
                    || n[2] <= 0.0
                    || n[3] <= 0.0
                    || n.iter().any(|v| v.abs() > RECT_BOUND)
                {
                    return None;
                }
                cards.push(LayoutCard {
                    id: id.clone(),
                    x: n[0],
                    y: n[1],
                    w: n[2],
                    h: n[3],
                });
            }
        }
        _ => return None,
    }
    Some(LinkMessage::Layout {
        note,
        sheet,
        scale,
        blocks,
        cards,
    })
}

/// Names per drawing tool; a key this build does not know, or a value that is not allowed, is dropped.
fn tool_map<V>(
    m: &Obj,
    key: &str,
    value: impl Fn(&str) -> Option<V>,
) -> Option<HashMap<InkTool, V>> {
    let raw = m.object(key)?;
    let mut out = HashMap::new();
    for (k, v) in raw.0 {
        if let Value::String(s) = v
            && let Some(tool) = InkTool::from_name(k)
            && s.chars().count() <= 80
            && let Some(v) = value(s)
        {
            out.insert(tool, v);
        }
    }
    Some(out)
}

fn read_tool(m: &Obj) -> Option<PadToolMessage> {
    Some(PadToolMessage {
        tool: m.one_of("tool", PadTool::from_name).ok()?,
        pen: m.one_of("pen", PenLook::from_name).ok()?,
        sizes: tool_map(m, "sizes", BrushSize::from_name)?,
        inks: tool_map(m, "inks", |s| {
            (s.starts_with("named:") || s.starts_with("oklch:")).then(|| s.to_string())
        })?,
        lasso_box: matches!(m.get("lassoBox"), Some(Value::Bool(true))),
        n: m.u32("n").ok()?,
        ack: m.opt_u32("ack"),
    })
}

fn read_path(m: &Obj) -> Option<PadPath> {
    let Value::Array(raw) = m.get("pts")? else {
        return None;
    };
    if raw.len() > MAX_PATH_NUMBERS || raw.len() % 2 != 0 {
        return None;
    }
    let pts: Vec<f64> = raw.iter().map(float_of).collect::<Option<_>>()?;
    Some(PadPath {
        kind: m.one_of("kind", PadPathKind::from_name).ok()?,
        id: m.id("id").ok()?,
        note: m.id("note").ok()?,
        sheet: m.id("sheet").ok()?,
        space: m.one_of("space", PadPathSpace::from_name).ok()?,
        rev: m.opt_u32("rev"),
        pts,
        phase: m.one_of("phase", PadPathPhase::from_name).ok()?,
    })
}
