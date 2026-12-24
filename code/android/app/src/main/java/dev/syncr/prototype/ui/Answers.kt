package dev.syncr.prototype.ui

import android.content.Context
import android.graphics.Bitmap
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.SystemClock
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import dev.syncr.core.AnchorTarget
import dev.syncr.core.Began
import dev.syncr.core.CompanionItemView
import dev.syncr.core.CompanionMode
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.companionWords
import dev.syncr.core.encodeSamples
import dev.syncr.core.writtenSign
import dev.syncr.prototype.companion.MeterStore
import dev.syncr.prototype.companion.NewStroke
import dev.syncr.prototype.companion.PauseRule
import dev.syncr.prototype.companion.PhoneCompanion
import dev.syncr.prototype.companion.ReadAlong
import dev.syncr.prototype.companion.SubscriptionClient
import dev.syncr.prototype.companion.Written
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.rememberTextMeasurer
import dev.syncr.prototype.notes.NotesRepository
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import java.io.ByteArrayOutputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal fun seconds() = SystemClock.elapsedRealtime() / 1000.0

/** The title's row on screen in px ([NoteCanvasView]'s callback). */
internal data class TitleRow(val right: Float, val middle: Float, val wordsEnd: Float)

/**
 * "Syncr answers" for the open note: the choice, the one line of a used share, and while "when I pause" the reading
 * itself, which goes on while the control is out of sight. On a note with a title it stands at the right end of the title's
 * [row], never over text; [shown] false while that row is away. On a canvas it has no row.
 */
@Composable
internal fun Answers(vm: NotesViewModel, note: NoteSnapshot, editor: EditorState, modifier: Modifier = Modifier, shown: Boolean = true,
    row: TitleRow? = null, titled: Boolean = false) {
    val c = Syncr.colors
    val context = LocalContext.current
    val meter by remember(context) { MeterStore.state(context) }.collectAsState()
    val mode = note.companionSettings?.settings?.mode ?: companionWords().defaultSettings.mode
    var choosing by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    if (mode == CompanionMode.THINKS_WITH_YOU) ReadingAlong(vm, note, editor)
    val pauses = mode == CompanionMode.THINKS_WITH_YOU
    val spent = if (pauses && meter.reached(byItself = true)) "No more answers by itself today." else null
    var buttonWidth by remember { mutableIntStateOf(0) }
    var labelShown by remember(note.noteId) { mutableStateOf(false) }
    var controlWidth by remember(note.noteId) { mutableIntStateOf(0) }
    val label = rememberTextMeasurer().measure("Syncr answers", Syncr.type.caption).size.width + with(LocalDensity.current) { Space.xs.roundToPx() }
    // The words go when they would run into the title.
    if (row != null) labelShown = row.right - row.wordsEnd >= label + buttonWidth
    if (titled) SideEffect { editor.view?.titleRoom(if (mode == CompanionMode.OFF) 0f else controlWidth.toFloat(), if (mode == CompanionMode.OFF) null else spent) }
    if (titled) DisposableEffect(note.noteId) { onDispose { editor.view?.titleRoom(0f, null) } }
    if (mode == CompanionMode.OFF || !shown) return
    val choice = if (pauses) "When I pause" else "When I ask"
    val button: @Composable () -> Unit = {
        CompositionLocalProvider(LocalEdgeSize provides SettingsButton) {
            TextAction(choice, { choosing = true }, Modifier.onSizeChanged { buttonWidth = it.width }, description = "Syncr answers: $choice")
        }
    }
    if (row != null) Row(modifier.layout { measurable, constraints ->
        val placed = measurable.measure(constraints.copy(minWidth = 0, minHeight = 0))
        layout(placed.width, placed.height) { placed.place(row.right.toInt() - placed.width, row.middle.toInt() - placed.height / 2) }
    }.onSizeChanged { controlWidth = it.width }, verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(Space.xs)) {
        if (labelShown) Text("Syncr answers", style = Syncr.type.caption, color = c.muted)
        button()
    } else if (!titled) Column(modifier.padding(horizontal = Space.l), horizontalAlignment = Alignment.End) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.xs)) {
            Text("Syncr answers", style = Syncr.type.caption, color = c.muted)
            button()
        }
        if (spent != null) Text(spent, style = Syncr.type.caption, color = c.muted)
    }
    if (choosing) SyncrDialog(onDismiss = { choosing = false }, title = "Syncr answers",
        confirm = { TextAction("Cancel", { choosing = false }) }) {
        fun pick(next: CompanionMode) { choosing = false; if (next != mode) scope.launch { vm.repository.setCompanionMode(next) } }
        Column {
            SettingsOption("When I ask", !pauses, "Only when you press Ask Syncr.") { pick(CompanionMode.WHEN_ASKED) }
            SettingsOption("When I pause", pauses, "When you write a ? or an =, and sometimes when you stop for a while.") {
                pick(CompanionMode.THINKS_WITH_YOU)
            }
        }
    }
}

/**
 * Asks [PauseRule] twice a second while the note is in front, and reads when it says so. Leaving the note, the app or
 * "when I pause" ends a read in flight. In Tablet mode this screen is not shown, so the phone reads nothing.
 */
