package dev.syncr.prototype.ui

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import dev.syncr.core.AnchorTarget
import dev.syncr.core.CompanionBody
import dev.syncr.core.MessageWho
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.companionThreads
import dev.syncr.prototype.companion.PhoneCompanion
import dev.syncr.prototype.companion.SubscriptionClient
import dev.syncr.prototype.notes.NotesRepository
import dev.syncr.prototype.notes.SketchTarget
import dev.syncr.prototype.notes.TaggedCrop
import dev.syncr.prototype.notes.TextCommands
import dev.syncr.prototype.notes.TextDraft
import dev.syncr.prototype.notes.nearest
import dev.syncr.prototype.notes.Utf16Offsets
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.TouchTarget
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

/**
 * The ChatGPT account the companion on this phone uses, and its model. Sign-in happens in the browser and comes back
 * here; tokens stay in the phone's keystore-encrypted store and are never shown. [onModel] hears the usable model, or
 * null while there is none. Used in Settings and inside the ask sheet.
 */
@Composable
internal fun CompanionAccount(onModel: (SubscriptionClient.Model?) -> Unit = {}) {
    val c = Syncr.colors
    val context = LocalContext.current
    val client = remember { SubscriptionClient.get(context) }
    val scope = rememberCoroutineScope()
    var accounts by remember { mutableStateOf(emptyList<SubscriptionClient.Account>()) }
    var active by remember { mutableStateOf("") }
    var models by remember { mutableStateOf(emptyList<SubscriptionClient.Model>()) }
    var model by remember { mutableStateOf(client.model) }
    var choosing by remember { mutableStateOf(false) }
    var inkModel by remember { mutableStateOf(client.inkModel) }
    var choosingInk by remember { mutableStateOf(false) }
    var status by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var job by remember { mutableStateOf<Job?>(null) }
    val signedIn = accounts.firstOrNull { it.client == active }?.signedIn == true

    fun choose(next: SubscriptionClient.Model?) { model = next; client.model = next; onModel(next.takeIf { signedIn || accounts.any { it.signedIn } }) }
    suspend fun reload() { accounts = client.accounts(); active = client.active() }
    suspend fun loadModels() {
        models = client.models()
        check(models.isNotEmpty()) { "This account has no models Syncr can use. Sign in with another one." }
        // Keep the remembered model while the account still offers it; else the first the account lists.
        choose(models.firstOrNull { it.id == model?.id } ?: models.first())
        // A chosen sketch model the account no longer lists is forgotten: the answering model draws.
        inkModel = models.firstOrNull { it.id == inkModel?.id }
        client.inkModel = inkModel
    }
    fun run(message: String, action: suspend () -> Unit) {
        busy = true; status = message
        job = scope.launch {
            try { action(); status = "" }
            catch (e: CancellationException) { status = ""; throw e }
            catch (e: Exception) { status = e.message ?: "That did not work. Try again." }
            finally { busy = false }
        }
    }
    LaunchedEffect(Unit) {
        try {
            reload()
            val ready = accounts.firstOrNull { it.client == active }?.signedIn == true
            onModel(model.takeIf { ready })
        } catch (_: Exception) { status = "The saved sign-in could not be read. Sign in again." }
    }

    Column(verticalArrangement = Arrangement.spacedBy(Space.xs)) {
        if (!signedIn) {
            Text("Answers use your ChatGPT plan. Your Mac doesn't need to be on.",
                style = Syncr.type.caption, color = c.muted, modifier = Modifier.padding(top = Space.xs))
            Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(top = Space.m)) {
                PrimaryAction(if (busy) "Waiting for the browser…" else "Continue with ChatGPT", enabled = !busy) {
                    run("Finish signing in in the browser, then come back here.") {
                        client.signIn(accounts.firstOrNull { it.client == active }?.client)
                        reload(); loadModels()
                    }
                }
                if (busy) TextAction("Cancel", { job?.cancel(); busy = false; status = "" })
            }
        } else {
            val account = accounts.first { it.client == active }
            MenuRow(account.label.substringBefore(" · "), "Signed in with ChatGPT", enabled = false) {}
            MenuRow("Model", model?.name ?: "Not chosen yet", enabled = !busy) {
                if (models.isEmpty()) run("Loading models…") { loadModels(); choosing = true } else choosing = !choosing
            }
            if (choosing) models.forEach { m -> SettingsOption(m.name, selected = m.id == model?.id) { choose(m); choosing = false } }
            MenuRow("Sketch model", inkModel?.name ?: "Same as for answers", enabled = !busy) {
                if (models.isEmpty()) run("Loading models…") { loadModels(); choosingInk = true } else choosingInk = !choosingInk
            }
            if (choosingInk) (listOf(null) + models).forEach { m ->
                SettingsOption(m?.name ?: "Same as for answers", selected = m?.id == inkModel?.id) { inkModel = m; client.inkModel = m; choosingInk = false }
            }
            Row {
                TextAction("Usage and limits", { runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://chatgpt.com/settings/usage"))) } })
                TextAction("Sign out", {
                    run("Signing out…") {
                        val revoked = client.signOut()
                        models = emptyList(); choosing = false; reload(); onModel(null)
                        if (!revoked) error("Signed out on this phone. ChatGPT did not confirm it; remove Syncr under Settings in ChatGPT to be sure.")
                    }
                }, enabled = !busy, tone = ActionTone.DESTRUCTIVE)
            }
            accounts.filter { it.client != active }.forEach { other ->
                MenuRow(other.label.substringBefore(" · "), if (other.signedIn) "Switch to this account" else "Signed out", enabled = !busy) {
                    run("Switching account…") {
                        client.select(other.client); reload(); models = emptyList()
                        if (!other.signedIn) client.signIn(other.client)
                        reload(); loadModels()
                    }
                }
            }
        }
        if (status.isNotEmpty()) Text(status, style = Syncr.type.caption, color = if (busy) c.muted else c.attention)
    }
}

/**
 * Ask about a passage of the open note, on the phone's own ChatGPT sign-in. The answer streams in, and once it is
 * complete it is saved under the passage, where the note shows it on the phone and on the Mac. Nothing is sent until
 * Ask is tapped, nothing partial is saved, and nothing is retried.
 * With [reply] it is a reply in that thread: the thread so far goes with the question, and both go on its end.
 */
@Composable
internal fun AskCompanion(repo: NotesRepository, title: String, draft: TextDraft, selectionStart: Int, selectionEnd: Int,
    dismiss: () -> Unit, saved: () -> Unit, initialSketch: Boolean = false, reply: ReplyThread? = null,
    /** Starts a sketch of the passage; the sheet then closes so the pen can be watched. */
    sketch: (PhoneCompanion.Span, String, SubscriptionClient.Model) -> Unit) {
    val c = Syncr.colors
    val context = LocalContext.current
    val client = remember { SubscriptionClient.get(context) }
    val scope = rememberCoroutineScope()
    val vm = androidx.lifecycle.viewmodel.compose.viewModel<NotesViewModel>()
    val run = vm.askRun
    // A new sheet starts clean; one that comes back after a turn of the phone picks its ask up where it was.
    val resumed = rememberSaveable { mutableStateOf(false) }
    remember { if (!resumed.value) { resumed.value = true; if (!run.busy) run.reset() } }
    val passage = remember(draft) {
        if (reply != null && selectionEnd <= selectionStart) null else PhoneCompanion.passage(draft.text, selectionStart, selectionEnd)
    }
    var question by rememberSaveable { mutableStateOf("") }
    var model by remember { mutableStateOf<SubscriptionClient.Model?>(null) }
    var sketching by rememberSaveable { mutableStateOf(initialSketch) }
    var account by remember { mutableStateOf(false) }
    val streamed = run.streamed
    val answer = run.answer
    val status = run.status
    val busy = run.busy
    val reduced = Syncr.reducedMotion
    val presence = remember { Presence(reduced) }
    val recorded = StippleDebug.answersFromRecording(context) // debug builds only
    val companionOff = !repo.companionEnabled()
    val canAsk = !companionOff && !busy && (model != null || recorded) && (question.isNotBlank() || (reply == null && passage != null))

    fun ask() {
        if (!repo.companionEnabled()) { run.status = "Companion is off for this note."; return }
        val using = model
        if (using == null && !recorded) return
        scope.launch {
            // An answer already shown dissolves out (two thirds of the time it took to arrive) before the next one comes.
            if (streamed.isNotEmpty() || answer != null) presence.leave()
            // The request runs in the view model's scope, so a turn of the phone does not cancel it.
            run.start(vm::launch, request = { stream ->
                if (using == null) StippleDebug.playRecording { stream(it) }
                else client.ask(using.id, PhoneCompanion.request(title, draft.text, passage, question, reply?.said.orEmpty())) { stream(it) }
            }, save = { words ->
                if (reply != null) repo.saveReply(draft.noteId, reply.id, question, words) else repo.saveAsk(draft, passage, question, words)
            })
        }
    }
    LaunchedEffect(run.saved) { if (run.saved) { run.reset(); saved() } }

    Dialog(onDismissRequest = { if (!busy) { run.reset(); dismiss() } }, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        SheetSystemBars(c.dark)
        Column(Modifier.fillMaxSize().background(c.surface2).safeDrawingPadding().imePadding()
            .verticalScroll(rememberScrollState()).padding(horizontal = Space.xl).padding(top = Space.s, bottom = Space.xl),
            verticalArrangement = Arrangement.spacedBy(Space.l)) {
            Row(Modifier.fillMaxWidth().heightIn(min = TouchTarget), verticalAlignment = Alignment.CenterVertically) {
                Text(if (reply != null) "Reply" else "Ask Syncr", style = Syncr.type.subheading, color = c.ink, modifier = Modifier.weight(1f).semantics { heading() })
                TextAction(if (busy) "Stop" else "Close", { if (busy) run.job?.cancel() else { run.reset(); dismiss() } })
            }
            if (passage != null) Row {
                Box(Modifier.width(2.dp).heightIn(min = 24.dp).background(c.accent))
                Text(draft.text.substring(passage.start, passage.end), style = Syncr.type.body, color = c.muted,
                    maxLines = 6, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(start = Space.m))
            }
            reply?.said?.forEach { (who, words) ->
                Text("$who: $words", style = Syncr.type.caption, color = c.muted, maxLines = 6, overflow = TextOverflow.Ellipsis)
            }
            SyncrTextField(question, { if (it.length <= PhoneCompanion.MAX_QUESTION) question = it }, Modifier.fillMaxWidth(),
                enabled = !busy, minLines = 2,
                placeholder = if (reply != null) "Reply to Syncr"
                    else if (passage != null) "Ask about this, or leave empty to have it explained" else "Ask a question; it becomes the note's next line")
            Row(verticalAlignment = Alignment.CenterVertically) {
                if (reply == null) Chip("Sketch", selected = sketching, enabled = !busy,
                    description = if (sketching) "A diagram is drawn under the passage. Turn off" else "Draw a diagram of the passage instead") { sketching = !sketching }
                Spacer(Modifier.weight(1f))
                if (sketching) PrimaryAction("Sketch", enabled = !companionOff && !busy && model != null && passage != null) {
                    val using = model; val about = passage
                    if (using != null && about != null) { sketch(about, question, using); run.reset(); saved() }
                }
                else PrimaryAction(if (busy) "Asking…" else if (answer != null) "Ask again" else "Ask", enabled = canAsk) { ask() }
            }
            if (companionOff) Text("Companion is off for this note.", style = Syncr.type.caption, color = c.attention)
            if (sketching && model == null) Text("To sketch on this phone, sign in to ChatGPT. Or sketch on your Mac and the drawing comes here.",
                style = Syncr.type.caption, color = c.attention)
            if (sketching && passage == null) Text("Write or select a passage to sketch first.", style = Syncr.type.caption, color = c.attention)
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(model?.let { "ChatGPT · ${it.name}" } ?: "Not signed in yet", style = Syncr.type.caption, color = c.muted, modifier = Modifier.weight(1f))
                if (model != null) TextAction(if (account) "Hide account" else "Account", { account = !account }, enabled = !busy)
            }
            // Always composed, so it can say whether a sign-in exists; shown when there is none or when asked for.
            Box(if (account || model == null) Modifier else Modifier.heightIn(max = 0.dp).clip(RoundedCornerShape(0.dp))) {
                CompanionAccount { model = it }
            }
            if (reply == null && passage == null && draft.text.isBlank()) Text("This note has no text yet. Your question is added to it and the answer goes underneath.",
                style = Syncr.type.caption, color = c.muted)
            val words = answer ?: streamed.trim()
            val has = words.isNotEmpty()
            LaunchedEffect(has) { if (has) presence.arrive() }
            // Waiting: the drifting band, until the first words.
            if (busy && !has) StippleBand()
            if (has) Column(Modifier.dissolve { presence.progress.value }.fillMaxWidth().border(1.dp, c.dots, RoundedCornerShape(12.dp)).padding(Space.l),
                verticalArrangement = Arrangement.spacedBy(Space.s)) {
                SelectionContainer { Text(words, style = Syncr.type.body, color = c.ink) }
                if (answer != null && !busy) Row { TextAction("Copy", { copyText(context, words) }) }
            }
            if (status.isNotEmpty()) Text(status, style = Syncr.type.caption, color = if (busy) c.muted else c.attention)
            Text("Only this note's text and your question are sent to OpenAI, and only when you tap Ask.", style = Syncr.type.caption, color = c.faint)
        }
    }
}

