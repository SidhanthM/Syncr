import Foundation

/// A burst of requests becomes one main-queue run, which reads current state. The caller decides how long to wait.
@MainActor package final class Coalescer {
    /// Runs the block on the main queue after the milliseconds, never within the current turn. Replaceable (strict timer,
    /// checks).
    package var schedule: (Double, @escaping @MainActor () -> Void) -> Void = { ms, block in
        DispatchQueue.main.asyncAfter(deadline: .now() + ms / 1000) { MainActor.assumeIsolated(block) }
    }
    private var waiting = false
    /// A run scheduled before the last `cancel` finds a newer number and does nothing.
    private var generation = 0

    package init() {}

    /// Runs `run` after `ms`, unless a run already waits: the wait is never pushed back, so a steady stream of requests still runs.
    package func request(afterMs ms: Double, _ run: @escaping @MainActor () -> Void) {
        guard !waiting else { return }
        waiting = true
        let mine = generation
        schedule(ms) { [weak self] in
            guard let self, self.generation == mine else { return }
            self.waiting = false
            run()
        }
    }

    /// Starts the wait again: `run` happens once the requests have stopped for `ms`.
    package func restart(afterMs ms: Double, _ run: @escaping @MainActor () -> Void) {
        cancel()
        request(afterMs: ms, run)
    }

    /// Drops the waiting run, if any.
    package func cancel() { generation += 1; waiting = false }
}
