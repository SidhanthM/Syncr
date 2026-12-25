//! Shared in-crate fixtures: [`ids`], [`notes`], [`ink`], [`sync`]. File-specific shapes stay beside their tests;
//! `tests/common` serves the exported surface.
//!
//! `ink` and `sync` are imported by name: theirs are too short to mix.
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

/// Panics on another thread holding `mutex`, after `damage` leaves its data half-updated.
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
