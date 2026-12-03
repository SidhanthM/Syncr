package dev.syncr.prototype.notes

import android.animation.ValueAnimator
import android.graphics.Canvas
import android.graphics.Paint
import android.view.HapticFeedbackConstants
import android.view.View
import android.widget.OverScroller
import androidx.compose.ui.graphics.toArgb
import dev.syncr.core.PullInput
import dev.syncr.core.pullThresholds
import dev.syncr.prototype.ui.theme.DustyRose
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.PaperPalette

/**
 * A finger pulling past the end of the paper, as [view] shows it: the haptic tick, the hint, what letting go does, the spring
 * back and the glide of a flip. The judgement is [PagePull]'s.
 */
internal class CanvasPull(
    private val view: View,
    private val viewport: CanvasViewport,
    private val pages: PageNavigation,
    private val scroller: OverScroller,
    /** The reading setting is paginated. */
    private val paginated: () -> Boolean,
    private val refreshGeometry: () -> Unit,
    private val addPageAtEnd: () -> Unit,
) {
    private val density = view.resources.displayMetrics.density
    /** Judged by numbers taken from the core when the finger goes down and kept for the gesture. */
    private val pull = PagePull { pullThresholds(view.width.toFloat(), Xn.zoomOf(viewport.mapping?.scale ?: 1f) * 100f, PullInput.TOUCH, density) }
    private var animator: ValueAnimator? = null
    private val hintPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { textAlign = Paint.Align.CENTER; textSize = 14f * view.resources.displayMetrics.scaledDensity }

    /** Paginated with pages: a pull sideways flips. Otherwise a pull down past the end adds a page. */
    private fun flipMode() = paginated() && pages.spots.isNotEmpty()

    fun forgetNumbers() = pull.forgetNumbers()

    fun fingerDown() { cancelAnimation(); pull.fingerDown() }

    /** Ends a spring back where it was going: no stretch. */
    fun cancelAnimation() { animator?.cancel(); viewport.setPull(0f, 0f) }

    /** The finger panned at [time]: a haptic tick when the pull crosses the point where letting go will act. */
    fun panned(time: Long) {
        pull.moved(time)
        if (pull.arm(flipMode(), viewport.pullX, viewport.pullY)) view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
    }

    /**
     * The finger lifted after a pan. Past the end of the document, a deep enough pull adds a page (vertical), and in paginated
     * mode a pull past the row's edge flips ([PagePull.lift]); either way the stretch springs back. True when the lift was used
     * that way, so no fling follows.
     */
    fun lift(vx: Float, now: Long): Boolean {
        val flip = flipMode()
        when (pull.lift(flip, viewport.pullX, viewport.pullY, vx, now, flip && pages.onLastRow())) {
            PagePull.Lift.UNUSED -> { viewport.setPull(0f, 0f); return false }
            PagePull.Lift.NEXT -> { flipRow(+1); return true }
            PagePull.Lift.PREVIOUS -> { flipRow(-1); return true }
            PagePull.Lift.ADD -> addPageAtEnd()
            PagePull.Lift.SPRING -> Unit
        }
        springBack()
        return true
    }

    private fun springBack() {
        animator?.cancel()
        val x0 = viewport.pullX; val y0 = viewport.pullY
        if (x0 == 0f && y0 == 0f) return
        if (Motion.reducedMotion(view.context)) { viewport.setPull(0f, 0f); view.invalidate(); return }
        animator = ValueAnimator.ofFloat(1f, 0f).apply {
            duration = 180
            addUpdateListener { viewport.setPull(x0 * it.animatedValue as Float, y0 * it.animatedValue as Float); view.invalidate() }
            start()
        }
    }

    /** Paginated mode: to the next or previous row of pages, the page's top-left in view, with a short glide. */
    private fun flipRow(delta: Int) {
        val real = viewport.mapping ?: return
        val shown = stretched(real)
        viewport.setPull(0f, 0f)
        val end = pages.flip(delta, shown.scale, view.width, view.height)
        if (end == null) { viewport.setMapping(shown); springBack(); return }
        refreshGeometry() // the whole strip while gliding
        viewport.setMapping(shown)
        scroller.forceFinished(true)
        scroller.startScroll(shown.tx.toInt(), shown.ty.toInt(), (end.tx - shown.tx).toInt(), (end.ty - shown.ty).toInt(), 260)
        view.postInvalidateOnAnimation()
    }

    /** The mapping as drawn: the real one, stretched by a finger pulling past the end (vertical scroll) or flipping (paginated). */
    fun stretched(m: SheetMapping): SheetMapping {
        val px = viewport.pullX; val py = viewport.pullY
        if (px == 0f && py <= 0f) return m
        return pull.stretched(m, flipMode(), px, py)
    }

    /** What the stretch is for, said in the space it opens at the bottom (or the side): pull to add, release to add. */
    fun drawHint(canvas: Canvas, dark: Boolean) {
        val flip = flipMode()
        val armed = pull.hint(flip, viewport.pullX, viewport.pullY, flip && pages.onLastRow()) ?: return
        hintPaint.color = if (armed) DustyRose.toArgb() else PaperPalette.quiet(dark)
        val text = if (armed) "Release to add a page" else "Pull to add a page"
        if (!flip) canvas.drawText(text, view.width / 2f, view.height - 20f * density, hintPaint)
        else canvas.drawText(text, view.width - 90f * density, view.height / 2f, hintPaint)
    }
}
