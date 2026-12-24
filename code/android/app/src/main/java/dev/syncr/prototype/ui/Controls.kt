package dev.syncr.prototype.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.MutableTransitionState
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.drag
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.disabled
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.setProgress
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupPositionProvider
import androidx.compose.ui.window.PopupProperties
import dev.syncr.prototype.ui.theme.Level
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.TouchTarget
import dev.syncr.prototype.ui.theme.raised
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.roundToInt

/* The app's own controls: drawn with the pen, 48dp targets, Motion timing. */

private val SwitchWidth = 38.dp
private val SwitchHeight = 22.dp
private val SwitchKnob = 12.dp
private val SwitchInset = 5.dp

/** What a finger that went down on a slider is doing. */
internal enum class SliderTouch { WAIT, TAP, SLIDE, LEAVE }

/**
 * [dx], [dy] from where it went down: a finger that leaves sideways slides, one that leaves up or down is the page's to
 * scroll, and one that lifts before either is a tap.
 */
internal fun sliderTouch(dx: Float, dy: Float, lifted: Boolean, slop: Float): SliderTouch = when {
    hypot(dx, dy) > slop -> if (abs(dx) > abs(dy)) SliderTouch.SLIDE else SliderTouch.LEAVE
    lifted -> SliderTouch.TAP
    else -> SliderTouch.WAIT
}

/**
 * A small drawn switch: the pen's line round a knob, filled and to the right when on, hollow and to the left when off.
 * It only draws; the row that holds it owns the toggling (and the Switch role).
 */
@Composable
fun SyncrSwitch(checked: Boolean, modifier: Modifier = Modifier) {
    val c = Syncr.colors
    val x by animateDpAsState(if (checked) SwitchWidth - SwitchKnob - SwitchInset else SwitchInset, Motion.quick(Syncr.reducedMotion), label = "knob")
    Box(modifier.size(SwitchWidth, SwitchHeight).penEdge(Edge.LINE, if (checked) c.ink else c.muted)) {
        Box(Modifier.offset(x, SwitchInset).size(SwitchKnob)
            .then(if (checked) Modifier.background(c.ink, CircleShape) else Modifier.border(1.4.dp, c.muted, CircleShape)))
    }
}

/**
 * A 0..1 slider: the part behind the knob is a drawn line, the part ahead is dots. The whole 48 dp row takes a tap or
 * a sideways drag; [onFinished] runs once the finger lifts from either. [label] and [state] are spoken, and the slider can be nudged by
 * accessibility actions.
 */
@Composable
fun SyncrSlider(value: Float, onChange: (Float) -> Unit, label: String, state: String, modifier: Modifier = Modifier,
    onFinished: (() -> Unit)? = null) {
    val c = Syncr.colors
    val v = value.coerceIn(0f, 1f)
    val change by rememberUpdatedState(onChange)
    val finished by rememberUpdatedState(onFinished)
    val thumb = with(LocalDensity.current) { (SwitchKnob + 2.dp).toPx() }
    Box(modifier.fillMaxWidth().height(TouchTarget)
        .pointerInput(Unit) {
            awaitEachGesture {
                val down = awaitFirstDown()
                val span = (size.width - thumb).coerceAtLeast(1f)
                fun at(x: Float) = ((x - thumb / 2) / span).coerceIn(0f, 1f)
                // Nothing changes until the finger has shown what it is doing.
                while (true) {
                    val move = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: return@awaitEachGesture
                    if (move.isConsumed) return@awaitEachGesture  // the page took it
                    val by = move.position - down.position
                    val touch = sliderTouch(by.x, by.y, !move.pressed, viewConfiguration.touchSlop)
                    if (touch == SliderTouch.WAIT) continue
                    if (touch == SliderTouch.LEAVE) return@awaitEachGesture
                    move.consume()
                    change(at(move.position.x))
                    if (touch == SliderTouch.SLIDE) drag(down.id) { next -> change(at(next.position.x)); next.consume() }
                    break
                }
                finished?.invoke()
            }
        }
        .semantics {
            contentDescription = label; stateDescription = state
            progressBarRangeInfo = ProgressBarRangeInfo(v, 0f..1f)
            setProgress { target -> change(target.coerceIn(0f, 1f)); finished?.invoke(); true }
        }
        .drawBehind {
            val cy = size.height / 2
            val x = thumb / 2 + (size.width - thumb) * v
            val width = 1.7.dp.toPx()
            drawPath(Path().apply { moveTo(2.dp.toPx(), cy + 0.4.dp.toPx()); quadraticTo(x / 2, cy - 1.2.dp.toPx(), x, cy) },
                c.ink, style = Stroke(width, cap = StrokeCap.Round))
            val ahead = x + 11.dp.toPx()
            if (ahead < size.width - width) drawLine(c.muted, Offset(ahead, cy), Offset(size.width - width, cy), width, StrokeCap.Round,
                PathEffect.dashPathEffect(floatArrayOf(0.01f, 4.4.dp.toPx())))
            drawCircle(c.ink, SwitchKnob.toPx() / 2, Offset(x, cy))
        })
}

/**
 * A text field: [surface1] ground with a hairline, an ink 1 dp line on focus, the app's type and an accent caret.
 * [label] sits above the field in the label style; [error] replaces [hint] under it.
 */
