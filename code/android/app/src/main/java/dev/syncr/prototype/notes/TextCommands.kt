package dev.syncr.prototype.notes

import dev.syncr.core.Began
import dev.syncr.core.*
import dev.syncr.prototype.companion.PhoneCompanion
import dev.syncr.prototype.editor.TextSel

/** Where a new free text block goes: [blockId] is chosen up front so a retry saves the same block; [x] and [y] are sheet-local. */
data class FreePlace(val sheetId: String, val x: Float, val y: Float, val width: Float, val blockId: String)

/** Immutable UI draft: exact note and head prevent overwriting a newer synced revision. */
data class TextDraft(val noteId: String, val blockId: String?, val head: String?, val text: String, val place: FreePlace? = null)

internal object TextCommands {
    /** The draft of block [id], or of the document; with [place] and no [id], of the free block being made there (empty until saved). */
    fun draft(note: NoteSnapshot, id: String? = null, place: FreePlace? = null): TextDraft {
        if (id == null && place != null) {
            val made = note.textBlocks.firstOrNull { !it.tombstone && it.id == place.blockId }
            return if (made != null) TextDraft(note.noteId, made.id, made.head.operationId, made.text) else TextDraft(note.noteId, null, null, "", place)
        }
        val block = note.textBlocks.firstOrNull { !it.tombstone && if (id == null) it.role == TextRole.DOCUMENT else it.id == id }
        require(id == null || block != null) { "This text no longer exists." }
        return TextDraft(note.noteId, block?.id, block?.head?.operationId, block?.text.orEmpty())
    }

    /** [text] as the core takes it: `\r\n` and `\r` become `\n`, NUL goes. The core refuses the others for good. */
    fun plain(text: String): String = text.replace("\r\n", "\n").replace('\r', '\n').replace("\u0000", "")

    /** Whether a refusal of [save] means the stored text is not the one the field started from, rather than another problem. */
    fun isConflict(message: String?) = message != null && (message.startsWith("This text changed") || message.startsWith("Text arrived"))

    fun save(note: NoteSnapshot, draft: TextDraft, rawText: String, id: () -> String): Command? {
        val text = plain(rawText)
        require(note.noteId == draft.noteId) { "The open note changed. Your draft was kept." }
        require(text.toByteArray().size <= 1_000_000) { "Text is too large (1 MB maximum)." }
        if (draft.blockId == null && draft.place != null) {
            val place = draft.place
            if (text.isEmpty()) return null
            require(note.pages.none { it.sheetId == place.sheetId && it.tombstone } && note.sheets.any { it.id == place.sheetId }) { "That page no longer exists. Your text was kept in the field." }
            val sheet = note.sheets.first { it.id == place.sheetId }
            return Command(id(), listOf(sheet.creationOperationId), CommandBody.Marks(listOf(
                MarkMutation.AddText(place.blockId, sheet.id, TextRole.FREE, place.x, place.y, place.width, text, TextStyle(BrushSize.MEDIUM, InkColour.INK)))))
        }
        if (draft.blockId == null) {
            require(note.textBlocks.none { !it.tombstone && it.role == TextRole.DOCUMENT }) { "Text arrived from another device. Reopen the editor before saving." }
            if (text.isEmpty()) return null
            // The document goes on the first live page (the only sheet of a note without a page list).
            val sheet = note.pages.firstOrNull { !it.tombstone }?.let { p -> note.sheets.first { it.id == p.sheetId } } ?: note.sheets.first()
            return Command(id(), listOf(sheet.creationOperationId), CommandBody.Marks(listOf(
                MarkMutation.AddText(id(), sheet.id, TextRole.DOCUMENT, 0f, 0f, 1600f, text, TextStyle(BrushSize.MEDIUM, InkColour.INK)))))
        }
        val block = note.textBlocks.firstOrNull { it.id == draft.blockId && !it.tombstone }
        require(block != null && block.head.operationId == draft.head && block.text == draft.text) { "This text changed on another device. Copy your draft and reopen the editor." }
        if (text == draft.text) return null
        val splice = splice(draft.text, text)
        return Command(id(), listOf(block.head.operationId), CommandBody.Marks(listOf(
            MarkMutation.SpliceText(block.id, Base.Operation(block.head.operationId), splice.first.toUInt(), splice.second.toUInt(), splice.third))))
    }

