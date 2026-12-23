package dev.syncr.prototype.tablet

import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import dev.syncr.prototype.ui.MenuRow
import dev.syncr.prototype.ui.SettingsSlider
import dev.syncr.prototype.ui.theme.Syncr
import java.util.Locale
import kotlin.math.roundToInt

/** The Trackpad's controls, in the pad's sheet and in Settings. The accelerations and the reset open under "More". */
@Composable
fun TrackpadControls(value: TrackpadTuning, onChange: (TrackpadTuning) -> Unit, trailMs: Long, onTrail: (Long) -> Unit) {
    var draft by remember(value) { mutableStateOf(value.normalized()) }
    var trail by remember(trailMs) { mutableFloatStateOf(trailMs.toFloat()) }
    var more by rememberSaveable { mutableStateOf(false) }
    val span = TabletSettings.TRAIL_MAX_MS - TabletSettings.TRAIL_MIN_MS
    SettingsSlider("Pointer speed", TrackpadTuning.POINTER_SPEED.fraction(draft.pointerSpeed), "Slow", "Fast",
        valueText = multiplier(draft.pointerSpeed), onFinished = { onChange(draft) }) { fraction ->
        draft = draft.copy(pointerSpeed = TrackpadTuning.POINTER_SPEED.at(fraction))
    }
    SettingsSlider("Scroll speed", TrackpadTuning.SCROLL_SPEED.fraction(draft.scrollSpeed), "Slow", "Fast",
        valueText = multiplier(draft.scrollSpeed), onFinished = { onChange(draft) }) { fraction ->
        draft = draft.copy(scrollSpeed = TrackpadTuning.SCROLL_SPEED.at(fraction))
    }
    SettingsSlider("Finger trail", (trail - TabletSettings.TRAIL_MIN_MS) / span, "Short", "Long",
        valueText = "${trail.roundToInt()} ms", onFinished = { onTrail(trail.roundToInt().toLong()) }) { fraction ->
        trail = TabletSettings.TRAIL_MIN_MS + fraction * span
    }
    MenuRow(if (more) "Less" else "More") { more = !more }
    if (!more) return
    SettingsSlider("Pointer acceleration", TrackpadTuning.POINTER_ACCELERATION.fraction(draft.pointerAcceleration), "Off", "Strong",
        valueText = percent(draft.pointerAcceleration), onFinished = { onChange(draft) }) { fraction ->
        draft = draft.copy(pointerAcceleration = TrackpadTuning.POINTER_ACCELERATION.at(fraction))
    }
    SettingsSlider("Scroll acceleration", TrackpadTuning.SCROLL_ACCELERATION.fraction(draft.scrollAcceleration), "Off", "Strong",
        valueText = percent(draft.scrollAcceleration), onFinished = { onChange(draft) }) { fraction ->
        draft = draft.copy(scrollAcceleration = TrackpadTuning.SCROLL_ACCELERATION.at(fraction))
    }
    Text("Acceleration makes fast swipes go further.", style = Syncr.type.caption, color = Syncr.colors.muted)
    MenuRow("Reset speeds", enabled = draft != TrackpadTuning()) {
        draft = TrackpadTuning(); onChange(draft)
    }
}

private fun multiplier(value: Float) = String.format(Locale.getDefault(), "%.1f×", value)
private fun percent(value: Float) = "${(value * 100).roundToInt()}%"
