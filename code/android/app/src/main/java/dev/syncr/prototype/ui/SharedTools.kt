package dev.syncr.prototype.ui

import androidx.compose.runtime.Composable
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * The tool choice, shared by the note editor and the Tablet pad (tablet-tools-v1 P.2): one process-wide value, so a tool chosen on
 * the pad is the tool in the notes afterwards and the other way round. The brush's ink and size live in `InkPreferences`.
 */
object SharedTools {
    private val flow = MutableStateFlow(ToolState())
    val state: StateFlow<ToolState> = flow.asStateFlow()

    fun set(next: ToolState) { flow.value = next }
    fun update(change: (ToolState) -> ToolState) { flow.value = change(flow.value) }
}

/** A Compose state over [SharedTools]: reads follow it, writes go to it. */
@Composable
fun rememberSharedTools(): MutableState<ToolState> {
    val local = remember { mutableStateOf(SharedTools.state.value) }
    LaunchedEffect(Unit) { SharedTools.state.collect { if (it != local.value) local.value = it } }
    return remember {
        object : MutableState<ToolState> {
            override var value: ToolState
                get() = local.value
                set(next) { local.value = next; SharedTools.set(next) }
            override fun component1() = value
            override fun component2(): (ToolState) -> Unit = { value = it }
        }
    }
}
