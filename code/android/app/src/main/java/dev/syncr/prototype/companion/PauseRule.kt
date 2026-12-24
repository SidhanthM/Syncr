package dev.syncr.prototype.companion

import dev.syncr.core.Began

/**
 * When Syncr may speak by itself: the phone's copy of `PauseRule` in `code/companion`. Both run the cases in
 * `code/shared/companion/pause-v1.json`.
 */
object PauseRule {
    /** The last thing written: a `?` or `=` typed, or told by the core's `writtenSign`. */
    enum class Sign { NONE, QUESTION, EQUALS }

    const val QUESTION_STILL = 2.5
    const val EQUALS_STILL = 6.0
    const val NOTICE_STILL = 30.0
    const val LONGEST_STILL = 240.0
    const val BETWEEN_READS = 20.0
    const val ENOUGH_STROKES = 12
    const val ENOUGH_LETTERS = 40

    /** What is known at one moment. Only writing made on this device counts. Times are in seconds. */
    data class Moment(
        /** Since the pen lifted or the last key, and since the last read (null before the first). */
        val still: Double,
        val sinceRead: Double? = null,
        /** The noticed reads in a row that stayed quiet. */
        val nothingToSay: Int = 0,
        val sign: Sign = Sign.NONE,
        val strokes: Int = 0,
        val letters: Int = 0,
        val busy: Boolean = false,
        val unopened: Boolean = false,
        val shareUsed: Boolean = false,
    )

    /** What may be read for now, or null: Syncr stays silent. */
    fun due(m: Moment): Began? {
        if (m.busy || m.unopened || m.shareUsed || (m.strokes <= 0 && m.letters <= 0)) return null
        if (m.sinceRead != null && m.sinceRead < BETWEEN_READS) return null
        return when (m.sign) {
            Sign.QUESTION -> Began.QUESTION.takeIf { m.still >= QUESTION_STILL }
            Sign.EQUALS -> Began.SUM.takeIf { m.still >= EQUALS_STILL }
            Sign.NONE -> {
                val wait = minOf(NOTICE_STILL * Math.pow(2.0, m.nothingToSay.toDouble()), LONGEST_STILL)
                Began.NOTICED.takeIf { (m.strokes >= ENOUGH_STROKES || m.letters >= ENOUGH_LETTERS) && m.still >= wait }
            }
        }
    }

    /** [Moment.nothingToSay] once a read has come back. A read for a sign changes nothing. */
    fun nothingToSay(count: Int, after: Began, spoke: Boolean): Int =
        if (after != Began.NOTICED) count else if (spoke) 0 else count + 1
}
