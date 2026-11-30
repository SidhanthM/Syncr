//! Fixtures the in-crate tests share: [`ids`], [`notes`], [`ink`] and the [`sync`] dialogue. What tells one file's tests from another's (the
//! geometry of its strokes, its command shapes) stays beside them. `tests/common` is the same for tests of the exported
//! surface.
//!
//! `ids` and `notes` are re-exported here. `ink` and `sync` are imported by name: their names (`frame`, `end`, `note`)
//! are too short to mix with the rest.
mod ids;
pub(crate) mod ink;
mod notes;
pub(crate) mod sync;

pub(crate) use ids::*;
pub(crate) use notes::*;

/// The error kind the codec tests ask for.
pub(crate) fn is_invalid(e: &crate::CoreError) -> bool {
    matches!(e, crate::CoreError::InvalidInput { .. })
}

/// Panics on another thread while it holds `mutex`, the way a bug inside a core call would, after `damage` has left what
/// it guards half-updated.
pub(crate) fn poison<T: Send>(mutex: &std::sync::Mutex<T>, damage: impl FnOnce(&mut T) + Send) {
    std::thread::scope(|s| {
        let joined = s
            .spawn(|| {
                let mut guard = mutex.lock().unwrap();
                damage(&mut guard);
                panic!("deliberate panic while holding a core lock");
            })
            .join();
        assert!(joined.is_err());
    });
    assert!(mutex.is_poisoned());
}
