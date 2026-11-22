package dev.syncr.prototype.ui

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.ui.platform.LocalContext
import androidx.core.content.ContextCompat
import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import dev.syncr.core.NoteKind
import dev.syncr.core.SampleChannels
import dev.syncr.core.newId
import dev.syncr.prototype.notes.InkPreview
import kotlin.math.sin

/**
 * Emulator-only hook for the home page (same gate as the other debug hooks, see [debugHooksAllowed]):
 * `adb -s emulator-5554 shell am broadcast -a dev.syncr.prototype.DEBUG_SEED_HOME --ei count 12 --ei strokes 14 --es prefix Seed`
 * makes [count] documents (every third a canvas) each with [strokes] handwriting-like lines, one after the other, and goes
 * back to the library. Titles are "<prefix> 1" and so on. To measure scrolling and to look at the page with real pictures.
 */
@Composable
internal fun HomeDebugHooks(vm: NotesViewModel) {
    val context = LocalContext.current
    DisposableEffect(Unit) {
        if (!debugHooksAllowed(context)) return@DisposableEffect onDispose {}
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(c: Context, intent: Intent) {
                val count = intent.getIntExtra("count", 6); val strokes = intent.getIntExtra("strokes", 12)
                val prefix = intent.getStringExtra("prefix") ?: "Seed"
                val notebook = intent.getStringExtra("notebook")
                vm.run { for (i in 1..count) seed(vm, "$prefix $i", notebook, if (i % 3 == 0) NoteKind.CANVAS else NoteKind.NOTE, strokes, i) }
            }
        }
        ContextCompat.registerReceiver(context, receiver, IntentFilter(SEED), ContextCompat.RECEIVER_EXPORTED)
        onDispose { context.unregisterReceiver(receiver) }
    }
}

private const val SEED = "dev.syncr.prototype.DEBUG_SEED_HOME"

private suspend fun seed(vm: NotesViewModel, title: String, notebook: String?, kind: NoteKind, strokes: Int, salt: Int) {
    val repo = vm.repository
    repo.create(title, notebook, kind)
    val snapshot = repo.state.value.snapshot ?: return
    val sheet = (if (kind == NoteKind.NOTE) snapshot.pages.firstOrNull { !it.tombstone }?.sheetId else snapshot.sheets.firstOrNull()?.id) ?: return
    val brush = Brush(BrushFamily.PEN, BrushSize.MEDIUM, InkColour.INK)
    val rnd = java.util.Random(salt.toLong())
    repeat(strokes) { line ->
        // A line of loose handwriting: a wave of random wavelength running along the page.
        val y0 = 160f + line * 110f
        val x0 = 120f + rnd.nextFloat() * 40f
        val length = 700f + rnd.nextFloat() * 700f
        val wave = 0.03f + rnd.nextFloat() * 0.05f
        val n = 60
        val samples = SampleChannels(List(n) { x0 + length * it / n }, List(n) { y0 + 26f * sin(it * wave * 6f) }, List(n) { 0.5f },
            List(n) { it.toUInt() * 8u }, null, null)
        repo.stageStroke(InkPreview(newId(), sheet, samples, brush))
    }
    repo.retry()
    var tries = 0
    while (tries++ < 40 && !repo.leave()) { kotlinx.coroutines.delay(150); repo.retry() }
}
