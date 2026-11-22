package dev.syncr.prototype.files

import java.io.File
import java.util.UUID

/** A copy of a document made for sharing or saving, with the name the other side will see. */
class StagedDocument(val file: File, val name: String, val mime: String)

/**
 * Short-lived copies in the cache folder: documents on their way out to the share sheet or a picked folder, and
 * picked files on their way in. Every copy sits in its own folder so its file name can be exactly the document's
 * name. Nothing here is ever the library: the library only ever receives a copy through the core.
 */
class StagedFiles(private val root: File) {
    /** A new, empty slot for a file called [name]. Its parent folder is created. */
    fun newCopy(name: String): File {
        val folder = File(root, UUID.randomUUID().toString())
        check(folder.mkdirs()) { "no room for a temporary copy" }
        return File(folder, name)
    }

    /** Removes a copy and its folder. */
    fun discard(file: File) {
        file.delete()
        file.parentFile?.takeIf { it.parentFile == root }?.delete()
    }

    /** Deletes every copy older than [maxAgeMs] (a share can outlive the screen that started it). */
    fun sweep(maxAgeMs: Long, now: Long = System.currentTimeMillis()) {
        root.listFiles()?.forEach { folder ->
            if (now - folder.lastModified() > maxAgeMs) folder.deleteRecursively()
        }
    }

    companion object {
        /** A shared copy is deleted on the next sweep after this long. */
        const val KEEP_MS = 60 * 60 * 1000L
    }
}
