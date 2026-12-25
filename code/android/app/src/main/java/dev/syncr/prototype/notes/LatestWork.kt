package dev.syncr.prototype.notes

import java.util.concurrent.Executor

/**
 * At most one [work] call runs and one request waits, replaced by each [submit]. Running work checks [newerWaiting] before
 * expensive stages and gives up. No Android types.
 */
internal class LatestWork<T : Any>(private val executor: Executor, private val work: (T) -> Unit) {
    private val lock = Any()
    private var newest: T? = null
    private var running = false

    /** True while a request is waiting behind the one running. */
    val newerWaiting: Boolean get() = synchronized(lock) { newest != null }

    fun submit(item: T) {
        synchronized(lock) {
            newest = item
            if (running) return
            running = true
        }
        executor.execute(::drain)
    }

    private fun drain() {
        while (true) {
            val item = synchronized(lock) { newest.also { newest = null; if (it == null) running = false } } ?: return
            work(item)
        }
    }
}