    /** Common prefix/suffix on Unicode scalar boundaries; core offsets count UTF-8 bytes. */
    fun splice(before: String, after: String): Triple<Int, Int, String> {
        val a = before.codePoints().toArray(); val b = after.codePoints().toArray()
        var prefix = 0
        while (prefix < minOf(a.size, b.size) && a[prefix] == b[prefix]) prefix++
        var suffix = 0
        while (suffix < minOf(a.size, b.size) - prefix && a[a.size - 1 - suffix] == b[b.size - 1 - suffix]) suffix++
        val start = String(a, 0, prefix).toByteArray().size
        val delete = String(a, prefix, a.size - prefix - suffix).toByteArray().size
        return Triple(start, delete, String(b, prefix, b.size - prefix - suffix))
    }

    /**
     * [typed], an edit of [base], made on [stored] instead, which this phone's last save made of it; the caret stays behind what was typed. An edit
     * clear of that change moves with it, one at its end goes on from there, and one that overlaps it only adds its words after it: none are lost.
     */
    fun rebased(base: String, typed: TextSel, stored: String): TextSel {
        if (typed.text == stored) return typed
        val (at, cut, words) = splice(base, typed.text)
        val (theirs, theirCut, theirWords) = splice(base, stored)
        val grown = theirWords.toByteArray().size
        val (start, delete) = when {
            at >= theirs + theirCut -> at + grown - theirCut to cut
            at + cut <= theirs -> at to cut
            else -> theirs + grown to 0
        }
        val bytes = stored.toByteArray()
        val before = String(bytes, 0, start) + words
        return TextSel(before + String(bytes, start + delete, bytes.size - start - delete), before.length)
    }

    /** What [ask] built: the command and the ask thread's ID. */
    class AskCommand(val command: Command, val threadId: String)

    /**
     * A direct ask, stored as the Mac stores one (`CompanionStore.addAsk` and `apply`): an anchor on the passage, the
     * thread's parent note (a question read by "You"), the question as message 0 and the answer as message 1. So it shows
     * under its passage on both devices. [start] and [end] are UTF-16 offsets into [draft]'s text.
     */
    fun ask(note: NoteSnapshot, draft: TextDraft, start: Int, end: Int, question: String, answer: String, id: () -> String,
        threadId: String? = null, drawing: CompanionBody.Sketch? = null): AskCommand {
        require(note.noteId == draft.noteId && start >= 0 && end > start && end <= draft.text.length)
        val block = note.textBlocks.firstOrNull { it.id == draft.blockId && !it.tombstone }
        require(block != null && block.head.operationId == draft.head && block.text == draft.text) { "The passage changed while the answer was being written. Copy the answer or ask again." }
        val thread = threadId ?: id()
        val words = readable { askThreadCommand(AskThreadInput(block.id, block.head.operationId, PhoneCompanion.utf8Offset(draft.text, start),
            PhoneCompanion.utf8Offset(draft.text, end), thread, question, answer)) }
        return AskCommand(if (drawing == null) words else joined(words, drawing, id), thread)
    }

    /** One answer in words and a drawing, in one step: the words hang from the drawing's anchor, so the two share it. */
    private fun joined(words: Command, drawing: CompanionBody.Sketch, id: () -> String): Command {
        val mutations = (words.body as CommandBody.CompanionMarks).mutations
        val own = mutations.first { it.body is CompanionBody.Anchor }.id
        val shared = mutations.map { m ->
            val body = m.body
            when {
                m.id == own -> CompanionMutation(drawing.anchorId, m.base, m.tombstone, body)
                body is CompanionBody.MarginNote -> CompanionMutation(m.id, m.base, m.tombstone, body.copy(anchorId = drawing.anchorId))
                else -> m
            }
        }
        return words.copy(body = CommandBody.CompanionMarks(shared + CompanionMutation(id(), Base.Absent, false, drawing)))
    }

