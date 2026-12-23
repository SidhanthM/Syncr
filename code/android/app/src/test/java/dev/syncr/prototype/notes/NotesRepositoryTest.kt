package dev.syncr.prototype.notes

import dev.syncr.core.*
import dev.syncr.prototype.ui.SaveRing
import dev.syncr.prototype.ui.saveStatus
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

@OptIn(ExperimentalCoroutinesApi::class)
class NotesRepositoryTest {
    private val samples = SampleChannels(listOf(10f, 20f), listOf(20f, 30f), listOf(.5f, 1f), listOf(0u, 10u), null, null)
    private val brush = Brush(BrushFamily.PEN, BrushSize.MEDIUM, InkColour.INK)
    private val identity = Affine(1.0, 0.0, 0.0, 1.0, 0.0, 0.0)
    private fun snapshot(seq: ULong = 1u, strokes: List<StrokeView> = emptyList(), undo: String? = null, redo: String? = null,
        undoDependencies: List<String> = emptyList(), redoDependencies: List<String> = emptyList()) =
        NoteSnapshot("note", "Test", null, EntityHead("creation", null),
            listOf(SheetView("sheet", "creation")),
            strokes, seq, EventCursor("stream", seq), undo, redo, undoDependencies, redoDependencies, kind = dev.syncr.core.NoteKind.NOTE)
    private fun preview(id: String = "mark") = InkPreview(id, "sheet", samples, brush)

    /** Test-only fake, deliberately no operation reducer or storage implementation. */
    private inner class Fake : CoreAdapter, LibraryAccess, NoteAccess {
        var current = this@NotesRepositoryTest.snapshot()
        /** Notes whose pages are fixed (one 1600 by 2263 page, not auto-height) when opened. */
        val fixed = mutableSetOf<String>()
        private var opened = ""
        var failSubmit: Exception? = null
        /** Refuses just the commands it answers for. */
        var refuse: ((Command) -> Exception?)? = null
        var failSnapshot: Exception? = null
        var failClose = false
        var failCreation = false
        var creationCommitted = false
        var encodeFailure = false
        var afterSubmit: (() -> Unit)? = null
        var changes: MutableList<ChangePage> = mutableListOf()
        val commands = mutableListOf<Command>()
        val creates = mutableListOf<CreateNoteRequest>()
        val recorded = mutableMapOf<String, Receipt>()
        var closes = 0
        var opens = 0
        var releases = 0
        val notebooks = mutableListOf<String>()
        val renamedNotebooks = mutableListOf<Pair<String, String>>()
        var failRenameNotebook = false
        var sampleReads = 0
        /** Recently deleted: note ID -> deletion time. Purged IDs are gone for good. */
        val deleted = mutableMapOf<String, Long>()
        val purged = mutableListOf<String>()
        val trashCalls = mutableListOf<String>()
        var clock = 1_000_000_000_000L
        var failDelete: Exception? = null
        var failRestore: Exception? = null
        var failPurge: Exception? = null
        var encodeCount = 0
        var expectWorker = false
        private fun worker() { if (expectWorker) assertTrue(Thread.currentThread().name.startsWith("repository-test-io")) }
        override fun open(root: String): LibraryAccess { worker(); return this }
        override fun encode(channels: SampleChannels): ByteArray {
            worker(); encodeCount++; if (encodeFailure) throw CoreException.InvalidInput("codec rejected", false)
            return byteArrayOf(1, 2, 3)
        }
        override fun decode(bytes: ByteArray): SampleChannels { worker(); return samples }
        override fun authorId(): String { worker(); return "author" }
        override fun listNotes(): List<NoteSummary> { worker()
            return listOf(NoteSummary("old", "Old", 1u, "Physics", 10, 20, false, kind = dev.syncr.core.NoteKind.NOTE),
                NoteSummary("note", current.title, current.localSequence, current.notebook, 10, 30, current.archived, kind = dev.syncr.core.NoteKind.NOTE))
                .filter { it.id !in deleted && it.id !in purged } }
        override fun deleteNote(id: String) {
            worker(); trashCalls += "delete:$id"; failDelete?.let { throw it }
            if (id !in deleted) deleted[id] = clock
        }
        override fun listDeletedNotes(): List<DeletedNoteSummary> { worker()
            return deleted.entries.sortedByDescending { it.value }.map { (id, at) -> DeletedNoteSummary(id, "Deleted $id", null, at, 10) } }
        override fun restoreNote(id: String) { worker(); trashCalls += "restore:$id"; failRestore?.let { throw it }; deleted -= id }
        override fun purgeNote(id: String) { worker(); trashCalls += "purge:$id"; failPurge?.let { throw it }; deleted -= id; purged += id }
        override fun purgeDeletedOlderThan(cutoffMs: Long): UInt { worker(); trashCalls += "purgeOlderThan:$cutoffMs"
            failPurge?.let { throw it }
            val old = deleted.filterValues { it < cutoffMs }.keys
            old.forEach { deleted -= it; purged += it }
            return old.size.toUInt() }
        val glyphs = mutableMapOf<String, String>()
        override fun listNotebooks(): List<NotebookSummary> { worker(); return notebooks.map { NotebookSummary(it, 0u, glyphs[it] ?: "folder") } }
        override fun createNotebook(name: String) { worker(); if (name !in notebooks) notebooks += name }
        override fun setNotebookGlyph(name: String, glyph: String) { worker(); glyphs[name] = glyph }
        override fun deleteNotebook(name: String) { worker(); notebooks -= name }
        override fun renameNotebook(oldName: String, newName: String) {
            worker(); renamedNotebooks += oldName to newName
            if (failRenameNotebook) throw CoreException.StaleBase("Member changed", true)
            notebooks -= oldName; notebooks += newName
        }
        override fun create(request: CreateNoteRequest): Receipt {
            worker(); creates += request; creationCommitted = true
            if (failCreation) throw CoreException.StorageIo("reply lost", true)
            return Receipt(request.operationId, 1u, current.cursor, false)
        }
        override fun lookupCreation(id: String): OperationLookup { worker(); return if (creationCommitted) OperationLookup.Committed(Receipt(id, 1u, current.cursor, false)) else OperationLookup.NotRecorded }
        override fun openNote(id: String): NoteAccess { worker(); opens++; opened = id; return this }
        override fun release() { worker(); releases++ }
        override fun snapshot(): NoteSnapshot { worker(); failSnapshot?.let { throw it }
            return if (opened in fixed) current.copy(pages = listOf(PageView("sheet", 1600f, 2262.9f, false, false, EntityHead("page", null), null, EntityHead("style", null)))) else current }
        override fun samples(id: String): ByteArray { worker(); sampleReads++; return byteArrayOf(1) }
        override fun submit(command: Command): Receipt {
            worker(); commands += command; failSubmit?.let { throw it }; refuse?.invoke(command)?.let { throw it }
            val receipt = Receipt(command.operationId, 2u, EventCursor("stream", 2u), false)
            recorded[command.operationId] = receipt
            afterSubmit?.invoke()
            return receipt
        }
        override fun lookup(id: String): OperationLookup { worker(); return recorded[id]?.let { OperationLookup.Committed(it) } ?: OperationLookup.NotRecorded }
        override fun changes(cursor: EventCursor): ChangePage { worker(); return if (changes.isNotEmpty()) changes.removeAt(0) else ChangePage.Events(emptyList(), cursor, false) }
        override fun export(path: String): ExportReceipt { worker(); throw CoreException.Internal("backup unavailable", false) }
        override fun closeDurably() { worker(); if (failClose) throw CoreException.StorageIo("checkpoint failed", true); closes++ }
    }
    private fun repo(fake: Fake, dispatcher: CoroutineDispatcher): NotesRepository {
        var ids = 0
        return NotesRepository("/unused", fake, dispatcher) { "id-${++ids}" }
    }

