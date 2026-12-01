package dev.syncr.prototype.ui.theme

import android.content.Context
import android.provider.Settings
import androidx.compose.animation.EnterTransition
import androidx.compose.animation.ExitTransition
import androidx.compose.animation.core.FiniteAnimationSpec
import androidx.compose.animation.core.InfiniteRepeatableSpec
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.LinearOutSlowInEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.snap
import androidx.compose.animation.scaleIn
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.core.CubicBezierEasing
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.ui.unit.IntSize

/**
 * One motion vocabulary (the Mac's `Motion` in Dither.swift has the same names). Calm: nothing moves at rest, motion only
 * answers the user, every change runs 150 to 280 ms on [EASE_OUT] (no springs, no bounce), appearing and leaving is the
 * stipple dissolve, line art is revealed once by drawing it on, and nothing here loops except the waiting band while the
 * companion works. With reduced motion ([Syncr.reducedMotion]) changes are instant or a short crossfade.
 */
object Motion {
    // ---- The table: three durations and one easing. ----
    /** A press, a hover, a menu: the quickest thing that still reads as an answer. */
    const val QUICK_MS = 150
    /** Things appearing or leaving in place: banners, the sticky title, panels. */
    const val STANDARD_MS = 220
    /** Shape changes and line art being drawn on: the slowest ordinary motion. */
    const val SLOW_MS = 280
    /** Ease-out: starts fast, settles gently. The only easing. */
    val EASE_OUT = CubicBezierEasing(0.2f, 0f, 0f, 1f)

    // ---- Names for what uses them. ----
    /** Fades for things appearing in place (banners, options). */
    const val FADE_MS = QUICK_MS
    /** The stipple dissolve of anything the owner's own actions bring in or send away (sticky title, menus). */
    const val DISSOLVE_MS = STANDARD_MS
    /** A one-shot hand-drawn reveal: an outline drawing itself on. */
    const val DRAW_ON_MS = SLOW_MS
    // The companion's stipple (editor-v2 §8), the Mac's `Motion` values. Only what the companion makes uses it; the owner's own
    // menus, toolbar and typing use [MENU_MS] or nothing.
    /** A companion card, picture or answer dissolving in from its top edge down. */
    const val REVEAL_MS = 420
    /** The same dissolve run backwards when something is dismissed, replaced or undone: two thirds of the time. */
    const val LEAVE_MS = REVEAL_MS * 2 / 3
    /** One loop of the waiting band across placeholder lines. */
    const val DRIFT_MS = 1500
    /** A dissolve does not start on the page while the pen is down or was active this recently. */
    const val PEN_QUIET_MS = 150L
    /** Images a dissolve steps through. */
    const val STIPPLE_FRAMES = 14
    /** A stipple cell, in dp, on every screen and at every zoom. */
    const val STIPPLE_CELL_DP = 3f

    /** The sticky title band dissolving in or out. */
    const val TITLE_MS = DISSOLVE_MS

    /** The slash menu and other plain panels of the owner's own actions (menus dissolve on [DISSOLVE_MS]). */
    const val MENU_MS = QUICK_MS
    /** Reduced-motion crossfade. */
    const val REDUCED_MS = 120

    /** Shape changes: the bubble's morph and the options tray. */
    fun <T> shape(): FiniteAnimationSpec<T> = tween(SLOW_MS, easing = EASE_OUT)
    /** Size changes that should feel quicker than the morph (collapsing a tray). */
    fun <T> quick(): FiniteAnimationSpec<T> = tween(QUICK_MS, easing = EASE_OUT)
    /** The dragged bubble coming to rest after a fling: it decelerates and stops, with no overshoot. */
    fun <T> settle(): FiniteAnimationSpec<T> = tween(SLOW_MS, easing = EASE_OUT)
    /** A one-shot draw-on of line art (path trim 0 to 1). */
    fun <T> drawOn(): FiniteAnimationSpec<T> = tween(DRAW_ON_MS, easing = EASE_OUT)
    /** The sticky title and menus dissolving: progress 0 to 1 on a straight line (the stipple steps are the easing). */
    fun <T> dissolve(): FiniteAnimationSpec<T> = tween(DISSOLVE_MS, easing = LinearEasing)