/** One ask in flight. The view model holds it, so a turn of the phone leaves it running; the sheet only shows it. */
internal class AskRun {
    var streamed by mutableStateOf("")
    var answer by mutableStateOf<String?>(null)
    var status by mutableStateOf("")
    var busy by mutableStateOf(false)
    /** The answer is stored: the sheet closes. */
    var saved by mutableStateOf(false)
    var job: Job? = null

    fun reset() { streamed = ""; answer = null; status = ""; busy = false; saved = false }

    /** Runs [request], which hands the words so far to its argument, then [save] on what it returns; nothing partial is saved. */
    fun start(launch: (suspend () -> Unit) -> Job, request: suspend ((String) -> Unit) -> String, save: suspend (String) -> Unit) {
        reset(); busy = true
        job = launch {
            try {
                val words = request { streamed = it }.trim()
                answer = words
                status = "Saving…"
                save(words)
                saved = true
            } catch (e: CancellationException) { status = "Stopped. Nothing was saved."; throw e }
            catch (e: Exception) { status = e.message ?: "Syncr couldn't finish the answer. Nothing was saved. Try again." }
            finally { busy = false }
        }
    }
}

/** A thread being replied to: its root item and what has been said, each line with who said it. */
internal class ReplyThread(val id: String, val said: List<Pair<String, String>>)

