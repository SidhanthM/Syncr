//! The link's control messages (`0x4A` + JSON) in one place: the message type, the writer, the reader and the limits both
//! sides use (deepen-link C). Before this each side defined, wrote and parsed every message itself.
//!
//! Writing: key order as the phone always wrote it, so a vector's `framed_hex` is reproduced byte for byte; flags only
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
use crate::{BrushSize, CoreError, CoreResult, GoneHead, GoneNote, PenLook, error::invalid};
use serde::{
    Serialize, Serializer,
    ser::{Error as _, SerializeMap},
};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, HashMap};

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
/// Runs of shifted strokes: at most about 30 KB, so a whole `layout` still fits a message.
pub(crate) const MAX_LAYOUT_SHIFTS: usize = 400;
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
/// The link version both sides speak; each refuses any but its own. 2 (2026-12-22): ink and paths are in canvas units only.
/// 3 (2026-12-24): deletes travel (`gone`, `kept`).
const LINK_VERSION: i32 = 3;
const REFERENCE_WIDTH: f64 = 4800.0;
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
    /// The link version in `hello` and `welcome`.
    pub version: i32,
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
    pub max_layout_shifts: u32,
    /// Pointer dx, dy, sx, sy stay within plus or minus this.
    pub pointer_bound: f64,
    /// The canvas width of a page.
    pub reference_width: f64,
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
        version: LINK_VERSION,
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
        max_layout_shifts: const { published(MAX_LAYOUT_SHIFTS) },
        pointer_bound: POINTER_BOUND,
        reference_width: REFERENCE_WIDTH,
    }
}

/// A rectangle in canvas units.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record, Serialize)]
pub struct WireRect {
    #[serde(serialize_with = "to_tenth")]
    pub x: f64,
    #[serde(serialize_with = "to_tenth")]
    pub y: f64,
    #[serde(serialize_with = "to_tenth")]
    pub w: f64,
    #[serde(serialize_with = "to_tenth")]
    pub h: f64,
}

/// One note in a manifest. `digest` (SHA-256 hex over the note's sorted operation IDs) and `ops` are absent only when the
/// sender could not read them.
#[derive(Clone, Debug, PartialEq, uniffi::Record, Serialize)]
pub struct NoteEntry {
    pub id: String,
    pub seq: i64,
    pub title: String,
    #[uniffi(default = None)]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub digest: Option<String>,
    #[uniffi(default = None)]
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ops: Option<i64>,
}

/// A file transfer's offer. `delta`: the file holds only operations, not a whole note. `heads`: the newest operation per author
/// the sender held when it made the file, absent when it could not read them.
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

/// The Mac's active note. The rest are the pad additions, in canvas units: `view` is what the Mac's window shows, `frame` the pen
/// frame in Local mode, and `paper` the note's pages' bounds, which the pen frame stays inside (none for a canvas).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct TargetInfo {
    pub note: String,
    pub sheet: String,
    pub writable: bool,
    #[uniffi(default = None)]
    pub frame: Option<WireRect>,
    #[uniffi(default = None)]
    pub view: Option<WireRect>,
    #[uniffi(default = None)]
    pub page_height: Option<f64>,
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
    /// The block's words, and whether it is a free text box and not the page's own text: in a message with a `title` only.
    #[uniffi(default = None)]
    pub text: Option<String>,
    #[uniffi(default = false)]
    pub free: bool,
}

/// A card (margin note, answer card) as the Mac placed it, in canvas units.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct LayoutCard {
    pub id: String,
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

/// Ink shown away from where it is stored, because the words it belongs to have moved: every stroke of the layout's sheet whose
/// id is from `first` to `last`, by (`dx`, `dy`) canvas units. A stroke in no run is shown where it is stored.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct LayoutShift {
    pub first: String,
    pub last: String,
    pub dx: f64,
    pub dy: f64,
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

