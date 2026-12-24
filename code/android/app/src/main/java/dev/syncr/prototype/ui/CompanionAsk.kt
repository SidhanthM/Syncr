package dev.syncr.prototype.ui

import android.content.Context
import kotlinx.coroutines.delay
import dev.syncr.prototype.notes.NoteCanvasView
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.KeyboardActions
import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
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
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

/**
 * The ChatGPT account the companion on this phone uses. Sign-in happens in the browser and comes back here; tokens stay
 * in the phone's keystore-encrypted store and are never shown. Syncr picks a model at sign-in (Settings > Model changes
 * it). Shown in Settings.
 */
@Composable
internal fun CompanionAccount() {
    val c = Syncr.colors
    val context = LocalContext.current
    val client = remember { SubscriptionClient.get(context) }
    val scope = rememberCoroutineScope()
    var accounts by remember { mutableStateOf(emptyList<SubscriptionClient.Account>()) }
    var active by remember { mutableStateOf("") }
    var model by remember { mutableStateOf(client.model) }
    var status by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var job by remember { mutableStateOf<Job?>(null) }
    val signedIn = accounts.firstOrNull { it.client == active }?.signedIn == true

    fun choose(next: SubscriptionClient.Model?) { model = next; client.model = next }
    suspend fun reload() { accounts = client.accounts(); active = client.active() }
    suspend fun loadModels() {
        val models = client.models()
        check(models.isNotEmpty()) { "This account has no models Syncr can use. Sign in with another one." }
        // Keep the remembered model while the account still offers it; else the first the account lists.
        choose(models.firstOrNull { it.id == model?.id } ?: models.first())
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
        try { reload() }
        catch (_: Exception) { status = "The saved sign-in could not be read. Sign in again." }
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
            Row {
                TextAction("Usage and limits", { runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://chatgpt.com/settings/usage"))) } })
                TextAction("Sign out", {
                    run("Signing out…") {
                        val revoked = client.signOut()
                        reload()
                        if (!revoked) error("Signed out on this phone. ChatGPT did not confirm it; remove Syncr under Settings in ChatGPT to be sure.")
                    }
                }, enabled = !busy, tone = ActionTone.DESTRUCTIVE)
            }
            accounts.filter { it.client != active }.forEach { other ->
                MenuRow(other.label.substringBefore(" · "), if (other.signedIn) "Switch to this account" else "Signed out", enabled = !busy) {
                    run("Switching account…") {
                        client.select(other.client); reload()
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
 * The ask sheet: the passage, a line to write on, and Return. Nothing is sent until then; the sheet closes and the answer
 * comes on the page. A [reply] is the same sheet on an answer.
 */
@Composable
internal fun AskSheet(passage: String?, reply: Boolean, companionOn: Boolean, dismiss: () -> Unit, send: (String) -> Unit) {
    val c = Syncr.colors
    val context = LocalContext.current
    var question by rememberSaveable { mutableStateOf("") }
    val signedIn = remember { SubscriptionClient.get(context).model != null || StippleDebug.answersFromRecording(context) }
    val blocked = when {
        !companionOn -> "Companion is off for this note."
        !signedIn -> "To ask, sign in to ChatGPT in Settings, Companion."
        else -> null
    }
    val focus = remember { FocusRequester() }
    SyncrSheet(dismiss, title = if (reply) "Reply" else "Ask Syncr") {
        if (passage != null) Text(passage, style = Syncr.type.body, color = c.muted, maxLines = 6, overflow = TextOverflow.Ellipsis,
            modifier = Modifier.padding(vertical = Space.s))
        LaunchedEffect(Unit) { focus.requestFocus() }
        SyncrTextField(question, { if (it.length <= PhoneCompanion.MAX_QUESTION) question = it }, Modifier.fillMaxWidth().focusRequester(focus),
            placeholder = if (reply) "Reply to Syncr" else if (passage != null) "Ask about this, or leave empty to have it explained"
                else "Ask a question; it becomes the note's next line",
            singleLine = true, keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
            keyboardActions = KeyboardActions(onSend = { if (blocked == null && (question.isNotBlank() || (!reply && passage != null))) send(question) }))
        if (blocked != null) Text(blocked, style = Syncr.type.caption, color = c.attention, modifier = Modifier.padding(top = Space.s))
        Text("Only this note's text and your question are sent to OpenAI, and only when you press Return.",
            style = Syncr.type.caption, color = c.faint, modifier = Modifier.padding(top = Space.l))
    }
}

/** A thread being replied to: its root item and what has been said, each line with who said it. */
internal class ReplyThread(val id: String, val said: List<Pair<String, String>>)

/**
 * Asks about [passage] of [draft] on the phone's own sign-in (or plays a recorded answer in a debug build): the answer comes
 * on the page, in words, a drawing or both, as Syncr decides. With no passage the question becomes the note's next line
 * first. A [reply] and a challenge are answered in words.
 */
internal suspend fun askOnPage(repo: NotesRepository, context: Context, view: NoteCanvasView, title: String, draft: TextDraft,
    passage: PhoneCompanion.Span?, typed: String, reply: ReplyThread? = null) {
    val client = SubscriptionClient.get(context)
    val model = client.model
    val recorded = StippleDebug.answersFromRecording(context) // debug builds only
    if (model == null && !recorded) { repo.message("To ask, sign in to ChatGPT in Settings, Companion."); return }
    val question = typed.trim().ifEmpty { PhoneCompanion.DEFAULT_QUESTION }
    var on = draft
    var span = passage
    if (span == null && reply == null) {
        val asked = TextCommands.plain(question)
        val text = draft.text.trimEnd().let { if (it.isEmpty()) asked else it + "\n\n" + asked }
        try { repo.saveText(draft, text) }
        catch (e: CancellationException) { throw e }
        catch (e: Exception) { repo.message(e.message ?: "Couldn't add your question to the note."); return }
        repo.state.first { !it.unsaved && !it.busy }
        on = repo.textDraft(draft.blockId)
        span = PhoneCompanion.Span(text.length - asked.length, text.length)
    }
    val at = span ?: PhoneCompanion.Span(0, 0)
    val draws = model != null && !recorded && reply == null && question != PhoneCompanion.CHALLENGE_QUESTION
    client.allow()
    repo.askInPlace(on, at, question, reply = reply?.id, draw = if (!draws) null else { about ->
        val passageText = on.text.substring(at.start, at.end)
        // The page may still be catching up with the last words.
        var target = view.sketchTarget(checkNotNull(on.blockId), passageText, at.start)
        var tries = 0
        while (target == null && tries++ < 20) { delay(50); target = view.sketchTarget(on.blockId!!, passageText, at.start) }
        target?.let { t -> NotesRepository.Drawing(t, source = { feed ->
            val input = PhoneCompanion.sketchInput(title, on.text, at, "Draw: $about".take(PhoneCompanion.MAX_QUESTION), t.request(), repo.earlierLines(t))
            client.sketch(model!!.id, input) { feed(it.toByteArray()) }
        }, inWords = { client.ask(model!!.id, PhoneCompanion.request(title, on.text, at, question)) }) }
    }) { onText ->
        if (recorded) StippleDebug.playRecording(onText)
        else client.ask(model!!.id, PhoneCompanion.request(title, on.text, span, question, reply?.said.orEmpty()),
            onText, if (draws) PhoneCompanion.ASK_INSTRUCTIONS else PhoneCompanion.INSTRUCTIONS)
    }
}

/** Reply on the answer [id] of the open note: words about words, and a new drawing about a drawing. */
@Composable
internal fun ReplyCompanion(vm: NotesViewModel, note: NoteSnapshot, id: String, view: NoteCanvasView?, dismiss: () -> Unit) {
    val repo = vm.repository
    val context = LocalContext.current
    // Read once: a sync arriving mid-reply must not restart the sheet.
    val opened = remember(id) {
        val byId = note.companionItems.filter { !it.tombstone }.associateBy { it.id }
        val body = byId[id]?.body
        val anchorId = when (body) { is CompanionBody.MarginNote -> body.anchorId; is CompanionBody.Sketch -> body.anchorId; else -> id }
        val target = (byId[anchorId]?.body as? CompanionBody.Anchor)?.target as? AnchorTarget.Text
        val draft = runCatching { repo.textDraft(target?.blockId) }.getOrNull() ?: repo.textDraft()
        val offsets = Utf16Offsets(draft.text)
        val said = byId.values.mapNotNull { it.body as? CompanionBody.ThreadMessage }.filter { it.marginId == id }.sortedBy { it.order }
            .map { (if (it.who == MessageWho.YOU) "You" else "Companion") to it.text }
        // A margin note's own words begin its thread; an ask's root holds only the thread's header.
        val asked = companionThreads(note.companionItems).any { it.rootId == id && it.isAsk }
        val first = (body as? CompanionBody.MarginNote)?.takeIf { !asked }?.let { listOf("Companion" to it.text) }.orEmpty()
        val span = target?.takeIf { !it.detached }?.let { PhoneCompanion.passage(draft.text, offsets.at(it.start), offsets.at(it.end)) }
        Triple(draft, span, ReplyThread(id, first + said) to (body is CompanionBody.Sketch))
    }
    val (draft, span, rest) = opened
    val (thread, drawing) = rest
    AskSheet(span?.let { draft.text.substring(it.start, it.end) }, reply = true, companionOn = repo.companionEnabled(note), dismiss = dismiss) { words ->
        dismiss()
        val canvas = view ?: return@AskSheet
        vm.run {
            if (!drawing) { askOnPage(repo, context, canvas, note.title, draft, span, words, thread); return@run }
            sketchOnPage(repo, context, canvas, note.title, draft, span, words)
        }
    }
}

/** A drawing of [passage] with no words asked for: a reply to a drawing, or /sketch. */
internal suspend fun sketchOnPage(repo: NotesRepository, context: Context, view: NoteCanvasView, title: String, draft: TextDraft,
    passage: PhoneCompanion.Span?, instruction: String) {
    val client = SubscriptionClient.get(context)
    val model = client.model
    val blockId = draft.blockId
    if (model == null) { repo.message("To sketch, sign in to ChatGPT in Settings, Companion."); return }
    if (passage == null || blockId == null) { repo.message("Write or select a passage to sketch first."); return }
    val quoted = draft.text.substring(passage.start, passage.end)
    var target = view.sketchTarget(blockId, quoted, passage.start)
    var tries = 0
    while (target == null && tries++ < 20) { delay(50); target = view.sketchTarget(blockId, quoted, passage.start) }
    target?.let { askForSketch(repo, client, it, title, draft, passage, instruction, model) }
        ?: repo.message("The page is not ready for a sketch. Try again.")
}

/**
 * One sketch on the phone's own sign-in: the model draws it; if the core refuses the drawing, the passage is answered in
 * words by the answering model, saved under it like any ask. Run in a scope that outlives the sheet.
 */
internal suspend fun askForSketch(repo: NotesRepository, client: SubscriptionClient, target: SketchTarget, title: String, draft: TextDraft,
    passage: PhoneCompanion.Span, question: String, answering: SubscriptionClient.Model) {
    client.allow()
    // A new ask is a change of the sketch above the passage, when there is one.
    val earlier = repo.earlierLines(target)
    repo.drawSketch(target, source = { feed ->
        val input = PhoneCompanion.sketchInput(title, draft.text, passage, question, target.request(), earlier)
        client.sketch(answering.id, input) { feed(it.toByteArray()) }
    }, inWords = {
        val words = client.ask(answering.id, PhoneCompanion.request(title, draft.text, passage, question)).trim()
        repo.state.first { !it.unsaved && !it.busy }
        repo.saveAskFound(draft, passage, question, words)
    })
}

/**
 * Marks on handwriting on the phone's own sign-in: the tagged crop and its clusters go to the model, and what it names
 * is marked on the owner's strokes. If the core refuses the drawing, typed words caught with the writing are answered in words.
 */
internal suspend fun markHandwriting(repo: NotesRepository, client: SubscriptionClient, crop: TaggedCrop, title: String, draft: TextDraft?,
    passage: PhoneCompanion.Span?, instruction: String, answering: SubscriptionClient.Model) {
    client.allow()
    val target = SketchTarget.over(crop)
    repo.drawSketch(target, source = { feed ->
        val input = PhoneCompanion.sketchInput(title, draft?.text.orEmpty(), passage, instruction, target.request())
        client.sketch(answering.id, input, crop.png) { feed(it.toByteArray()) }
    }, inWords = {
        answerRefusedMarks(repo, title, draft, passage, instruction) { client.ask(answering.id, it) }
    })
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
