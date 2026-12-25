package dev.syncr.prototype.files

import android.content.Intent
import android.net.Uri
import android.os.Build
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/**
 * Holds a document that another app handed to Syncr until the app imports it. The activity clears the intent after reading it,
 * so a rotation or return never imports it twice.
 */
object IncomingFiles {
    private val waiting = MutableStateFlow<Uri?>(null)
    val uri: StateFlow<Uri?> = waiting

    /** True when [intent] carried a file (and it is now waiting here). */
    fun offer(intent: Intent?): Boolean {
        intent ?: return false
        val found = when (intent.action) {
            Intent.ACTION_VIEW -> intent.data
            Intent.ACTION_SEND -> stream(intent)
            else -> null
        }?.takeIf { it.scheme == "content" } ?: return false
        intent.data = null
        intent.removeExtra(Intent.EXTRA_STREAM)
        intent.action = null
        waiting.value = found
        return true
    }

    /** Takes [uri] off the queue once it has been handled. */
    fun done(uri: Uri) { waiting.compareAndSet(uri, null) }

    @Suppress("DEPRECATION")
    private fun stream(intent: Intent): Uri? =
        if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        else intent.getParcelableExtra(Intent.EXTRA_STREAM)
}