    /** The command that pins, dismisses or reopens a margin note (the core's), refused in words the screen can show. */
    fun state(note: NoteSnapshot, itemId: String, expectedHead: String, state: MarginState): Command =
        readable { marginStateCommand(note.companionItems, itemId, expectedHead, state) }

    /**
     * What x takes away: the answer [itemId] (its words, and the drawing on the same anchor) or the drawing alone, in one
     * step that depends on those items only, so that the owner's Undo brings it back whoever wrote it.
     */
    fun remove(note: NoteSnapshot, itemId: String, id: () -> String): Command? {
        val item = note.companionItems.firstOrNull { it.id == itemId && !it.tombstone } ?: return null
        val body = item.body as? CompanionBody.MarginNote ?: return SketchCommands.remove(note, itemId, id)
        val dismiss = state(note, itemId, item.head.operationId, MarginState.DISMISSED)
        val drawings = note.companionItems.filter { !it.tombstone && (it.body as? CompanionBody.Sketch)?.anchorId == body.anchorId }
        if (drawings.isEmpty()) return dismiss
        return dismiss.copy(dependencies = (dismiss.dependencies + drawings.map { it.head.operationId }).distinct().sorted(),
            body = CommandBody.CompanionMarks((dismiss.body as CommandBody.CompanionMarks).mutations +
                drawings.map { CompanionMutation(it.id, Base.Operation(it.head.operationId), true, it.body) }))
    }

    /** What [remove] changes: the item, and the drawings that hang where its words do. */
    fun parts(note: NoteSnapshot, itemId: String): List<CompanionItemView> {
        val item = note.companionItems.firstOrNull { it.id == itemId && !it.tombstone } ?: return emptyList()
        val anchor = (item.body as? CompanionBody.MarginNote)?.anchorId
        return listOf(item) + note.companionItems.filter { anchor != null && !it.tombstone && (it.body as? CompanionBody.Sketch)?.anchorId == anchor }
    }

    /** An x taken back: [before] as it was, for whatever of it is not that way now; null when all of it is. */
    fun putBack(note: NoteSnapshot, before: List<CompanionItemView>, id: () -> String): Command? {
        val changed = before.mapNotNull { was ->
            note.companionItems.firstOrNull { it.id == was.id }?.takeIf { it.tombstone || it.body != was.body }?.let { it to was }
        }
        if (changed.isEmpty()) return null
        return Command(id(), changed.map { it.first.head.operationId }.distinct().sorted(), CommandBody.CompanionMarks(
            changed.map { (now, was) -> CompanionMutation(was.id, Base.Operation(now.head.operationId), false, was.body) }))
    }

    /** [standing], stored or about to be, as the change that makes it so: an aside answer's words are found where they are now. */
    fun standTo(note: NoteSnapshot, standing: Standing): StandTo = when (standing) {
        is Standing.InText -> StandTo.InText
        is Standing.Folded -> StandTo.Folded
        is Standing.Aside -> {
            val target = (note.companionItems.firstOrNull { it.id == standing.by }?.body as? CompanionBody.Anchor)?.target as? AnchorTarget.Text
            val block = note.textBlocks.firstOrNull { it.id == target?.blockId && !it.tombstone }
            StandTo.Aside(if (target == null || block == null) null else StandWords(block.id, block.head.operationId, target.start, target.end),
                standing.side, standing.x, standing.y)
        }
    }

    /** A refusal from the core as its detail text alone, without the class name `diagnostic` puts first: the screens show plain words. */
    private inline fun <T> readable(block: () -> T): T = try { block() } catch (e: CoreException) { throw IllegalArgumentException(diagnostic(e).removePrefix("${e.javaClass.simpleName}: "), e) }

    /** A question and its answer, added to the end of thread [threadId], stored as [ask] stores them. */
    fun reply(note: NoteSnapshot, threadId: String, question: String, answer: String, id: () -> String): Command {
        val root = note.companionItems.firstOrNull { it.id == threadId && !it.tombstone }
        require(root != null) { "This thread was removed while the answer was being written. Copy the answer or ask again." }
        require(question.isNotBlank() && answer.isNotBlank())
        val next = nextOrder(note, threadId)
        return Command(id(), listOf(root.head.operationId), CommandBody.CompanionMarks(listOf(
            CompanionMutation(id(), Base.Absent, false, CompanionBody.ThreadMessage(threadId, next, MessageWho.YOU, clipAskText(question), emptyList()))) +
            answerMessages(threadId, next + 1u, pieces(answer), id)))
    }

