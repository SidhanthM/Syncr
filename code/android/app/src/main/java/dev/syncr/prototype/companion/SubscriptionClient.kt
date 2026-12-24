package dev.syncr.prototype.companion

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.net.Uri
import android.util.Log
import dev.syncr.core.inkPrompt
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import okhttp3.*
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import java.net.InetAddress
import java.net.ServerSocket
import java.net.URLDecoder
import java.util.UUID
import dev.syncr.prototype.companion.SubscriptionTransport.Companion.bounded

/** Direct, user-authorized ChatGPT plan requests. No API key, Mac relay, retry or backend-api fallback. */
class SubscriptionClient private constructor(context: Context) {
    data class Account(val client: String, val label: String, val signedIn: Boolean)
    data class Model(val id: String, val name: String)
    private val context = context.applicationContext
    private val vault = SubscriptionVault(this.context)
    private val mutex = Mutex()
    private val transport = SubscriptionTransport()
    /** An ask past the day's limit waits here for the owner's yes or no; the app shows the question. */
    val pastLimit = MutableStateFlow<CompletableDeferred<Boolean>?>(null)

    /** Call once before anything the owner asked for: past the day's limit it asks first, and a no cancels. */
    suspend fun allow() {
        if (!MeterStore.now(context).reached) return
        val answer = CompletableDeferred<Boolean>()
        pastLimit.value = answer
        try { if (!answer.await()) throw CancellationException("Not sent.") } finally { pastLimit.compareAndSet(answer, null) }
    }

    private fun records(root: JSONObject): JSONObject = root.optJSONObject("accounts") ?: JSONObject().also { root.put("accounts", it) }
    suspend fun accounts(): List<Account> = mutex.withLock { withContext(Dispatchers.IO) {
        val root = vault.read(); val rows = records(root)
        rows.keys().asSequence().map { id -> val a = rows.getJSONObject(id)
            Account(id, a.getString("email") + " · " + id.takeLast(6), a.optString("access_token").isNotEmpty()) }.toList()
    } }
    suspend fun active(): String = mutex.withLock { withContext(Dispatchers.IO) { vault.read().optString("active") } }
    suspend fun select(client: String) = mutex.withLock { withContext(Dispatchers.IO) {
        val root = vault.read(); require(records(root).has(client)); root.put("active", client); vault.write(root)
    } }

    suspend fun signIn(existing: String? = null) = mutex.withLock {
        val root = withContext(Dispatchers.IO) { vault.read() }
        val old = existing?.let { records(root).getJSONObject(it) }
        val host = root.optString("host").ifEmpty { "urn:uuid:${UUID.randomUUID()}" }.also { root.put("host", it) }
        withContext(Dispatchers.IO) { vault.write(root) }
        val state = SubscriptionProtocol.random(); val nonce = SubscriptionProtocol.random(); val verifier = SubscriptionProtocol.random()
        val server = withContext(Dispatchers.IO) { ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).apply { soTimeout = 1000 } }
        try {
            val redirect = "http://127.0.0.1:${server.localPort}/auth/callback"
            val url = Uri.parse("${SubscriptionProtocol.ISSUER}/api/accounts/authorize").buildUpon()
                .appendQueryParameter("client_id", existing ?: "dynamic_agent_client")
                .appendQueryParameter("ext_agent_host_id", host).appendQueryParameter("response_type", "code")
                .appendQueryParameter("redirect_uri", redirect).appendQueryParameter("resource", SubscriptionProtocol.RESOURCE)
                .appendQueryParameter("scope", "openid profile email offline_access resource.invoke ${SubscriptionProtocol.PERMISSION}")
                .appendQueryParameter("state", state).appendQueryParameter("nonce", nonce)
                .appendQueryParameter("code_challenge_method", "S256").appendQueryParameter("code_challenge", SubscriptionProtocol.challenge(verifier))
            if (existing == null) url.appendQueryParameter("agent_name_hint", "Syncr")
            else old?.optString("id_token")?.takeIf { it.isNotEmpty() }?.let { url.appendQueryParameter("id_token_hint", it) }
            withContext(Dispatchers.Main) {
                context.startActivity(Intent(Intent.ACTION_VIEW, url.build()).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            }
            val callback = withTimeout(180_000) { withContext(Dispatchers.IO) {
                var found: Map<String, String>? = null
                while (found == null) {
                    ensureActive()
                    val socket = try { server.accept() } catch (_: java.net.SocketTimeoutException) { continue }
                    socket.use {
                        it.soTimeout = 2000
                        val input = it.getInputStream()
                        val line = StringBuilder()
                        while (line.length < 8192) { val c = input.read(); if (c < 0 || c == 10) break; line.append(c.toChar()) }
                        val parts = line.toString().trim().split(' ')
                        val uri = parts.getOrNull(1)?.let(Uri::parse)
                        if (parts.firstOrNull() == "GET" && uri?.path == "/auth/callback") {
                            val query = uri.encodedQuery.orEmpty().split('&').filter { q -> q.contains('=') }.map { q ->
                                val pair = q.split('=', limit = 2)
                                URLDecoder.decode(pair[0], "UTF-8") to URLDecoder.decode(pair[1], "UTF-8")
                            }
                            if (query.map { q -> q.first }.distinct().size == query.size && query.toMap()["state"] == state) found = query.toMap()
                        }
                        val message = if (found != null) "Return to Syncr to finish signing in." else "That didn't work. Go back to the sign-in page and try again."
                        it.getOutputStream().write(("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: ${message.toByteArray().size}\r\n\r\n$message").toByteArray())
                    }
                }
                requireNotNull(found)
            } }
            val client = SubscriptionProtocol.client(callback, state, existing)
            val tokens = postForm("token", mapOf("grant_type" to "authorization_code", "client_id" to client,
                "code" to callback.getValue("code"), "code_verifier" to verifier, "redirect_uri" to redirect, "resource" to SubscriptionProtocol.RESOURCE))
            val jwks = get("${SubscriptionProtocol.ISSUER}/.well-known/jwks.json")
            val identity = SubscriptionProtocol.identity(tokens.getString("id_token"), jwks, client, nonce, old?.getString("subject"))
            val record = JSONObject().put("subject", identity.first).put("email", identity.second)
            storeTokens(record, tokens)
            records(root).put(client, record); root.put("active", client)
            withContext(Dispatchers.IO) { vault.write(root) }
        } finally { server.close() }
    }

