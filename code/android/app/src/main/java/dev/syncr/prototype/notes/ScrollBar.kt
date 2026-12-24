package dev.syncr.prototype.notes

import android.animation.ValueAnimator
import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.os.SystemClock
import android.view.View
import android.view.animation.DecelerateInterpolator
import dev.syncr.prototype.ui.theme.Motion
import kotlin.math.hypot

/** Where the note's bar is on screen, in view pixels, and the scroll it stands for: [range] is how far down the view can go. */
internal data class ScrollThumb(val top: Float, val length: Float, val trackTop: Float, val trackBottom: Float, val range: Float) {
    /** A finger at ([x], [y]) is on the bar: its length, in a strip [target] wide at the right edge of a view [width] wide. */
    fun hit(x: Float, y: Float, width: Int, target: Float) = x >= width - target && y in top..(top + length)

    /** The `ty` that puts the bar's top at [at]. */
    fun tyFor(at: Float): Float {
        val travel = trackBottom - trackTop - length
        return if (travel <= 0f) 0f else -range * ((at - trackTop) / travel).coerceIn(0f, 1f)
    }
}

/** The bar for a note scrolled to [ty] that reaches [range] pixels down; null when its content fits the view. */
internal fun scrollThumb(range: Float, viewHeight: Int, trackTop: Float, trackBottom: Float, ty: Float, minLength: Float): ScrollThumb? {
    val track = trackBottom - trackTop
    if (range <= viewHeight || track <= 0f) return null
    val length = (track * viewHeight / (range + viewHeight)).coerceAtLeast(minLength).coerceAtMost(track)
    val top = trackTop + (track - length) * (-ty / range).coerceIn(0f, 1f)
    return ScrollThumb(top, length, trackTop, trackBottom, range)
}

/** When the bar is open: while held, and for [SETTLE_MS] after the view last moved up or down (or zoomed). */
internal class ScrollWake {
    private var ty = 0f
    private var scale = Float.NaN
    private var movedAt: Long? = null
    var held = false
        private set

    /** A newly opened note: it starts at the top, so a first view anywhere else is a move. */
    fun reset() { ty = 0f; scale = Float.NaN; movedAt = null; held = false }

    /** The view as drawn; true when it moved since the last one. */
    fun see(nextTy: Float, nextScale: Float, now: Long): Boolean {
        val moved = nextTy != ty || (!scale.isNaN() && nextScale != scale)
        ty = nextTy; scale = nextScale
        if (moved) movedAt = now
        return moved
    }

    fun hold() { held = true }
    fun release(now: Long) { if (held) { held = false; movedAt = now } }
    fun open(now: Long) = held || movedAt?.let { now - it < SETTLE_MS } == true

    companion object { const val SETTLE_MS = 1000L }
}

/**
 * The note's scrollbar (scrollbar v1, the "Whisper" look): a line in the theme's accent at rest that opens into a hatched capsule while the
 * view moves or a finger holds it. A child of the canvas with its own display list, so its fades never redraw the ink.
 */