/// Phone to Mac: what the pen does on the pad under Eraser, Lasso or Typing. `pts` is x0, y0, x1, y1, ... in canvas units.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PadPath {
    pub kind: PadPathKind,
    pub id: String,
    pub note: String,
    pub sheet: String,
    pub pts: Vec<f64>,
    pub phase: PadPathPhase,
}

/// A control message either side sends. Absent optional fields and false flags are written as nothing.
#[derive(Clone, Debug, PartialEq, uniffi::Enum)]
pub enum LinkMessage {
    /// `v`: the link version the sender speaks. Each side refuses any but its own.
    Hello {
        device: String,
        phone_id: String,
        token: Option<String>,
        v: i32,
    },
    Welcome {
        v: i32,
        mac: String,
        mac_id: String,
        epoch: i64,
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
    /// `got_us`/`now_us` (optional): the answerer's clock in microseconds when the ping was read and when this pong was
    /// written. With both, the asker takes out the time the answer was held and the whole-ms rounding of `now`.
    Pong {
        id: i64,
        at: i64,
        now: i64,
        #[uniffi(default = None)]
        got_us: Option<i64>,
        #[uniffi(default = None)]
        now_us: Option<i64>,
    },
    /// `trash` (phone to Mac): IDs the phone has deleted.
    Notes {
        notes: Vec<NoteEntry>,
        #[uniffi(default = None)]
        trash: Option<Vec<String>>,
    },
    /// `base`: per wanted note, the newest operation ID the asker holds from each author.
    Want {
        ids: Vec<String>,
        #[uniffi(default = None)]
        base: Option<HashMap<String, HashMap<String, String>>>,
    },
    File {
        offer: FileOffer,
    },
    /// Either way, on every connection and right after a delete: notes deleted for good.
    Gone {
        notes: Vec<GoneNote>,
    },
    /// The answer to `gone`: these have newer writing here and stay, so the other side takes them back whole.
    Kept {
        ids: Vec<String>,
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
    /// `title` is there by Bluetooth only, where the phone takes no copy of the note: then `blocks` are all the typed text the sheet has, each
    /// with its words, for the pad to show in place of its own copy's.
    Layout {
        note: String,
        sheet: String,
        scale: f64,
        blocks: Vec<LayoutBlock>,
        cards: Vec<LayoutCard>,
        title: Option<String>,
        #[uniffi(default = [])]
        shifts: Vec<LayoutShift>,
    },
    /// Phone: how the pad maps (`local`: onto the pen frame, else the Mac's whole view) and its width over height.
    PadMode {
        local: bool,
        aspect: f64,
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
    /// Mac (themes-v1): whether its page is dark, after welcome and when it changes. The phone's page follows unless its owner
    /// chose otherwise.
    Paper {
        dark: bool,
    },
    PointerMode {
        v: i32,
        on: bool,
    },
    /// `aspect`: the shape (width over height) of the Mac's screen the pen acts on, once the phone may control it.
    PointerState {
        v: i32,
        ready: bool,
        message: String,
        #[uniffi(default = None)]
        aspect: Option<f64>,
    },
    /// `scroll_end` closes a two-finger scroll; `ts` is the phone's clock when the packet was made. `ax`, `ay` (both or neither): the
    /// pen, at that part of the Mac's screen across and down (0 to 1); `dx` and `dy` are then 0.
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
        #[uniffi(default = None)]
        ax: Option<f64>,
        #[uniffi(default = None)]
        ay: Option<f64>,
    },
    /// Mac: the stroke `id` is in the note (`ok`), or it is not and `why` says what the phone should do.
    StrokeAck {
        id: String,
        ok: bool,
        #[uniffi(default = None)]
        why: Option<String>,
    },
    /// Mac, Bluetooth only (no note sync there): the strokes of the shown note that are not where this phone last saw them (undone, erased or
    /// moved), all of them each time, so the pad can leave them out.
    StrokesGone {
        ids: Vec<String>,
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
    /// Mac: the strokes and text blocks selected on note `note`, all of them each time; empty: nothing is. The pad draws
    /// the box round them from the phone's own copy. A message that does not read is ignored.
    Selection {
        note: String,
        ids: Vec<String>,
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

fn refuse(why: Bad) -> CoreError {
    invalid(why.0)
}

// ---------------------------------------------------------------------------------------------------------------------------
// Writing
// ---------------------------------------------------------------------------------------------------------------------------

/// A finite number. serde_json writes one that is not finite as `null`; the message is refused instead.
struct Num(f64);

impl Serialize for Num {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        if self.0.is_finite() {
            s.serialize_f64(self.0)
        } else {
            Err(S::Error::custom("a number is not finite"))
        }
    }
}

/// A list of finite numbers.
struct Nums<'a>(&'a [f64]);

impl Serialize for Nums<'_> {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.collect_seq(self.0.iter().map(|v| Num(*v)))
    }
}

fn tenth(v: f64) -> f64 {
    (v * 10.0).round() / 10.0
}

/// `serialize_with` for a number written to 0.1.
fn to_tenth<S: Serializer>(v: &f64, s: S) -> Result<S::Ok, S::Error> {
    Num(tenth(*v)).serialize(s)
}

/// A target's `page`: the reference width and the pages' height.
#[derive(Serialize)]
struct Page {
    w: u32,
    #[serde(serialize_with = "to_tenth")]
    h: f64,
}

/// A string-to-value map, keys sorted: the order of a hash map is not stable.
fn sorted<V>(map: &HashMap<String, V>) -> BTreeMap<&String, &V> {
    map.iter().collect()
}

/// An object whose keys are written in the order given.
struct Ordered<'a>(Vec<(&'static str, &'a str)>);

impl Serialize for Ordered<'_> {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.collect_map(self.0.iter().copied())
    }
}

