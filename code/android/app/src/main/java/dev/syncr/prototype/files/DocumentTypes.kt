package dev.syncr.prototype.files

import dev.syncr.core.NoteKind

/** The three document file types (the core names the extensions; these are the Android MIME types for them). */
object DocumentTypes {
    const val NOTE_MIME = "application/vnd.syncr.note"
    const val CANVAS_MIME = "application/vnd.syncr.canvas"
    /** A note or canvas written before file types: `<ID>.syncr`, either kind. */
    const val LEGACY_MIME = "application/vnd.syncr.document"
    private const val UNKNOWN_MIME = "application/octet-stream"

    fun mimeFor(kind: NoteKind): String = if (kind == NoteKind.CANVAS) CANVAS_MIME else NOTE_MIME

    /**
     * What the Import picker offers. Files that arrive by mail or Quick Share are often typed as plain bytes, so that
     * type is allowed too; the kind inside the file decides what it is, never its name.
     */
    val pickerTypes: Array<String> = arrayOf(NOTE_MIME, CANVAS_MIME, LEGACY_MIME, UNKNOWN_MIME)
}
