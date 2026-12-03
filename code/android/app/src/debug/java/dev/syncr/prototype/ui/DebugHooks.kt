package dev.syncr.prototype.ui

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.os.Build
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.ui.platform.LocalContext
import androidx.core.content.ContextCompat

/**
 * The one decision for the debug-only broadcast hooks (`DEBUG_FOREIGN_EDIT`, `DEBUG_STIPPLE`, the recorded stream): a
 * debuggable build on an emulator. The owner's phone runs the debug build too, so debuggable alone is not enough.
 */
internal fun debugHooksAllowed(debuggable: Boolean, hardware: String, fingerprint: String): Boolean =
    debuggable && (hardware.equals("ranchu", true) || hardware.equals("goldfish", true) ||
        fingerprint.startsWith("generic", true) || fingerprint.contains("emulator", true))

internal fun debugHooksAllowed(context: Context): Boolean = debugHooksAllowed(
    context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0, Build.HARDWARE, Build.FINGERPRINT)

/**
 * The one debug broadcast receiver: while composed (registered again whenever [key] changes), and only where [debugHooksAllowed],
 * [onReceive] hears the broadcasts named by [actions]. Exported, so `adb shell am broadcast` reaches it.
 */
@Composable
internal fun DebugReceiver(vararg actions: String, key: Any? = Unit, onReceive: (Intent) -> Unit) {
    val context = LocalContext.current
    DisposableEffect(key) {
        if (!debugHooksAllowed(context)) return@DisposableEffect onDispose {}
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(c: Context, intent: Intent) = onReceive(intent)
        }
        ContextCompat.registerReceiver(context, receiver, IntentFilter().apply { actions.forEach(::addAction) }, ContextCompat.RECEIVER_EXPORTED)
        onDispose { context.unregisterReceiver(receiver) }
    }
}

/** Every hook that listens while the app is on screen. */
@Composable
internal fun AppDebugHooks(vm: NotesViewModel) {
    StippleDebug.Listen()
    CanvasDebugHooks(vm)
    HomeDebugHooks(vm)
    TextDebugHooks()
}