/// A map keyed by drawing tool, in the order of `InkTool::ORDER`.
fn by_tool<'a, V>(map: &'a HashMap<InkTool, V>, value: impl Fn(&'a V) -> &'a str) -> Ordered<'a> {
    Ordered(
        InkTool::ORDER
            .into_iter()
            .filter_map(|tool| map.get(&tool).map(|v| (tool.name(), value(v))))
            .collect(),
    )
}

/// A block's lines go as pairs (start, top) of whole numbers, each a difference from the line before (the first from zero), the
/// top in tenths of a unit: a typical line is about seven bytes. [`check_layout`] has passed the block before it is written.
impl Serialize for LayoutBlock {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut lines = Vec::with_capacity(self.starts.len() * 2);
        let (mut start, mut top) = (0i64, 0i64);
        for (s, t) in self.starts.iter().zip(&self.tops) {
            let (s, t) = (i64::from(*s), tenths(*t));
            lines.extend([s - start, t - top]);
            (start, top) = (s, t);
        }
        let mut m = serializer.serialize_map(None)?;
        m.serialize_entry("id", &self.id)?;
        m.serialize_entry("stamp", &self.stamp.to_ascii_lowercase())?;
        m.serialize_entry("x", &Num(tenth(self.x)))?;
        m.serialize_entry("w", &Num(tenth(self.w)))?;
        m.serialize_entry("l", &lines)?;
        if let Some(text) = &self.text {
            m.serialize_entry("text", text)?;
        }
        if self.free {
            m.serialize_entry("free", &true)?;
        }
        m.end()
    }
}

/// `{"id": .., "heads": {author: [newest, count]}}`, authors sorted.
impl Serialize for GoneNote {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let heads: BTreeMap<&str, (&str, u32)> = self
            .heads
            .iter()
            .map(|h| (h.author_id.as_str(), (h.newest_id.as_str(), h.count)))
            .collect();
        let mut m = serializer.serialize_map(None)?;
        m.serialize_entry("id", self.id.as_str())?;
        m.serialize_entry("heads", &heads)?;
        m.end()
    }
}

