//! Deleted is gone (answers-v1). A delete moves the closed note to `<root>/.deleting/<NOTE_ID>.<ms>.<ext>`, records it in
//! `purged` with what that copy held (its heads), and removes the file; a file found there at a start is a delete to finish.
//! It is not `.trash`: a file left in the old bin must never turn into a delete that travels.
//!
//! Only a record with heads is told to the other device, and only such a record can be taken back when that device kept the
//! note. Records made before (the emptied bin included) keep their note from coming back here, and nothing else.
use super::{SyncrLibrary, catalog::Catalog, delta, lock, trash::Trashed};
use crate::{
    error::{internal, io, locked, missing, storage},
    fault::crash_point,
    files,
    model::validation,
    store, *,
};
use rusqlite::{OptionalExtension, params};

const DELETING_DIR: &str = ".deleting";

/// Whether heads are whole enough to judge a copy by. If not, the copy is kept.
fn readable(heads: &[GoneHead]) -> bool {
    let mut authors = std::collections::HashSet::new();
    !heads.is_empty()
        && heads.iter().all(|h| {
            h.count > 0
                && validation::id(h.author_id.as_str()).is_ok()
                && validation::id(h.newest_id.as_str()).is_ok()
                && authors.insert(&h.author_id)
        })
}

/// Whether a copy holding `mine` has writing a delete of `theirs` does not cover: an author it never had, a newer operation,
/// or more operations. Never a digest: a copy that is only behind has nothing more. Newest and count are enough because an
/// author writes on one device only: a new operation gets the author of the installation that makes it, and a merge only
/// replays operations already made.
fn holds_more(mine: &[GoneHead], theirs: &[GoneHead]) -> bool {
    mine.iter().any(|m| {
        theirs
            .iter()
            .find(|t| t.author_id == m.author_id)
            .is_none_or(|t| m.newest_id > t.newest_id || m.count > t.count)
    })
}

impl SyncrLibrary {
    /// Files of deletes not yet finished.
    pub(super) fn deleting(&self) -> CoreResult<Vec<Trashed>> {
        Self::scan_dir(&self.root.join(DELETING_DIR))
    }

    /// Finishes the deletes a crash or a failure left, but for a note that is in the library again.
    fn finish(&self, catalog: &mut Catalog, only: Option<&NoteId>) -> CoreResult<()> {
        let mut result = Ok(());
        for entry in self.deleting()? {
            if only.is_some_and(|id| *id != entry.note_id)
                || self.find_published(catalog, &entry.note_id)?.is_some()
            {
                continue;
            }
            // One that cannot be finished does not hold up the rest.
            result = result.and(self.remove_deleted(catalog, &entry, true));
        }
        result
    }

    /// Removes a closed note of the library for good.
    fn remove_published(&self, catalog: &mut Catalog, note_id: &NoteId) -> CoreResult<()> {
        let published = self.find_published(catalog, note_id)?.ok_or_else(missing)?;
        store::fold_journal(&published.path)?;
        // Read before it is moved: a note that cannot be read stays where it is, and the error says why.
        let db = store::open(&published.path, false)?;
        let read = store::load(&db).and_then(|_| delta::gone_heads(&db));
        drop(db);
        files::remove_idle_sidecars(&published.path);
        read?;
        let dir = self.root.join(DELETING_DIR);
        if !dir.is_dir() {
            std::fs::create_dir_all(&dir).map_err(io)?;
            files::sync(&self.root)?;
        }
        let going = dir.join(format!(
            "{note_id}.{}.{}",
            store::now_ms(),
            files::extension_of(&published.path)
        ));
        crash_point("gone_before_rename");
        files::move_noreplace(&published.path, &going)?;
        crash_point("gone_after_rename");
        let entry = Trashed::from_path(going).ok_or_else(internal)?;
        catalog
            .db
            .execute("DELETE FROM kept WHERE note_id=?1", [note_id])
            .map_err(storage)?;
        self.remove_deleted(catalog, &entry, true)?;
        // Refresh the cache only; the delete itself already succeeded.
        let _ = self.scan(catalog);
        Ok(())
    }
}

/// The record of a delete that travels, if `note_id` has one.
fn recorded(catalog: &Catalog, note_id: &NoteId) -> CoreResult<Option<GoneNote>> {
    let heads: Option<String> = catalog
        .db
        .query_row(
            "SELECT heads FROM purged WHERE note_id=?1 AND heads IS NOT NULL",
            [note_id],
            |r| r.get(0),
        )
        .optional()
        .map_err(storage)?;
    heads
        .map(|h| {
            Ok(GoneNote {
                id: note_id.clone(),
                heads: store::parse(&h)?,
            })
        })
        .transpose()
}

/// Empties the old bin, once. True when every file has been dealt with: one that cannot be removed stays, and nothing
/// stops because of it. An ID that is also in the library is left alone, so its note is never written down as gone.
pub(super) fn empty_bin(library: &SyncrLibrary) -> CoreResult<bool> {
    let mut catalog = lock(&library.catalog)?;
    let Ok(entries) = library.scan_trash() else {
        return Ok(false);
    };
    let published: std::collections::HashSet<NoteId> = library
        .scan(&mut catalog)?
        .into_iter()
        .map(|p| p.note.id)
        .collect();
    for entry in entries.iter().filter(|e| !published.contains(&e.note_id)) {
        let _ = library.remove_deleted(&catalog, entry, false);
    }
    Ok(true)
}