@Composable
fun SyncrTextField(value: TextFieldValue, onChange: (TextFieldValue) -> Unit, modifier: Modifier = Modifier,
    label: String? = null, placeholder: String? = null, hint: String? = null, error: String? = null, enabled: Boolean = true,
    singleLine: Boolean = false, minLines: Int = 1, textStyle: TextStyle = Syncr.type.body,
    keyboardOptions: KeyboardOptions = KeyboardOptions.Default, keyboardActions: KeyboardActions = KeyboardActions.Default) {
    val c = Syncr.colors
    val source = remember { MutableInteractionSource() }
    val focused by source.collectIsFocusedAsState()
    val shape = Radius.m
    Column(modifier) {
        if (label != null) Label(label, Modifier.padding(bottom = Space.xs))
        BasicTextField(value, onChange, Modifier.fillMaxWidth().heightIn(min = TouchTarget)
            .background(c.surface1, shape)
            .border(1.dp, if (error != null) c.destructive else if (focused) c.ink else c.dots, shape)
            .padding(horizontal = Space.m, vertical = Space.m),
            enabled = enabled, singleLine = singleLine, minLines = minLines,
            textStyle = textStyle.copy(color = if (enabled) c.ink else c.muted),
            cursorBrush = SolidColor(c.accent), keyboardOptions = keyboardOptions, keyboardActions = keyboardActions,
            interactionSource = source,
            decorationBox = { inner ->
                Box(contentAlignment = Alignment.CenterStart) {
                    if (value.text.isEmpty() && placeholder != null) Text(placeholder, style = textStyle, color = c.faint)
                    inner()
                }
            })
        val note = error ?: hint
        if (note != null) Text(note, style = Syncr.type.caption, color = if (error != null) c.destructive else c.muted,
            modifier = Modifier.padding(top = Space.xs))
    }
}

/** [SyncrTextField] over a plain string. */
@Composable
fun SyncrTextField(value: String, onChange: (String) -> Unit, modifier: Modifier = Modifier, label: String? = null,
    placeholder: String? = null, hint: String? = null, error: String? = null, enabled: Boolean = true, singleLine: Boolean = false,
    minLines: Int = 1, textStyle: TextStyle = Syncr.type.body, keyboardOptions: KeyboardOptions = KeyboardOptions.Default,
    keyboardActions: KeyboardActions = KeyboardActions.Default) {
    // Keep the selection and composition across recompositions; only a changed string resets them.
    var held by remember { androidx.compose.runtime.mutableStateOf(TextFieldValue(value)) }
    if (held.text != value) held = TextFieldValue(value, androidx.compose.ui.text.TextRange(value.length))
    SyncrTextField(held, { held = it; if (it.text != value) onChange(it.text) }, modifier, label, placeholder, hint, error, enabled,
        singleLine, minLines, textStyle, keyboardOptions, keyboardActions)
}

/** Opens below its anchor, flips above when it would leave the window, and stays inside the window's sides. */
private class MenuPosition(private val gap: Int) : PopupPositionProvider {
    override fun calculatePosition(anchorBounds: IntRect, windowSize: IntSize, layoutDirection: LayoutDirection, popupContentSize: IntSize): IntOffset {
        val x = anchorBounds.left.coerceIn(gap, (windowSize.width - popupContentSize.width - gap).coerceAtLeast(gap))
        val below = anchorBounds.bottom + gap
        val y = if (below + popupContentSize.height <= windowSize.height - gap) below
        else (anchorBounds.top - gap - popupContentSize.height).coerceAtLeast(gap)
        return IntOffset(x, y)
    }
}

/**
 * A popover menu on [surface3]: it opens under the composable it sits in, with the slash menu's row style
 * ([MenuItem]), and comes and goes behind a soft front ([Motion.DISSOLVE_MS]). It stays composed while it leaves.
 */
@Composable
fun SyncrMenu(expanded: Boolean, onDismiss: () -> Unit, modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    val reduced = Syncr.reducedMotion
    var present by remember { androidx.compose.runtime.mutableStateOf(expanded) }
    val progress = remember { androidx.compose.animation.core.Animatable(if (expanded) 1f else 0f) }
    androidx.compose.runtime.LaunchedEffect(expanded, reduced) {
        if (expanded) present = true
        val target = if (expanded) 1f else 0f
        if (reduced) progress.snapTo(target) else progress.animateTo(target, Motion.dissolve())
        if (!expanded) present = false
    }
    val gap = with(LocalDensity.current) { 4.dp.roundToPx() }
    if (present) {
        Popup(MenuPosition(gap), onDismissRequest = onDismiss, properties = PopupProperties(focusable = true)) {
            Column(modifier.padding(8.dp).sizeIn(minWidth = 200.dp, maxWidth = 280.dp).dissolve { progress.value }.raised(Level.THREE, Radius.m)
                .padding(vertical = Space.xs).verticalScroll(rememberScrollState()), content = content)
        }
    }
}

/** One row of a [SyncrMenu]: an optional icon, a title, 48 dp tall; destructive rows read in the destructive colour. */
@Composable
fun MenuItem(title: String, onClick: () -> Unit, icon: PenArt? = null, enabled: Boolean = true, tone: ActionTone = ActionTone.DEFAULT) {
    val c = Syncr.colors
    val colour = when {
        !enabled -> c.faint
        tone == ActionTone.DESTRUCTIVE -> c.destructive
        else -> c.ink
    }
    Row(Modifier.fillMaxWidth().heightIn(min = TouchTarget).clip(Radius.s).pressSonar(Radius.s, enabled = enabled).clickable(enabled = enabled, role = Role.Button, onClick = onClick)
        .padding(horizontal = Space.l), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.m)) {
        if (icon != null) SyncrIcon(icon, colour, size = 20.dp)
        Text(title, style = Syncr.type.body, color = colour, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}