/// A card goes as `[id, x, y, w, h]`.
impl Serialize for LayoutCard {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        let n = |v: f64| Num(tenth(v));
        (&self.id, n(self.x), n(self.y), n(self.w), n(self.h)).serialize(s)
    }
}

/// A run goes as `[dx, dy, first, last]`.
impl Serialize for LayoutShift {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        let n = |v: f64| Num(tenth(v));
        (n(self.dx), n(self.dy), &self.first, &self.last).serialize(s)
    }
}

/// The message's JSON: `t` first, then the keys in the order the phone has always written them. Absent optional fields and false
/// flags are left out.
impl Serialize for LinkMessage {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use LinkMessage as M;
        let mut m = serializer.serialize_map(None)?;
        // Entries that are always written.
        macro_rules! put {
            ($($key:literal: $value:expr),+) => {{ $(m.serialize_entry($key, &$value)?;)+ }};
        }
        // Entries written only when there is a value.
        macro_rules! some {
            ($($key:literal: $value:expr),+) => {{ $(if let Some(v) = $value { m.serialize_entry($key, &v)?; })+ }};
        }
        // Flags, written only when true.
        macro_rules! flags {
            ($($key:literal: $on:expr),+) => {{ $(if *$on { m.serialize_entry($key, &true)?; })+ }};
        }
        match self {
            M::Hello {
                device,
                phone_id,
                token,
                v,
            } => {
                put!("t": "hello", "v": v, "device": device, "phone_id": phone_id, "token": token)
            }
            M::Welcome {
                v,
                mac,
                mac_id,
                epoch,
            } => put!("t": "welcome", "v": v, "mac": mac, "mac_id": mac_id, "epoch": epoch),
            M::PairRequest => put!("t": "pair"),
            M::Code { code } => put!("t": "code", "code": code),
            M::Paired { token } => put!("t": "paired", "token": token),
            M::Denied { left } => put!("t": "denied", "left": left),
            M::Bye { reason } => put!("t": "bye", "reason": reason),
            M::Ping { id, at } => put!("t": "ping", "id": id, "at": at),
            M::Pong {
                id,
                at,
                now,
                got_us,
                now_us,
            } => {
                put!("t": "pong", "id": id, "at": at, "now": now);
                some!("got_us": got_us, "now_us": now_us);
            }
            M::Notes { notes, trash } => {
                put!("t": "notes", "notes": notes);
                some!("trash": trash);
            }
            M::Want { ids, base } => {
                put!("t": "want", "ids": ids);
                let base = base.as_ref().filter(|b| !b.is_empty()).map(|b| {
                    b.iter()
                        .map(|(note, heads)| (note, sorted(heads)))
                        .collect::<BTreeMap<_, _>>()
                });
                some!("base": base);
            }
            M::Gone { notes } => put!("t": "gone", "notes": notes),
            M::Kept { ids } => put!("t": "kept", "ids": ids),
            M::File { offer } => {
                put!("t": "file", "xfer": offer.xfer, "id": offer.id, "seq": offer.seq);
                put!("size": offer.size, "sha256": offer.sha256, "chunks": offer.chunks);
                flags!("delta": &offer.delta);
                some!("heads": offer.heads.as_ref().filter(|h| !h.is_empty()).map(sorted));
            }
            M::FileEnd { xfer } => put!("t": "file_end", "xfer": xfer),
            M::Have {
                id,
                seq,
                digest,
                ops,
            } => {
                put!("t": "have", "id": id, "seq": seq);
                some!("digest": digest, "ops": ops);
            }
            M::FileError { xfer, id, reason } => {
                put!("t": "file_error", "xfer": xfer, "id": id, "reason": reason)
            }
            M::Viewing { id } => put!("t": "viewing", "id": id),
            M::Pad { on } => put!("t": "pad", "on": on),
            M::Target { info: None } => put!("t": "target", "note": None::<&str>),
            M::Target { info: Some(i) } => {
                put!("t": "target", "note": i.note, "sheet": i.sheet);
                put!("writable": i.writable);
                some!("frame": i.frame, "view": i.view);
                some!("page": i.page_height.map(|h| Page { w: 4800, h }));
                some!("paper": i.paper);
            }
            M::Layout {
                note,
                sheet,
                scale,
                blocks,
                cards,
                title,
                shifts,
            } => {
                let scale = Num((scale * 1000.0).round() / 1000.0);
                put!("t": "layout", "note": note, "sheet": sheet, "scale": scale, "blocks": blocks);
                if !cards.is_empty() {
                    put!("cards": cards);
                }
                some!("title": title);
                if !shifts.is_empty() {
                    put!("shifts": shifts);
                }
            }
            M::PadMode { local, aspect } => {
                put!("t": "padmode", "local": local, "aspect": Num(*aspect))
            }
            M::Frame { rect: r } => {
                put!("t": "frame", "x": Num(tenth(r.x)), "y": Num(tenth(r.y)));
                put!("w": Num(tenth(r.w)), "h": Num(tenth(r.h)));
            }
            M::Udp { port, key } => put!("t": "udp", "port": port, "key": key),
            M::Bluetooth { service, key } => {
                put!("t": "bluetooth", "service": service, "key": key)
            }
            M::Paper { dark } => put!("t": "paper", "dark": dark),
            M::PointerMode { v, on } => put!("t": "pointermode", "v": v, "on": on),
            M::PointerState {
                v,
                ready,
                message,
                aspect,
            } => {
                put!("t": "pointerstate", "v": v, "ready": ready, "message": message);
                some!("aspect": aspect.map(Num));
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
                ax,
                ay,
            } => {
                put!("t": "pointer", "v": 1, "seq": seq);
                put!("dx": Num(*dx), "dy": Num(*dy), "sx": Num(*sx), "sy": Num(*sy));
                put!("buttons": buttons, "click": click);
                flags!("se": scroll_end);
                some!("ts": ts, "ax": ax.map(Num), "ay": ay.map(Num));
            }
            M::StrokeAck { id, ok, why } => {
                put!("t": "stroke_ack", "id": id, "ok": ok);
                some!("why": why);
            }
            M::StrokesGone { ids } => put!("t": "strokes_gone", "ids": ids),
            M::Tool { tool: t } => {
                put!("t": "tool", "tool": t.tool.name(), "pen": t.pen.name());
                put!("sizes": by_tool(&t.sizes, |size| size.name()));
                put!("inks": by_tool(&t.inks, |ink| ink.as_str()));
                put!("lassoBox": t.lasso_box, "n": t.n);
                some!("ack": t.ack);
            }
            M::Path { path: p } => {
                put!("t": "path", "kind": p.kind.name(), "id": p.id);
                put!("note": p.note, "sheet": p.sheet);
                put!("pts": Nums(&p.pts), "phase": p.phase.name());
            }
            M::History { redo } => put!("t": "history", "redo": redo),
            M::Selection { note, ids } => put!("t": "selection", "note": note, "ids": ids),
        }
        m.end()
    }
}

