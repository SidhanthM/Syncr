package dev.syncr.prototype.notes

import dev.syncr.core.NoteSnapshot
import dev.syncr.core.Affine
import dev.syncr.core.Base
import dev.syncr.core.Brush
import dev.syncr.core.ChangePage
import dev.syncr.core.Command
import dev.syncr.core.CommandBody
import dev.syncr.core.CoreException
import dev.syncr.core.MarkMutation
import dev.syncr.core.SampleChannels
import dev.syncr.core.SketchChange
import dev.syncr.core.SketchStroke
import dev.syncr.core.StrokeView
import kotlin.math.abs
import kotlin.math.sqrt

/**
 * Edits to the open note. Staging runs on the caller's thread and only appends an immutable
 * [PendingEdit] to the state; [refresh] runs on the worker and reconciles those edits with the
 * core snapshot. There is no local document reducer.
 */
internal class OpenNoteEditor(
    private val session: CoreSession,
    private val core: CoreAdapter,
    private val newId: () -> String,
) {
    /** Re-reads the snapshot and drops each overlay whose receipt it now contains. Worker only. */
    fun refresh() {
        val handle = session.note ?: return
        // Changes only invalidate: re-read the snapshot once if events arrived in between.
        var snapshot = handle.snapshot()
        var changes = handle.changes(snapshot.cursor)
        if (changes is ChangePage.ResyncRequired || (changes is ChangePage.Events && changes.items.isNotEmpty())) {
            snapshot = handle.snapshot()
            changes = handle.changes(snapshot.cursor)
        }
        check(changes is ChangePage.Events && changes.items.isEmpty()) {
            "Core changed during serialized snapshot refresh"
        }
        check(session.current.pending.none { (it.receipt?.localSequence ?: 0uL) > snapshot.localSequence }) {
            "Snapshot has not reached the durable receipt"
        }
        val samples = buildMap {
            for (stroke in snapshot.strokes) {
                if (stroke.tombstone) continue
                put(stroke.id, session.current.samples[stroke.id] ?: core.decode(handle.samples(stroke.id)))
            }
        }
        session.update { current ->
            val remaining = current.pending.filterNot { edit ->
                val sequence = edit.receipt?.localSequence
                sequence != null && sequence <= snapshot.localSequence
            }
            current.copy(
                snapshot = snapshot,
                samples = samples,
                pending = remaining,
                error = if (remaining.isEmpty()) null else current.error,
            )
        }
    }

    /**
     * Read mode: every edit to the open note is refused here, whatever asked for it (pen, finger, text, page chrome, the
     * companion), so nothing is staged, nothing is saved and nothing is queued. Sync from the Mac does not come through here.
     */
    @Volatile var readOnly = false

    /** Retains the complete measured stroke before any asynchronous codec or submit. */
    fun stageStroke(preview: InkPreview): Boolean {
        if (readOnly) return false
        val state = session.current
        val snapshot = state.snapshot ?: return false
        if (state.closing) return false
        // New ink goes to the page under the pen, with that sheet's exact creation provenance; never to a deleted page.
        // A note with a page list takes ink on its live pages only; one without (a canvas) on its first sheet.
        val sheet = snapshot.sheets.firstOrNull { it.id == preview.sheetId }?.takeIf { s ->
            if (snapshot.pages.isEmpty()) s.id == snapshot.sheets.first().id else snapshot.pages.any { it.sheetId == s.id && !it.tombstone }
        } ?: return false
        val queuedSamples = state.pending.sumOf { it.preview?.channels?.x?.size ?: 0 }
        if (state.pending.size >= MAX_PENDING_EDITS || queuedSamples + preview.channels.x.size > MAX_PENDING_SAMPLES) {
            message("Too many unsaved changes. Retry saving, export a copy or discard them before writing more.")
            return false
        }
        val edit = PendingEdit(newId(), null, preview, dependencies = listOf(sheet.creationOperationId))
        stage(edit)
        return true
    }

    /**
     * Operation IDs of eraser commands, by gesture, so history can take a whole gesture as one step. Staged on one thread and read on
     * another, so synchronized; bounded, the oldest forgotten first (those undo command by command); emptied when the note closes.
     */
    private val gestures: MutableMap<String, String> = java.util.Collections.synchronizedMap(object : LinkedHashMap<String, String>() {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, String>) = size > MAX_GESTURE_COMMANDS
    })

    fun forgetGestures() = gestures.clear()

    /** The gesture an operation belongs to, if it was one of several eraser commands. */
    fun gestureOf(operationId: String): String? = gestures[operationId]

    /** The operation undo (or redo) would target now, or null when there is none. */
    fun historyTarget(redo: Boolean): String? {
        val snapshot = session.current.snapshot ?: return null
        if (!handwritingHistoryAvailable(snapshot, redo)) return null
        return if (redo) snapshot.redoTarget else snapshot.undoTarget
    }

    /**
     * Stages one atomic Marks command. Each target's base is its current head and the dependencies are
     * those heads, sorted. A delete may run while earlier edits are still saving: a stroke whose latest
     * change is still pending is based on that pending operation, which the queue submits first. Moves
     * and restyles still edit saved ink only.
     */
    fun stageMarks(edit: MarkEdit): Boolean {
        if (readOnly) return false
        if (edit.ids.isEmpty()) return false
        val state = session.current
        if (edit is MarkEdit.Delete) return stageDelete(edit)
        if (edit is MarkEdit.Add) return stageAdd(edit)
        if (state.unsaved) {
            message("Wait a moment. Your last changes are still saving.")
            return false
        }
        if (storedMarks(edit) > MAX_GESTURE_STROKES) {
            message("That's too many strokes at once (1,024 at most). Nothing changed.")
            return false
        }
        val snapshot = state.snapshot ?: return false
        if (state.closing) return false
        val strokes = snapshot.strokes.filter { it.id in edit.ids && !it.tombstone }
        val texts = snapshot.textBlocks.filter { it.id in edit.ids && !it.tombstone }
        val sketched = edit.ids.filter { sketchOf(it, edit) != null }.toSet()
        if (strokes.size + texts.size + sketched.size != edit.ids.size) return false
        val change = (edit as? MarkEdit.Style)?.change

        val transforms = mutableMapOf<String, Affine>()
        val restyles = mutableMapOf<String, Brush>()
        val changed = mutableListOf<Pair<String, MarkMutation>>()
        for (stroke in strokes) {
            val base = Base.Operation(stroke.head.operationId)
            val mutation = when (edit) {
                is MarkEdit.Transform -> {
                    val (px, py) = edit.placement[stroke.sheetId] ?: (0f to 0f)
                    val next = compose(localGesture(edit.gesture, px to py), stroke.transform)
                    if (!isValidTransform(next)) {
                        message("That move couldn't be applied, so nothing changed.")
                        return false
                    }
                    transforms[stroke.id] = next
                    MarkMutation.TransformStroke(stroke.id, base, next)
                }
                is MarkEdit.Style -> {
                    val brush = StyleRules.brush(stroke.brush, change!!)
                    if (brush == stroke.brush) continue
                    restyles[stroke.id] = brush
                    MarkMutation.RestyleStroke(stroke.id, base, brush)
                }
                else -> return false
            }
            changed += stroke.head.operationId to mutation
        }
        for (block in texts) {
            val base = Base.Operation(block.head.operationId)
            val mutation = when (edit) {
                is MarkEdit.Transform -> {
                    // Free text is drawn upright at its corner: the corner follows the gesture, the words stay as they are.
                    val (px, py) = edit.placement[block.sheetId] ?: (0f to 0f)
                    val x = (block.originX + block.transform.tx + px).toFloat(); val y = (block.originY + block.transform.ty + py).toFloat()
                    val (nx, ny) = transformedPoint(x, y, edit.gesture)
                    val next = compose(translation((nx - x).toDouble(), (ny - y).toDouble()), block.transform)
                    if (!isValidTransform(next)) continue
                    MarkMutation.TransformText(block.id, base, next)
                }
                is MarkEdit.Style -> {
                    val style = StyleRules.text(block.style, change!!)
                    if (style == block.style) continue
                    MarkMutation.RestyleText(block.id, base, style)
                }
                else -> return false
            }
            changed += block.head.operationId to mutation
        }
        val sketchWrites = sketchWrites(snapshot, edit) ?: return false
        if (changed.isEmpty() && sketchWrites.isEmpty()) return false

        val dependencies = (changed.map { it.first } + sketchWrites.flatMap { it.dependencies }).distinct().sorted()
        val command = Command(newId(), dependencies, CommandBody.Marks(changed.map { it.second } + sketchWrites.map { it.mark }))
        stage(PendingEdit(command.operationId, command, transforms = transforms, restyles = restyles,
            sketches = sketchWrites.associate { it.id to it.body }))
        return true
    }

    private fun sketchOf(id: String, edit: MarkEdit): String? = id.substringBeforeLast(':', "").takeIf { it in edit.sketches }

    /** The marks a gesture names one by one; a sketch's strokes go as one record write, so its limit leaves them out. */
    private fun storedMarks(edit: MarkEdit): Int = edit.ids.count { sketchOf(it, edit) == null }

    /** The record writes [edit] makes to the sketches it touches; null, with a message, when one cannot be written now. */
    private fun sketchWrites(snapshot: NoteSnapshot, edit: MarkEdit): List<SketchWrite>? {
        if (edit.sketches.isEmpty()) return emptyList()
        val sheet = snapshot.sheets.firstOrNull()?.id ?: return null
        return edit.sketches.mapNotNull { (sketchId, place) ->
            if (session.current.pending.any { sketchId in it.sketches }) {
                message("Wait a moment. Your last changes are still saving.")
                return null
            }
            try {
                SketchCommands.edit(snapshot, sketchId, place) { sketchChanges(edit, sheet, sketchStrokeId(sketchId, it), it) }
            } catch (e: CoreException) {
                message("That change couldn't be applied, so nothing changed.")
                return null
            }
        }
    }

    /** What [edit] does to the sketch stroke [stroke], known as [id]. */
    private fun sketchChanges(edit: MarkEdit, sheet: String, id: String, stroke: SketchStroke): List<SketchChange> {
        if (id !in edit.ids) return emptyList()
        fun restyle(change: StyleChange) = StyleRules.brush(stroke.brush, change).let { brush ->
            if (brush == stroke.brush) emptyList() else listOf(SketchChange.Restyle(stroke.index, stroke.piece, brush))
        }
        return when (edit) {
            is MarkEdit.Delete -> listOf(SketchChange.Replace(stroke.index, stroke.piece, emptyList()))
            is MarkEdit.Style -> restyle(edit.change)
            is MarkEdit.Transform -> {
                val local = localGesture(edit.gesture, edit.placement[sheet] ?: (0f to 0f))
                // The record's transform moves points only, so a resize also steps the nib.
                val factor = sqrt(abs(local.a * local.d - local.b * local.c)).toFloat()
                listOf(SketchChange.Transform(stroke.index, stroke.piece, local)) + restyle(StyleChange.Scale(factor))
            }
            is MarkEdit.Add -> emptyList()
        }
    }

    /** Pastes or duplicates: copies with fresh ids, added by one command (two when some were moved or turned), one undo step. */
    private fun stageAdd(edit: MarkEdit.Add): Boolean {
        val state = session.current
        val snapshot = state.snapshot ?: return false
        if (state.closing) return false
        if (edit.clip.items.size > SelectionCommands.MAX_ITEMS) {
            message("That's too many marks at once (1,024 at most). Nothing changed.")
            return false
        }
        if (state.pending.size + 2 >= MAX_PENDING_EDITS) {
            message("Too many unsaved changes. Retry saving, export a copy or discard them before writing more.")
            return false
        }
        // Planned twice under the same IDs: here without the sample codec, for what it adds and skips; on the worker with it.
        val operations = List(2) { newId() }
        fun planned(encode: (SampleChannels) -> ByteArray) = SelectionCommands.add(snapshot, edit.clip, edit.shift,
            { item -> edit.sheetId ?: item.sheetId }, { sheet -> edit.placement[sheet] ?: (0f to 0f) }, edit.newIds, operations.iterator()::next, encode)
        val plan = planned { ByteArray(0) }
        if (plan.commands.isEmpty()) {
            message("Nothing could be placed here. Nothing changed.")
            return false
        }
        val gesture = newId()
        val encoded by lazy { planned(core::encode).commands }
        plan.commands.forEachIndexed { i, command ->
            gestures[command.operationId] = gesture
            stage(PendingEdit(command.operationId, null, dependencies = command.dependencies, build = { encoded[i] }))
        }
        if (plan.skipped > 0) message(if (plan.skipped == 1) "One item could not be placed here and was left out." else "${plan.skipped} items could not be placed here and were left out.")
        return true
    }

    private fun stageDelete(edit: MarkEdit.Delete): Boolean {
        val state = session.current
        val snapshot = state.snapshot ?: return false
        if (state.closing) return false
        if (storedMarks(edit) > MAX_GESTURE_STROKES) {
            message("That's too many strokes at once (1,024 at most). Nothing changed.")
            return false
        }
        val saved = snapshot.strokes.associateBy { it.id }
        val words = snapshot.textBlocks.associateBy { it.id }
        // Never delete twice: skip strokes a pending edit already hides or the core already tombstoned.
        val sketched = edit.ids.filter { sketchOf(it, edit) != null }.toSet()
        val targets = edit.ids.filterNot { id -> id in sketched || state.pending.any { id in it.hidden } || saved[id]?.tombstone == true || words[id]?.tombstone == true }
        if (targets.isEmpty() && sketched.isEmpty()) return true
        val mutations = mutableListOf<MarkMutation>()
        val dependencies = sortedSetOf<String>()
        for (id in targets) {
            val block = words[id]
            if (block != null) {
                mutations += MarkMutation.DeleteText(id, Base.Operation(block.head.operationId))
                dependencies += block.head.operationId
                continue
            }
            val head = state.pending.lastOrNull { it.touches(id) }?.id ?: saved[id]?.head?.operationId ?: return false
            mutations += MarkMutation.DeleteStroke(id, Base.Operation(head))
            dependencies += head
        }
        if (state.pending.size >= MAX_PENDING_EDITS) {
            message("Too many unsaved changes. Retry saving, export a copy or discard them before writing more.")
            return false
        }
        val sketchWrites = sketchWrites(snapshot, edit) ?: return false
        mutations += sketchWrites.map { it.mark }
        dependencies += sketchWrites.flatMap { it.dependencies }
        if (mutations.isEmpty()) return true
        val command = Command(newId(), dependencies.toList(), CommandBody.Marks(mutations))
        edit.gesture?.let { gestures[command.operationId] = it }
        stage(PendingEdit(command.operationId, command, hidden = targets.toSet(), sketches = sketchWrites.associate { it.id to it.body }))
        return true
    }

    /** Whether this pending edit is the stroke's latest change: it adds, moves or restyles it. */
    private fun PendingEdit.touches(id: String) = preview?.id == id || id in transforms || id in restyles

    /**
     * Stages a rename, move or archive of the open note against its current metadata head. Like
     * history, it waits until nothing is unsaved or busy. Returns whether anything was staged.
     */
    fun stageMetadata(body: (Base) -> CommandBody): Boolean {
        if (readOnly) return false
        val state = session.current
        if (state.unsaved || state.busy) return false
        val head = state.snapshot?.metadataHead ?: return false
        stageCommand(Command(newId(), listOf(head.operationId), body(Base.Operation(head.operationId))))
        return true
    }

    /** Stages core-owned undo or redo. Returns whether anything was staged. */
    fun stageHistory(redo: Boolean): Boolean {
        if (readOnly) return false
        val state = session.current
        if (state.unsaved || state.busy) return false
        val snapshot = state.snapshot ?: return false
        if (!handwritingHistoryAvailable(snapshot, redo)) return false
        val target = (if (redo) snapshot.redoTarget else snapshot.undoTarget) ?: return false
        // Target and exact affected-mark heads come from the same atomic core snapshot.
        val dependencies = (if (redo) snapshot.redoDependencies else snapshot.undoDependencies).toList()
        val body = if (redo) CommandBody.Redo(target) else CommandBody.Undo(target)
        stageCommand(Command(newId(), dependencies, body))
        return true
    }

    fun stageContent(noteId: String, agent: Boolean = false, build: (dev.syncr.core.NoteSnapshot) -> Command?): Boolean {
        if (readOnly) return false
        val state = session.current
        require(!state.unsaved && !state.busy && !state.closing) { "Wait for the current changes to finish saving." }
        val note = state.snapshot
        require(note != null && note.noteId == noteId) { "The open note changed." }
        val command = build(note) ?: return false
        stage(PendingEdit(command.operationId, command, agent = agent))
        return true
    }

    /** Stages several commands in order as one undo step (history takes a gesture's commands together). */
    fun stageContents(noteId: String, gesture: String, build: (dev.syncr.core.NoteSnapshot) -> List<Command>): Boolean {
        if (readOnly) return false
        val state = session.current
        require(!state.unsaved && !state.busy && !state.closing) { "Wait for the current changes to finish saving." }
        val note = state.snapshot
        require(note != null && note.noteId == noteId) { "The open note changed." }
        val commands = build(note)
        if (commands.isEmpty()) return false
        for (command in commands) { gestures[command.operationId] = gesture; stageCommand(command) }
        return true
    }

    fun message(text: String) = session.update { it.copy(error = text) }

    private fun stageCommand(command: Command) = stage(PendingEdit(command.operationId, command))

    private fun stage(edit: PendingEdit) = session.update {
        it.copy(pending = it.pending + edit, error = null, recoveryExported = false)
    }

    private companion object {
        const val MAX_PENDING_EDITS = 64
        const val MAX_PENDING_SAMPLES = 500_000
        const val MAX_GESTURE_STROKES = 1024
        const val MAX_GESTURE_COMMANDS = 4096
    }
}

/**
 * Whether the pen's Undo (or Redo) may run: not when the step's dependencies include a text block's head, so handwriting history
 * never changes text, or a batch that mixes text and ink.
 */
internal fun handwritingHistoryAvailable(snapshot: NoteSnapshot, redo: Boolean): Boolean {
    val target = if (redo) snapshot.redoTarget else snapshot.undoTarget
    if (target == null) return false
    val dependencies = if (redo) snapshot.redoDependencies else snapshot.undoDependencies
    return snapshot.textBlocks.none { it.head.operationId in dependencies }
}
