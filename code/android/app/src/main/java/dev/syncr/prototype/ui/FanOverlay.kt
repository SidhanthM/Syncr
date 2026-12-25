package dev.syncr.prototype.ui

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.clickable
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupPositionProvider
import androidx.compose.ui.window.PopupProperties
import dev.syncr.prototype.notes.Fan
import dev.syncr.prototype.notes.openIn
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Syncr
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.math.roundToInt

/** One option of a fan: its word (also what TalkBack says), its tone, and its glyph drawn in the colour it is given, 24 dp. */
internal class FanItem(val label: String, val tone: ActionTone = ActionTone.DEFAULT, val glyph: @Composable (Color) -> Unit)

/**
 * A 44 dp disc and word per item at its [layout] slot, plus optional [centre]; [shown] 0..1. [aimed] swells with a ring.
 * Without [onPick] it takes no input. Pen and animation state is read only in layout and draw.
 */
@Composable
internal fun FanOverlay(items: List<FanItem>, centre: FanItem?, layout: () -> Fan.Layout?, aimed: () -> Int, shown: () -> Float,
    onPick: ((Int) -> Unit)? = null) {
    val from = { layout()?.let { Offset(it.x, it.y) } }
    Box(Modifier.fillMaxSize()) {
        items.forEachIndexed { i, item ->
            FanDisc(item, { aimed() == i }, shown, { layout()?.slots?.getOrNull(i)?.let { Offset(it.x, it.y) } }, from, onPick?.let { f -> { f(i) } })
        }
        if (centre != null) FanDisc(centre, { aimed() < 0 }, shown, from, from, null)
    }
}

@Composable
private fun FanDisc(item: FanItem, aimed: () -> Boolean, shown: () -> Float, at: () -> Offset?, from: () -> Offset?, onClick: (() -> Unit)?) {
    val c = Syncr.colors
    val lit by animateFloatAsState(if (aimed()) 1f else 0f, Motion.fan(Syncr.reducedMotion), label = "fan aim")
    val colour = if (item.tone == ActionTone.DESTRUCTIVE) c.destructive else c.ink
    val density = LocalDensity.current
    val half = with(density) { 36.dp.toPx() }
    val top = with(density) { 22.dp.toPx() }
    val ring = with(density) { 2.dp.toPx() }
    Column(Modifier
        .offset { val p = at() ?: Offset.Zero; IntOffset((p.x - half).roundToInt(), (p.y - top).roundToInt()) }
        .width(72.dp)
        .graphicsLayer {
            val k = shown()
            alpha = k
            val s = 0.6f + 0.4f * k
            scaleX = s; scaleY = s
            val p = at(); val o = from()
            if (p != null && o != null) { translationX = (1f - k) * (o.x - p.x); translationY = (1f - k) * (o.y - p.y) }
        }
        .semantics(mergeDescendants = true) { contentDescription = item.label }
        .then(if (onClick == null) Modifier else Modifier.clickable(remember { MutableInteractionSource() }, null, role = Role.Button, onClick = onClick)),
        horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.size(44.dp)
            .graphicsLayer { val s = 1f + 0.25f * lit; scaleX = s; scaleY = s }
            .background(c.surface3, CircleShape).border(1.dp, c.lineStrong, CircleShape)
            .drawBehind { drawCircle(c.accent, size.minDimension / 2 - ring / 2, style = Stroke(ring), alpha = lit) },
            contentAlignment = Alignment.Center) { item.glyph(colour) }
        Text(item.label, style = Syncr.type.caption, color = colour, textAlign = TextAlign.Center, maxLines = 1,
            modifier = Modifier.padding(top = 4.dp).graphicsLayer { alpha = 0.65f + 0.35f * lit })
    }
}

/** A note's fan while held or open: its point and aimed disc. [fanHold] sets it, [FanPopup] shows it; [lay] places options. */
@Stable
internal class FanHold(private val lay: (at: Offset, count: Int) -> Fan.Layout) {
    /** How many options it will have; the screen sets this before it can open. */
    var count = 0
    var layout by mutableStateOf<Fan.Layout?>(null)
        private set
    var aimed by mutableIntStateOf(-1)
        private set

    val open get() = layout != null

    /** The hold is about to complete: the popup's window is made now, empty, so the fan's first frame is not spent making it. */
    var warm by mutableStateOf(false)
        private set
    fun warmUp() { warm = true }

    /** Opens round [at] (window pixels), turning to stay inside the window. */
    fun show(at: Offset) {
        layout = lay(at, count)
        aimed = -1
    }