/// Why a `layout` cannot be written, if it cannot: a block or card that would be wrong (starts that do not rise, tops that
/// fall, a count over its limit) makes the whole message an error rather than a wrong one.
fn check_layout(
    shifts: &[LayoutShift],
    blocks: &[LayoutBlock],
    cards: &[LayoutCard],
    title: Option<&String>,
) -> Result<(), &'static str> {
    if title.is_some() && blocks.iter().any(|b| b.text.is_none()) {
        return Err("a layout with a title brings every block's words");
    }
    let lines: usize = blocks.iter().map(|b| b.starts.len()).sum();
    if blocks.len() > MAX_LAYOUT_BLOCKS
        || lines > MAX_LAYOUT_LINES
        || cards.len() > MAX_LAYOUT_CARDS
        || shifts.len() > MAX_LAYOUT_SHIFTS
    {
        return Err("a layout is over its limits");
    }
    for b in blocks {
        let rising = b.starts.windows(2).all(|p| p[0] < p[1]);
        let level = b.tops.windows(2).all(|p| tenths(p[0]) <= tenths(p[1]));
        if !valid_id(&b.id)
            || !valid_hex(&b.stamp, 16)
            || b.starts.len() != b.tops.len()
            || !rising
            || !level
            || b.starts.iter().any(|s| i64::from(*s) > MAX_LAYOUT_UNITS)
            || b.tops
                .iter()
                .any(|t| !t.is_finite() || t.abs() > RECT_BOUND)
        {
            return Err("a layout block is not valid");
        }
    }
    for c in cards {
        if !valid_id(&c.id)
            || c.w <= 0.0
            || c.h <= 0.0
            || [c.x, c.y, c.w, c.h]
                .iter()
                .any(|v| !v.is_finite() || v.abs() > RECT_BOUND)
        {
            return Err("a layout card is not valid");
        }
    }
    if !shifts.iter().all(valid_shift) {
        return Err("a layout shift is not valid");
    }
    Ok(())
}

