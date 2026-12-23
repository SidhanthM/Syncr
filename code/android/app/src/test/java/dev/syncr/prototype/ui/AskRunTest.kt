package dev.syncr.prototype.ui

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.launch
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AskRunTest {
    @Test fun anAskGoesOnAndIsStoredWhoeverIsLookingAndStopStoresNothing() = runBlocking {
        val run = AskRun()
        val gate = CompletableDeferred<Unit>()
        val stored = mutableListOf<String>()
        // The sheet is gone (turned away) while the request runs; a new sheet reads the same run.
        run.start({ block -> launch { block() } }, request = { stream -> stream("Use a"); gate.await(); " Use a map. " }, save = { stored += it })
        while (run.streamed.isEmpty()) kotlinx.coroutines.yield()
        assertTrue(run.busy); assertEquals("Use a", run.streamed)
        gate.complete(Unit); run.job!!.join()
        assertEquals(listOf("Use a map."), stored); assertTrue(run.saved); assertFalse(run.busy)

        run.start({ block -> launch { block() } }, request = { CompletableDeferred<String>().await() }, save = { stored += it })
        kotlinx.coroutines.yield(); run.job!!.cancel(); run.job!!.join()
        assertEquals(1, stored.size); assertEquals("Stopped. Nothing was saved.", run.status); assertFalse(run.saved)
    }
}