/** The ask sheet on thread [id] of the open note: its passage and what has been said, then the reply. */
@Composable
internal fun ReplyCompanion(repo: NotesRepository, note: NoteSnapshot, id: String, dismiss: () -> Unit) {
    // Read once: a sync arriving mid-reply must not restart the sheet.
    val opened = remember(id) {
        val byId = note.companionItems.filter { !it.tombstone }.associateBy { it.id }
        val body = byId[id]?.body
        val anchor = (if (body is CompanionBody.MarginNote) byId[body.anchorId]?.body else body) as? CompanionBody.Anchor
        val target = anchor?.target as? AnchorTarget.Text
        val draft = runCatching { repo.textDraft(target?.blockId) }.getOrNull() ?: repo.textDraft()
        val offsets = Utf16Offsets(draft.text)
        val said = byId.values.mapNotNull { it.body as? CompanionBody.ThreadMessage }.filter { it.marginId == id }.sortedBy { it.order }
            .map { (if (it.who == MessageWho.YOU) "You" else "Companion") to it.text }
        // A margin note's own words begin its thread; an ask's root holds only the thread's header.
        val asked = companionThreads(note.companionItems).any { it.rootId == id && it.isAsk }
        val first = (body as? CompanionBody.MarginNote)?.takeIf { !asked }?.let { listOf("Companion" to it.text) }.orEmpty()
        val span = target?.takeIf { !it.detached }?.let { offsets.at(it.start) to offsets.at(it.end) } ?: (0 to 0)
        Triple(draft, span, ReplyThread(id, first + said))
    }
    val (draft, span, thread) = opened
    AskCompanion(repo, note.title, draft, span.first, span.second, dismiss = dismiss, saved = dismiss, reply = thread) { _, _, _ -> }
}

