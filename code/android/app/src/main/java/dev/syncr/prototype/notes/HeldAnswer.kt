package dev.syncr.prototype.notes

import dev.syncr.core.CompanionBody
import dev.syncr.core.CompanionItemView
import dev.syncr.core.MessageWho
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.companionThreads

/**
 * What holding answer or drawing [id] offers: [words] to copy, [drawing] to replay, cited pages. An ask's question is not part
 * of the answer.
 */
internal class HeldAnswer(val words: String, val drawing: String?, val sources: List<String>)

/** A thread's messages as they read: by order, and by ID where two devices gave one order. */
internal fun threadMessages(items: Iterable<CompanionItemView>, threadId: String): List<CompanionBody.ThreadMessage> =
    items.mapNotNull { item -> (item.body as? CompanionBody.ThreadMessage)?.takeIf { it.marginId == threadId }?.let { item.id to it } }
        .sortedWith(compareBy({ it.second.order }, { it.first })).map { it.second }

internal fun heldAnswer(note: NoteSnapshot, id: String): HeldAnswer? {
    val live = note.companionItems.filter { !it.tombstone }
    val body = live.firstOrNull { it.id == id }?.body ?: return null
    if (body is CompanionBody.Sketch) return HeldAnswer("", id, emptyList())
    val margin = body as? CompanionBody.MarginNote
    val anchor = margin?.anchorId ?: id
    val messages = threadMessages(live, id)
    val asked = companionThreads(note.companionItems).any { it.rootId == id && it.isAsk }
    val said = if (asked && messages.firstOrNull()?.who == MessageWho.YOU) messages.drop(1) else messages
    val words = listOfNotNull(margin?.text.takeUnless { asked }) + said.map { it.text }
    val drawing = live.firstOrNull { (it.body as? CompanionBody.Sketch)?.anchorId == anchor }?.id
    val sources = (margin?.sources.orEmpty() + messages.flatMap { it.sources }).map { it.url }.distinct()
        .filter { it.startsWith("https://") || it.startsWith("http://") }
    return HeldAnswer(words.filter { it.isNotBlank() }.joinToString("\n\n"), drawing, sources)
}
