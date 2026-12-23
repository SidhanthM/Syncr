package dev.syncr.prototype.tablet

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.ui.MacLinkSection
import dev.syncr.prototype.ui.SyncrSheet
import dev.syncr.prototype.ui.TextAction
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.TouchTarget

/** What stands between the phone and the Mac, and the one thing to do about it, floating over the pad's top edge. */
@Composable
fun StreamPadStatus(state: StreamPadState, modifier: Modifier = Modifier, onAction: (StreamAction) -> Unit) {
    if (state.problem == null) return
    val c = Syncr.colors
    val shape = RoundedCornerShape(50)
    Row(modifier.widthIn(max = 620.dp).background(c.surface3, shape).border(1.dp, c.lineStrong, shape)
        .heightIn(min = TouchTarget).padding(start = Space.l, end = if (state.action != null) Space.xs else Space.l),
        verticalAlignment = Alignment.CenterVertically) {
        Text(state.message, Modifier.weight(1f, fill = false), style = Syncr.type.caption, color = c.muted)
        state.action?.let { action -> TextAction(action.label, { onAction(action) }) }
    }
}

@Composable
fun TabletMacLinkSettings(onDismiss: () -> Unit) {
    SyncrSheet(onDismiss, title = "Mac link") { MacLinkSection() }
}
