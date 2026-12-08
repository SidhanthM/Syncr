package dev.syncr.prototype.companion

import org.junit.Assert.*
import org.junit.Test

/** The sketch request against the real core's frozen bytes (opt-in -PsyncrNativeHost=true). */
class SketchRequestHostTest {
    @Test fun theFrozenSchemaGoesIntoTheRequestByteForByte() {
        val schema = dev.syncr.core.inkSchema().bytes.decodeToString()
        val body = SubscriptionProtocol.sketchBody("m", dev.syncr.core.inkPrompt().bytes.decodeToString(), schema, "x")
        assertTrue(body.contains(schema))
        org.json.JSONObject(body)
    }
}
