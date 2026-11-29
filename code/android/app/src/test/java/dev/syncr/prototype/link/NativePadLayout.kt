package dev.syncr.prototype.link

import dev.syncr.core.MarginInput
import dev.syncr.core.MarginLayout
import dev.syncr.core.MarginPolicy
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.TextRole
import dev.syncr.core.filterPicture
import dev.syncr.core.layoutMargins
import dev.syncr.core.newId
import dev.syncr.core.pictureDisplayList
import dev.syncr.prototype.notes.Attr
import dev.syncr.prototype.notes.Family
import dev.syncr.prototype.notes.MacMetrics
import dev.syncr.prototype.notes.NoteTextScene
import dev.syncr.prototype.notes.NoteTextSceneBuilder
import dev.syncr.prototype.notes.Prim
import dev.syncr.prototype.notes.Run
import dev.syncr.prototype.notes.Seg
import dev.syncr.prototype.notes.ShapedLine
import dev.syncr.prototype.notes.Shaper
import dev.syncr.prototype.notes.TextCommands
import dev.syncr.prototype.notes.Typeset
import org.json.JSONObject
import java.io.File
import kotlin.math.abs
import kotlin.math.max

/**
 * Native pad N.0, item 3: how far apart the Mac's layout of a note and the phone's `Typeset` / `NoteTextSceneBuilder` are, in canvas units.
 * The Mac's layout comes from its `layout-dump` (every visual line with the x of each character, and every companion card as placed);
 * the phone's from the real builder run on the host with a [Shaper] that wraps by the Mac's own glyph advances. A host has no Android
 * `StaticLayout`, so how the phone's own fonts wrap is not measured here: [AdvanceShaper.scale] stands in for a wider or narrower font.
 */
internal object NativePadLayout {
    class MacLine(val start: Int, val end: Int, val x: Double, val top: Double, val h: Double, val usedW: Double, val xs: DoubleArray, val gx: Double = Double.NaN, val baseline: Double = Double.NaN)
    class MacCard(val id: String, val kind: String, val x: Double, val y: Double, val w: Double, val h: Double)
    class MacFree(val x: Double, val y: Double, val width: Double, val text: String, val lines: List<MacLine>)
    class Dump(
        val text: String, val columnLeft: Double, val columnRight: Double, val textWidth: Double, val pageWidth: Double,
        val textScale: Double, val lineSpacing: Double, val lines: List<MacLine>, val cards: List<MacCard>, val free: List<MacFree>,
        /** The lines (start, end, top) the Mac gives the core's margin layout, measured again at dump time. */
        val marginLines: List<Triple<Int, Int, Double>> = emptyList(),
    )

    fun parse(json: String): Dump {
        val o = JSONObject(json)
        fun lines(a: org.json.JSONArray) = (0 until a.length()).map { i ->
            val l = a.getJSONObject(i)
            val xs = l.getJSONArray("xs")
            MacLine(l.getInt("start"), l.getInt("end"), l.getDouble("x"), l.getDouble("top"), l.getDouble("h"), l.getDouble("usedW"), DoubleArray(xs.length()) { xs.getDouble(it) }, l.optDouble("gx", Double.NaN), l.optDouble("baseline", Double.NaN))
        }
        val cards = o.getJSONArray("cards").let { a -> (0 until a.length()).map { val c = a.getJSONObject(it); MacCard(c.getString("id"), c.getString("kind"), c.getDouble("x"), c.getDouble("y"), c.getDouble("w"), c.getDouble("h")) } }
        val free = o.getJSONArray("free").let { a -> (0 until a.length()).map { val f = a.getJSONObject(it); MacFree(f.getDouble("x"), f.getDouble("y"), f.getDouble("width"), f.getString("text"), lines(f.getJSONArray("lines"))) } }
        return Dump(o.getString("text"), o.getDouble("columnLeft"), o.getDouble("columnRight"), o.getDouble("textWidth"), o.getDouble("pageWidth"),
            o.optDouble("textScale", 1.0), o.optDouble("lineSpacing", 1.0 / 3.0), lines(o.getJSONArray("lines")), cards, free,
            o.optJSONArray("marginLines")?.let { a -> (0 until a.length()).map { val l = a.getJSONObject(it); Triple(l.getInt("start"), l.getInt("end"), l.getDouble("top")) } } ?: emptyList())
    }

    // ------------------------------------------------------------------ a shaper that wraps by the Mac's glyph advances

    /** Per-character advance of [text] as the Mac laid it out, paragraph by paragraph (by the paragraph's text), and where the Mac broke each. */
    class Metrics(val advances: Map<String, FloatArray>, val breaks: Map<String, List<Int>>, val body: Float)