/// At a start. What cannot be finished now stays for the next one; it is still counted as deleted.
pub(super) fn finish_deletes(library: &SyncrLibrary) -> CoreResult<()> {
    let _ = library.finish(&mut *lock(&library.catalog)?, None);
    Ok(())
}

pub(super) fn delete_note_forever(library: &SyncrLibrary, note_id: NoteId) -> CoreResult<GoneNote> {
    validation::id(note_id.as_str())?;
    let mut catalog = lock(&library.catalog)?;
    if catalog.open_handle(&note_id)?.is_some() {
        return Err(locked("Close the note before deleting it"));
    }
    if library.find_published(&mut catalog, &note_id)?.is_some() {
        library.remove_published(&mut catalog, &note_id)?;
    } else {
        library.finish(&mut catalog, Some(&note_id))?;
    }
    recorded(&catalog, &note_id)?.ok_or_else(missing)
}

pub(super) fn deletes_to_send(library: &SyncrLibrary) -> CoreResult<Vec<GoneNote>> {
    let catalog = lock(&library.catalog)?;
    let mut statement = catalog
        .db
        .prepare("SELECT note_id, heads FROM purged WHERE heads IS NOT NULL ORDER BY note_id")
        .map_err(storage)?;
    let rows = statement
        .query_map([], |r| Ok((r.get(0)?, r.get::<_, String>(1)?)))
        .map_err(storage)?
        .collect::<Result<Vec<(NoteId, String)>, _>>()
        .map_err(storage)?;
    // A damaged record says nothing, rather than something wrong.
    Ok(rows
        .into_iter()
        .filter_map(|(id, heads)| {
            let heads: Vec<GoneHead> = store::parse(&heads).ok()?;
            readable(&heads).then_some(GoneNote { id, heads })
        })
        .collect())
}

pub(super) fn apply_peer_delete(
    library: &SyncrLibrary,
    delete: GoneNote,
) -> CoreResult<PeerDelete> {
    let GoneNote { id, heads } = delete;
    validation::id(id.as_str())?;
    if !readable(&heads) {
        return Ok(PeerDelete::Nothing);
    }
    let mut catalog = lock(&library.catalog)?;
    if let Some(note) = catalog.open_handle(&id)? {
        let mine = delta::gone_heads(lock(&note.runtime)?.db()?)?;
        return Ok(if holds_more(&mine, &heads) {
            PeerDelete::Kept
        } else {
            PeerDelete::Open
        });
    }
    // The catalog stays locked from here to the removal, so no writer can open the note in between.
    let Some(published) = library.find_published(&mut catalog, &id)? else {
        // Never here, or already gone. Written down, so that no copy still on its way brings it.
        if !library.is_deleted_or_purged(&catalog, &id)? {
            catalog.record_purge(&id, None, None)?;
        }
        return Ok(PeerDelete::Nothing);
    };
    let db = store::open(&published.path, false)?;
    let mine = delta::gone_heads(&db);
    drop(db);
    files::remove_idle_sidecars(&published.path);
    if holds_more(&mine?, &heads) {
        return Ok(PeerDelete::Kept);
    }
    library.remove_published(&mut catalog, &id)?;
    Ok(PeerDelete::Removed)
}

pub(super) fn take_back_note(library: &SyncrLibrary, note_id: NoteId) -> CoreResult<bool> {
    validation::id(note_id.as_str())?;
    let mut catalog = lock(&library.catalog)?;
    // A file a failed delete left would refuse the copy, and be recorded again at the next start.
    library.finish(&mut catalog, Some(&note_id))?;
    let tx = catalog.db.unchecked_transaction().map_err(storage)?;
    let taken = tx
        .execute(
            "DELETE FROM purged WHERE note_id=?1 AND heads IS NOT NULL",
            [&note_id],
        )
        .map_err(storage)?
        > 0;
    if taken {
        tx.execute("INSERT OR IGNORE INTO kept VALUES (?1)", params![note_id])
            .map_err(storage)?;
    }
    tx.commit().map_err(storage)?;
    Ok(taken)
}

pub(super) fn kept_notes(library: &SyncrLibrary) -> CoreResult<Vec<NoteId>> {
    let mut catalog = lock(&library.catalog)?;
    let present: std::collections::HashSet<NoteId> = library
        .scan(&mut catalog)?
        .into_iter()
        .map(|p| p.note.id)
        .collect();
    let mut statement = catalog
        .db
        .prepare("SELECT note_id FROM kept ORDER BY note_id")
        .map_err(storage)?;
    let kept = statement
        .query_map([], |r| r.get(0))
        .map_err(storage)?
        .collect::<Result<Vec<NoteId>, _>>()
        .map_err(storage)?;
    Ok(kept.into_iter().filter(|id| present.contains(id)).collect())
}

pub(super) fn dismiss_kept(library: &SyncrLibrary, note_id: NoteId) -> CoreResult<()> {
    validation::id(note_id.as_str())?;
    lock(&library.catalog)?
        .db
        .execute("DELETE FROM kept WHERE note_id=?1", [&note_id])
        .map_err(storage)?;
    Ok(())
}