@Composable
private fun ReadingAlong(vm: NotesViewModel, note: NoteSnapshot, editor: EditorState) {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current
    val latest by rememberUpdatedState(note)
    LaunchedEffect(note.noteId, lifecycle) {
        val repo = vm.repository
        val client = SubscriptionClient.get(context)
        var gate: String? = null
        lifecycle.lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            coroutineScope {
                var reading: Job? = null
                var answering = false
                var started = 0.0
                var asking = false
                // Whether a noticed line is unopened, worked out once for each new set of items.
                var seen: List<CompanionItemView>? = null
                var closed = false
                fun held(): Boolean {
                    val items = latest.companionItems
                    if (items !== seen) { seen = items; closed = ReadAlong.unopened(items) }
                    return closed
                }
                while (true) {
                    delay(500)
                    val written = repo.written(note.noteId)
                    val now = seconds()
                    val asked = repo.asking.value.let { it != null && it.stopped == null } || repo.sketch.value != null
                    // An ask is a read too: Syncr does not answer the same writing again by itself.
                    if (asked && !asking) { written.read(); repo.lastRead = now }
                    asking = asked
                    reading?.takeIf { it.isActive }?.let {
                        // Writing again drops what has not started to be written.
                        if (!answering && written.at > started) it.cancel()
                    }
                    val model = client.model
                    if (reading?.isActive == true || asked || model == null || !written.anything) continue
                    val canvas = editor.view
                    val began = ReadAlong.due(CompanionMode.THINKS_WITH_YOU, written, now, repo.lastRead,
                        busy = canvas == null || canvas.penDown || canvas.penNear || !online(context), latest.companionItems,
                        shareUsed = MeterStore.now(context).reached(byItself = true), held = ::held) { last ->
                        runCatching { writtenSign(last.map(::encodeSamples)) }.getOrNull()
                    } ?: continue
                    repo.lastRead = now; started = now; answering = false
                    reading = launch {
                        try {
                            val reader = gate ?: ReadAlong.cheapest(client.models().map { it.id })?.also { gate = it } ?: return@launch
                            read(repo, client, latest, written, began, reader, model, started) { answering = true }
                        } catch (e: CancellationException) { throw e }
                        catch (_: Exception) { /* Nobody asked, so nothing is said: the next pause tries again. */ }
                    }
                }
            }
        }
    }
}

/** One pause: the cheapest model looks at the new writing, and only if it says so is it answered. Two requests at most. */
private suspend fun read(repo: NotesRepository, client: SubscriptionClient, note: NoteSnapshot, written: Written, began: Began,
    reader: String, model: SubscriptionClient.Model, started: Double, speaking: () -> Unit) {
    val draft = repo.textDraft()
    val text = draft.text
    val typed = written.place?.let { PhoneCompanion.passage(text, it, it) }
    val sheet = written.strokes.lastOrNull()?.sheetId
    val strokes = written.strokes.filter { it.sheetId == sheet }
    val png = if (strokes.isEmpty()) null else withContext(Dispatchers.Default) { picture(strokes) }
    written.read()
    // Written on since the pause: what was read is no longer the end of it, so it is not answered.
    val look = ReadAlong.look(note.title, text, typed, png, reader, model.id,
        ask = { id, input, instructions, picture -> client.ask(id, input, instructions = instructions, png = picture, byItself = true) },
        stale = { written.at > started }, speaking)
    written.nothingToSay = PauseRule.nothingToSay(written.nothingToSay, began, look.spoke)
    val words = look.words ?: return
    val passage = typed ?: PhoneCompanion.passage(text, text.length, text.length)
    val region = sheet?.let { id ->
        val x = strokes.flatMap { it.channels.x }; val y = strokes.flatMap { it.channels.y }
        AnchorTarget.Canvas(id, x.min().toDouble(), y.min().toDouble(), maxOf(1.0, (x.max() - x.min()).toDouble()),
            maxOf(1.0, (y.max() - y.min()).toDouble()))
    }
    repo.saveByItself(note.noteId, draft, passage, region, words, began)
}

/** The new strokes alone on a light page, at most 768 px: what a model is shown of handwriting. */
private fun picture(strokes: List<NewStroke>): ByteArray? {
    val x = strokes.flatMap { it.channels.x }; val y = strokes.flatMap { it.channels.y }
    if (x.isEmpty()) return null
    val left = x.min() - 24; val top = y.min() - 24
    val width = x.max() + 24 - left; val height = y.max() + 24 - top
    val scale = minOf(1f, 768f / maxOf(width, height))
    val bitmap = Bitmap.createBitmap(maxOf(1, (width * scale).toInt()), maxOf(1, (height * scale).toInt()), Bitmap.Config.ARGB_8888)
    val canvas = android.graphics.Canvas(bitmap)
    canvas.drawColor(0xfff7f5f0.toInt())
    canvas.scale(scale, scale); canvas.translate(-left, -top)
    val ink = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG).apply {
        style = android.graphics.Paint.Style.STROKE; color = 0xff2b2a27.toInt(); strokeWidth = maxOf(4f, 2f / scale)
        strokeCap = android.graphics.Paint.Cap.ROUND; strokeJoin = android.graphics.Paint.Join.ROUND
    }
    for (stroke in strokes) {
        val path = android.graphics.Path()
        stroke.channels.x.indices.forEach { i ->
            if (i == 0) path.moveTo(stroke.channels.x[0], stroke.channels.y[0])
            path.lineTo(stroke.channels.x[i], stroke.channels.y[i])
        }
        canvas.drawPath(path, ink)
    }
    return ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it); bitmap.recycle() }.toByteArray()
}

private fun online(context: Context): Boolean {
    val manager = context.getSystemService(ConnectivityManager::class.java) ?: return false
    return manager.getNetworkCapabilities(manager.activeNetwork)?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) == true
}