    fun metrics(d: Dump): Metrics {
        val adv = FloatArray(d.text.length)
        for (l in d.lines) {
            val n = l.end - l.start
            if (n <= 0 || l.xs.size != n) continue
            val spaces = (0 until n - 1).filter { d.text[l.start + it] == ' ' }.map { l.xs[it + 1] - l.xs[it] }
            val space = if (spaces.isEmpty()) 0.0 else spaces.average()
            for (i in 0 until n) {
                val c = d.text[l.start + i]
                adv[l.start + i] = (if (i < n - 1) l.xs[i + 1] - l.xs[i] else if (c == ' ' || c == '\n') space else l.usedW - l.xs[i]).coerceAtLeast(0.0).toFloat()
            }
        }
        val table = HashMap<String, FloatArray>()
        val breaks = HashMap<String, List<Int>>()
        var at = 0
        for (paragraph in d.text.split('\n')) {
            val end = at + paragraph.length
            table[paragraph] = adv.copyOfRange(at, end)
            breaks[paragraph] = d.lines.filter { it.start > at && it.start < end }.map { it.start - at }
            at = end + 1
        }
        // The body size's mean advance, to size text that is not in the document (margin cards, captions).
        val body = adv.filter { it > 0f }.average().toFloat() / MacMetrics.BODY
        return Metrics(table, breaks, body)
    }

    /**
     * Greedy word wrap on advances. [scale] widens or narrows every glyph (a different font); [forced] breaks each paragraph where the Mac did
     * instead of wrapping it, which separates the vertical formula from the break rule.
     */
    class AdvanceShaper(private val m: Metrics, private val scale: Float = 1f, private val forced: Boolean = false) : Shaper {
        private fun advance(text: String, runs: List<Run>): FloatArray {
            val known = m.advances[text]
            return FloatArray(text.length) { i ->
                val attr = runs.firstOrNull { it.start <= i && i < it.end }?.attr ?: Attr()
                if (attr.hidden) 0f
                else if (known != null && known.size == text.length) known[i] * scale
                else attr.size * (if (attr.family == Family.MONO) 0.6f else m.body) * scale
            }
        }

        override fun shape(text: String, runs: List<Run>, width: Float): List<ShapedLine> {
            if (text.isEmpty()) return listOf(ShapedLine(0, 0, emptyList()))
            val adv = advance(text, runs)
            val cuts = ArrayList<Int>()
            val fixed = if (forced) m.breaks[text] else null
            if (fixed != null) cuts += fixed else {
                var x = 0f
                var i = 0
                while (i < text.length) {
                    var j = i; while (j < text.length && text[j] != ' ') j++
                    var k = j; while (k < text.length && text[k] == ' ') k++
                    var word = 0f; for (c in i until j) word += adv[c]
                    if (x > 0f && x + word > width + 0.01f) { cuts += i; x = 0f }
                    if (word > width) { for (c in i until j) { if (x > 0f && x + adv[c] > width + 0.01f) { cuts += c; x = 0f }; x += adv[c] } } else x += word
                    for (c in j until k) x += adv[c]
                    i = k
                }
            }
            val ends = cuts + text.length
            var s = 0
            return ends.map { e ->
                val segs = ArrayList<Seg>(); var sx = 0f
                for (r in runs) {
                    val a = max(r.start, s); val b = minOf(r.end, e)
                    if (b > a) { segs += Seg(a, b, sx); for (c in a until b) sx += adv[c] }
                }
                ShapedLine(s, e, segs).also { s = e }
            }
        }
    }

    // ------------------------------------------------------------------ the phone's scene

    fun scene(snapshot: NoteSnapshot, shaper: Shaper, policy: MarginPolicy, macHeights: Map<String, Float>? = null, mac: dev.syncr.prototype.notes.MacLayout? = null): NoteTextScene {
        val margins: (MarginInput) -> MarginLayout = { input ->
            val items = if (macHeights == null) input.items else input.items.map { it.copy(height = macHeights[it.id] ?: it.height) }
            layoutMargins(input.copy(policy = policy, items = items))
        }
        return NoteTextSceneBuilder(shaper, margins) { svg -> runCatching { pictureDisplayList(svg) }.getOrNull() }.build(snapshot, mac = mac)
    }

    // ------------------------------------------------------------------ comparing

    class Result(val label: String, val rows: List<String>, val summary: String, val maxLine: Double, val maxCard: Double, val brokenParagraphs: Int)

    private fun f(v: Double) = "%.1f".format(v)

