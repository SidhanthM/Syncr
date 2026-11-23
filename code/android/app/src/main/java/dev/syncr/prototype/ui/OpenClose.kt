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
import androidx.compose.runtime.withFrameNanos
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
import kotlin.coroutines.resume
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Opening and closing a document (flow-v1 H.8): the editor is revealed as grain from the card that was tapped, in
 * [Motion.OPEN_MS], with the home page beneath until it finishes. Closing sends a picture of the editor away the same way,
 * toward its card, over the home page. The picture is taken before the document is left ([capture]), so it already covers
 * the home page on the first frame that page is back: the page never shows through and then hides again. A new document
 * grows from the New bubble. With reduced motion the editor is simply there, and simply gone.
 */
internal class OpenClose(private val window: () -> android.view.Window?) {
    var size by mutableStateOf(IntSize.Zero)
    /** Where the next opening grows from (window pixels); null grows from the middle. */
    var origin by mutableStateOf<Offset?>(null)
    var revealedFor by mutableStateOf<String?>(null)
    val reveal = Animatable(0f)
    /** The editor's picture, held from [capture] until its way out has played. */
    var shot by mutableStateOf<ImageBitmap?>(null)
    var leaveTo by mutableStateOf<Offset?>(null)
    val leave = Animatable(1f)
    /** A close is waiting for its picture: a second Back meanwhile is the same close. */
    var capturing = false
        private set

    /** True from the first frame an editor for [noteId] exists until its reveal is over: the page is still shown beneath. */
    fun revealing(noteId: String?): Boolean = noteId != null && (revealedFor != noteId || reveal.value < 1f || StippleDebug.freeze != null)
    fun progress(noteId: String?): Float = if (revealedFor != noteId) 0f else reveal.value
    fun frontFor(point: Offset?): Front =
        if (point == null || point == Offset.Zero || size.width < 1) Front.From(0.5f, 0.5f) else Front.From(point.x / size.width, point.y / size.height)

    /**
     * Takes a picture of the window for the way out, toward [toward], and builds the grain it leaves by. Returns when both
     * are ready, or after [CAPTURE_WAIT_MS] without a picture: the close that follows then simply happens.
     */
    suspend fun capture(toward: Offset?, cellPx: Float) {
        shot = null
        val w = window() ?: return
        val width = w.decorView.width; val height = w.decorView.height
        if (width < 1 || height < 1 || size.width < 1) return
        capturing = true
        try {
            leaveTo = toward
            val front = frontFor(toward)
            val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
            val taken = withTimeoutOrNull(CAPTURE_WAIT_MS) {
                coroutineScope {
                    launch(Dispatchers.Default) { GrainMasks.build(GrainMasks.key(size, cellPx, front), front) }
                    suspendCancellableCoroutine { waiting ->
                        try {
                            PixelCopy.request(w, bitmap, { result -> if (waiting.isActive) waiting.resume(result == PixelCopy.SUCCESS) },
                                Handler(Looper.getMainLooper()))
                        } catch (_: Exception) { if (waiting.isActive) waiting.resume(false) }
                    }
                }
            } ?: false
            if (taken) { leave.snapTo(1f); shot = bitmap.asImageBitmap() }
        } finally { capturing = false }
    }

    private companion object { const val CAPTURE_WAIT_MS = 150L }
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
    LaunchedEffect(noteId == null, oc.shot) {
        if (noteId == null && oc.shot != null) {
            if (!reduced) {
                // The page beneath is composed and drawn first (its first frame is the long one), under the picture;
                // only then does the picture start to go, so none of its way out is spent on a frame that never showed.
                repeat(2) { withFrameNanos { } }
                oc.leave.animateTo(0f, Motion.open())
            }
            oc.shot = null
        }
    }
    // A close that the guard held back leaves no picture behind.
    LaunchedEffect(oc.shot) {
        if (oc.shot != null) { delay(3_000); oc.shot = null }
    }
    return oc
}

/** The editor's picture going away toward its card, over the page, once the document is [closed]. Nothing otherwise. */
@Composable
internal fun LeavingShot(oc: OpenClose, closed: Boolean) {
    val shot = oc.shot
    if (closed && shot != null) {
        Box(Modifier.fillMaxSize().dissolve(oc.frontFor(oc.leaveTo), whole = true) { oc.leave.value }) {
            Image(shot, null, Modifier.fillMaxSize(), contentScale = ContentScale.FillBounds, filterQuality = FilterQuality.Low)
        }
    }
}

/** Tracks the root's size so fronts can be given as fractions of it. */
internal fun Modifier.trackSize(oc: OpenClose): Modifier = this.onSizeChanged { oc.size = it }
