package dev.syncr.prototype.editor

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.File

/**
 * The shared typing examples (`code/shared/typing/examples-v1.json`): every row of tasks/contracts/editor-v2.md §3.6 (S) and §4 (T), and
 * each place the two editors differed (D). The Mac runs the same file in `swift run SyncrMacChecks --editor`. Marks: `|` the caret,
 * `«…»` a selection. Below them, what only the phone has: the keyboard's own edits read back through the rules.
 */
class EditorRulesTest {
    private val date = "2026-11-16"
    private val time = "14:05"

    /** `|` is the caret, `«…»` a selection, as in the contract. */
    private fun sel(marked: String): TextSel {
        val a = marked.indexOf('«'); val b = marked.indexOf('»')
        if (a >= 0) {
            val plain = marked.replace("«", "").replace("»", "")
            return TextSel(plain, a, b - 1)
        }
        val i = marked.indexOf('|')
        return TextSel(marked.replace("|", ""), i)
    }
    private fun show(s: TextSel): String =
        if (s.caret) s.text.substring(0, s.start) + "|" + s.text.substring(s.start)
        else s.text.substring(0, s.start) + "«" + s.text.substring(s.start, s.end) + "»" + s.text.substring(s.end)

    private fun insert(s: TextSel, text: String) = TextSel(s.text.substring(0, s.lo) + text + s.text.substring(s.hi), s.lo + text.length)
    private fun plainDelete(s: TextSel): TextSel = when {
        !s.caret -> insert(s, "")
        s.start == 0 -> s
        else -> {
            val n = if (s.start >= 2 && s.text[s.start - 1].isLowSurrogate()) 2 else 1
            TextSel(s.text.substring(0, s.start - n) + s.text.substring(s.start), s.start - n)
        }
    }
    private fun ids(a: JSONArray) = (0 until a.length()).map { a.getString(it) }

    @Test fun sharedExamples() {
        val doc = JSONObject(File("../../shared/typing/examples-v1.json").canonicalFile.readText())
        val examples = doc.getJSONArray("examples")
        assertTrue("examples present (${examples.length()})", examples.length() >= 100)
        val failures = ArrayList<String>()
        var ran = 0
        for (i in 0 until examples.length()) {
            val ex = examples.getJSONObject(i)
            if (ex.optString("side") == "mac") continue
            runExample(ex, failures)
            ran++
        }
        assertTrue("$ran examples ran", ran >= 100)
        assertTrue("${failures.size} failed:\n  " + failures.joinToString("\n  "), failures.isEmpty())
    }