    /** Mac against phone for one note: every visual line by its start offset, every card by its ID. Rows are CSV for the report. */
    fun compare(label: String, d: Dump, scene: NoteTextScene, snapshot: NoteSnapshot): Result {
        val rows = ArrayList<String>()
        val phoneByStart = scene.lines.associateBy { it.start }
        val macStarts = d.lines.map { it.start }.toSet()
        var worst = 0.0; var over = 0; var matched = 0; var missing = 0
        val brokenAt = ArrayList<String>()
        for ((i, l) in d.lines.withIndex()) {
            val p = phoneByStart[l.start]
            if (p == null) {
                missing++; brokenAt += "line $i @${l.start} \"${d.text.substring(l.start, minOf(d.text.length, l.start + 24)).replace('\n', '|')}\""
                rows += "line,$label,$i,${l.start},${f(l.top)},,"
                continue
            }
            val dy = p.top - l.top
            matched++; if (abs(dy) > worst) worst = abs(dy.toDouble()); if (abs(dy) > 12) over++
            rows += "line,$label,$i,${l.start},${f(l.top)},${f(p.top.toDouble())},${f(dy.toDouble())}"
        }
        val extra = scene.lines.count { it.start !in macStarts }
        val paragraphsBroken = brokenAt.size
        // Cards: the Mac's rectangle against the phone's box for the same ID (margin note, answer, picture).
        var worstCard = 0.0; val cardNotes = ArrayList<String>()
        for (c in d.cards) {
            val box = scene.items[c.id]
            if (box == null) { rows += "card,$label,${c.kind},${c.id},${f(c.x)},${f(c.y)},,,${f(c.w)},${f(c.h)},,,absent"; cardNotes += "${c.kind} ${c.id.takeLast(6)} not drawn on the phone"; continue }
            val dx = box.x - c.x; val dy = box.y - c.y
            worstCard = max(worstCard, max(abs(dx), abs(dy)))
            rows += "card,$label,${c.kind},${c.id},${f(c.x)},${f(c.y)},${f(box.x.toDouble())},${f(box.y.toDouble())},${f(c.w)},${f(c.h)},${f(box.w.toDouble())},${f(box.h.toDouble())},${f(dx)}/${f(dy)}"
            cardNotes += "${c.kind} ${c.id.takeLast(6)} dx=${f(dx)} dy=${f(dy)} macH=${f(c.h)} phoneH=${f(box.h.toDouble())}"
        }
        val phoneIds = scene.items.keys - d.cards.map { it.id }.toSet()
        for (b in d.free) {
            val phone = snapshot.textBlocks.firstOrNull { it.role == TextRole.FREE && !it.tombstone && it.text == b.text }
            if (phone != null && b.lines.isNotEmpty()) {
                val want = phone.originY + phone.transform.ty.toFloat() + 45f
                rows += "free,$label,,,${f(b.lines.first().top)},${f(want.toDouble())},${f(want - b.lines.first().top)}"
            }
        }
        val summary = "$label: ${d.lines.size} Mac lines, ${scene.lines.size} phone lines, $matched match by start, worst ${f(worst)} units, $over over 12, " +
            "$missing Mac line starts missing on the phone, $extra phone starts the Mac lacks; cards: ${d.cards.size} Mac, worst ${f(worstCard)}" +
            (if (phoneIds.isNotEmpty()) "; phone-only boxes ${phoneIds.size}" else "")
        return Result(label, rows + cardNotes.map { "#,$label,$it" } + brokenAt.map { "#,$label,break differs: $it" }, summary, worst, worstCard, missing)
    }


    // ------------------------------------------------------------------ where the glyphs land (N.3)

    /**
     * What the pad draws against what the Mac draws, per Mac line: [worstBaseline] and [worstX] are the differences between the Mac's own first
     * glyph (the layout manager's baseline and x) and the nearest text the phone draws for that line (its baseline, and its x when the text
     * starts at the line's first character); [unmatched] counts Mac lines with visible words for which the phone draws no text within [REACH] of
     * the Mac's baseline. Text inside a card is not a line of the document.
     */
    class Glyphs(val label: String, val lines: Int, val matched: Int, val unmatched: Int, val worstBaseline: Double, val worstX: Double, val xChecked: Int, val rows: List<String>)

    const val REACH = 40.0

