//! One type per kind of ID, so that passing one kind where another belongs does not compile.
//!
//! Each is a transparent wrapper of the text: the same canonical bytes, JSON (as a value and as a map key), SQLite TEXT
//! and wire. UniFFI sees a custom type over `String`, so Kotlin and Swift get a type alias of their own `String`; the
//! guarantee is the core's only. Nothing here validates: `validation::id` checks where a command is admitted.
//!
//! What holds: no kind turns into another by itself. There is no `Deref`, `AsRef` or `Borrow` (any of them would let an
//! ID pass as plain text), no comparison across kinds, and no default. Text becomes an ID only where `From` is written
//! out: bytes decoded, a row or a file name read, text another device sent, a new ID.
//!
//! ```compile_fail
//! fn read(note: &syncr_core::Note, id: syncr_core::SheetId) {
//!     let _ = note.get_samples(id); // a sheet is not a mark
//! }
//! ```
//!
//! With the right kind the same lines compile, so the example above fails for its type and nothing else:
//!
//! ```no_run
//! fn read(note: &syncr_core::Note, id: syncr_core::MarkId) {
//!     let _ = note.get_samples(id);
//! }
//! ```
use rusqlite::types::{FromSql, FromSqlResult, ToSql, ToSqlOutput, ValueRef};
use serde::{Deserialize, Serialize};
use std::fmt;

macro_rules! id_types {
    ($($(#[$doc:meta])* $name:ident),+ $(,)?) => {$(
        $(#[$doc])*
        #[derive(Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
        #[serde(transparent)]
        pub struct $name(String);

        impl $name {
            /// The text, for what is not typed: canonical bytes, binary codecs, file names.
            pub fn as_str(&self) -> &str {
                &self.0
            }
        }
        impl From<String> for $name {
            fn from(text: String) -> Self {
                Self(text)
            }
        }
        impl From<&str> for $name {
            fn from(text: &str) -> Self {
                Self(text.into())
            }
        }
        /// As the text alone.
        impl fmt::Debug for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                fmt::Debug::fmt(&self.0, f)
            }
        }
        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                fmt::Display::fmt(&self.0, f)
            }
        }
        impl ToSql for $name {
            fn to_sql(&self) -> rusqlite::Result<ToSqlOutput<'_>> {
                self.0.to_sql()
            }
        }
        impl FromSql for $name {
            fn column_result(value: ValueRef<'_>) -> FromSqlResult<Self> {
                String::column_result(value).map(Self)
            }
        }
        uniffi::custom_newtype!($name, String);
    )+};
}

id_types!(
    /// A Note or a Canvas.
    NoteId,
    /// A sheet of a document; a page is a sheet.
    SheetId,
    /// One committed operation: also every entity's head, and every dependency.
    OperationId,
    /// Who made an operation: an installation, or its companion.
    AuthorId,
    /// A stroke, text block, companion item or picture. One kind, because the four share a namespace.
    MarkId,
    /// The change event stream of one open handle.
    StreamId,
);

/// A key of `History::expected`, which holds marks and page sheets in one map: the text of either, so that a mark and a
/// sheet spelled alike share a key, as they always have.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub(crate) struct TargetKey(String);

impl From<&str> for TargetKey {
    fn from(id: &str) -> Self {
        Self(id.into())
    }
}
impl std::borrow::Borrow<str> for TargetKey {
    fn borrow(&self) -> &str {
        &self.0
    }
}
impl From<&MarkId> for TargetKey {
    fn from(mark: &MarkId) -> Self {
        Self(mark.0.clone())
    }
}
impl From<&SheetId> for TargetKey {
    fn from(sheet: &SheetId) -> Self {
        Self(sheet.0.clone())
    }
}