    private fun storeTokens(record: JSONObject, tokens: JSONObject) {
        require(tokens.optString("token_type").equals("Bearer", true) && tokens.optString("access_token").isNotEmpty()) { SIGN_IN_FAILED }
        for (key in listOf("access_token", "refresh_token", "id_token")) if (tokens.has(key)) record.put(key, tokens.getString(key))
        record.put("scope", tokens.optString("scope", record.optString("scope")))
        record.put("expires", System.currentTimeMillis() + tokens.getLong("expires_in") * 1000)
    }

    private suspend fun token(): String = mutex.withLock {
        val root = withContext(Dispatchers.IO) { vault.read() }
        val client = root.optString("active")
        val record = records(root).optJSONObject(client) ?: error("Continue with ChatGPT first.")
        require(record.optString("access_token").isNotEmpty()) { "Sign in to this account again." }
        if (record.optLong("expires") < System.currentTimeMillis() + 60_000) {
            // A refresh that has started is finished and stored, even if the ask is stopped: the server may already have retired
            // the old refresh token, and a new one that is lost signs the owner out without saying so.
            withContext(NonCancellable) {
                val next = postForm("token", mapOf("grant_type" to "refresh_token", "client_id" to client,
                    "refresh_token" to record.getString("refresh_token"), "resource" to SubscriptionProtocol.RESOURCE))
                storeTokens(record, next)
                withContext(Dispatchers.IO) { vault.write(root) }
                if (next.has("id_token")) SubscriptionProtocol.identity(next.getString("id_token"),
                    get("${SubscriptionProtocol.ISSUER}/.well-known/jwks.json"), client, null, record.getString("subject"))
            }
        }
        require(SubscriptionProtocol.PERMISSION in record.optString("scope").split(' ')) { "Syncr may not use your ChatGPT plan yet. Sign in again and allow it." }
        record.getString("access_token")
    }

