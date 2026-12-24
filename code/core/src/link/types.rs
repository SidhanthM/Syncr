//! Two-way sync records: operation digests and heads, merge reports and delta receipts.
#![deny(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    clippy::cast_possible_wrap
)]
use crate::{Affine, AuthorId, MarkId, NoteId, OperationId};

/// Identity of a note's operation set: equal sets give equal digests whatever the log order.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct SyncDigest {
    pub operation_count: u64,
    /// SHA-256 (lowercase hex) over the sorted operation IDs, each followed by `\n`.
    pub digest: String,
}

/// An operation of a copy that was not applied, kept whole so nothing is lost.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct RejectedOperation {
    pub operation_id: OperationId,
    pub author_id: AuthorId,
    pub payload_json: String,
    pub canonical_hex: String,
    pub reason: String,
}

#[derive(
    Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Record,
)]
pub struct MergeReport {
    pub applied: u32,
    pub duplicates: u32,
    pub rejected: Vec<RejectedOperation>,
}

/// What `export_delta` wrote. Without `anchored` nothing was written.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct DeltaReceipt {
    pub anchored: bool,
    pub operations: u32,
    pub bytes: u64,
    pub exported_local_sequence: u64,
}

impl DeltaReceipt {
    pub(crate) fn unanchored(exported_local_sequence: u64) -> Self {
        Self {
            anchored: false,
            operations: 0,
            bytes: 0,
            exported_local_sequence,
        }
    }
}

/// The newest operation a log holds from one author.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct AuthorHead {
    pub author_id: AuthorId,
    pub newest_id: OperationId,
}

/// Where a stroke is on another device.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct StrokePlace {
    pub mark_id: MarkId,
    pub transform: Affine,
}

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct DeltaMerge {
    pub report: MergeReport,
    pub complete: bool,
}

/// How far a deleted note's copy had come with one author's operations: the newest one, and how many there were.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct GoneHead {
    pub author_id: AuthorId,
    pub newest_id: OperationId,
    pub count: u32,
}

/// A note deleted for good, as the other device is told. A copy holding anything `heads` does not cover is kept there.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct GoneNote {
    pub id: NoteId,
    pub heads: Vec<GoneHead>,
}

/// What another device's delete did here.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PeerDelete {
    /// The note was removed, and cannot come back.
    Removed,
    /// This copy has newer writing and stays: tell the other device (`LinkMessage::Kept`).
    Kept,
    /// The note is open: close it, then apply the delete again.
    Open,
    /// Nothing to do: the note is not here, or the delete says nothing to judge it by.
    Nothing,
}