/**
 * One sketch on the phone's own sign-in: the sketch model draws it; if the core refuses the drawing, the passage is answered in
 * words by the answering model, saved under it like any ask. Run in a scope that outlives the sheet.
 */
internal suspend fun askForSketch(repo: NotesRepository, client: SubscriptionClient, target: SketchTarget, title: String, draft: TextDraft,
    passage: PhoneCompanion.Span, question: String, answering: SubscriptionClient.Model,
    /** A redirect's lines; a new ask takes those of the sketch above the passage. */
    redirected: String? = null) {
    val earlier = redirected ?: repo.earlierLines(target)
    repo.drawSketch(target, source = { feed ->
        val input = PhoneCompanion.sketchInput(title, draft.text, passage, question, target.request(), earlier)
        client.sketch((client.inkModel ?: answering).id, input) { feed(it.toByteArray()) }
    }, inWords = {
        val words = client.ask(answering.id, PhoneCompanion.request(title, draft.text, passage, question)).trim()
        repo.state.first { !it.unsaved && !it.busy }
        repo.saveAskFound(draft, passage, question, words)
    }, again = { words, lines -> askForSketch(repo, client, target, title, draft, passage, words, answering, lines) }, earlier = earlier)
}

/**
 * Marks on handwriting on the phone's own sign-in: the tagged crop and its clusters go to the sketch model, and what it names
 * is marked on the owner's strokes. If the core refuses the drawing, typed words caught with the writing are answered in words.
 */