    fun aim(at: Offset) { aimed = layout?.aim(at.x, at.y) ?: -1 }
    fun close() { layout = null; aimed = -1; warm = false }

    /** Lifted on a disc: closes and returns it. In the middle: stays open (-1). Cancelled: closes, does nothing. */
    fun lift(cancelled: Boolean): Int {
        val picked = if (cancelled) -1 else aimed
        if (cancelled || picked >= 0) close()
        return picked
    }
}

@Composable
internal fun rememberFanHold(count: Int): FanHold {
    val view = LocalView.current
    val density = LocalDensity.current.density
    return remember(view, density) { val fan = Fan(density); FanHold { at, n -> fan.openIn(view.rootView, at.x, at.y, n) } }.also { it.count = count }
}

/**
 * A still hold of [Motion.FAN_HOLD_MS] opens the fan; earlier scroll or tap passes below. Then slide and lift on a disc
 * ([onRelease]); middle stays open, cancel closes. Once open the touch is only this modifier's. Put it above the item's click
 * handling.
 */
@Composable
internal fun Modifier.fanHold(hold: FanHold, enabled: Boolean, onRelease: (Int) -> Unit): Modifier {
    val release by rememberUpdatedState(onRelease)
    val coords = remember { arrayOfNulls<LayoutCoordinates>(1) }
    return this.onGloballyPositioned { coords[0] = it }.pointerInput(enabled, hold) {
        if (!enabled) return@pointerInput
        val slop = viewConfiguration.touchSlop
        awaitEachGesture {
            // Initial pass and unconsumed or not: the item's own clickable, inside this, takes the down in the Main pass and would hide it.
            val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
            var left = false
            withTimeoutOrNull(Motion.FAN_HOLD_MS - Motion.FAN_WARM_MS) {
                while (!left) {
                    val c = awaitPointerEvent(PointerEventPass.Initial).changes.firstOrNull { it.id == down.id }
                    left = c == null || c.isConsumed || !c.pressed || (c.position - down.position).getDistance() > slop
                }
            }
            if (!left) {
                hold.warmUp()
                withTimeoutOrNull(Motion.FAN_WARM_MS) {
                    while (!left) {
                        val c = awaitPointerEvent(PointerEventPass.Initial).changes.firstOrNull { it.id == down.id }
                        left = c == null || c.isConsumed || !c.pressed || (c.position - down.position).getDistance() > slop
                    }
                }
            }
            val to = coords[0]
            if (left || to == null || !to.isAttached) { if (hold.warm && !hold.open) hold.close(); return@awaitEachGesture }
            hold.show(to.localToWindow(down.position))
            while (true) {
                val c = awaitPointerEvent(PointerEventPass.Initial).changes.firstOrNull { it.id == down.id } ?: break
                // Compose delivers a cancel as an already consumed lift, so read that before consuming.
                val cancelled = c.isConsumed
                c.consume()
                if (!c.pressed) { hold.lift(cancelled = cancelled).let { if (it >= 0) release(it) }; break }
                hold.aim(to.localToWindow(c.position))
            }
        }
    }
}

/** The popup's window is the whole window, so the fan's points (window pixels) are the popup's own. */
private object WholeWindow : PopupPositionProvider {
    override fun calculatePosition(anchorBounds: IntRect, windowSize: IntSize, layoutDirection: LayoutDirection, popupContentSize: IntSize) = IntOffset.Zero
}

/** [hold]'s fan, open while [FanHold.layout] is set. Tapping a disc picks it after closing; elsewhere or Back closes. */
@Composable
internal fun FanPopup(hold: FanHold, items: List<FanItem>, onPick: (Int) -> Unit) {
    if (!hold.open && !hold.warm) return
    val open = hold.open
    // Warm: full-size, empty, unfocusable window; the finger stays with its original window. No resize on open.
    Popup(WholeWindow, onDismissRequest = hold::close, properties = PopupProperties(focusable = open, clippingEnabled = false)) {
        val reduced = Syncr.reducedMotion
        val shown = remember { Animatable(if (reduced) 1f else 0f) }
        LaunchedEffect(open) { if (open) shown.animateTo(1f, Motion.fan(reduced)) }
        if (open) Box(Modifier.fillMaxSize().pointerInput(Unit) { detectTapGestures { hold.close() } }) {
            FanOverlay(items, null, { hold.layout }, { hold.aimed }, { shown.value }) { i -> hold.close(); onPick(i) }
        } else Box(Modifier.fillMaxSize())
    }
}
