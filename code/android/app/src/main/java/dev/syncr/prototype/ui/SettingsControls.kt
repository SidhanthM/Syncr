package dev.syncr.prototype.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.sp
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.TouchTarget
import kotlin.math.roundToInt

/* The one page of Settings: a bit smaller than the rest of the app, rows still 48dp. */

internal val RowName = TextStyle(fontSize = 13.5.sp, lineHeight = 18.sp)
internal val RowHelp = TextStyle(fontSize = 11.sp, lineHeight = 15.sp)
internal val RowValue = TextStyle(fontSize = 12.5.sp, lineHeight = 17.sp)

private val RowGap = 10.dp
/** The room above and below the words of a row taller than [TouchTarget]. */
private val RowAir = 8.dp
/** A name longer than this may wrap to keep its control beside it; in sp, so large text moves the control under. */
private val NameAtLeast = 112.sp

/** Whether a control stands beside its name: the name keeps [least] px of its own, or all of it if it is shorter. */
internal fun fitsBeside(width: Int, control: Int, gap: Int, name: Int, least: Int) = control + gap + minOf(name, least) <= width

/** A row [touch] px high at least, with [air] above and below its words, or above them with the control under. */
internal fun rowHeight(words: Int, control: Int, beside: Boolean, touch: Int, air: Int) =
    maxOf(touch, if (beside) maxOf(words + 2 * air, control) else air + words + control)

/** One row: the name and its help line, and [control] on the same line, or under it when there is no room. */
@Composable
internal fun SettingLine(name: String, help: String?, modifier: Modifier = Modifier, control: @Composable () -> Unit = {}) {
    val c = Syncr.colors
    Layout(listOf<@Composable () -> Unit>({
        Column {
            Text(name, style = RowName, color = c.ink)
            if (help != null) Text(help, style = RowHelp, color = c.muted)
        }
    // A control under its name brings its own room below, so it is a touch high too.
    }, { Box(Modifier.heightIn(min = TouchTarget), contentAlignment = Alignment.CenterStart) { control() } }),
        modifier.fillMaxWidth()) { (names, controls), constraints ->
        val width = constraints.maxWidth
        val gap = RowGap.roundToPx()
        val end = controls.first().measure(Constraints(maxWidth = width))
        val beside = fitsBeside(width, end.width, gap, names.first().maxIntrinsicWidth(Constraints.Infinity), NameAtLeast.roundToPx())
        val text = names.first().measure(Constraints(maxWidth = if (beside) (width - end.width - gap).coerceAtLeast(0) else width))
        val air = RowAir.roundToPx()
        val height = rowHeight(text.height, end.height, beside, TouchTarget.roundToPx(), air)
        layout(width, height) {
            if (beside) {
                text.placeRelative(0, (height - text.height) / 2)
                end.placeRelative(width - end.width, (height - end.height) / 2)
            } else {
                text.placeRelative(0, air)
                end.placeRelative(0, air + text.height)
            }
        }
    }
}

/** A row that opens a list or a page: its value in plain words and a small arrow, no dots. */
@Composable
internal fun SettingsOpen(name: String, value: String?, help: String? = null, mark: Color? = null, onClick: () -> Unit) {
    val c = Syncr.colors
    SettingLine(name, help, Modifier.clip(Radius.s).clickable(role = Role.Button, onClick = onClick)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(7.dp)) {
            if (mark != null) Box(Modifier.size(7.dp).background(mark, CircleShape))
            if (value != null) Text(value, style = RowValue, color = c.muted, modifier = Modifier.weight(1f, fill = false))
            SyncrIcon(PenArtData.CHEVRON, c.muted, size = 14.dp)
        }
    }
}

/** Two or three short choices inside one dotted edge, the chosen one in the pen's line, and a line about it. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun <T> SettingsChips(title: String, options: List<T>, selected: T, label: (T) -> String, detail: (T) -> String? = { null },
    onSelect: (T) -> Unit) {
    SettingLine(title, detail(selected)) {
        CompositionLocalProvider(LocalEdgeSize provides PickButton) {
            // The edge is 3dp round the chosen pill, inside the 48dp the choices take.
            FlowRow(Modifier.penEdge(Edge.DOTS, Syncr.colors.muted, inset = (TouchTarget - PickButton.height) / 2 - 3.dp)
                .padding(horizontal = Space.xs).selectableGroup()) {
                options.forEach { option -> Chip(label(option), selected = option == selected, grouped = true) { onSelect(option) } }
            }
        }
    }
}

/** A titled group of selectable rows, announced as one group. */
@Composable
fun <T> SettingsChoices(title: String?, options: List<T>, selected: T, label: (T) -> String, detail: (T) -> String? = { null },
    enabled: (T) -> Boolean = { true }, onSelect: (T) -> Unit) {
    if (title != null) Label(title, Modifier.padding(top = Space.m))
    Column(Modifier.selectableGroup()) {
        options.forEach { option -> SettingsOption(label(option), option == selected, detail(option), enabled(option)) { onSelect(option) } }
    }
}

/** One selectable row; the whole row selects and the choice is marked by a small ink check at the right. */
@Composable
fun SettingsOption(label: String, selected: Boolean, detail: String? = null, enabled: Boolean = true, onClick: () -> Unit) {
    val c = Syncr.colors
    Row(Modifier.fillMaxWidth().heightIn(min = TouchTarget).clip(Radius.s)
        .selectable(selected = selected, enabled = enabled, role = Role.RadioButton, onClick = onClick)
        .padding(vertical = Space.xs), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f).padding(end = Space.m)) {
            Text(label, style = Syncr.type.body, color = if (enabled) c.ink else c.faint)
            if (detail != null) Text(detail, style = Syncr.type.caption, color = if (enabled) c.muted else c.faint)
        }
        if (selected) SyncrIcon(PenArtData.CHECK, if (enabled) c.ink else c.faint, size = 20.dp)
        else androidx.compose.foundation.layout.Spacer(Modifier.size(20.dp))
    }
}

/** A labelled on/off row; the whole row toggles. The word beside the switch says which way it is. */
@Composable
fun SettingsSwitch(label: String, detail: String?, checked: Boolean, onChange: (Boolean) -> Unit) {
    SettingLine(label, detail, Modifier.clip(Radius.s).toggleable(checked, role = Role.Switch, onValueChange = onChange)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(RowGap)) {
            // Spoken by the switch's own state.
            Text(if (checked) "On" else "Off", style = RowValue, color = Syncr.colors.muted, modifier = Modifier.clearAndSetSemantics { })
            SyncrSwitch(checked)
        }
    }
}

/** A 0..1 slider with words at each end and no number; [valueText] is only spoken. [onFinished] runs once the finger lifts. */
@Composable
fun SettingsSlider(label: String, value: Float, low: String, high: String, valueText: String? = null,
    onFinished: (() -> Unit)? = null, onChange: (Float) -> Unit) {
    val c = Syncr.colors
    SettingLine(label, null) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.s)) {
            Text(low, style = RowHelp, color = c.muted)
            SyncrSlider(value, onChange, label, valueText ?: "${(value.coerceIn(0f, 1f) * 100).roundToInt()} percent",
                Modifier.width(112.dp), onFinished)
            Text(high, style = RowHelp, color = c.muted)
        }
    }
}
