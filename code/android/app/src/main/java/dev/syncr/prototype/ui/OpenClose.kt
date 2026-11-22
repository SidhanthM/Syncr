package dev.syncr.prototype.ui

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.graphics.Bitmap
import android.os.Handler
import android.os.Looper
import android.view.PixelCopy
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.IntSize
import dev.syncr.prototype.stipple.Front
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Syncr

/**
 * Opening and closing a document (flow-v1 H.8): the editor is revealed as grain from the card that was tapped, in
 * [Motion.OPEN_MS], with the home page beneath until it finishes. Closing sends a picture of the editor away the same way,
 * toward its card, over the page that is already back. A new document grows from the New bubble. With reduced motion the
 * editor is simply there.
 */
internal class OpenClose(private val window: () -> android.view.Window?) {
    var size by mutableStateOf(IntSize.Zero)
    /** Where the next opening grows from (window pixels); null grows from the middle. */
    var origin by mutableStateOf<Offset?>(null)
    var revealedFor by mutableStateOf<String?>(null)
    val reveal = Animatable(0f)
    var shot by mutableStateOf<ImageBitmap?>(null)
    var wantLeave by mutableStateOf(false)
    var leaveTo by mutableStateOf<Offset?>(null)
    var leaving by mutableStateOf(false)
    val leave = Animatable(0f)

    /** True from the first frame an editor for [noteId] exists until its reveal is over: the page is still shown beneath. */
    fun revealing(noteId: String?): Boolean = noteId != null && (revealedFor != noteId || reveal.value < 1f || StippleDebug.freeze != null)
    fun progress(noteId: String?): Float = if (revealedFor != noteId) 0f else reveal.value
    fun frontFor(point: Offset?): Front =
        if (point == null || point == Offset.Zero || size.width < 1) Front.From(0.5f, 0.5f) else Front.From(point.x / size.width, point.y / size.height)

    /** Takes a picture of the window for the way out; the close that follows plays it if it is ready by then. */
    fun capture(toward: Offset?) {
        val w = window() ?: return
        val width = w.decorView.width; val height = w.decorView.height
        if (width < 1 || height < 1) return
        wantLeave = true; leaveTo = toward; shot = null
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        try {
            PixelCopy.request(w, bitmap, { result -> if (result == PixelCopy.SUCCESS && wantLeave) shot = bitmap.asImageBitmap() },
                Handler(Looper.getMainLooper()))
        } catch (_: Exception) { wantLeave = false }
    }
}

private tailrec fun Context.activity(): Activity? = this as? Activity ?: (this as? ContextWrapper)?.baseContext?.activity()

@Composable
internal fun rememberOpenClose(noteId: String?): OpenClose {
    val context = LocalContext.current
    val reduced = Syncr.reducedMotion
    val oc = remember { OpenClose { context.activity()?.window } }
    LaunchedEffect(noteId, reduced) {
        if (noteId != null && oc.revealedFor != noteId) {
            oc.reveal.snapTo(0f); oc.revealedFor = noteId
            if (reduced) oc.reveal.snapTo(1f) else oc.reveal.animateTo(1f, Motion.open())
        }
    }
    LaunchedEffect(noteId == null, oc.shot, oc.wantLeave) {
        if (noteId == null && oc.wantLeave && oc.shot != null) {
            oc.leaving = true
            if (reduced) oc.leave.snapTo(0f) else { oc.leave.snapTo(1f); oc.leave.animateTo(0f, Motion.open()) }
            oc.leaving = false; oc.shot = null; oc.wantLeave = false
        }
    }
    // A close that the guard refused leaves no picture behind.
    LaunchedEffect(oc.wantLeave) {
        if (oc.wantLeave) { kotlinx.coroutines.delay(3_000); if (noteId != null) { oc.wantLeave = false; oc.shot = null } }
    }
    return oc
}

/** The editor's picture going away toward its card, over the page. Nothing when no close is playing. */
@Composable
internal fun LeavingShot(oc: OpenClose) {
    val shot = oc.shot
    if (oc.leaving && shot != null) {
        Box(Modifier.fillMaxSize().dissolve(oc.frontFor(oc.leaveTo)) { oc.leave.value }) {
            Image(shot, null, Modifier.fillMaxSize(), contentScale = ContentScale.FillBounds, filterQuality = FilterQuality.Low)
        }
    }
}

/** Tracks the root's size so fronts can be given as fractions of it. */
internal fun Modifier.trackSize(oc: OpenClose): Modifier = this.onSizeChanged { oc.size = it }
