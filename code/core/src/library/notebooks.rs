//! Flat notebooks. Membership is each note's own metadata (`SetNotebook`) and travels with
//! the file. The `notebooks` table only registers names, so empty notebooks can exist. A notebook's glyph is kept on this
//! device only, in `notebook_glyphs`; none stored means the folder.
use super::{Note, SyncrLibrary, lock, note};
use crate::{error::invalid, error::storage, model::validation, *};
use std::{collections::BTreeMap, sync::Arc};

pub(super) fn list_notebooks(library: &SyncrLibrary) -> CoreResult<Vec<NotebookSummary>> {
    let mut catalog = lock(&library.catalog)?;
    let mut counts = BTreeMap::<String, u64>::new();
    for p in library.scan(&mut catalog)? {
        if let Some(name) = p.note.notebook {
            *counts.entry(name).or_default() += 1;
        }
    }
    let mut statement = catalog
        .db
        .prepare("SELECT name FROM notebooks")
        .map_err(storage)?;
    let names = statement
        .query_map([], |r| r.get::<_, String>(0))
        .map_err(storage)?;
    for name in names {
        counts.entry(name.map_err(storage)?).or_default();
    }
    let mut glyphs = BTreeMap::<String, String>::new();
    let mut statement = catalog
        .db
        .prepare("SELECT name, glyph FROM notebook_glyphs")
        .map_err(storage)?;
    let rows = statement
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
        .map_err(storage)?;
    for row in rows {
        let (name, glyph) = row.map_err(storage)?;
        glyphs.insert(name, glyph);
    }
    let mut result: Vec<_> = counts
        .into_iter()
        .map(|(name, note_count)| NotebookSummary {
            glyph: glyphs
                .remove(&name)
                .unwrap_or_else(|| validation::DEFAULT_NOTEBOOK_GLYPH.into()),
            name,
            note_count,
        })
        .collect();
    // Exact name breaks ties between names differing only in case.
    result.sort_by(|a, b| (a.name.to_lowercase(), &a.name).cmp(&(b.name.to_lowercase(), &b.name)));
    Ok(result)
}

pub(super) fn create_notebook(library: &SyncrLibrary, name: String) -> CoreResult<()> {
    validation::notebook_name(&name)?;
    lock(&library.catalog)?
        .db
        .execute("INSERT OR IGNORE INTO notebooks VALUES (?1)", [&name])
        .map_err(storage)?;
    Ok(())
}

/// Remembers which glyph a notebook wears. The name needs no registry entry: a notebook that only exists through its notes can
/// wear one too.
pub(super) fn set_notebook_glyph(
    library: &SyncrLibrary,
    name: String,
    glyph: String,
) -> CoreResult<()> {
    validation::notebook_name(&name)?;
    validation::notebook_glyph(&glyph)?;
    lock(&library.catalog)?
        .db
        .execute(
            "INSERT OR REPLACE INTO notebook_glyphs VALUES (?1, ?2)",
            [&name, &glyph],
        )
        .map_err(storage)?;
    Ok(())
}

pub(super) fn delete_notebook(library: &SyncrLibrary, name: String) -> CoreResult<()> {
    validation::notebook_name(&name)?;
    let mut catalog = lock(&library.catalog)?;
    if library
        .scan(&mut catalog)?
        .iter()
        .any(|p| p.note.notebook.as_deref() == Some(name.as_str()))
    {
        return Err(invalid("Notebook still contains notes"));
    }
    catalog
        .db
        .execute("DELETE FROM notebooks WHERE name=?1", [&name])
        .map_err(storage)?;
    catalog
        .db
        .execute("DELETE FROM notebook_glyphs WHERE name=?1", [&name])
        .map_err(storage)?;
    Ok(())
}

pub(super) fn rename_notebook(
    library: &Arc<SyncrLibrary>,
    old_name: String,
    new_name: String,
) -> CoreResult<()> {
    validation::notebook_name(&old_name)?;
    validation::notebook_name(&new_name)?;
    if old_name == new_name {
        return Ok(());
    }
    let members: Vec<NoteId> = {
        let mut catalog = lock(&library.catalog)?;
        let tx = catalog.db.transaction().map_err(storage)?;
        let registered = tx
            .execute("DELETE FROM notebooks WHERE name=?1", [&old_name])
            .map_err(storage)?;
        if registered > 0 {
            tx.execute("INSERT OR IGNORE INTO notebooks VALUES (?1)", [&new_name])
                .map_err(storage)?;
        }
        // The glyph moves with the name; onto an existing name, the glyph that name already wears stays.
        tx.execute(
            "INSERT OR IGNORE INTO notebook_glyphs SELECT ?1, glyph FROM notebook_glyphs WHERE name=?2",
            [&new_name, &old_name],
        )
        .map_err(storage)?;
        tx.execute("DELETE FROM notebook_glyphs WHERE name=?1", [&old_name])
            .map_err(storage)?;
        tx.commit().map_err(storage)?;
        library
            .scan(&mut catalog)?
            .into_iter()
            .filter(|p| p.note.notebook.as_deref() == Some(old_name.as_str()))
            .map(|p| p.note.id)
            .collect()
    };
    // The catalog lock is released: open_note and submit take their own locks.
    for note_id in members {
        // open_note shares an already-open live writer, so this serializes with
        // the app's own submissions to the same note.
        let opened = library.open_note(note_id)?;
        let moved = move_note(&opened, &old_name, &new_name);
        let released = release(library, opened);
        moved.and(released)?;
    }
    Ok(())
}

/// Moves `member` to `new_name` if it is still in `old_name`.
fn move_note(member: &Note, old_name: &str, new_name: &str) -> CoreResult<()> {
    let (notebook, head) = note::metadata(member)?;
    if notebook.as_deref() != Some(old_name) {
        return Ok(());
    }
    member.submit(Command {
        operation_id: new_id().into(),
        dependencies: vec![head.clone()],
        body: CommandBody::SetNotebook {
            notebook: Some(new_name.into()),
            base: Base::Operation { operation_id: head },
        },
    })?;
    Ok(())
}

/// Closes a handle `open_note` gave, unless someone else holds it too. Under the catalog lock, so that nobody can
/// take the handle while it is judged and closed.
fn release(library: &SyncrLibrary, handle: Arc<Note>) -> CoreResult<()> {
    let _catalog = lock(&library.catalog)?;
    if Arc::strong_count(&handle) == 1 {
        note::close_note(&handle)?;
    }
    Ok(())
}
