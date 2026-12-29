package dev.syncr.prototype.notes

import dev.syncr.core.*
import dev.syncr.prototype.companion.PhoneCompanion
import dev.syncr.prototype.ui.storeLast
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import org.junit.Assert.*
import org.junit.Test
import java.nio.file.Files

/** What follows a failed save or a box deleted elsewhere (opt-in -PsyncrNativeHost=true). */
class HardeningHostTest {
    /** The real core, with delivery failing on request. */
    private class Failing(private val real: CoreAdapter = GeneratedCoreAdapter()) : CoreAdapter by real {
        @Volatile var fail = false
        override fun open(root: String): LibraryAccess {
            val library = real.open(root)
            return object : LibraryAccess by library {
                override fun openNote(id: String): NoteAccess {
                    val note = library.openNote(id)
                    return object : NoteAccess by note {
                        override fun submit(command: Command): Receipt {
                            if (fail) throw CoreException.StorageIo("Injected delivery failure", true)
                            return note.submit(command)
                        }
                    }
                }
            }
        }
    }

    private class Open(val repo: NotesRepository, val core: Failing) {
        val note get() = repo.state.value.snapshot!!
        /** An edit that cannot be saved until [mend]. */
        suspend fun stuck() {
            core.fail = true
            val samples = SampleChannels(listOf(10f), listOf(20f), listOf(.5f), listOf(0u), null, null)
            assertTrue(repo.stageStroke(InkPreview(newId(), note.sheets.single().id, samples, Brush(BrushFamily.PEN, BrushSize.SMALL, InkColour.INK))))
            repo.retry()
            assertTrue(repo.state.value.unsaved)
        }
        suspend fun mend() { core.fail = false; repo.retry(); repo.state.first { !it.unsaved && !it.busy } }
        fun messages() = note.companionItems.filter { !it.tombstone }.mapNotNull { it.body as? CompanionBody.ThreadMessage }.sortedBy { it.order }
        suspend fun delete(blockId: String) { assertTrue(repo.stageMarks(MarkEdit.Delete(setOf(blockId)))); repo.retry(); assertFalse(repo.state.value.unsaved) }
        /** A free text box holding [text]. */
        suspend fun box(text: String): TextDraft {
            val place = FreePlace(note.sheets.single().id, 10f, 10f, 400f, newId())
            repo.saveText(repo.textDraft(place = place), text)
            return repo.textDraft(place.blockId)
        }
    }

    private fun open(body: suspend CoroutineScope.(Open) -> Unit) = runBlocking {
        val root = Files.createTempDirectory("syncr-hardening-").toFile()
        val core = Failing()
        val repo = NotesRepository(root.absolutePath, core)
        try {
            repo.create("Hardening"); assertNull(repo.state.value.error)
            body(Open(repo, core))
        } finally {
            core.fail = false
            repo.leave(discard = true); repo.releaseLibrary(); root.deleteRecursively()
        }
    }

    private val long = (1..600).joinToString("\n") { "Line $it of a long answer about this passage." }

    @Test fun changingHowSyncrAnswersWhileASaveIsStuckKeepsTheWaitingEdit() = open {
        it.stuck()
        it.repo.setCompanionMode(CompanionMode.WHEN_ASKED)
        assertEquals(1, it.repo.state.value.pending.size)
        it.mend()
        // And when the setting's own save is the one that fails.
        it.core.fail = true
        it.repo.setCompanionMode(CompanionMode.THINKS_WITH_YOU)
        assertTrue(it.repo.state.value.unsaved)
    }

    @Test fun anAnswerWaitsForAStuckSaveAndIsThenKept() = open {
        it.repo.saveText(it.repo.textDraft(), "Why?")
        val draft = it.repo.textDraft()
        it.stuck()
        val ask = launch { it.repo.askInPlace(draft, PhoneCompanion.Span(0, 4), "How?") { "Because." } }
        delay(1_500)
        it.mend()
        ask.join()
        assertEquals(listOf("How?", "Because."), it.messages().map { m -> m.text })
    }

    @Test fun whatSyncrSaidByItselfWaitsForAStuckSaveAndIsThenKept() = open {
        it.repo.saveText(it.repo.textDraft(), "2 + 2 =")
        val draft = it.repo.textDraft()
        it.stuck()
        val said = launch {
            runCatching { it.repo.saveByItself(it.note.noteId, draft, PhoneCompanion.Span(0, 7), null, "Four.", Began.SUM) }
        }
        delay(500)
        it.mend()
        said.join()
        it.repo.state.first { s -> !s.unsaved && !s.busy }
        assertEquals(listOf("Four."), it.note.companionItems.mapNotNull { item -> (item.body as? CompanionBody.MarginNote)?.text })
    }

    @Test fun aLongAnswerIsKeptWholeWhenSavingItsFirstPartFails() = open {
        it.repo.saveText(it.repo.textDraft(), "Why?")
        val draft = it.repo.textDraft()
        it.core.fail = true
        val saved = launch { runCatching { it.repo.saveAsk(draft, PhoneCompanion.Span(0, 4), "How?", long) } }
        delay(500)
        it.mend()
        saved.join()
        assertEquals(listOf("How?") + TextCommands.pieces(long), it.messages().map { m -> m.text })
    }

    @Test fun aLongAnswerOnThePageIsKeptWholeToo() = open {
        it.repo.saveText(it.repo.textDraft(), "Why?")
        val draft = it.repo.textDraft()
        val ask = launch {
            it.repo.askInPlace(draft, PhoneCompanion.Span(0, 4), "How?") { _ -> it.core.fail = true; long }
        }
        delay(1_500)
        it.mend()
        ask.join()
        assertEquals(listOf("How?") + TextCommands.pieces(long), it.messages().map { m -> m.text })
    }

    @Test fun renamingWhileAChangeIsUnsavedSaysSo() = open {
        it.stuck()
        it.repo.rename("Another name")
        assertEquals("Wait for the current changes to finish saving.", it.repo.state.value.error)
    }

    @Test fun wordsTypedIntoABoxRemovedElsewhereGoToTheClipboard() = open {
        val draft = it.box("typed")
        it.delete(draft.blockId!!)
        var copied: String? = null
        storeLast(it.repo, Mutex(), { draft }, "typed and more", false) { words -> copied = words }
        assertEquals("typed and more", copied)
        assertTrue(it.repo.state.value.error!!.contains("removed"))
    }

    @Test fun askingAgainAboutARemovedBoxDoesNotCrash() = open {
        val draft = it.box("Why?")
        val ask = launch { it.repo.askInPlace(draft, PhoneCompanion.Span(0, 4), "How?") { awaitCancellation() } }
        delay(500)
        it.repo.stopAnswer()
        ask.join()
        it.delete(draft.blockId!!)
        it.repo.askAgain()
        assertEquals("The passage changed. Choose it again.", it.repo.state.value.error)
    }
}