    fun glyphs(label: String, d: Dump, scene: NoteTextScene): Glyphs {
        val rows = ArrayList<String>()
        val inCard = { p: Prim.Text -> d.cards.any { c -> p.x >= c.x - 1 && p.x <= c.x + c.w && p.baseline >= c.y - 1 && p.baseline <= c.y + c.h } }
        val text = scene.prims.filterIsInstance<Prim.Text>().filter { it.attr.size >= 20f && it.baseline >= 250f && !inCard(it) && it.x >= d.columnLeft - 1 && it.x <= d.columnRight + 1 }
        var worstB = 0.0; var worstX = 0.0; var matched = 0; var unmatched = 0; var xChecked = 0
        for ((i, l) in d.lines.withIndex()) {
            val words = d.text.substring(l.start, minOf(l.end, d.text.length)).trimEnd('\n')
            if (words.isBlank() || l.baseline.isNaN()) continue
            // A fenced block's hidden fences and a rule draw no words.
            if (words.trim().startsWith("```") || words.trim() == "---") continue
            // A picture's embed line holds room for the picture and shows no words.
            if (words.trim().startsWith("![[syncr-drawing:")) continue
            val near = text.filter { abs(it.baseline - l.baseline) <= REACH && words.contains(it.text.trim().take(6)) }.minByOrNull { abs(it.baseline - l.baseline) }
            if (near == null) { unmatched++; rows += "glyph,$label,$i,${l.start},${f(l.baseline)},,,missing"; continue }
            matched++
            val db = near.baseline - l.baseline
            worstB = max(worstB, abs(db))
            var dx = Double.NaN
            if (words.startsWith(near.text) && !l.gx.isNaN()) { dx = near.x - l.gx; worstX = max(worstX, abs(dx)); xChecked++ }
            rows += "glyph,$label,$i,${l.start},${f(l.baseline)},${f(near.baseline.toDouble())},${f(db)},${if (dx.isNaN()) "" else f(dx)}"
        }
        return Glyphs(label, d.lines.size, matched, unmatched, worstB, worstX, xChecked, rows)
    }

    // ------------------------------------------------------------------ fixtures (made in a temp library, never a real one)

    class Fixture(val name: String, val id: String, val cards: Int)

    private const val SVG_A = "<svg viewBox=\"0 0 320 120\"><text fill=\"var(--ink)\" font-family=\"var(--font-voice)\" font-size=\"16\" x=\"18\" y=\"28\">Boxes</text>" +
        "<g data-caption=\"One box.\" data-step=\"1\"><rect x=\"30\" y=\"50\" width=\"100\" height=\"40\" fill=\"none\" stroke=\"var(--soft)\"/></g>" +
        "<g data-caption=\"Then an arrow to a second box.\" data-step=\"2\"><line x1=\"130\" y1=\"70\" x2=\"190\" y2=\"70\" stroke=\"var(--soft)\"/><rect x=\"190\" y=\"50\" width=\"100\" height=\"40\" fill=\"none\" stroke=\"var(--soft)\"/></g></svg>"
    private const val SVG_B = "<svg viewBox=\"0 0 320 520\"><text fill=\"var(--ink)\" font-family=\"var(--font-voice)\" font-size=\"16\" x=\"20\" y=\"30\">Tall</text>" +
        "<g data-caption=\"A tall one.\" data-step=\"1\"><rect x=\"60\" y=\"70\" width=\"200\" height=\"400\" fill=\"none\" stroke=\"var(--soft)\"/></g></svg>"

    private val ONE = """# Native pad layout fixture one

A first paragraph that is long enough to wrap over several lines in the text column, so that the places where the Mac and the phone break their lines can be compared one by one across the whole page of this note.

## Lists and quotes

- A bullet that is short
- A bullet with enough words in it that it has to wrap onto a second visual line when the column is only fourteen hundred units wide, like this one
1. First numbered item
2. Second numbered item that is also quite long, running on past the edge of the column so that it wraps once

> A quoted passage that wraps as well, to check that the quote bar and its indent leave the line breaks where they were put by the plain text.

- [ ] An open task
- [x] A finished task with some **bold** and *italic* words and `inline code` in it, and a [link](https://example.com/a/long/path/that/is/hidden) too

---

```swift
let value = compute(first, second)
func total(of items: [Int]) -> Int { items.reduce(0, +) }
```

### A third level heading

Closing paragraph after the code block, with a blank line before it, ending the first fixture.
"""

    private val TWO = """# Margin notes fixture

The first paragraph has a margin note beside its opening words and is long enough to wrap onto two lines so that the note sits level with its first line only.

The second paragraph carries two notes, one on its start and one near its end, so the lanes have to stack them without overlap and keep each as near its passage as they can.

A short third paragraph.

The fourth paragraph is here to leave a gap, and it is also long enough to wrap over a couple of lines at the usual column width of the page.

The fifth paragraph holds a note with a long text, which is taller than the paragraph beside it and so pushes the next note below its own bottom edge.

Last paragraph with the final note anchored at its very last word.
"""

