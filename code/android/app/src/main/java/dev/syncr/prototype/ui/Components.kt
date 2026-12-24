package dev.syncr.prototype.ui

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.foundation.background
import androidx.compose.foundation.LocalIndication
import androidx.compose.foundation.clickable
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.TouchTarget

/** Small quiet label, sentence case. */
@Composable
fun Label(text: String, modifier: Modifier = Modifier, color: Color = Syncr.colors.muted) {
    Text(text, modifier, color = color, style = Syncr.type.label)
}

/** A section heading inside a sheet; announced as a heading. */
@Composable
fun SectionLabel(text: String, modifier: Modifier = Modifier) {
    Label(text, modifier.semantics { heading() }.padding(top = Space.xl, bottom = Space.s))
}

/** A full-width 1dp rule in the line colour. */
@Composable
fun Hairline(modifier: Modifier = Modifier, color: Color = Syncr.colors.dots) {
    Box(modifier.fillMaxWidth().height(1.dp).background(color))
}

/** How strongly a [TextAction] speaks. */
enum class ActionTone { DEFAULT, DESTRUCTIVE }

/** Every worded button: the drawn pill in a 48dp touch box. Pressed, its dots close into a line. */
@Composable
private fun EdgeButton(text: String, edge: Edge, onClick: () -> Unit, modifier: Modifier, enabled: Boolean = true,
    tone: ActionTone = ActionTone.DEFAULT, description: String? = null, maxLines: Int = 1) {
    val act = rememberDialogAction(onClick)
    val press = remember { MutableInteractionSource() }
    Box(modifier.clickable(interactionSource = press, indication = null, enabled = enabled, role = Role.Button, onClick = act)
        .then(if (description != null) Modifier.semantics { contentDescription = description } else Modifier)
        .touchRoom(), contentAlignment = Alignment.Center) {
        EdgePill(text, edge, press, enabled, tone, maxLines, main = edge == Edge.LINE)
    }
}

/** The room round a drawn pill that makes it 48dp to touch and parts it from its neighbour. */
@Composable
private fun Modifier.touchRoom(): Modifier = padding(horizontal = Space.xs, vertical = (TouchTarget - LocalEdgeSize.current.height) / 2)

@Composable
private fun EdgePill(text: String, edge: Edge, press: MutableInteractionSource, enabled: Boolean, tone: ActionTone,
    maxLines: Int, main: Boolean, color: Color = Syncr.colors.ink) {
    val c = Syncr.colors
    val size = LocalEdgeSize.current
    val pressed by press.collectIsPressedAsState()
    val reduced = Syncr.reducedMotion
    val closed by animateFloatAsState(if (pressed) 1f else 0f, if (reduced) snap() else Motion.press(pressed, false), label = "edge")
    val red = tone == ActionTone.DESTRUCTIVE
    val ring = (if (red) c.destructive else if (edge == Edge.LINE) c.ink else c.muted).let { if (enabled) it else it.copy(alpha = 0.45f) }
    // The press fill belongs to the drawn pill, not the touch box round it.
    Box(Modifier.heightIn(min = size.height).penEdge(edge, ring) { closed }.clip(Radius.pill).indication(press, LocalIndication.current)
        .padding(horizontal = size.side), contentAlignment = Alignment.Center) {
        Text(text, style = Syncr.type.label.copy(fontSize = size.text, fontWeight = if (main) FontWeight.SemiBold else FontWeight.Normal),
            color = if (!enabled) c.faint else if (red) c.destructive else color, maxLines = maxLines, overflow = TextOverflow.Ellipsis,
            textAlign = TextAlign.Center)
    }
}

/** A button: its words in a dotted edge. Disabled ones stay legible. */
@Composable
fun TextAction(text: String, onClick: () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true,
    tone: ActionTone = ActionTone.DEFAULT, description: String? = null, maxLines: Int = 1) =
    EdgeButton(text, Edge.DOTS, onClick, modifier, enabled, tone, description, maxLines)

