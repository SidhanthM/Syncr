package dev.syncr.prototype.ui

/** Canned drawings in the companion's line language, for the debug hook and its test. */
internal object CannedSketch {
    /** A tree told in three stages. */
    val TREE = """
        SAY Start at f(3).
        T 500 40 28 f(3)
        O 500 40 62 34
        SAY It asks for f(2) and f(1).
        L 468 72 330 160
        L 532 72 670 160
        T 320 200 28 f(2)
        T 680 200 28 f(1)
        SAY f(2) asks again.
        C 300 240 280 260 250 290 240 320
        L 340 240 400 320
        T 230 360 28 f(1)
        T 410 360 28 f(0)
    """.trimIndent()
    /** A picture of a thing: curves, an oval and a dot, one stage. */
    val KITE = """
        SAY A kite on its string.
        L 500 20 700 200 500 420 300 200 500 20
        L 500 20 500 420
        C 500 420 560 480 480 520 540 560 600 600 500 620 520 700
        O 500 200 12 12
        D 520 705
    """.trimIndent()
    /** Marks on two tagged clusters of handwriting. */
    val MARKS = """
        SAY Start here.
        AT 1
        O 30 45 45 60
        SAY This one is the slip.
        AT 2
        L 0 100 60 100
        T 30 -60 34 4
    """.trimIndent()
    /** Nothing to draw: the core refuses it, which is how "answer in words" reads. */
    const val REFUSED = "NONE"

    fun of(name: String?) = when (name) { "thing" -> KITE; "marks" -> MARKS; "refused" -> REFUSED; else -> TREE }
}