    private val THREE = """# Pictures and answers fixture

An introduction paragraph that explains what the first picture shows, long enough to wrap over two lines of the text column.

Why is the picture here? It answers a question asked about this line.

A paragraph after the answer, to see how far the answer card pushed it down the page.

A paragraph that a margin picture hangs beside, with no embed line of its own to hold space in the text.

The closing paragraph.
"""

    /** Makes the three fixture notes in [lib] and returns them; the notes are plain phone notes that sync to the Mac like any other. */
    fun makeFixtures(lib: Probe.Library): List<Fixture> {
        fun text(id: String, body: String) = lib.edit(id) { note ->
            note.submit(requireNotNull(TextCommands.save(note.snapshot(), TextCommands.draft(note.snapshot()), body, ::newId)))
        }
        fun explain(id: String, needle: String, length: Int, answer: String) = lib.edit(id) { note ->
            val draft = TextCommands.draft(note.snapshot())
            val at = draft.text.indexOf(needle); check(at >= 0) { "fixture text lacks $needle" }
            note.submit(TextCommands.explanation(note.snapshot(), draft, at, at + length, answer, ::newId))
        }
        val one = lib.create("Layout one").also { text(it, ONE) }
        val two = lib.create("Layout two").also { id ->
            text(id, TWO)
            explain(id, "The first paragraph", 19, "A short note.")
            explain(id, "The second paragraph", 20, "Two lines of note text here, long enough to wrap in the margin card at its width of a thousand units, no more.")
            explain(id, "keep each as near", 17, "Another note on the same paragraph, placed below the first.")
            explain(id, "The fourth paragraph", 20, "Medium note: it says a little more than the short ones, in about three lines of card text so that its height differs from the others in the lane.")
            explain(id, "holds a note with a long text", 29, "A long note. ".repeat(24).trim())
            explain(id, "final note anchored at its very last word", 41, "Final.")
        }
        val three = lib.create("Layout three").also { id ->
            text(id, THREE)
            val clean = filterPicture(SVG_A); val tall = filterPicture(SVG_B)
            lib.edit(id) { note ->
                val draft = TextCommands.draft(note.snapshot())
                val at = draft.text.indexOf("introduction paragraph")
                val ask = TextCommands.ask(note.snapshot(), draft, at, at + 22, "What does it show?", "Two boxes joined by an arrow.", "Boxes" to clean, ::newId)
                note.submit(ask.command)
                note.submit(requireNotNull(TextCommands.embed(note.snapshot(), draft.blockId!!, ask.pictureId!!, at + 22, ::newId)))
            }
            lib.edit(id) { note ->
                val draft = TextCommands.draft(note.snapshot())
                val at = draft.text.indexOf("Why is the picture here?")
                val ask = TextCommands.ask(note.snapshot(), draft, at, at + 24, "Why?", "Because the answer card sits under the passage it answers, and it takes room in the text.\n\nA second paragraph of the answer.", null, ::newId)
                note.submit(ask.command)
            }
            lib.edit(id) { note ->
                val draft = TextCommands.draft(note.snapshot())
                val at = draft.text.indexOf("A paragraph that a margin picture")
                val ask = TextCommands.ask(note.snapshot(), draft, at, at + 33, "Show me", "Here is a tall one.", "Tall" to tall, ::newId)
                note.submit(ask.command)
            }
            lib.edit(id) { note ->
                val draft = TextCommands.draft(note.snapshot())
                val at = draft.text.indexOf("closing paragraph")
                note.submit(TextCommands.explanation(note.snapshot(), draft, maxOf(0, at), maxOf(0, at) + 17, "A margin note beside the last paragraph.", ::newId))
            }
            lib.edit(id) { note ->
                val sheet = note.snapshot().sheets.first()
                note.submit(dev.syncr.core.Command(newId(), listOf(sheet.creationOperationId), dev.syncr.core.CommandBody.Marks(listOf(
                    dev.syncr.core.MarkMutation.AddText(newId(), sheet.id, TextRole.FREE, 200f, 3300f, 700f,
                        "A free text block with two lines of words in it, written to wrap at seven hundred units.", dev.syncr.core.TextStyle(dev.syncr.core.BrushSize.MEDIUM, dev.syncr.core.InkColour.INK))))))
            }
        }
        return listOf(Fixture("one", one, 0), Fixture("two", two, 6), Fixture("three", three, 4))
    }

    fun write(out: File, name: String, lines: List<String>) { out.mkdirs(); File(out, name).writeText(lines.joinToString("\n") + "\n") }
}