fn valid_shift(s: &LayoutShift) -> bool {
    valid_id(&s.first)
        && valid_id(&s.last)
        && s.first <= s.last
        && [s.dx, s.dy]
            .iter()
            .all(|v| v.is_finite() && v.abs() <= RECT_BOUND)
}

/// In whole tenths of a unit. A float cast saturates at the ends of `i64` and gives 0 for NaN: [`check_layout`] compares
/// tops through this before it has checked them, then refuses the block unless each is finite and within `RECT_BOUND`.
fn tenths(v: f64) -> i64 {
    #[expect(
        clippy::cast_possible_truncation,
        reason = "a tenth is written only of a top check_layout found finite and within RECT_BOUND, at most 1e8"
    )]
    let whole = (v * 10.0).round() as i64;
    whole
}

fn unwritable(why: &str) -> CoreError {
    invalid(&format!("link message: {why}"))
}

fn write_message(message: &LinkMessage, prefix: bool) -> CoreResult<Vec<u8>> {
    if let LinkMessage::Layout {
        blocks,
        cards,
        title,
        shifts,
        ..
    } = message
    {
        check_layout(shifts, blocks, cards, title.as_ref()).map_err(unwritable)?;
    }
    let mut out = Vec::with_capacity(256);
    if prefix {
        out.extend_from_slice(&[0, 0, 0, 0]);
    }
    out.push(KIND_CONTROL);
    // Writing to memory cannot fail and every key is a string: the one error is `Num`'s.
    serde_json::to_writer(&mut out, message).map_err(|_| unwritable("a number is not finite"))?;
    let body = out.len() - if prefix { 4 } else { 0 };
    let length = u32::try_from(body)
        .ok()
        .filter(|_| body <= MAX_MESSAGE)
        .ok_or_else(|| unwritable("larger than the 64 KiB message limit"))?;
    if prefix {
        out[..4].copy_from_slice(&length.to_be_bytes());
    }
    Ok(out)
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

    /// A flag: true only when the field is the boolean true.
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

    /// A part of a whole, 0 to 1; anything else is absent.
    fn opt_part(&self, key: &str) -> Option<f64> {
        self.get(key)
            .and_then(float_of)
            .filter(|v| (0.0..=1.0).contains(v))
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

fn gone_note(item: &Value) -> Option<GoneNote> {
    let Value::Object(m) = item else { return None };
    let e = Obj(m);
    let Value::Object(raw) = e.get("heads")? else {
        return None;
    };
    if raw.is_empty() || raw.len() > MAX_AUTHORS {
        return None;
    }
    let heads = raw
        .iter()
        .map(|(author, head)| {
            let Value::Array(pair) = head else {
                return None;
            };
            let [Value::String(newest), count] = pair.as_slice() else {
                return None;
            };
            let count = u32::try_from(uint_of(count)?).ok()?;
            (valid_id(author) && valid_id(newest) && count > 0).then(|| GoneHead {
                author_id: author.as_str().into(),
                newest_id: newest.as_str().into(),
                count,
            })
        })
        .collect::<Option<_>>()?;
    Some(GoneNote {
        id: e.id("id").ok()?.into(),
        heads,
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
        },
        "welcome" => M::Welcome {
            v: m.small("v", i32::MAX)?,
            mac: m.string("mac", MAX_DEVICE)?,
            mac_id: m.id("mac_id")?,
            epoch: m.u32("epoch")?,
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
        "gone" => {
            let list = m.list("notes")?;
            let mut notes = Vec::with_capacity(list.len());
            for item in list {
                // An entry that does not read is left out: that note is kept.
                match gone_note(item) {
                    Some(n) => notes.push(n),
                    None => *skipped += 1,
                }
            }
            M::Gone { notes }
        }
        "kept" => M::Kept {
            ids: id_list(m.list("ids")?, skipped),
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
                    frame: m.opt_rect("frame"),
                    view: m.opt_rect("view"),
                    page_height: m.object("page").and_then(|p| p.get("h").and_then(float_of)),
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
            }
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
        "paper" => M::Paper {
            dark: m.boolean("dark")?,
        },
        "pointermode" => M::PointerMode {
            v: m.small("v", 100)?,
            on: m.boolean("on")?,
        },
        "pointerstate" => M::PointerState {
            v: m.small("v", 100)?,
            ready: m.boolean("ready")?,
            message: m.string("message", MAX_STRING)?,
            aspect: m.get("aspect").and_then(float_of).filter(|a| *a > 0.0),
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
                ax: m.opt_part("ax").filter(|_| m.opt_part("ay").is_some()),
                ay: m.opt_part("ay").filter(|_| m.opt_part("ax").is_some()),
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
        "strokes_gone" => M::StrokesGone {
            ids: id_list(m.list("ids")?, skipped),
        },
        // An addition is never worth closing the link for: one of these that does not read is ignored.
        "layout" => return Ok(read_layout(m)),
        "tool" => return Ok(read_tool(m).map(|tool| M::Tool { tool })),
        "path" => return Ok(read_path(m).map(|path| M::Path { path })),
        "history" => return Ok(m.boolean("redo").ok().map(|redo| M::History { redo })),
        "selection" => return Ok(read_selection(m, skipped)),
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
    let title = m.opt_string("title", MAX_STRING).ok()?;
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
        let text = b.opt_string("text", MAX_MESSAGE).ok()?;
        if title.is_some() && text.is_none() {
            return None;
        }
        blocks.push(LayoutBlock {
            id: b.id("id").ok()?,
            stamp: b.hex("stamp", 16).ok()?,
            x,
            w,
            starts,
            tops,
            text,
            free: b.flag("free"),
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
    let mut shifts = Vec::new();
    match m.get("shifts") {
        None | Some(Value::Null) => {}
        Some(Value::Array(a)) if a.len() <= MAX_LAYOUT_SHIFTS => {
            for item in a {
                let Value::Array(c) = item else { return None };
                let [dx, dy, Value::String(first), Value::String(last)] = c.as_slice() else {
                    return None;
                };
                let shift = LayoutShift {
                    first: first.clone(),
                    last: last.clone(),
                    dx: float_of(dx)?,
                    dy: float_of(dy)?,
                };
                if !valid_shift(&shift) {
                    return None;
                }
                shifts.push(shift);
            }
        }
        _ => return None,
    }
    Some(LinkMessage::Layout {
        shifts,
        note,
        sheet,
        scale,
        blocks,
        cards,
        title,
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

fn read_selection(m: &Obj, skipped: &mut u32) -> Option<LinkMessage> {
    Some(LinkMessage::Selection {
        note: m.id("note").ok()?,
        ids: id_list(m.list("ids").ok()?, skipped),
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
        pts,
        phase: m.one_of("phase", PadPathPhase::from_name).ok()?,
    })
}