    /** [shape] and [quick] with animations off: the value just changes. */
    fun <T> shape(reduced: Boolean): FiniteAnimationSpec<T> = if (reduced) snap() else shape()
    fun <T> quick(reduced: Boolean): FiniteAnimationSpec<T> = if (reduced) snap() else quick()

    /** The press fill arriving under a finger (quick) and leaving it (a fade). */
    fun <T> press(down: Boolean, reduced: Boolean = false): FiniteAnimationSpec<T> = tween(if (reduced) REDUCED_MS else if (down) MENU_MS else FADE_MS, easing = EASE_OUT)

    /** A plain fade, [FADE_MS] (or [REDUCED_MS] with animations off), for things appearing or leaving in place. */
    fun <T> fade(reduced: Boolean = false): FiniteAnimationSpec<T> = tween(if (reduced) REDUCED_MS else FADE_MS, easing = EASE_OUT)
    /** The owner's own panels (menus, popovers, the slash menu, the editor toolbar): a fade of [MENU_MS]. */
    fun <T> menu(reduced: Boolean = false): FiniteAnimationSpec<T> = tween(if (reduced) REDUCED_MS else MENU_MS, easing = EASE_OUT)
    fun menuIn(reduced: Boolean = false): EnterTransition = fadeIn(menu(reduced))
    fun menuOut(reduced: Boolean = false): ExitTransition = fadeOut(menu(reduced))
    fun fadeInOnly(reduced: Boolean = false): EnterTransition = fadeIn(fade(reduced))
    fun fadeOutOnly(reduced: Boolean = false): ExitTransition = fadeOut(fade(reduced))
    /** A dialog: the menu fade and a slight scale up from 0.96. With animations off, the fade alone. */
    fun dialogIn(reduced: Boolean = false): EnterTransition =
        if (reduced) menuIn(true) else fadeIn(menu()) + scaleIn(shape(), initialScale = 0.96f)
    /** A page of a sheet (Settings) arriving from the right, and the page below leaving to the left. */
    fun pageIn(reduced: Boolean, back: Boolean): EnterTransition =
        if (reduced) fadeIn(menu(true)) else slideInHorizontally(shape()) { if (back) -it / 4 else it } + fadeIn(menu())
    fun pageOut(reduced: Boolean, back: Boolean): ExitTransition =
        if (reduced) fadeOut(menu(true)) else slideOutHorizontally(shape()) { if (back) it else -it / 4 } + fadeOut(menu())
    /** The companion's dissolve, run on a straight line over [ms]. */
    fun <T> linear(ms: Int): FiniteAnimationSpec<T> = tween(ms, easing = LinearEasing)
    /** The waiting band's loop. */
    fun <T> drift(): InfiniteRepeatableSpec<T> = infiniteRepeatable(tween(DRIFT_MS, easing = LinearEasing), RepeatMode.Restart)
    /** The saving ring's pulse: [halfMs] each way. */
    fun <T> pulse(halfMs: Int): InfiniteRepeatableSpec<T> = infiniteRepeatable(tween(halfMs, easing = FastOutSlowInEasing), RepeatMode.Reverse)

    /** A pen head drawing itself on, once: [PEN_DRAW_MS], ease-out. */
    const val PEN_DRAW_MS = 260
    fun <T> penDraw(): FiniteAnimationSpec<T> = tween(PEN_DRAW_MS, easing = LinearOutSlowInEasing)
    /** The ink picker's stipple dissolve in and out (a straight line through the dissolve's own steps). */
    const val PICKER_IN_MS = 240
    const val PICKER_OUT_MS = 180
    fun <T> pickerIn(): FiniteAnimationSpec<T> = linear(PICKER_IN_MS)
    fun <T> pickerOut(): FiniteAnimationSpec<T> = linear(PICKER_OUT_MS)

