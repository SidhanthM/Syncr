package dev.syncr.prototype.ui.theme

import android.content.Context
import android.content.SharedPreferences
import androidx.core.content.edit
import dev.syncr.core.Theme
import dev.syncr.core.ThemeColour
import dev.syncr.core.newId
import dev.syncr.core.parseColourHex
import dev.syncr.core.presetThemes
import dev.syncr.core.themeFromText
import dev.syncr.core.themeToText
import dev.syncr.core.themeWithColour
import dev.syncr.prototype.notes.SETTINGS_FILE
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Whether the page is dark, apart from the chrome. */
enum class PaperChoice { AUTOMATIC, LIGHT, DARK }

/** The person's choice; on Automatic what the paired Mac's page last was, and without one the theme's mark. */
fun paperIsDark(choice: PaperChoice, paired: Boolean, macDark: Boolean?, themeDark: Boolean): Boolean = when (choice) {
    PaperChoice.LIGHT -> false
    PaperChoice.DARK -> true
    PaperChoice.AUTOMATIC -> macDark?.takeIf { paired } ?: themeDark
}

/** `theme` with one colour typed as hex, or null when [text] is not one (nothing changes). */
fun withHex(theme: Theme, colour: ThemeColour, text: String): Theme? =
    parseColourHex(text)?.let { themeWithColour(theme, colour, it) }

/**
 * The person's own themes, one file a theme holding exactly the core's text form, named by its ID. A file that cannot be read is
 * skipped and left alone.
 */
class ThemeFiles(private val dir: File) {
    fun list(): List<Theme> = dir.listFiles().orEmpty()
        .filter { it.name.startsWith(PREFIX) && it.name.endsWith(SUFFIX) }
        .sortedBy { it.name }.asSequence()
        .mapNotNull { file ->
            // The core refuses long text; this only keeps a huge file out of memory.
            if (file.length() > MAX_BYTES) null
            else runCatching { themeFromText(file.readText(), file.name.removeSuffix(SUFFIX)) }.getOrNull()
        }
        .take(MAX_THEMES).toList()

    /** Written beside the old file and moved over it, so a theme is never half there. */
    @Throws(IOException::class)
    fun write(theme: Theme) {
        dir.mkdirs()
        val next = File(dir, "${theme.id}.tmp")
        FileOutputStream(next).use { it.write(themeToText(theme).toByteArray()); it.fd.sync() }
        if (!next.renameTo(File(dir, theme.id + SUFFIX))) throw IOException("could not replace the theme file")
    }

    fun delete(id: String) { File(dir, id + SUFFIX).delete() }

    companion object {
        const val PREFIX = "custom-"
        private const val SUFFIX = ".json"
        private const val MAX_BYTES = 64 * 1024L
        const val MAX_THEMES = 100
        fun freshId() = PREFIX + newId()
    }
}

/** The themes there are and which are chosen. */
data class ThemeChoices(
    val darkId: String? = null,
    val lightId: String? = null,
    val paper: PaperChoice = PaperChoice.AUTOMATIC,
    val custom: List<Theme> = emptyList(),
    val presets: List<Theme> = presetThemes(),
) {
    fun ofKind(dark: Boolean): List<Theme> = (presets + custom).filter { it.dark == dark }

    /** The chosen theme of a kind; an ID that is gone, or now of the other kind, falls back to the default. */
    fun theme(dark: Boolean): Theme {
        val id = if (dark) darkId else lightId
        return ofKind(dark).firstOrNull { it.id == id } ?: presets.first { it.dark == dark }
    }

    val full: Boolean get() = custom.size >= ThemeFiles.MAX_THEMES
    /** A theme of the person's own to start from: Syncr's own of that kind (the first preset of it), not yet kept. */
    fun newCustom(dark: Boolean): Theme =
        presets.first { it.dark == dark }.copy(id = ThemeFiles.freshId(), name = if (dark) "My dark theme" else "My light theme")
    fun chosen(theme: Theme) = if (theme.dark) copy(darkId = theme.id) else copy(lightId = theme.id)
}

/** Process-wide: the chosen IDs in the settings preferences, the person's themes in `filesDir/themes/`. */
object ThemeStore {
    private const val DARK = "theme-dark"
    private const val LIGHT = "theme-light"
    private const val PAPER = "paper"
    private var flow: MutableStateFlow<ThemeChoices>? = null

    private fun flow(context: Context): MutableStateFlow<ThemeChoices> = synchronized(this) {
        flow ?: prefs(context).let { p ->
            MutableStateFlow(ThemeChoices(p.getString(DARK, null), p.getString(LIGHT, null),
                PaperChoice.entries.firstOrNull { it.name == p.getString(PAPER, null) } ?: PaperChoice.AUTOMATIC,
                files(context).list()))
        }.also { flow = it }
    }

    fun state(context: Context): StateFlow<ThemeChoices> = flow(context).asStateFlow()

    private fun update(context: Context, next: ThemeChoices) {
        flow(context).value = next
        prefs(context).edit {
            putString(DARK, next.darkId)
            putString(LIGHT, next.lightId)
            putString(PAPER, next.paper.name)
        }
    }

    fun choose(context: Context, theme: Theme) = update(context, state(context).value.chosen(theme))

    fun setPaper(context: Context, paper: PaperChoice) = update(context, state(context).value.copy(paper = paper))

    /** Keeps a theme of the person's own (new or edited) and chooses it for its kind; false when it could not be written. */
    fun save(context: Context, theme: Theme): Boolean {
        try { files(context).write(theme) } catch (_: IOException) { return false }
        val now = state(context).value
        val custom = if (now.custom.any { it.id == theme.id }) now.custom.map { if (it.id == theme.id) theme else it } else now.custom + theme
        update(context, now.copy(custom = custom).chosen(theme))
        return true
    }

    fun delete(context: Context, id: String) {
        files(context).delete(id)
        val now = state(context).value
        update(context, now.copy(custom = now.custom.filterNot { it.id == id }))
    }

    private fun files(context: Context) = ThemeFiles(File(context.applicationContext.filesDir, "themes"))

    private fun prefs(context: Context): SharedPreferences =
        context.applicationContext.getSharedPreferences(SETTINGS_FILE, Context.MODE_PRIVATE)
}