/** The one you probably want, in the pen's line: at most one in a group. Red when it takes something away. */
@Composable
fun PrimaryAction(text: String, enabled: Boolean = true, modifier: Modifier = Modifier, tone: ActionTone = ActionTone.DEFAULT,
    description: String? = null, onClick: () -> Unit) = EdgeButton(text, Edge.LINE, onClick, modifier, enabled, tone, description)

/** The same button as [TextAction], with its action last. */
@Composable
fun OutlinedAction(text: String, modifier: Modifier = Modifier, tone: ActionTone = ActionTone.DEFAULT, onClick: () -> Unit) =
    EdgeButton(text, Edge.DOTS, onClick, modifier, tone = tone)

/** A 48dp icon-only button; [label] is spoken. */
@Composable
fun IconAction(icon: PenArt, label: String, onClick: () -> Unit, modifier: Modifier = Modifier,
    enabled: Boolean = true, tint: Color = Syncr.colors.ink) {
    Box(modifier.size(TouchTarget).clip(Radius.pill)
        .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
        .semantics { contentDescription = label }, contentAlignment = Alignment.Center) {
        SyncrIcon(icon, if (enabled) tint else Syncr.colors.faint, size = 22.dp)
    }
}

/** A full-width tappable row for sheets: title, an optional detail line, and an optional leading icon. */
@Composable
fun MenuRow(title: String, subtitle: String? = null, enabled: Boolean = true, icon: PenArt? = null,
    tone: ActionTone = ActionTone.DEFAULT, onClick: () -> Unit) {
    val c = Syncr.colors
    val colour = when {
        !enabled -> c.faint
        tone == ActionTone.DESTRUCTIVE -> c.destructive
        else -> c.ink
    }
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).clip(Radius.s)
        .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
        .padding(vertical = Space.s), verticalAlignment = Alignment.CenterVertically) {
        if (icon != null) {
            SyncrIcon(icon, colour, size = 22.dp)
            Spacer(Modifier.width(Space.l))
        }
        Column(Modifier.weight(1f)) {
            Text(title, style = Syncr.type.body, color = colour)
            if (subtitle != null) Text(subtitle, style = Syncr.type.caption, color = if (enabled) c.muted else c.faint)
        }
    }
}

/**
 * A choice that stays chosen: the pen's line when it is. Unchosen, a lone one is a dotted button and one of a [grouped]
 * row is plain words, because the group has the dots.
 */
@Composable
fun Chip(text: String, selected: Boolean, modifier: Modifier = Modifier, description: String? = null, enabled: Boolean = true,
    grouped: Boolean = false, onClick: () -> Unit) {
    val c = Syncr.colors
    val press = remember { MutableInteractionSource() }
    Box(modifier.selectable(selected, interactionSource = press, indication = null, enabled = enabled,
            role = if (grouped) Role.RadioButton else Role.Tab, onClick = onClick)
        .then(if (description != null) Modifier.semantics { contentDescription = description } else Modifier)
        .then(if (grouped) Modifier.padding(vertical = (TouchTarget - LocalEdgeSize.current.height) / 2) else Modifier.touchRoom()),
        contentAlignment = Alignment.Center) {
        EdgePill(text, if (selected) Edge.LINE else if (grouped) Edge.NONE else Edge.DOTS, press, enabled, ActionTone.DEFAULT,
            maxLines = 1, main = false, color = if (grouped && !selected) c.muted else c.ink)
    }
}

/**
 * A calm empty state: a drawn picture written on once, one line saying what this place is for, and an optional hint.
 */
@Composable
fun EmptyState(glyph: PenArt, title: String, hint: String?, modifier: Modifier = Modifier) {
    val c = Syncr.colors
    Column(modifier.fillMaxWidth().padding(vertical = Space.xxl, horizontal = Space.l)
        .semantics(mergeDescendants = true) { },
        horizontalAlignment = Alignment.CenterHorizontally) {
        InkGlyph(glyph, c.ink, size = 88.dp, playKey = glyph, playOnFirst = true)
        Text(title, style = Syncr.type.title, color = c.ink, textAlign = TextAlign.Center,
            modifier = Modifier.padding(top = Space.m))
        if (hint != null) Text(hint, style = Syncr.type.caption, color = c.muted, textAlign = TextAlign.Center,
            modifier = Modifier.padding(top = Space.xs))
    }
}
