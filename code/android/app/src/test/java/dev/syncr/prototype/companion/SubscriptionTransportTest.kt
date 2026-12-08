package dev.syncr.prototype.companion

import kotlinx.coroutines.*
import okhttp3.Request
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.SocketPolicy
import org.junit.Assert.*
import org.junit.Test

class SubscriptionTransportTest {
    @Test fun handlesChunkedJsonAndOnlyCompleteSse() = runBlocking {
        MockWebServer().use { server ->
            server.start(); val transport = SubscriptionTransport()
            server.enqueue(MockResponse().setChunkedBody("{\"models\":[]}", 3))
            assertEquals("{\"models\":[]}", transport.exchange(Request.Builder().url(server.url("/models")).build(), SubscriptionTransport::bounded))
            val delta = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"An explanation\"}\n\n"
            val completed = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n"
            server.enqueue(MockResponse().setChunkedBody(delta + completed, 9))
            assertEquals("An explanation", transport.exchange(Request.Builder().url(server.url("/responses")).build(), { SubscriptionTransport.stream(it, null) }))
            server.enqueue(MockResponse().setBody(delta))
            try { transport.exchange(Request.Builder().url(server.url("/responses")).build(), { SubscriptionTransport.stream(it, null) }); fail("Partial stream accepted") }
            catch (_: IllegalStateException) { }
        }
    }
    @Test fun aSketchStreamHandsOverEachPieceAndWhatItThrowsEndsIt() = runBlocking {
        MockWebServer().use { server ->
            server.start(); val transport = SubscriptionTransport()
            fun delta(s: String) = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"$s\"}\n\n"
            val completed = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n"
            val request = { Request.Builder().url(server.url("/responses")).build() }
            server.enqueue(MockResponse().setChunkedBody(delta("{\\\"fra") + delta("me\\\"") + completed, 5))
            val pieces = ArrayList<String>()
            transport.exchange(request()) { SubscriptionTransport.stream(it, null) { piece -> pieces += piece } }
            assertEquals(listOf("{\"fra", "me\""), pieces)
            server.enqueue(MockResponse().setBody(delta("x") + delta("y") + completed))
            val seen = ArrayList<String>()
            try { transport.exchange(request()) { SubscriptionTransport.stream(it, null) { piece -> seen += piece; throw UnsupportedOperationException("refused") } }; fail() }
            catch (e: UnsupportedOperationException) { assertEquals("refused", e.message) }
            assertEquals(listOf("x"), seen)
        }
    }
    @Test fun errorsAndRedirectsAreNotRetriedAndCancellationStopsRequest() = runBlocking {
        MockWebServer().use { server ->
            server.start(); val transport = SubscriptionTransport()
            for (code in listOf(401, 429, 500, 302)) {
                server.enqueue(MockResponse().setResponseCode(code).setHeader("Location", server.url("/wrong")))
                try { transport.exchange(Request.Builder().url(server.url("/responses")).build(), SubscriptionTransport::bounded); fail("HTTP $code accepted") }
                catch (_: IllegalStateException) { }
            }
            assertEquals(4, server.requestCount)
            server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE))
            val pending = launch { transport.exchange(Request.Builder().url(server.url("/waiting")).build(), SubscriptionTransport::bounded) }
            delay(200); pending.cancelAndJoin()
            assertTrue(pending.isCancelled)
            assertEquals(5, server.requestCount)
        }
    }
}
