package dev.syncr.prototype.notes

import dev.syncr.core.CompanionBody
import dev.syncr.core.MessageWho
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.companionThreads

/**
 * What a hold on an answer can do with [id], the answer or a drawing on its own: the [words] to copy, the [drawing] to
 * replay and the web pages it cites. An ask's own question is not part of the answer.
 */
internal class HeldAnswer(val words: String, val drawing: String?, val sources: List<String>)

internal fun heldAnswer(note: NoteSnapshot, id: String): HeldAnswer? {
    val live = note.companionItems.filter { !it.tombstone }
    val body = live.firstOrNull { it.id == id }?.body ?: return null
    if (body is CompanionBody.Sketch) return HeldAnswer("", id, emptyList())
    val margin = body as? CompanionBody.MarginNote
    val anchor = margin?.anchorId ?: id
    val messages = live.mapNotNull { it.body as? CompanionBody.ThreadMessage }.filter { it.marginId == id }.sortedBy { it.order }
    val asked = companionThreads(note.companionItems).any { it.rootId == id && it.isAsk }
    val said = if (asked && messages.firstOrNull()?.who == MessageWho.YOU) messages.drop(1) else messages
    val words = listOfNotNull(margin?.text.takeUnless { asked }) + said.map { it.text }
    val drawing = live.firstOrNull { (it.body as? CompanionBody.Sketch)?.anchorId == anchor }?.id
    val sources = (margin?.sources.orEmpty() + messages.flatMap { it.sources }).map { it.url }.distinct()
        .filter { it.startsWith("https://") || it.startsWith("http://") }
    return HeldAnswer(words.filter { it.isNotBlank() }.joinToString("\n\n"), drawing, sources)
}