@SuppressLint("ViewConstructor")
internal class ScrollBarView(context: Context, accent: Int) : View(context) {
    private val density = context.resources.displayMetrics.density
    private val wake = ScrollWake()
    private var thumb: ScrollThumb? = null
    private var grabbedAt = 0f
    private var opened = false
    private var shade = REST
    private var spread = 0f
    private var shading: ValueAnimator? = null
    private var spreading: ValueAnimator? = null
    private val settle = Runnable { if (!wake.open(SystemClock.uptimeMillis())) open(false) }
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = accent }
    fun recolour(accent: Int) { paint.color = accent; invalidate() }
    private val capsule = Path()

    init { importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO }

    val held get() = wake.held

    /** The view as the canvas just drew it. */
    fun show(next: ScrollThumb?, ty: Float, scale: Float) {
        if (next != thumb) { thumb = next; invalidate() }
        if (wake.see(ty, scale, SystemClock.uptimeMillis())) { open(true); settleLater() }
    }

    fun hits(x: Float, y: Float) = thumb?.hit(x, y, width, TARGET_DP * density) == true

    /** A finger down at ([x], [y]): true when it takes the bar. */
    fun grab(x: Float, y: Float): Boolean {
        val t = thumb?.takeIf { hits(x, y) } ?: return false
        grabbedAt = y - t.top
        wake.hold()
        removeCallbacks(settle)
        open(true)
        return true
    }

    /** The `ty` the held finger at [y] asks for. */
    fun dragTo(y: Float): Float? = thumb?.tyFor(y - grabbedAt)

    fun release() {
        if (!wake.held) return
        wake.release(SystemClock.uptimeMillis())
        settleLater()
    }

    /** Back to rest at once, for another note or a detach. */
    fun reset() {
        removeCallbacks(settle)
        shading?.cancel(); spreading?.cancel()
        wake.reset()
        thumb = null; opened = false; shade = REST; spread = 0f
        invalidate()
    }

    private fun settleLater() {
        removeCallbacks(settle)
        if (!wake.held) postDelayed(settle, ScrollWake.SETTLE_MS)
    }

    private fun open(on: Boolean) {
        if (on == opened) return
        opened = on
        shading?.cancel(); spreading?.cancel()
        val toShade = if (on) 1f else REST
        val toSpread = if (on) 1f else 0f
        if (Motion.reducedMotion(context)) { shade = toShade; spread = toSpread; invalidate(); return }
        shading = glide(shade, toShade, if (on) FADE_IN_MS else SETTLE_FADE_MS) { shade = it }
        spreading = glide(spread, toSpread, if (on) WIDEN_MS else SETTLE_FADE_MS) { spread = it }
    }

    private fun glide(from: Float, to: Float, ms: Long, set: (Float) -> Unit) = ValueAnimator.ofFloat(from, to).apply {
        duration = ms
        interpolator = DecelerateInterpolator()
        addUpdateListener { set(it.animatedValue as Float); invalidate() }
        start()
    }

    override fun onDraw(canvas: Canvas) {
        val t = thumb ?: return
        val across = (LINE_DP + (OPEN_DP - LINE_DP) * spread) * density
        val middle = width - (INSET_DP + OPEN_DP / 2) * density
        val left = middle - across / 2
        val right = middle + across / 2
        val bottom = t.top + t.length
        val radius = across / 2
        if (spread < 1f) {
            paint.style = Paint.Style.FILL
            paint.alpha = alpha(shade * (1f - spread))
            canvas.drawRoundRect(left, t.top, right, bottom, radius, radius, paint)
        }
        if (spread == 0f) return
        val hair = density
        // Hatching: 1 dp lines every 3.5 dp, rising to the right at 50 degrees (the chosen 6a card), clipped to the capsule.
        capsule.rewind()
        capsule.addRoundRect(left, t.top, right, bottom, radius, radius, Path.Direction.CW)
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = hair
        paint.alpha = alpha(shade * spread * HATCH_ALPHA)
        canvas.save()
        canvas.clipPath(capsule)
        canvas.translate(middle, t.top)
        canvas.rotate(-HATCH_DEGREES)
        val reach = hypot(across, t.length)
        var y = 0f
        while (y <= reach) {
            canvas.drawLine(-reach, y, reach, y, paint)
            y += HATCH_STEP_DP * density
        }
        canvas.restore()
        paint.alpha = alpha(shade * spread * OUTLINE_ALPHA)
        canvas.drawRoundRect(left + hair / 2, t.top + hair / 2, right - hair / 2, bottom - hair / 2, radius, radius, paint)
    }

    private fun alpha(share: Float) = (share * 255f).toInt().coerceIn(0, 255)

    companion object {
        /** From the right edge to the open capsule, and from the top and bottom of the area the note scrolls in. */
        private const val INSET_DP = 8f
        const val END_INSET_DP = 10f
        const val MIN_LENGTH_DP = 36f
        private const val TARGET_DP = 24f
        private const val LINE_DP = 2f
        private const val OPEN_DP = 7f
        private const val REST = 0.38f
        private const val HATCH_ALPHA = 0.55f
        private const val OUTLINE_ALPHA = 0.8f
        private const val HATCH_STEP_DP = 3.5f
        private const val HATCH_DEGREES = 50f
        private const val FADE_IN_MS = 120L
        private const val WIDEN_MS = 160L
        private const val SETTLE_FADE_MS = 520L
    }
}
