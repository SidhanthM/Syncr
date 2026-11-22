package dev.syncr.prototype.ui

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.platform.LocalContext
import androidx.core.content.ContextCompat
import dev.syncr.prototype.notes.PenPresence

/**
 * Best effort: Samsung phones with an S Pen silo broadcast `com.samsung.pen.INSERT` with a boolean extra `penInsert`
 * (true: the pen went into its holster) when it moves. The names are from memory of community code, NOT confirmed
 * from Samsung documentation (a public search found nothing); if they are wrong nothing happens. Never verified on
 * hardware. Phones and emulators that never send it behave as before.
 */
object PenHolster {
    const val ACTION = "com.samsung.pen.INSERT"
    /** Names seen in community code for the same event; only logged until one is confirmed on hardware. */
    val CANDIDATES = listOf(ACTION, "com.samsung.pen.INSERT_PEN", "com.samsung.android.intent.action.PEN_INSERT", "com.samsung.android.action.SPEN_INSERT")
    const val EXTRA = "penInsert"

    /** Whether the pen is now in its holster, or null when this is not the holster broadcast. */
    fun inserted(action: String?, penInsert: Boolean?): Boolean? = if (action == ACTION && penInsert != null) penInsert else null
}

/**
 * Listens for the holster broadcast for as long as the editor is on screen, text field open or not; [onChange] hears
 * true when the pen is put away. Every broadcast received on a candidate action is logged under `SyncrPen` (action and
 * extras), so the names Samsung really uses can be read off a real phone. The pen's presence is recorded for the tap rules.
 */
@Composable
internal fun PenHolsterEffect(onChange: (Boolean) -> Unit) {
    val context = LocalContext.current
    val latest = rememberUpdatedState(onChange)
    DisposableEffect(context) {
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(c: Context, intent: Intent) {
                val has = intent.hasExtra(PenHolster.EXTRA)
                val extras = intent.extras?.keySet()?.joinToString { k -> "$k=${intent.extras?.get(k)}" }.orEmpty()
                android.util.Log.i("SyncrPen", "holster broadcast action=${intent.action} extras=[$extras]")
                PenHolster.inserted(intent.action, if (has) intent.getBooleanExtra(PenHolster.EXTRA, false) else null)?.let {
                    PenPresence.shared.holster(it)
                    latest.value(it)
                }
            }
        }
        val filter = IntentFilter().apply { PenHolster.CANDIDATES.forEach(::addAction) }
        runCatching { ContextCompat.registerReceiver(context, receiver, filter, ContextCompat.RECEIVER_EXPORTED) }
        onDispose { runCatching { context.unregisterReceiver(receiver) } }
    }
}
