package dev.syncr.prototype.companion

import com.nimbusds.jose.JWSAlgorithm
import com.nimbusds.jose.crypto.RSASSAVerifier
import com.nimbusds.jose.jwk.JWKSet
import com.nimbusds.jose.jwk.RSAKey
import com.nimbusds.jwt.SignedJWT
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import org.json.JSONArray
import org.json.JSONObject

internal const val SIGN_IN_FAILED = "Sign-in didn't work. Try signing in again."

internal object SubscriptionProtocol {
    const val ISSUER = "https://auth.openai.com"
    const val RESOURCE = "https://api.openai.com/v1"
    const val PERMISSION = "chatgpt.tokens.use.direct"
    fun random(): String = Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32).also { SecureRandom().nextBytes(it) })
    fun challenge(verifier: String): String = Base64.getUrlEncoder().withoutPadding().encodeToString(MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray(Charsets.US_ASCII)))

    /**
     * The body of a sketch request. The one prompt leads as a `developer` message (so it can be cached); a drawing may
     * think briefly. [png] is the tagged crop of a sketch over handwriting.
     */
    fun sketchBody(model: String, prompt: String, input: String, png: ByteArray? = null): String {
        val content = content(input, png)
        return JSONObject().put("model", model).put("store", false).put("stream", true)
            .put("reasoning", JSONObject().put("effort", "low"))
            .put("input", JSONArray().put(JSONObject().put("role", "developer").put("content", prompt))
                .put(JSONObject().put("role", "user").put("content", content))).toString()
    }

    /** A user message's content: the words, and the picture beside them when there is one. */
    fun content(input: String, png: ByteArray?): Any = if (png == null) input else JSONArray()
        .put(JSONObject().put("type", "input_text").put("text", input))
        .put(JSONObject().put("type", "input_image").put("image_url", "data:image/png;base64," + Base64.getEncoder().encodeToString(png)))

    fun identity(token: String, jwks: String, client: String, nonce: String?, subject: String? = null, now: Long = System.currentTimeMillis()): Pair<String, String> {
        val jwt = SignedJWT.parse(token)
        require(jwt.header.algorithm == JWSAlgorithm.RS256) { SIGN_IN_FAILED }
        val key = JWKSet.parse(jwks).getKeyByKeyId(jwt.header.keyID) as? RSAKey ?: error(SIGN_IN_FAILED)
        require(jwt.verify(RSASSAVerifier(key))) { SIGN_IN_FAILED }
        val c = jwt.jwtClaimsSet
        require(c.issuer == ISSUER && c.audience.contains(client) && c.expirationTime?.time?.let { it > now } == true) { "Sign-in didn't work. Check the phone's date and time, then try again." }
        require(c.notBeforeTime == null || c.notBeforeTime.time <= now + 30_000)
        require(nonce == null || c.getStringClaim("nonce") == nonce) { SIGN_IN_FAILED }
        require(!c.subject.isNullOrBlank() && (subject == null || subject == c.subject)) { "A different account signed in. Sign in with the one you picked." }
        return c.subject to (c.getStringClaim("email") ?: c.subject)
    }

    fun client(callback: Map<String, String>, state: String, issued: String?): String {
        require(callback["state"] == state) { SIGN_IN_FAILED }
        require(callback["error"] == null) { "Sign-in was declined. No account was changed." }
        val client = callback["client_id"] ?: issued
        require(!client.isNullOrBlank() && client != "dynamic_agent_client") { SIGN_IN_FAILED }
        require(issued == null || client == issued) { SIGN_IN_FAILED }
        require(!callback["code"].isNullOrBlank()) { SIGN_IN_FAILED }
        return client
    }
}

/**
 * Only a terminal completed event makes output eligible for persistence. [onText] sees the words so far as they
 * arrive (at most every [everyMs]), for showing only: nothing is saved from it.
 */
internal class ResponseStream(private val onText: ((String) -> Unit)? = null, private val everyMs: Long = 60,
    /** Every piece as it arrives, for a reader that takes bytes as they come (a sketch's); what it throws ends the stream. */
    private val onDelta: ((String) -> Unit)? = null,
    /** What the request cost in tokens, when the last event says. */
    private val onCost: (Int) -> Unit = {}, private val now: () -> Long = System::currentTimeMillis) {
    private val text = StringBuilder()
    private var bytes = 0
    private var completed = false
    private var shownAt = 0L
    fun event(json: String) {
        val e = JSONObject(json)
        when (e.optString("type")) {
            "response.output_text.delta" -> {
                val delta = e.getString("delta")
                bytes += delta.toByteArray().size
                require(bytes <= 64_000) { "The answer was too long. Ask for something shorter." }
                text.append(delta)
                onDelta?.invoke(delta)
                val t = now()
                if (onText != null && t - shownAt >= everyMs) { shownAt = t; onText.invoke(text.toString()) }
            }
            "response.failed", "response.incomplete", "error" -> error(failure(e))
            "response.completed" -> {
                require(e.optJSONObject("response")?.optString("status") == "completed") { "The answer was cut off. Nothing was saved. Try again." }
                e.optJSONObject("response")?.optJSONObject("usage")?.let { u ->
                    val cost = u.optInt("total_tokens", u.optInt("input_tokens") + u.optInt("output_tokens"))
                    if (cost > 0) onCost(cost)
                }
                completed = true
            }
        }
    }
    fun result(): String {
        check(completed && text.isNotBlank()) { "The answer was cut off or empty. Nothing was saved. Try again." }
        return text.toString()
    }

    /** What to tell the user: the plan's usage limits are named for what they are, anything else stays general. */
    private fun failure(e: JSONObject): String {
        val code = (e.optJSONObject("response")?.optJSONObject("error") ?: e.optJSONObject("error"))?.optString("code").orEmpty()
        return when (code) {
            "subscription_sharing_usage_limit_exceeded" -> "Your ChatGPT plan's usage limit is reached. Nothing was saved; try again when it resets."
            "subscription_sharing_usage_unavailable" -> "Your ChatGPT plan can't be used right now. Nothing was saved. Try again later."
            else -> "The request did not complete. Check ChatGPT usage limits and try again."
        }
    }
}
