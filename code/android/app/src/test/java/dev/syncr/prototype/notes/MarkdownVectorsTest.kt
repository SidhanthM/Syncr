package dev.syncr.prototype.notes

import java.io.File
import java.util.regex.Pattern
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The drift guard between the two Markdown parsers (`code/shared/typing/markdown-v1.json`; the Mac check `--editor` runs the same
 * file against `Markdown.swift`): line kinds, line and prefix ends and inline spans with their hidden delimiters, in UTF-16
 * units. `mac` is what the Mac reads; where the phone reads otherwise the row says so, for each of two host runs.
 *
 * Android's regular expressions take `\s` and `\w` as Unicode; a host JVM takes them as ASCII unless a flag is given, and the
 * flag must never be given on Android (it is refused there). So the table is run both ways, the second by swapping each
 * pattern's compiled form here in the test. Neither run is the phone's engine: a row where they differ is settled only on a device.
 */
class MarkdownVectorsTest {
    private val rows = JSONObject(File("../../shared/typing/markdown-v1.json").canonicalFile.readText()).getJSONArray("rows")
        .let { a -> (0 until a.length()).map { a.getJSONObject(it) } }

    private fun encode(lines: List<MdLine>) = JSONArray(lines.map { line ->
        val kind = when (val k = line.kind) {
            MdKind.Plain -> "plain"; is MdKind.Heading -> "heading:${k.level}"; MdKind.Bullet -> "bullet"; is MdKind.Numbered -> "numbered:${k.n}"
            is MdKind.Task -> "task:${k.checked}"; MdKind.Quote -> "quote"; is MdKind.Fence -> "fence:${k.language}"; is MdKind.Code -> "code:${k.language}"
            is MdKind.Rule -> "rule:${k.marker}"
        }
        JSONArray(listOf(kind, line.start, line.end, line.prefixEnd, JSONArray(line.spans.map { span ->
            JSONArray(listOf(span.kind.name.lowercase(), span.start, span.end, JSONArray(span.syntax.map { JSONArray(listOf(it.first, it.last + 1)) })))
        })))
    })

    private fun differences(column: String): List<String> = rows.mapNotNull { row ->
        val want = (if (row.has(column)) row.getJSONArray(column) else row.getJSONArray("mac")).toString()
        val got = encode(TextMarkdown.lines(row.getString("text"))).toString()
        if (got == want) null else "${row.getString("name")}: got $got, wanted $want"
    }

    /** Runs [block] with every pattern of [TextMarkdown] compiled with Unicode character classes, then puts them back. */
    private fun <T> withUnicodeClasses(block: () -> T): T {
        val compiled = Regex::class.java.getDeclaredField("nativePattern").apply { isAccessible = true }
        val patterns = TextMarkdown::class.java.declaredFields.flatMap { field ->
            field.isAccessible = true
            when (val value = field.get(TextMarkdown)) {
                is Regex -> listOf(value)
                is List<*> -> value.mapNotNull { (it as? Triple<*, *, *>)?.first as? Regex }
                else -> emptyList()
            }
        }
        assertEquals("every pattern of the parser is switched", 15, patterns.size)
        val before = patterns.map { compiled.get(it) as Pattern }
        try {
            patterns.zip(before).forEach { (regex, was) -> compiled.set(regex, Pattern.compile(was.pattern(), was.flags() or Pattern.UNICODE_CHARACTER_CLASS)) }
            return block()
        } finally {
            patterns.zip(before).forEach { (regex, was) -> compiled.set(regex, was) }
        }
    }

    @Test fun theHostRunWithItsOwnCharacterClassesReadsEveryRow() {
        assertEquals(emptyList<String>(), differences("phone_host").take(5))
    }

    @Test fun theHostRunWithUnicodeCharacterClassesReadsEveryRow() {
        assertEquals(emptyList<String>(), withUnicodeClasses { differences("phone_unicode") }.take(5))
    }
}
