package dev.syncr.prototype.notes

import dev.syncr.core.PageFlip
import dev.syncr.core.PullAxis
import dev.syncr.core.PullThresholds
import dev.syncr.core.flipDecision
import kotlin.math.abs

/**
 * A finger pulling past the end of the paper: in scroll mode down past the end (letting go deep enough adds a page), in paginated
 * ("flip") mode sideways past the row's edge (letting go flips the row, or past the last row adds a page). The pull itself is the
 * viewport's ([CanvasViewport.pullX], [CanvasViewport.pullY]); this judges it by the core's numbers, taken from [measure] when
 * first needed and kept for the finger. Pure: the view keeps the haptic tick, the spring-back and the flip's glide.
 */
internal class PagePull(private val measure: () -> PullThresholds) {
    private var numbers: PullThresholds? = null
    private var armed = false
    private var lastMoveTime = 0L

    /** What letting go of a pull does. */
    enum class Lift {
        /** There was no pull: nothing springs back, and a fling may follow. */
        UNUSED,
        NEXT,
        PREVIOUS,
        /** Add a page at the end, then spring back. */
        ADD,
        /** Only spring back. */
        SPRING,
    }

    /** The numbers a pull is judged by. */
    val rules: PullThresholds get() = numbers ?: measure().also { numbers = it }

    /** A finger went down: its pull is judged by numbers taken now, and starts unarmed. */
    fun fingerDown() {
        armed = false
        numbers = null
    }

    /** The view changed size; the numbers depend on its width. */
    fun forgetNumbers() {
        numbers = null
    }

    /** The finger panned at [time]: how old the pull is when it lets go. */
    fun moved(time: Long) {
        lastMoveTime = time
    }

    /** True only on the move that crosses the point where letting go will act (the haptic tick). */
    fun arm(flip: Boolean, pullX: Float, pullY: Float): Boolean {
        val now = if (flip) abs(pullX) >= rules.flip else pullY >= rules.verticalAdd
        val crossed = now && !armed
        armed = now
        return crossed
    }

    /** The finger lifted at [now] moving at [vx] (pixels per second); [lastRow]: paginated, on the last row. */
    fun lift(flip: Boolean, pullX: Float, pullY: Float, vx: Float, now: Long, lastRow: Boolean): Lift {
        val used = if (flip) pullX != 0f else pullY > 0f
        if (!used) return Lift.UNUSED
        if (flip) return when (flipDecision(rules, PullAxis.HORIZONTAL, pullX, -vx, now - lastMoveTime, lastRow)) {
            PageFlip.NEXT -> Lift.NEXT
            PageFlip.PREVIOUS -> Lift.PREVIOUS
            PageFlip.ADD -> Lift.ADD
            PageFlip.STAY -> Lift.SPRING
        }
        return if (flipDecision(rules, PullAxis.VERTICAL, pullY, 0f, 0, false) == PageFlip.ADD) Lift.ADD else Lift.SPRING
    }

    /** The mapping as drawn: [m] stretched by the pull (sideways when paginated, down past the end when scrolling). */
    fun stretched(m: SheetMapping, flip: Boolean, pullX: Float, pullY: Float): SheetMapping {
        if (pullX == 0f && pullY <= 0f) return m
        val sx = if (flip) (pullX * pageRules.resist).coerceIn(-rules.stretchCap, rules.stretchCap) else 0f
        val sy = if (!flip && pullY > 0f) (pullY * pageRules.resist).coerceIn(0f, pageRules.maxStretch) else 0f
        return if (sx == 0f && sy == 0f) m else SheetMapping(m.scale, m.tx - sx, m.ty - sy)
    }

    /**
     * The hint said in the space the stretch opens: null when none shows (only an added page has one), else whether letting go
     * now adds the page ("Release to add a page") or not yet ("Pull to add a page").
     */
    fun hint(flip: Boolean, pullX: Float, pullY: Float, lastRow: Boolean): Boolean? {
        val shown = if (!flip) pullY > 0f else (lastRow && pullX > 0f)
        if (!shown) return null
        return if (!flip) pullY >= rules.verticalAdd else pullX >= rules.add
    }
}