    private fun runExample(ex: JSONObject, failures: MutableList<String>) {
        val id = ex.getString("id")
        var s = sel(ex.getString("before"))
        var history = EditHistory(s)
        val menu = SlashMenu()
        val steps = ex.getJSONArray("steps")
        fun record(next: TextSel) { s = next; history.record(next, coalesce = false, now = 0) }
        for (n in 0 until steps.length()) {
            val st = steps.getJSONObject(n)
            val op = st.getString("op")
            val name = "$id step ${n + 1} ($op)"
            val arg = if (st.has("arg")) st.get("arg").toString() else null
            try {
                when (op) {
                    "slash", "menu-enter" -> {
                        val token = Slash.token(s.text, s.start) ?: error("no menu token in ${show(s)}")
                        val cmd = if (op == "slash") Slash.commands.first { it.name == arg } else Slash.matches(token.query).first()
                        val out = Slash.run(s, token, cmd, date, time)
                        record(out.edit)
                        val action = when (out.action) { SlashAction.ASK -> "ask"; SlashAction.DRAW -> "draw"; SlashAction.NOTE_COMPLETER -> "note"; null -> null }
                        val wanted = if (st.has("action")) st.getString("action") else null
                        if (action != wanted) failures += "$name: action $action, wanted $wanted"
                    }
                    "token" -> {
                        val got = if (s.caret) Slash.token(s.text, s.start)?.query else null
                        val wanted = if (st.isNull("query")) null else st.getString("query")
                        if (got != wanted) failures += "$name: token $got, wanted $wanted in ${show(s)}"
                    }
                    "menu" -> {
                        val token = if (s.caret) Slash.token(s.text, s.start) else null
                        val names = token?.let { Slash.matches(it.query).map { c -> c.name } } ?: emptyList()
                        if (st.has("rows")) { val rows = ids(st.getJSONArray("rows")); if (names.take(rows.size) != rows) failures += "$name: rows ${names.take(rows.size)}, wanted $rows" }
                        if (st.has("count") && names.size != st.getInt("count")) failures += "$name: ${names.size} rows, wanted ${st.getInt("count")}"
                        if (st.has("has")) { val has = ids(st.getJSONArray("has")); if (!names.containsAll(has)) failures += "$name: rows $names lack $has" }
                    }
                    "enter" -> record(Typing.enter(s) ?: insert(s, "\n"))
                    "tab", "shift-tab" -> record(Typing.tab(s, outdent = op == "shift-tab"))
                    "backspace" -> record(Typing.backspace(s) ?: plainDelete(s))
                    "type" -> record(Typing.type(s, arg!![0]) ?: insert(s, arg))
                    "paste" -> record(Typing.paste(s, arg!!) ?: insert(s, arg))
                    "toggle" -> record(Typing.toggle(s, mapOf(
                        "bold" to Typing.Format.BOLD, "italic" to Typing.Format.ITALIC, "strike" to Typing.Format.STRIKE,
                        "highlight" to Typing.Format.HIGHLIGHT, "code" to Typing.Format.CODE, "link" to Typing.Format.LINK).getValue(arg!!)))
                    "task" -> record(Typing.toggleTask(s))
                    "flip" -> Typing.flipTask(s.text, arg!!.toInt())?.let { record(TextSel(it.text, s.start.coerceAtMost(it.text.length), s.end.coerceAtMost(it.text.length))) }
                    "renumber" -> record(Lists.renumber(s, only = s.text.substring(0, s.start).count { it == '\n' }))
                    "undo" -> s = history.undo() ?: error("nothing to undo")
                    "insert" -> { record(insert(s, arg!!)); menu.update(s) }
                    "escape" -> menu.escape()
                    "menu-open" -> {
                        val open = menu.update(s) != null
                        if (open != st.getBoolean("open")) failures += "$name: the menu is ${if (open) "open" else "closed"}, wanted ${if (st.getBoolean("open")) "open" else "closed"}"
                    }
                    "every-command-clears-its-token" -> for (cmd in Slash.commands) {
                        val text = "x /${cmd.name}"
                        val start = TextSel(text, text.length)
                        val out = Slash.run(start, Slash.token(text, text.length)!!, cmd, date, time)
                        if (out.edit.text.contains("/${cmd.name}") || out.edit.text.contains("{") || out.edit.text == text) failures += "$id: command ${cmd.name} removes its token"
                    }
                    else -> error("unknown op")
                }
                if (st.has("after")) {
                    val want = st.getString("after").replace("{date}", date).replace("{time}", time)
                    val got = if (want.any { it in "|«»" }) show(s) else s.text
                    if (got != want) failures += "$name: got ${got.quoted()}, wanted ${want.quoted()}"
                }
            } catch (e: IllegalStateException) {
                failures += "$name: ${e.message}"
                break
            }
        }
    }

    private fun String.quoted() = "\"" + replace("\n", "\\n").replace("\t", "\\t") + "\""

    // How the keyboard's own edits are read back through the rules.
    private fun typed(before: String, after: String, composing: Boolean = false) =
        Typing.reconcile(sel(before), after, composing)?.let(::show)

    @Test fun reconcileReadsKeyboardEdits() {
        assertEquals("- one\n- |", typed("- one|", "- one\n"))
        assertEquals("(|)", typed("|", "("))
        assertNull(typed("|", "(", composing = true))
        assertEquals("(«word»)", typed("«word»", "("))
        assertEquals("|", typed("(|)", ")"))
        assertEquals("|text", typed("- |text", "-text"))
        assertEquals("[word](https://a.b)|", typed("«word»", "https://a.b"))
        assertNull(typed("ab|", "abc"))
        assertNull(typed("ab|", "a"))
    }
}