    suspend fun signOut(): Boolean = mutex.withLock {
        val root = withContext(Dispatchers.IO) { vault.read() }
        val client = root.optString("active"); val record = records(root).optJSONObject(client) ?: return@withLock true
        var revoked = false
        try {
            val refresh = record.optString("refresh_token")
            if (refresh.isNotEmpty()) {
                val request = Request.Builder().url("${SubscriptionProtocol.ISSUER}/api/accounts/oauth/revoke")
                    .post(form(mapOf("token" to refresh, "token_type_hint" to "refresh_token", "client_id" to client))).build()
                exchange(request) { "" }; revoked = true
            } else revoked = true
        } catch (e: CancellationException) { throw e } catch (_: Exception) { /* clear locally; UI reports revocation not confirmed */ }
        finally {
            withContext(NonCancellable + Dispatchers.IO) {
                for (k in listOf("access_token", "refresh_token", "id_token", "scope", "expires")) record.remove(k)
                vault.write(root)
            }
        }
        revoked
    }
    suspend fun models(): List<Model> {
        val json = JSONObject(get("${SubscriptionProtocol.RESOURCE}/models", token()))
        val rows = json.getJSONArray("models")
        return (0 until rows.length()).map { rows.getJSONObject(it) }.filter { it.optString("visibility") == "list" }
            .map { Model(it.getString("slug"), it.getString("display_name")) }
    }
    /**
     * One explicit request on the signed-in ChatGPT plan: [input] is the whole user message ([PhoneCompanion.request]).
     * [onText] sees the output so far while it streams, on a background thread, for showing only. Returns the complete
     * output; throws when the stream did not finish, so nothing partial is ever saved. Never retried.
     */
    suspend fun ask(model: String, input: String, onText: (String) -> Unit = {}, instructions: String = PhoneCompanion.INSTRUCTIONS,
        png: ByteArray? = null, byItself: Boolean = false): String {
        require(input.isNotBlank() && input.toByteArray().size <= 120_000) { "That is too much to send. Choose a shorter passage." }
        val payload = JSONObject().put("model", model).put("store", false).put("stream", true)
            .put("instructions", instructions)
            .put("input", JSONArray().put(JSONObject().put("role", "user").put("content", SubscriptionProtocol.content(input, png))))
        return responses(model, payload.toString(), onText = onText, byItself = byItself)
    }

    /** A sketch on the signed-in plan: [onDelta] gets the drawing's lines as they stream. Throws when the stream did not finish. */
    suspend fun sketch(model: String, input: String, png: ByteArray? = null, onDelta: (String) -> Unit) {
        require(input.isNotBlank() && input.toByteArray().size <= 120_000 && (png == null || png.size <= 2_000_000)) { "That is too much to send. Choose a shorter passage." }
        responses(model, SubscriptionProtocol.sketchBody(model, inkPrompt(), input, png), onDelta = onDelta)
    }

    /** Every request to a model goes through here, and is counted before it is made. */
    private suspend fun responses(model: String, payload: String, onText: (String) -> Unit = {}, onDelta: ((String) -> Unit)? = null,
        byItself: Boolean = false): String {
        val body = payload.toByteArray().toRequestBody("application/json".toMediaType())
        val request = Request.Builder().url("${SubscriptionProtocol.RESOURCE}/responses").header("Authorization", "Bearer ${token()}")
            .header("Accept", "text/event-stream")
            .post(body).build()
        val timer = AskTimer(model, body.contentLength().toInt())
        var completed = false
        // What Syncr begins by itself stops at its share, checked before each request.
        check(!byItself || !MeterStore.now(context).reached(true)) { "Syncr won't answer by itself again today." }
        MeterStore.update(context) { it.sent(byItself) }
        try {
            val cost = { tokens: Int -> MeterStore.update(context) { it.metered(tokens, byItself) } }
            return exchange(request) { SubscriptionTransport.stream(it, { text -> timer.text(); onText(text) }, cost, onDelta) }
                .also { completed = true }
        } finally {
            if (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0) Log.i("SyncrAsk", timer.line(completed))
        }
    }

    /** The model last chosen on this phone (its slug and its name), kept in plain preferences: it is not a secret. */
    var model: Model?
        get() = prefs.getString("model", null)?.let { id -> Model(id, prefs.getString("model_name", null) ?: id) }
        set(value) { prefs.edit().putString("model", value?.id).putString("model_name", value?.name).apply() }
    private val prefs get() = context.getSharedPreferences("companion", Context.MODE_PRIVATE)
    private fun form(values: Map<String, String>) = FormBody.Builder().apply { values.forEach { (k, v) -> add(k, v) } }.build()
    private suspend fun postForm(endpoint: String, values: Map<String, String>): JSONObject = JSONObject(exchange(
        Request.Builder().url("${SubscriptionProtocol.ISSUER}/api/accounts/oauth/$endpoint").post(form(values)).build(), ::bounded))
    private suspend fun get(url: String, token: String? = null): String = exchange(Request.Builder().url(url).apply {
        if (token != null) header("Authorization", "Bearer $token")
    }.build(), ::bounded)
    private suspend fun <T> exchange(request: Request, read: (Response) -> T): T = transport.exchange(request, read)
    companion object {
        @Volatile private var instance: SubscriptionClient? = null
        fun get(context: Context): SubscriptionClient = instance ?: synchronized(this) {
            instance ?: SubscriptionClient(context).also { instance = it }
        }
    }
}