    /** The rest of a long answer, as more of the companion's messages at the end of thread [threadId]. */
    fun more(note: NoteSnapshot, threadId: String, rest: List<String>, id: () -> String): Command {
        val root = note.companionItems.firstOrNull { it.id == threadId && !it.tombstone }
        require(root != null) { "This thread was removed while the answer was being written. Copy the answer or ask again." }
        return Command(id(), listOf(root.head.operationId), CommandBody.CompanionMarks(answerMessages(threadId, nextOrder(note, threadId), rest, id)))
    }

    private fun nextOrder(note: NoteSnapshot, threadId: String) =
        note.companionItems.mapNotNull { it.body as? CompanionBody.ThreadMessage }.filter { it.marginId == threadId }.maxOfOrNull { it.order + 1u } ?: 0u

    private fun answerMessages(threadId: String, first: UInt, parts: List<String>, id: () -> String) = parts.mapIndexed { i, part ->
        CompanionMutation(id(), Base.Absent, false, CompanionBody.ThreadMessage(threadId, first + i.toUInt(), MessageWho.COMPANION, part, emptyList()))
    }

    /**
     * [answer] in pieces a thread message can hold (the core stores [MAX_ANSWER_BYTES] at most), cut at a line end where there is
     * one in the second half of a piece, and never inside a character. An answer that fits is one piece.
     */
    fun pieces(answer: String): List<String> {
        val out = mutableListOf<String>()
        var rest = answer.trim()
        while (rest.isNotEmpty()) {
            var bytes = 0; var end = 0
            while (end < rest.length) {
                val cp = rest.codePointAt(end); val size = String(Character.toChars(cp)).toByteArray().size
                if (bytes + size > MAX_ANSWER_BYTES) break
                bytes += size; end += Character.charCount(cp)
            }
            if (end < rest.length) rest.lastIndexOf('\n', end - 1).takeIf { it > end / 2 }?.let { end = it }
            out += rest.substring(0, end).trim()
            rest = rest.substring(end).trim()
        }
        return out.filter { it.isNotEmpty() }
    }

    /** The most bytes a thread message holds, the core's limit. */
    private const val MAX_ANSWER_BYTES = 8_192

    fun explanation(note: NoteSnapshot, draft: TextDraft, start: Int, end: Int, answer: String, id: () -> String, began: Began? = null): Command {
        require(note.noteId == draft.noteId && start >= 0 && end > start && end <= draft.text.length)
        val block = note.textBlocks.firstOrNull { it.id == draft.blockId && !it.tombstone }
        require(block != null && block.head.operationId == draft.head && block.text == draft.text) { "The passage changed while generating. Copy the response or request it again." }
        require(answer.isNotBlank() && answer.toByteArray().size <= 64_000)
        return response(block.head.operationId, AnchorTarget.Text(block.id, draft.text.substring(0, start).toByteArray().size.toUInt(),
            draft.text.substring(0, end).toByteArray().size.toUInt(), false), answer, began, id)
    }

    /**
     * A margin note on [target], which stands on the entity whose head is [after], with why Syncr began it (null: asked).
     * One it only noticed arrives folded.
     */
    fun response(after: String, target: AnchorTarget, words: String, began: Began?, id: () -> String): Command {
        val anchor = id()
        return Command(id(), listOf(after), CommandBody.CompanionMarks(listOfNotNull(
            CompanionMutation(anchor, Base.Absent, false, CompanionBody.Anchor(target, began)),
            CompanionMutation(id(), Base.Absent, false, CompanionBody.MarginNote(anchor, MarginKind.EXPLANATION, words, "Companion", MarginState.OPEN, emptyList())),
            if (began == Began.NOTICED) CompanionMutation(id(), Base.Absent, false, CompanionBody.Stand(anchor, Standing.Folded)) else null)))
    }
}
