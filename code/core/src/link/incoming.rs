//! What an incoming note file must add up to: its chunks in order and in size, and its end (improve-v1 A3). Pure: the
//! platform writes and hashes the bytes; [`crate::SyncPlan`] holds one of these while chunks arrive.
use crate::link::wire::{FileOffer, MAX_FILE_CHUNK_DATA};

/// The file being received, and how much of it has been taken. Its offer was checked when it was accepted.
#[derive(Debug)]
pub(crate) struct IncomingFile {
    pub(crate) offer: FileOffer,
    next: i64,
    received: i64,
}

impl IncomingFile {
    pub(crate) fn new(offer: FileOffer) -> Self {
        Self {
            offer,
            next: 0,
            received: 0,
        }
    }

    /// Takes chunk `index` of `len` bytes: the next one, within the offered count and size, and not empty. False when
    /// it is not, and the file is then refused whole.
    pub(crate) fn chunk(&mut self, index: u32, len: u32) -> bool {
        let fits = i64::from(index) == self.next
            && i64::from(index) < self.offer.chunks
            && (1..=MAX_FILE_CHUNK_DATA).contains(&len)
            && self
                .received
                .checked_add(i64::from(len))
                .is_some_and(|total| total <= self.offer.size);
        if fits {
            self.next += 1;
            self.received += i64::from(len);
        }
        fits
    }

    /// Whether every chunk and every byte the offer named has been taken.
    pub(crate) fn complete(&self) -> bool {
        self.next == self.offer.chunks && self.received == self.offer.size
    }
}
