package dev.syncr.prototype.companion

import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.*
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

internal class SubscriptionTransport {
    private val http = OkHttpClient.Builder().retryOnConnectionFailure(false).followRedirects(false)
        .connectTimeout(20, TimeUnit.SECONDS).readTimeout(90, TimeUnit.SECONDS).callTimeout(180, TimeUnit.SECONDS).build()

    suspend fun <T> exchange(request: Request, read: (Response) -> T): T = suspendCancellableCoroutine { continuation ->
        val call = http.newCall(request)
        continuation.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: java.io.IOException) {
                if (continuation.isActive) continuation.resumeWithException(IllegalStateException("Couldn't reach ChatGPT. Check your connection and try again."))
            }
            override fun onResponse(call: Call, response: Response) {
                try {
                    val value = response.use {
                        check(it.isSuccessful) { "ChatGPT turned the request down (error ${it.code}). Check your sign-in, the model and your plan's limits." }
                        read(it)
                    }
                    if (continuation.isActive) continuation.resume(value)
                } catch (e: Exception) { if (continuation.isActive) continuation.resumeWithException(e) }
            }
        })
    }
    companion object {
        fun bounded(response: Response): String {
            val source = requireNotNull(response.body).source()
            require(!source.request(2_000_001L)) { "The answer was too long. Ask for something shorter." }
            return source.readUtf8()
        }
        fun stream(response: Response, onText: ((String) -> Unit)?, onCost: (Int) -> Unit = {}, onDelta: ((String) -> Unit)? = null): String {
            val parser = ResponseStream(onText, onDelta = onDelta, onCost = onCost); val input = requireNotNull(response.body).source()
            var bytes = 0L; val data = StringBuilder()
            while (!input.exhausted()) {
                val line = input.readUtf8LineStrict(256_000)
                bytes += line.length
                require(bytes <= 2_000_000) { "The answer was too long. Ask for something shorter." }
                if (line.isEmpty()) {
                    if (data.isNotEmpty() && data.toString() != "[DONE]") parser.event(data.toString())
                    data.setLength(0)
                } else if (line.startsWith("data:")) {
                    if (data.isNotEmpty()) data.append('\n')
                    data.append(line.removePrefix("data:").trimStart())
                }
            }
            if (data.isNotEmpty() && data.toString() != "[DONE]") parser.event(data.toString())
            return parser.result()
        }
    }
}
