//! Test-only fault injection. The hook compiles to a no-op outside `cfg(test)`, so no
//! production build has an environment-controlled failure switch.

/// Crash point: a test child process started with `SYNCR_CRASH_STAGE=<stage>` exits with
/// code 91 here, which models the process dying at exactly this step.
#[cfg(test)]
pub(crate) fn crash_point(stage: &str) {
    if std::env::var("SYNCR_CRASH_STAGE").ok().as_deref() == Some(stage) {
        std::process::exit(91);
    }
}
#[cfg(not(test))]
pub(crate) fn crash_point(_: &str) {}