    // ---- Ink and grain (flow-v1 A): lines are written, surfaces are grain. ----
    /** A line being written, strand by strand: the pen draw. */
    const val WRITE_MS = PEN_DRAW_MS
    /** A surface arriving or leaving as grain. */
    const val GRAIN_MS = STANDARD_MS
    /** An outline with a fill written in: the line leads, the grain starts at [WRITTEN_GRAIN_START] of the time. */
    const val WRITTEN_IN_MS = SLOW_MS
    const val WRITTEN_GRAIN_START = 0.35f
    /** A screen's first entrance: each item starts [STAGGER_MS] after the one before, the whole entrance ends within [ENTRANCE_CAP_MS]. */
    const val STAGGER_MS = 28
    const val ENTRANCE_CAP_MS = 420
    /** The latest an item of a first entrance may start, so the last one finishes inside the cap. */
    const val STAGGER_LAST_START_MS = ENTRANCE_CAP_MS - WRITTEN_IN_MS
    /** The grain under a finger: spreads over [PRESS_MS], reaches [PRESS_DENSITY] of the cells, and is gone [PRESS_MS] after release. */
    const val PRESS_MS = QUICK_MS
    const val PRESS_DENSITY = 0.04
    /** A touch that turns into a scroll before this has not pressed anything: no grain yet. */
    const val PRESS_HOLD_MS = 40L
    /** Where the item of a first entrance starts, in milliseconds after the screen: [index] in reading order. */
    fun staggerMs(index: Int): Int = minOf(index.coerceAtLeast(0) * STAGGER_MS, STAGGER_LAST_START_MS)

    /** A front's position easing from 0 to 1 (the grain frames themselves stay stepped: that is the look). */
    fun <T> front(ms: Int): FiniteAnimationSpec<T> = tween(ms, easing = EASE_OUT)
    fun <T> written(reduced: Boolean = false): FiniteAnimationSpec<T> = if (reduced) tween(REDUCED_MS, easing = EASE_OUT) else tween(WRITE_MS, easing = EASE_OUT)
    fun <T> grain(reduced: Boolean = false): FiniteAnimationSpec<T> = if (reduced) tween(REDUCED_MS, easing = EASE_OUT) else front(GRAIN_MS)
    fun <T> writtenIn(reduced: Boolean = false, delayMs: Int = 0): FiniteAnimationSpec<T> =
        if (reduced) tween(REDUCED_MS, easing = EASE_OUT) else tween(WRITTEN_IN_MS, delayMillis = delayMs, easing = EASE_OUT)
    fun <T> pressGrain(): FiniteAnimationSpec<T> = front(PRESS_MS)
    /** An editor opening from the card that was tapped, and going back to it: the grain front crossing the screen. */
    const val OPEN_MS = SLOW_MS
    fun <T> open(): FiniteAnimationSpec<T> = front(OPEN_MS)

    /** The S Pen tool wheel appearing and closing, and a spoke swelling under aim. */
    const val WHEEL_IN_MS = 90
    const val WHEEL_OUT_MS = 110
    fun <T> wheel(open: Boolean): FiniteAnimationSpec<T> = tween(if (open) WHEEL_IN_MS else WHEEL_OUT_MS, easing = FastOutSlowInEasing)
    fun <T> wheelAim(reduced: Boolean): FiniteAnimationSpec<T> = if (reduced) snap() else tween(WHEEL_IN_MS, easing = FastOutSlowInEasing)

    /** Something growing into a column (a banner); reduced motion just fades. */
    fun appear(reduced: Boolean): EnterTransition =
        if (reduced) fadeIn(menu(true))
        else expandVertically(shape<IntSize>()) + fadeIn(tween(FADE_MS, delayMillis = 40, easing = EASE_OUT))

    fun disappear(reduced: Boolean): ExitTransition =
        if (reduced) fadeOut(tween(REDUCED_MS, easing = EASE_OUT))
        else shrinkVertically(quick<IntSize>()) + fadeOut(tween(FADE_MS / 2, easing = EASE_OUT))

    /** "Remove animations" sets the animator duration scale to 0; honour it as reduced motion. */
    fun reducedMotion(context: Context): Boolean =
        Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
}