internal suspend fun markHandwriting(repo: NotesRepository, client: SubscriptionClient, crop: TaggedCrop, title: String, draft: TextDraft?,
    passage: PhoneCompanion.Span?, instruction: String, answering: SubscriptionClient.Model) {
    val target = SketchTarget.over(crop)
    repo.drawSketch(target, source = { feed ->
        val input = PhoneCompanion.sketchInput(title, draft?.text.orEmpty(), passage, instruction, target.request())
        client.sketch((client.inkModel ?: answering).id, input, crop.png) { feed(it.toByteArray()) }
    }, inWords = {
        answerRefusedMarks(repo, title, draft, passage, instruction) { client.ask(answering.id, it) }
    }, again = { words, _ -> markHandwriting(repo, client, crop, title, draft, passage, words, answering) })
}

/**
 * Marks the core refused: typed words caught with the writing are answered in words and saved as an ask of them
 * (Sketch asks nothing of its own, so it asks what Ask would); handwriting alone only says so.
 */
internal suspend fun answerRefusedMarks(repo: NotesRepository, title: String, draft: TextDraft?, passage: PhoneCompanion.Span?,
    instruction: String, ask: suspend (String) -> String) {
    if (draft == null || passage == null) { repo.message("Syncr could not mark that."); return }
    val question = instruction.ifBlank { PhoneCompanion.MARK_INSTRUCTION }
    val words = ask(PhoneCompanion.request(title, draft.text, passage, question)).trim()
    repo.state.first { !it.unsaved && !it.busy }
    repo.saveAskFound(draft, passage, question, words)
}

/**
 * Saves an answer under [passage] of [draft] as the note holds that passage now: words typed or synced meanwhile move it, and the
 * old draft's head would make the save refuse an answer nobody has seen.
 */
internal suspend fun NotesRepository.saveAskFound(draft: TextDraft, passage: PhoneCompanion.Span, question: String, words: String) {
    val fresh = textDraft(draft.blockId, draft.place)
    val quoted = draft.text.substring(passage.start, passage.end)
    val start = checkNotNull(nearest(fresh.text, quoted, passage.start)) { "The passage changed while the answer was being written. Nothing was saved." }
    saveAsk(fresh, PhoneCompanion.Span(start, start + quoted.length), question, words)
}

internal fun copyText(context: Context, text: String) {
    (context.getSystemService(Context.CLIPBOARD_SERVICE) as android.content.ClipboardManager)
        .setPrimaryClip(android.content.ClipData.newPlainText("Syncr", text))
}