    @Test fun storageFullRetainsCompleteDraftBlocksClosureAndRetriesIdenticalCommand() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        fake.failSubmit = CoreException.StorageFull("Storage is full", true)
        assertTrue(repo.stageStroke(preview())); repo.retry()
        val failed = repo.state.value
        assertTrue(failed.unsaved); assertEquals(SaveRing.ATTENTION, saveStatus(failed).ring)
        assertEquals("StorageFull: Storage is full", failed.error)
        assertEquals(samples, failed.pending.single().preview!!.channels)
        assertFalse(repo.leave()); assertEquals(0, fake.closes)
        val immutable = failed.pending.single().command!!
        fake.failSubmit = null
        fake.afterSubmit = { fake.current = snapshot(2u) }
        repo.retry()
        assertEquals(immutable, fake.commands.last())
        assertSame(fake.commands.first(), fake.commands.last())
        assertEquals(1, fake.encodeCount)
        assertFalse(repo.state.value.unsaved)
        assertEquals(SaveRing.SAVED_ON_PHONE, saveStatus(repo.state.value).ring) // no claim about Mac sync: the link says that itself
        assertTrue(repo.leave()); assertEquals(1, fake.closes)
    }
    @Test fun receiptIsNotEnoughOverlayRemainsUntilSnapshotThenLostReplyUsesLookup() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        fake.afterSubmit = { fake.failSnapshot = CoreException.StorageIo("read failed", true) }
        repo.stageStroke(preview()); repo.retry()
        assertNotNull(repo.state.value.pending.single().receipt)
        assertFalse(repo.leave())
        fake.failSnapshot = null; fake.current = snapshot(2u)
        repo.retry()
        assertTrue(repo.state.value.pending.isEmpty()); assertEquals(1, fake.commands.size)
    }
    @Test fun submitReplyLostUsesPersistedLookupAndNeverAllocatesReplacementIds() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        fake.afterSubmit = { fake.current = snapshot(2u); throw CoreException.StorageIo("reply lost", true) }
        repo.stageStroke(preview()); repo.retry()
        val original = repo.state.value.pending.single().command!!
        assertNull(repo.state.value.pending.single().receipt)
        fake.afterSubmit = null; repo.retry()
        assertEquals(original.operationId, fake.commands.single().operationId)
        assertFalse(repo.state.value.unsaved)
    }
    @Test fun oldSnapshotNeverRemovesAcknowledgedPreviewOrSpins() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        repo.stageStroke(preview()); repo.retry()
        assertNotNull(repo.state.value.pending.single().receipt)
        assertNotNull(repo.state.value.error)
        assertFalse(repo.state.value.busy)
        fake.current = snapshot(2u); repo.retry()
        assertFalse(repo.state.value.unsaved); assertEquals(1, fake.commands.size)
    }
    @Test fun creationReplyLostRetainsOriginalIdsAndLookupRecoversWithoutSecondCreate() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler))
        fake.failCreation = true; repo.create("Hello")
        val original = repo.state.value.creation!!
        assertEquals(original, fake.creates.single()); assertFalse(repo.leave())
        fake.failCreation = false; repo.retry()
        assertEquals(1, fake.creates.size); assertNull(repo.state.value.creation); assertNotNull(repo.state.value.snapshot)
    }
    @Test fun childrenWaitBehindFailedParentAndSurviveSnapshotRefresh() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        repo.stageStroke(preview("one")); repo.stageStroke(preview("two"))
        fake.failSubmit = CoreException.MissingDependency("Parent missing", true); repo.retry(); repo.refresh()
        assertEquals(2, repo.state.value.pending.size); assertEquals(1, fake.commands.size)
        val first = repo.state.value.pending.first().command!!
        fake.failSubmit = null; fake.afterSubmit = { fake.current = snapshot(2u) }; repo.retry()
        assertEquals(first.operationId, fake.commands[1].operationId)
        assertEquals(3, fake.commands.size); assertFalse(repo.state.value.unsaved)
    }
    @Test fun wholeEraserGestureHasOneBatchSortedDependenciesAndCancelDoesNothing() = runTest {
        val fake = Fake()
        fake.current = snapshot(strokes = listOf(
            StrokeView("a", "sheet", "author", EntityHead("z-head", null), identity, brush, false),
            StrokeView("b", "sheet", "author", EntityHead("a-head", null), identity, brush, false)))
        val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        assertFalse(repo.stageMarks(MarkEdit.Delete(emptySet()))); assertEquals(0, fake.commands.size)
        assertTrue(repo.stageMarks(MarkEdit.Delete(setOf("a", "b"))))
        assertEquals(setOf("a", "b"), repo.state.value.pending.single().hidden)
        fake.afterSubmit = { fake.current = snapshot(2u) }; repo.retry()
        val command = fake.commands.single()
        assertEquals(listOf("a-head", "z-head"), command.dependencies)
        assertEquals(2, (command.body as CommandBody.Marks).mutations.size)
        assertFalse(repo.stageMarks(MarkEdit.Delete((1..1025).map { "mark-$it" }.toSet())))
        assertEquals(1, fake.commands.size)
    }
    @Test fun eraserDeletesInkThatIsStillSavingBasedOnItsPendingOperation() = runTest {
        val fake = Fake(); fake.current = snapshot(strokes = listOf(stroke("a", "a-head")))
        val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        assertTrue(repo.stageStroke(preview("new")))
        val added = repo.state.value.pending.single().id
        // No waiting for the save: the delete is based on the stroke's own pending operation.
        assertTrue(repo.stageMarks(MarkEdit.Delete(setOf("new", "a"))))
        val delete = repo.state.value.pending.last().command!!
        assertEquals(listOf("a-head", added).sorted(), delete.dependencies)
        assertEquals(setOf(MarkMutation.DeleteStroke("new", Base.Operation(added)), MarkMutation.DeleteStroke("a", Base.Operation("a-head"))),
            (delete.body as CommandBody.Marks).mutations.toSet())
        // Sweeping the same strokes again stages nothing more.
        assertTrue(repo.stageMarks(MarkEdit.Delete(setOf("new"))))
        assertEquals(2, repo.state.value.pending.size)
        fake.afterSubmit = { fake.current = snapshot(2u) }; repo.retry()
        assertEquals(listOf(added, delete.operationId), fake.commands.map { it.operationId })
    }
    @Test fun oneEraserGestureIsOneUndoAndRedoStepAcrossItsCommands() = runTest {
        for (redo in listOf(false, true)) {
            val fake = Fake(); fake.current = snapshot(strokes = listOf(stroke("a", "a-head"), stroke("b", "b-head"), stroke("c", "c-head")))
            val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
            assertTrue(repo.stageMarks(MarkEdit.Delete(setOf("a"), gesture = "g")))
            assertTrue(repo.stageMarks(MarkEdit.Delete(setOf("b"), gesture = "g")))
            assertTrue(repo.stageMarks(MarkEdit.Delete(setOf("c"))))
            val (first, second, other) = repo.state.value.pending.map { it.id }
            fake.afterSubmit = { fake.current = snapshot(2u) }; repo.retry()
            fake.commands.clear()
            // History walks back through the gesture's commands, saving each before the next.
            val targets = ArrayDeque(listOf(second, first, other))
            fun history() = snapshot(3u, undo = if (redo) null else targets.first(), redo = if (redo) targets.first() else null)
            fake.current = history(); repo.refresh()
            fake.afterSubmit = { targets.removeFirst(); fake.current = history() }
            repo.history(redo)
            val expected = listOf(second, first).map { if (redo) CommandBody.Redo(it) else CommandBody.Undo(it) }
            assertEquals(expected, fake.commands.map { it.body })
            assertFalse(repo.state.value.unsaved)
        }
    }
    @Test fun undoRedoCaptureOnlyMatchingExactDependenciesAndNeverRebaseStaleRetryOrExport() = runTest {
        for (redo in listOf(false, true)) {
            val fake = Fake()
            val heads = mutableListOf("a-affected", "z-affected")
            fake.current = snapshot(strokes = listOf(
                StrokeView("unrelated", "sheet", "author", EntityHead("unrelated-head", null), identity, brush, false)),
                undo = "undo-target", redo = "redo-target",
                undoDependencies = if (redo) listOf("wrong-undo-head") else heads,
                redoDependencies = if (redo) heads else listOf("wrong-redo-head"))
            val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
            fake.failSubmit = CoreException.StorageIo("Disk busy", true); repo.history(redo)
            val original = fake.commands.single()
            assertEquals(if (redo) CommandBody.Redo("redo-target") else CommandBody.Undo("undo-target"), original.body)
            assertEquals(listOf("a-affected", "z-affected"), original.dependencies)
            assertTrue(repo.state.value.unsaved)
            heads.clear() // Generated records/lists are mutable; staged dependencies must be detached.
            fake.current = snapshot(3u, undo = "new-undo", redo = "new-redo",
                undoDependencies = listOf("new-head"), redoDependencies = listOf("new-head"))
            repo.refresh()
            repo.exportRecovery { assertSame(original, it.commands.single()) }
            repo.retry()
            assertSame(original, fake.commands.last())
            assertEquals(listOf("a-affected", "z-affected"), original.dependencies)
            fake.failSubmit = null; repo.retry()
            assertSame(original, fake.commands.last()); assertFalse(repo.state.value.unsaved)
        }
    }
    @Test fun aRefusedUndoIsDroppedAndInkWrittenAfterItIsSaved() = runTest {
        val fake = Fake(); fake.current = snapshot(undo = "target", undoDependencies = listOf("head"))
        val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        fake.failSubmit = CoreException.StorageIo("Disk busy", true); repo.history(false)
        assertTrue(repo.stageStroke(preview("later")))
        fake.failSubmit = null
        fake.refuse = { if (it.body is CommandBody.Undo) CoreException.StaleBase("Ink changed", false) else null }
        fake.afterSubmit = { fake.current = snapshot(2u) }; repo.retry()
        assertEquals(1, fake.commands.count { it.body is CommandBody.Marks })
        assertTrue(fake.commands.last().body is CommandBody.Marks)
        assertFalse(repo.state.value.unsaved); assertTrue(repo.state.value.setAside.isEmpty())
        assertEquals("Could not undo that. Nothing changed.", repo.state.value.error)
    }
    @Test fun aRefusedEditIsSetAsideWithWhatNamesItAndKeptForExport() = runTest {
        // Text the core will not take, a stale edit after a merge, a move over the size limit.
        for (refusal in listOf(CoreException.InvalidText("Text must not contain NUL or carriage returns", false),
            CoreException.StaleBase("Ink changed", false), CoreException.ResourceLimit("Too many strokes", false))) {
            val fake = Fake(); fake.current = snapshot(strokes = listOf(stroke("a", "a-head")))
            val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
            fake.failSubmit = CoreException.StorageIo("Disk busy", true)
            assertTrue(repo.stageStroke(preview("first")))
            assertTrue(repo.stageStroke(preview("second")))
            val first = repo.state.value.pending.first().id
            repo.retry()
            // A delete of the first stroke names its operation; a delete of "a" and a new stroke do not.
            assertTrue(repo.stageMarks(MarkEdit.Delete(setOf("first"))))
            val dependent = repo.state.value.pending.last().id
            fake.failSubmit = null
            fake.refuse = { if (it.operationId == first) refusal else null }
            fake.afterSubmit = { fake.current = snapshot(2u) }; repo.retry()
            assertFalse(repo.state.value.unsaved)
            assertEquals(listOf(first, dependent), repo.state.value.setAside.map { it.operationId })
            assertTrue(fake.commands.any { it.body is CommandBody.Marks && it.operationId !in listOf(first, dependent) })
            assertTrue(repo.state.value.error!!.startsWith("One change could not be saved and was set aside."))
            // The note cannot be left without the owner exporting or discarding what was set aside, and export hands it over.
            assertFalse(repo.leave())
            repo.exportRecovery { assertEquals(listOf(first, dependent), it.commands.map { c -> c.operationId }) }
            assertTrue(repo.state.value.setAside.isEmpty()); assertTrue(repo.leave())
        }
    }
    @Test fun aRetryableFailureStillStopsTheQueue() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        assertTrue(repo.stageStroke(preview("one"))); assertTrue(repo.stageStroke(preview("two")))
        fake.failSubmit = CoreException.StorageFull("Storage is full", true); repo.retry()
        assertEquals(2, repo.state.value.pending.size); assertTrue(repo.state.value.setAside.isEmpty())
    }
    @Test fun absentHistoryTargetStagesNothing() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        repo.history(false); repo.history(true)
        assertTrue(fake.commands.isEmpty()); assertFalse(repo.state.value.unsaved)
    }
    @Test fun firstSheetProvenanceIsCapturedBeforeRefreshAndExportPreparesPayloadOnlyOnce() = runTest {
        val fake = Fake()
        fake.current = snapshot().copy(sheets = listOf(SheetView("sheet", "first-creation"), SheetView("old-sheet", "old-creation")))
        val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        assertFalse(repo.stageStroke(preview().copy(sheetId = "unknown")))
        assertFalse(repo.stageStroke(preview().copy(sheetId = "old-sheet")))
        assertTrue(repo.stageStroke(preview()))
        assertEquals(listOf("first-creation"), repo.state.value.pending.single().dependencies)
        fake.current = snapshot()
        repo.refresh()
        var original: Command? = null
        repo.exportRecovery { original = it.commands.single(); throw IOException("destination failed") }
        assertFalse(repo.state.value.recoveryExported)
        assertSame(original, repo.state.value.pending.single().command)
        fake.encodeFailure = true // A prepared payload must never be encoded again.
        repo.exportRecovery { assertSame(original, it.commands.single()) }
        fake.failSubmit = CoreException.StorageFull("Storage is full", true); repo.retry()
        assertSame(original, fake.commands.single())
        assertEquals(listOf("first-creation"), original!!.dependencies)
        val add = (original!!.body as CommandBody.Marks).mutations.single() as MarkMutation.AddStroke
        assertEquals("sheet", add.sheetId); assertEquals("mark", add.markId)
        assertArrayEquals(byteArrayOf(1, 2, 3), add.samples)
        fake.failSubmit = null; fake.afterSubmit = { fake.current = snapshot(2u) }; repo.retry()
        assertSame(original, fake.commands.last()); assertEquals(1, fake.encodeCount)
        assertFalse(repo.state.value.unsaved)
    }
    @Test fun recoveryNeedsSuccessfulDestinationCloseAndNewDraftRevokesAuthorization() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        repo.stageStroke(preview())
        repo.exportRecovery { throw IOException("destination close failed") }
        assertFalse(repo.state.value.recoveryExported); assertFalse(repo.leave())
        var archive: RecoveryData? = null
        repo.exportRecovery { archive = it }
        assertEquals("author", archive!!.authorId)
        assertTrue((archive!!.commands.single().body as CommandBody.Marks).mutations.single() is MarkMutation.AddStroke)
        assertTrue(repo.state.value.recoveryExported); assertTrue(repo.state.value.unsaved)
        repo.stageStroke(preview("new")); assertFalse(repo.state.value.recoveryExported); assertFalse(repo.leave())
        repo.exportRecovery { }
        assertTrue(repo.leave()); assertTrue(repo.state.value.pending.isEmpty())
    }
    @Test fun draftAddedDuringDestinationWriteIsNotAuthorizedByEarlierExport() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        repo.stageStroke(preview()); repo.exportRecovery { repo.stageStroke(preview("newer")) }
        assertFalse(repo.state.value.recoveryExported); assertFalse(repo.leave())
    }
    @Test fun failedDurableCloseDoesNotReleaseOrDiscardEvenWithExplicitDiscard() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        repo.stageStroke(preview()); fake.failClose = true
        assertFalse(repo.leave(discard = true)); assertTrue(repo.state.value.unsaved)
        assertEquals(0, fake.closes); assertEquals(0, fake.releases)
        fake.failClose = false; assertTrue(repo.leave(discard = true)); repo.releaseLibrary()
        assertEquals(1, fake.closes); assertEquals(1, fake.releases)
    }
    @Test fun resyncInvalidatesRatherThanReducingAndSampleCacheSurvivesRefresh() = runTest {
        val fake = Fake()
        fake.current = snapshot(strokes = listOf(StrokeView("a", "sheet", "author", EntityHead("head", null), identity, brush, false)))
        fake.changes += ChangePage.ResyncRequired
        val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note"); repo.refresh()
        assertEquals(fake.current, repo.state.value.snapshot); assertEquals(1, fake.sampleReads)
    }
    @Test fun codecFailureRetainsRawMeasuredDraftAndNeverSendsFakeSamples() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        fake.encodeFailure = true; repo.stageStroke(preview()); repo.retry()
        assertEquals(samples, repo.state.value.pending.single().preview!!.channels)
        assertTrue(fake.commands.isEmpty()); assertFalse(repo.leave())
    }
    @Test fun delayedSaveRemainsUnsavedAndDurableCloseSerializesBehindIt() = runBlocking {
        val dispatcher = Executors.newSingleThreadExecutor().asCoroutineDispatcher()
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        try {
            val fake = Fake(); val repo = repo(fake, dispatcher); repo.open("note")
            fake.afterSubmit = {
                entered.countDown(); check(release.await(5, TimeUnit.SECONDS))
                fake.current = snapshot(2u)
            }
            repo.stageStroke(preview())
            val save = launch(start = CoroutineStart.UNDISPATCHED) { repo.retry() }
            assertTrue(entered.await(5, TimeUnit.SECONDS))
            assertTrue(repo.state.value.unsaved); assertEquals(SaveRing.SAVING, saveStatus(repo.state.value).ring)
            assertEquals(0, fake.closes)
            val close = async(start = CoroutineStart.UNDISPATCHED) { repo.leave() }
            release.countDown(); save.join(); assertTrue(close.await())
            assertEquals(1, fake.closes); assertFalse(repo.state.value.unsaved)
        } finally { release.countDown(); dispatcher.close() }
    }
    @Test fun allBlockingCallsIncludingCodecAndCloseRunOnInjectedWorker() = runBlocking {
        val dispatcher = Executors.newSingleThreadExecutor { r -> Thread(r, "repository-test-io") }.asCoroutineDispatcher()
        try {
            val fake = Fake(); fake.expectWorker = true
            val repo = repo(fake, dispatcher); repo.loadLibrary(); repo.open("note")
            fake.afterSubmit = { fake.current = snapshot(2u) }
            repo.stageStroke(preview()); repo.retry(); repo.refresh(); repo.leave(); repo.releaseLibrary()
        } finally { dispatcher.close() }
    }

    private fun stroke(id: String, head: String, transform: Affine = identity, colour: InkColour = InkColour.INK) =
        StrokeView(id, "sheet", "author", EntityHead(head, null), transform, brush.copy(colour = colour), false)

    @Test fun eachSelectionGestureIsOneAtomicMarksCommandWithCurrentHeadsAndComposedTransforms() = runTest {
        val fake = Fake()
        val existing = Affine(2.0, 0.0, 0.0, 2.0, 5.0, 5.0)
        fake.current = snapshot(strokes = listOf(stroke("a", "z-head", existing, InkColour.RED), stroke("b", "a-head")))
        val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        val move = translation(10.0, 20.0)
        assertTrue(repo.stageMarks(MarkEdit.Transform(setOf("a", "b"), move)))
        val staged = repo.state.value.pending.single()
        assertEquals(compose(move, existing), staged.transforms["a"]); assertEquals(move, staged.transforms["b"])
        fake.afterSubmit = { fake.current = fake.current.copy(localSequence = 2u, cursor = EventCursor("stream", 2u)) }; repo.retry()
        val transform = fake.commands.single()
        assertEquals(listOf("a-head", "z-head"), transform.dependencies)
        assertEquals(setOf(MarkMutation.TransformStroke("a", Base.Operation("z-head"), Affine(2.0, 0.0, 0.0, 2.0, 15.0, 25.0)),
            MarkMutation.TransformStroke("b", Base.Operation("a-head"), Affine(1.0, 0.0, 0.0, 1.0, 10.0, 20.0))),
            (transform.body as CommandBody.Marks).mutations.toSet())
        // Restyle sends only marks whose colour changes; a no-op recolour stages nothing.
        assertTrue(repo.stageMarks(MarkEdit.Style(setOf("a", "b"), StyleChange.Ink(Ink.Named(InkColour.RED)))))
        assertEquals(mapOf("b" to brush.copy(colour = InkColour.RED)), repo.state.value.pending.single().restyles)
        repo.retry()
        val restyle = fake.commands.last()
        assertEquals(listOf("a-head"), restyle.dependencies)
        assertEquals(listOf(MarkMutation.RestyleStroke("b", Base.Operation("a-head"), brush.copy(colour = InkColour.RED))),
            (restyle.body as CommandBody.Marks).mutations)
        fake.current = snapshot(3u, strokes = listOf(stroke("a", "h1", colour = InkColour.RED), stroke("b", "h2", colour = InkColour.RED)))
        repo.refresh()
        assertFalse(repo.stageMarks(MarkEdit.Style(setOf("a", "b"), StyleChange.Ink(Ink.Named(InkColour.RED)))))
        assertTrue(repo.stageMarks(MarkEdit.Delete(setOf("a", "b"))))
        assertEquals(setOf("a", "b"), repo.state.value.pending.single().hidden)
        repo.retry()
        assertEquals(3, fake.commands.size)
        assertTrue((fake.commands.last().body as CommandBody.Marks).mutations.all { it is MarkMutation.DeleteStroke })
    }
    @Test fun selectionEditsWaitForSavedInkRejectSingularAndOversizedGestures() = runTest {
        val fake = Fake(); fake.current = snapshot(strokes = listOf(stroke("a", "head")))
        val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        assertFalse(repo.stageMarks(MarkEdit.Transform(setOf("a"), scaleAbout(0.0, 0.0, 0.0))))
        assertTrue(repo.state.value.pending.isEmpty())
        assertFalse(repo.stageMarks(MarkEdit.Transform((1..1025).map { "m$it" }.toSet(), translation(1.0, 1.0))))
        assertEquals("That's too many strokes at once (1,024 at most). Nothing changed.", repo.state.value.error)
        assertFalse(repo.stageMarks(MarkEdit.Transform(setOf("missing"), translation(1.0, 1.0))))
        repo.stageStroke(preview("unsaved"))
        assertFalse(repo.stageMarks(MarkEdit.Transform(setOf("a"), translation(1.0, 1.0))))
        assertTrue(repo.state.value.error!!.startsWith("Wait a moment"))
        assertEquals(1, repo.state.value.pending.size)
        assertTrue(fake.commands.isEmpty())
    }
    @Test fun drawingFarDownAndRightSubmitsOnlyInkWithoutAddingStructure() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        val far = preview().copy(channels = samples.copy(x = listOf(3200f, 4700f), y = listOf(10000f, 11000f)))
        assertTrue(repo.stageStroke(far))
        fake.afterSubmit = { fake.current = snapshot(2u) }
        repo.retry()
        val add = ((fake.commands.single().body as CommandBody.Marks).mutations.single() as MarkMutation.AddStroke)
        assertEquals("sheet", add.sheetId)
        assertEquals(1, repo.state.value.snapshot!!.sheets.size)
        assertFalse(repo.state.value.unsaved)
    }
    @Test fun createUsesCanvasAndTheChosenNotebook() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler))
        repo.create("Canvas note")
        assertEquals("Canvas note", fake.creates.single().title); assertNull(fake.creates.single().notebook)
        val other = Fake(); val second = repo(other, StandardTestDispatcher(testScheduler))
        second.create("Physics note", "Physics")
        assertEquals("Physics", other.creates.single().notebook)
    }
    @Test fun movingClosedNoteOpensSubmitsOneSetNotebookAndClosesDurablyWithImmutableRetry() = runTest {
        val fake = Fake(); fake.current = snapshot().copy(metadataHead = EntityHead("meta", null))
        val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.loadLibrary()
        assertEquals(listOf("note", "old"), repo.state.value.notes.map { it.id }) // newest modified first
        fake.failSubmit = CoreException.StorageFull("Storage is full", true)
        repo.moveNote("note", "Physics")
        val task = repo.state.value.libraryTask as LibraryTask.EditNote
        val command = task.command!!
        assertEquals(CommandBody.SetNotebook("Physics", Base.Operation("meta")), command.body)
        assertEquals(listOf("meta"), command.dependencies)
        assertEquals("StorageFull: Storage is full", repo.state.value.error)
        assertNull(repo.state.value.snapshot); assertEquals(0, fake.closes)
        // Retry: the side handle is durably closed first, then the SAME command is resubmitted.
        fake.failSubmit = null
        fake.afterSubmit = { fake.current = fake.current.copy(notebook = "Physics", localSequence = 2u) }
        repo.retry()
        assertSame(command, fake.commands.last()); assertEquals(2, fake.commands.size)
        assertEquals(2, fake.closes); assertEquals(2, fake.opens)
        assertNull(repo.state.value.libraryTask); assertNull(repo.state.value.error); assertNull(repo.state.value.snapshot)
        assertEquals("Physics", repo.state.value.notes.first { it.id == "note" }.notebook) // read back from the core
    }
    @Test fun peekReadsAClosedNoteThroughASideHandleAndTouchesNoEditorState() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.loadLibrary()
        fake.current = snapshot(strokes = listOf(StrokeView("a", "sheet", "author", EntityHead("head", null), identity, brush, false),
            StrokeView("gone", "sheet", "author", EntityHead("gone-head", null), identity, brush, true)))
        val copy = repo.peek("note")!!
        assertEquals(setOf("a", "gone"), copy.strokeIds)           // an erased stroke is still "in the copy"
        assertEquals(setOf("a"), copy.samples.keys)                // but only live strokes are decoded
        assertEquals(1, fake.sampleReads); assertEquals(1, fake.opens); assertEquals(1, fake.closes) // the side handle is closed again
        assertNull(repo.state.value.snapshot); assertNull(repo.state.value.error); assertFalse(repo.state.value.busy)
        // Strokes the caller already decoded are not decoded again.
        assertSame(samples, repo.peek("note", mapOf("a" to samples))!!.samples["a"]); assertEquals(1, fake.sampleReads)
        assertNull(repo.peek("nobody"))                            // a note the phone does not have
    }
    @Test fun peekOfTheOpenNoteIsTheEditorsOwnSnapshotWithNothingStaged() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        val opens = fake.opens
        val copy = repo.peek("note")!!
        assertEquals(opens, fake.opens)                            // no second handle on a note the editor holds
        assertEquals(repo.state.value.snapshot, copy.snapshot)
        assertEquals("note", copy.noteId)
    }
    @Test fun lostMoveReplyIsResolvedByLookupNotResubmitted() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler))
        fake.afterSubmit = { throw CoreException.StorageIo("reply lost", true) }
        repo.renameNote("note", "Renamed")
        assertNotNull(repo.state.value.libraryTask)
        fake.afterSubmit = null; repo.retry()
        assertEquals(1, fake.commands.size); assertTrue(fake.commands.single().body is CommandBody.RenameNote)
        assertNull(repo.state.value.libraryTask)
        repo.releaseLibrary(); assertEquals(fake.opens, fake.closes); assertEquals(1, fake.releases)
    }
    @Test fun aNotebookGlyphIsChosenAtCreationAndChangedLaterAndShownFromTheNextList() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.loadLibrary()
        repo.createNotebook("Physics", "flask"); repo.createNotebook("Recipes")
        assertEquals(listOf("Physics" to "flask", "Recipes" to "folder"), repo.state.value.notebooks.map { it.name to it.glyph })
        repo.setNotebookGlyph("Recipes", "heart")
        assertEquals(listOf("Physics" to "flask", "Recipes" to "heart"), repo.state.value.notebooks.map { it.name to it.glyph })
    }
    @Test fun notebookRenameRetriesTheSameCallAndCreateDeleteReloadFromCore() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.loadLibrary()
        repo.createNotebook("Physics"); assertEquals(listOf("Physics"), repo.state.value.notebooks.map { it.name })
        fake.failRenameNotebook = true; repo.renameNotebook("Physics", "Mechanics")
        assertNotNull(repo.state.value.libraryTask); assertNotNull(repo.state.value.error)
        fake.failRenameNotebook = false; repo.retry()
        assertEquals(listOf("Physics" to "Mechanics", "Physics" to "Mechanics"), fake.renamedNotebooks)
        assertEquals(listOf("Mechanics"), repo.state.value.notebooks.map { it.name }); assertNull(repo.state.value.libraryTask)
        repo.deleteNotebook("Mechanics"); assertTrue(repo.state.value.notebooks.isEmpty())
    }
    @Test fun leavingBuildsThumbnailFromDurableSnapshotWithoutExtraCoreReads() = runTest {
        val fake = Fake(); fake.current = snapshot(strokes = listOf(stroke("a", "head")))
        val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        val reads = fake.sampleReads; val opens = fake.opens
        assertTrue(repo.leave())
        val thumbnail = repo.state.value.thumbnails.getValue("note")
        assertEquals(1, thumbnail.strokes.size); assertEquals(fake.current.localSequence, thumbnail.localSequence)
        assertEquals(reads, fake.sampleReads); assertEquals(opens, fake.opens)
        // Library thumbnails for the other note open a side handle on the worker and close it durably.
        repo.loadThumbnails()
        assertEquals(setOf("note", "old"), repo.state.value.thumbnails.keys)
        assertEquals(fake.opens, fake.closes)
    }

    private fun thumbnail(seq: ULong) = Thumbnail(seq, 1600f, 3200f, emptyList())

    @Test fun archivingClosedNoteSubmitsOneSetArchivedRetriedUnchangedAndUnarchiveIsTheSamePath() = runTest {
        val fake = Fake(); fake.current = snapshot().copy(metadataHead = EntityHead("meta", null))
        val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.loadLibrary()
        fake.failSubmit = CoreException.StorageIo("disk", true)
        repo.archiveNote("note", true)
        val task = repo.state.value.libraryTask as LibraryTask.EditNote
        val command = task.command!!
        assertEquals(CommandBody.SetArchived(true, Base.Operation("meta")), command.body)
        assertEquals(listOf("meta"), command.dependencies)
        assertEquals("Couldn't archive the note. Nothing changed.", dev.syncr.prototype.ui.libraryTaskFailure(task))
        assertFalse(repo.state.value.notes.first { it.id == "note" }.archived) // never shown before the receipt
        fake.failSubmit = null
        fake.afterSubmit = { fake.current = fake.current.copy(archived = true, localSequence = 2u) }
        repo.retry()
        assertSame(command, fake.commands.last()); assertEquals(fake.opens, fake.closes)
        assertNull(repo.state.value.libraryTask)
        assertTrue(repo.state.value.notes.first { it.id == "note" }.archived) // read back from the core
        fake.current = fake.current.copy(metadataHead = EntityHead(command.operationId, null))
        fake.afterSubmit = { fake.current = fake.current.copy(archived = false, localSequence = 3u) }
        repo.archiveNote("note", false)
        assertEquals(CommandBody.SetArchived(false, Base.Operation(command.operationId)), fake.commands.last().body)
        assertFalse(repo.state.value.notes.first { it.id == "note" }.archived)
    }
    @Test fun archivingTheOpenNoteStagesOneMetadataCommand() = runTest {
        val fake = Fake(); fake.current = snapshot().copy(metadataHead = EntityHead("meta", null))
        val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        fake.afterSubmit = { fake.current = fake.current.copy(archived = true, localSequence = 2u, cursor = EventCursor("stream", 2u)) }
        repo.archiveOpenNote(true)
        assertEquals(Command("id-1", listOf("meta"), CommandBody.SetArchived(true, Base.Operation("meta"))), fake.commands.single())
        assertTrue(repo.state.value.snapshot!!.archived); assertFalse(repo.state.value.unsaved)
    }
    @Test fun deleteMovesToRecentlyDeletedOffersUndoAndUndoRestores() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.loadLibrary()
        repo.deleteNote("note")
        assertEquals(listOf("delete:note"), fake.trashCalls)
        assertEquals("note", repo.state.value.recentlyDeleted)
        assertEquals(listOf("old"), repo.state.value.notes.map { it.id })
        assertEquals(listOf("note"), repo.state.value.deleted.map { it.id })
        assertNull(repo.state.value.libraryTask); assertNull(repo.state.value.error)
        repo.undoDelete()
        assertEquals(listOf("delete:note", "restore:note"), fake.trashCalls)
        assertNull(repo.state.value.recentlyDeleted)
        assertEquals(setOf("note", "old"), repo.state.value.notes.map { it.id }.toSet())
        assertTrue(repo.state.value.deleted.isEmpty())
        repo.undoDelete(); assertEquals(2, fake.trashCalls.size) // nothing left to undo
    }
    @Test fun failedDeleteLeavesTheNoteVisibleWithAnErrorAndRetryIsTheSameCall() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.loadLibrary()
        fake.failDelete = CoreException.StorageIo("disk", true)
        repo.deleteNote("note")
        assertEquals(LibraryTask.DeleteNote("note"), repo.state.value.libraryTask)
        assertEquals("StorageIo: disk", repo.state.value.error)
        // The UI explains the retained task; its exact copy is ui/'s to own.
        assertTrue(dev.syncr.prototype.ui.libraryTaskFailure(repo.state.value.libraryTask)!!
            .startsWith("Couldn't move the note to Recently deleted."))
        assertTrue(repo.state.value.notes.any { it.id == "note" }); assertNull(repo.state.value.recentlyDeleted)
        repo.deleteNote("old") // one library task at a time
        assertEquals(listOf("delete:note"), fake.trashCalls)
        fake.failDelete = null; repo.retry()
        assertEquals(listOf("delete:note", "delete:note"), fake.trashCalls)
        assertFalse(repo.state.value.notes.any { it.id == "note" }); assertEquals("note", repo.state.value.recentlyDeleted)
        assertNull(repo.state.value.error)
    }
    @Test fun aNoteIsNeverDeletedFromTheLibraryWhileOpen() = runTest {
        val fake = Fake(); val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        repo.deleteNote("note"); repo.archiveNote("note", true)
        assertTrue(fake.trashCalls.isEmpty()); assertTrue(fake.commands.isEmpty()); assertNull(repo.state.value.libraryTask)
        assertTrue(repo.leave()); repo.deleteNote("note")
        assertEquals(listOf("delete:note"), fake.trashCalls); assertEquals(fake.opens, fake.closes)
    }
    @Test fun restoreAndDeleteForeverFromRecentlyDeletedDropTheThumbnailOnlyWhenPurged() = runTest {
        val dir = java.nio.file.Files.createTempDirectory("thumbs").toFile()
        try {
            val fake = Fake(); var ids = 0
            val repo = NotesRepository("/unused", fake, StandardTestDispatcher(testScheduler), thumbnailDir = dir, now = { fake.clock }) { "id-${++ids}" }
            ThumbnailCache.write(dir, "note", thumbnail(1u)); ThumbnailCache.write(dir, "old", thumbnail(1u))
            repo.loadLibrary(); repo.deleteNote("note"); repo.dismissDeleted()
            assertNull(repo.state.value.recentlyDeleted)
            repo.loadLibrary() // a deleted note keeps its card for a restore
            assertNotNull(ThumbnailCache.read(dir, "note", 1u))
            fake.failRestore = CoreException.IdCollision("taken", false)
            repo.restoreNote("note")
            assertEquals(LibraryTask.RestoreNote("note"), repo.state.value.libraryTask)
            assertTrue(dev.syncr.prototype.ui.libraryTaskFailure(repo.state.value.libraryTask)!!.startsWith("Couldn't restore the note."))
            repo.dismissMessage(); fake.failRestore = null
            repo.restoreNote("note"); assertTrue(repo.state.value.notes.any { it.id == "note" })
            repo.deleteNote("note")
            fake.failPurge = CoreException.StorageIo("disk", true); repo.purgeNote("note")
            assertEquals(listOf("note"), repo.state.value.deleted.map { it.id }); assertNotNull(repo.state.value.error)
            assertNotNull(ThumbnailCache.read(dir, "note", 1u))
            fake.failPurge = null; repo.retry()
            assertTrue(repo.state.value.deleted.isEmpty()); assertEquals(listOf("note"), fake.purged)
            assertNull(ThumbnailCache.read(dir, "note", 1u)); assertNotNull(ThumbnailCache.read(dir, "old", 1u))
            assertFalse("note" in repo.state.value.thumbnails)
        } finally { dir.deleteRecursively() }
    }
    @Test fun libraryLoadPurgesOnlyNotesAnEarlierLoadOnAnEarlierDayFoundPastTheirDateAndTheirThumbnails() = runTest {
        val dir = java.nio.file.Files.createTempDirectory("thumbs").toFile()
        try {
            val fake = Fake(); var ids = 0
            val seen = File(dir, "expired-seen")
            val repo = NotesRepository("/unused", fake, StandardTestDispatcher(testScheduler), thumbnailDir = dir, now = { fake.clock }, expiredSeen = seen) { "id-${++ids}" }
            ThumbnailCache.write(dir, "note", thumbnail(1u)); ThumbnailCache.write(dir, "old", thumbnail(1u))
            ThumbnailCache.write(dir, "GONE", thumbnail(1u)) // orphan from an interrupted purge
            val day = 24L * 60 * 60 * 1000
            fake.deleted["note"] = fake.clock - 31 * day
            fake.deleted["old"] = fake.clock - 29 * day
            // One reading of the clock deletes nothing, however far ahead it is.
            repo.loadLibrary(); repo.loadLibrary()
            assertTrue(fake.purged.isEmpty()); assertEquals(setOf("note", "old"), repo.state.value.deleted.map { it.id }.toSet())
            assertNotNull(ThumbnailCache.read(dir, "note", 1u))
            // The next day, "note" was already past its date at the earlier load, and "old" is past it only now.
            fake.clock += day + 1
            repo.loadLibrary()
            assertEquals(listOf("note"), fake.purged); assertEquals(listOf("old"), repo.state.value.deleted.map { it.id })
            assertNull(ThumbnailCache.read(dir, "note", 1u)); assertNull(ThumbnailCache.read(dir, "GONE", 1u))
            assertNotNull(ThumbnailCache.read(dir, "old", 1u))
            // A clock set back finds nothing past its date, so the record empties and a later wrong clock starts again.
            fake.clock -= 10 * day; repo.loadLibrary()
            assertEquals(listOf("note"), fake.purged)
            // A purge failure is housekeeping: no error, the expired note simply stays listed.
            fake.clock += 40 * day; repo.loadLibrary(); fake.clock += 2 * day; fake.failPurge = CoreException.StorageIo("disk", true)
            repo.loadLibrary()
            assertNull(repo.state.value.error); assertEquals(listOf("old"), repo.state.value.deleted.map { it.id })
            assertNotNull(ThumbnailCache.read(dir, "old", 1u))
        } finally { dir.deleteRecursively() }
    }
    @Test fun readModeRefusesEveryEditToTheOpenNoteAndSubmitsNothing() = runTest {
        val fake = Fake()
        fake.current = snapshot(strokes = listOf(StrokeView("old-stroke", "sheet", "x", EntityHead("h", null), identity, brush, false)), undo = "target", redo = "again")
        val repo = repo(fake, StandardTestDispatcher(testScheduler)); repo.open("note")
        val before = repo.state.value.snapshot
        repo.readOnly = true
        assertFalse(repo.stageStroke(preview()))
        assertFalse(repo.stageMarks(MarkEdit.Delete(setOf("old-stroke"))))
        assertFalse(repo.stageMarks(MarkEdit.Delete(setOf("old-stroke"))))
        repo.saveText(repo.textDraft(), "typed in read mode")
        repo.rename("Renamed"); repo.archiveOpenNote(true); repo.moveOpenNote("Physics")
        repo.history(false); repo.history(true)
        repo.retry()
        assertTrue("nothing was submitted to the core", fake.commands.isEmpty())
        val after = repo.state.value
        assertFalse(after.unsaved); assertTrue(after.pending.isEmpty()); assertNull(after.error)
        assertEquals(before, after.snapshot)
        // The same attempts work again once Read mode is off, so the refusal above is the mode and not the fixture.
        repo.readOnly = false
        assertTrue(repo.stageStroke(preview())); repo.retry()
        assertEquals(1, fake.commands.size)
    }

    @Test fun aNoteWithFixedPagesIsRefusedOnOpenAndNothingIsChangedOrDeleted() = runTest {
        val fake = Fake(); fake.fixed += "note"; val repo = repo(fake, StandardTestDispatcher(testScheduler))
        repo.open("note")
        val state = repo.state.value
        assertNull(state.snapshot); assertEquals(RefusedNote("note", "Test"), state.refused); assertNull(state.error)
        assertEquals(1, fake.closes) // the handle it looked through is closed again
        assertTrue(fake.commands.isEmpty()); assertTrue(fake.trashCalls.isEmpty())
        // An open-page note opens as before, and clears an earlier refusal.
        fake.fixed.clear(); repo.open("note")
        assertNull(repo.state.value.refused); assertEquals("note", repo.state.value.snapshot!!.noteId)
    }
}
