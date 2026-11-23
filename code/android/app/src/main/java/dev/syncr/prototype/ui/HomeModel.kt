package dev.syncr.prototype.ui

import java.time.DayOfWeek
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.temporal.TemporalAdjusters
import java.time.temporal.WeekFields
import java.util.Locale

/*
 * The home page's pure logic (flow-v1 H): shelves by time, the find line, and the small time phrases. No Android types, so
 * the boundaries (midnight, week start, month start) and the find rules are tested with an injected clock.
 */

/** One shelf of the library: a label ("Today", "October 2026") and the documents on it, newest first. */
class Shelf(val key: String, val label: String, val items: List<Any>) {
    @Suppress("UNCHECKED_CAST") fun <T> of(): List<T> = items as List<T>
}

object Shelves {
    /** Which shelf a day belongs to, from the nearest to the furthest back. */
    enum class Bucket { TODAY, YESTERDAY, THIS_WEEK, THIS_MONTH, MONTH }

    private val monthYear = DateTimeFormatter.ofPattern("MMMM yyyy", Locale.ENGLISH)

    fun firstDayOfWeek(locale: Locale = Locale.getDefault()): DayOfWeek = WeekFields.of(locale).firstDayOfWeek

    /**
     * The shelf for [day] seen from [today]: Today, Yesterday, then Earlier this week (since [weekStart], and not today or
     * yesterday), Earlier this month, and every older month on its own. A day in the future (a clock change) is Today.
     */
    fun bucket(day: LocalDate, today: LocalDate, weekStart: DayOfWeek): Bucket {
        if (!day.isBefore(today)) return Bucket.TODAY
        if (day == today.minusDays(1)) return Bucket.YESTERDAY
        val startOfWeek = today.with(TemporalAdjusters.previousOrSame(weekStart))
        if (!day.isBefore(startOfWeek)) return Bucket.THIS_WEEK
        if (day.year == today.year && day.month == today.month) return Bucket.THIS_MONTH
        return Bucket.MONTH
    }

    /** [items] newest first, split into shelves in the same order. Items on one shelf keep their order. */
    fun <T : Any> group(items: List<T>, modifiedMs: (T) -> Long, now: Long, zone: ZoneId = ZoneId.systemDefault(),
        weekStart: DayOfWeek = firstDayOfWeek()): List<Shelf> {
        val today = Instant.ofEpochMilli(now).atZone(zone).toLocalDate()
        val shelves = LinkedHashMap<String, MutableList<Any>>()
        val labels = HashMap<String, String>()
        for (item in items.sortedByDescending(modifiedMs)) {
            val day = Instant.ofEpochMilli(modifiedMs(item)).atZone(zone).toLocalDate()
            val b = bucket(day, today, weekStart)
            val (key, label) = when (b) {
                Bucket.TODAY -> "today" to "Today"
                Bucket.YESTERDAY -> "yesterday" to "Yesterday"
                Bucket.THIS_WEEK -> "week" to "Earlier this week"
                Bucket.THIS_MONTH -> "month" to "Earlier this month"
                Bucket.MONTH -> "m${day.year}-${day.monthValue}" to monthYear.format(day)
            }
            shelves.getOrPut(key) { ArrayList() }.add(item)
            labels[key] = label
        }
        return shelves.map { (k, v) -> Shelf(k, labels.getValue(k), v) }
    }
}

/** The kind filter under the find line, and how the page orders what it shows (flow-v1 R1.3). Both are remembered. */
enum class HomeKind(val label: String) { ALL("All"), NOTES("Notes"), CANVASES("Canvases") }
enum class HomeSort(val label: String) { RECENT("Recent"), TITLE("Title"), CREATED("Created") }

object HomeView {
    /** [items] of the chosen kind, in the chosen order (Recent and Created newest first, Title A to Z ignoring case). */
    fun <T> apply(items: List<T>, kind: HomeKind, sort: HomeSort, isCanvas: (T) -> Boolean, title: (T) -> String,
        modifiedMs: (T) -> Long, createdMs: (T) -> Long): List<T> {
        val of = when (kind) { HomeKind.ALL -> items; HomeKind.NOTES -> items.filter { !isCanvas(it) }; HomeKind.CANVASES -> items.filter(isCanvas) }
        return when (sort) {
            HomeSort.RECENT -> of.sortedByDescending(modifiedMs)
            HomeSort.CREATED -> of.sortedByDescending(createdMs)
            HomeSort.TITLE -> of.sortedBy { title(it).lowercase() }
        }
    }
}

object HomeFind {
    /** Titles longest to keep when a document is made from what was typed (the same cap F gives file names). */
    const val TITLE_MAX = 80

    /** What was typed, as a title: control characters and runs of spaces collapsed, trimmed, capped; empty if nothing is left. */
    fun titleOf(typed: String): String =
        typed.map { if (it.isISOControl()) ' ' else it }.joinToString("").trim().replace(Regex("\\s+"), " ").take(TITLE_MAX).trim()

    /**
     * The documents whose title holds every word of [query] (case-insensitive), titles that start with the first word first,
     * then the most recently changed. An empty query matches nothing: the page shows its shelves instead.
     */
    fun <T> filter(items: List<T>, query: String, title: (T) -> String, modifiedMs: (T) -> Long): List<T> {
        val words = query.lowercase().split(Regex("\\s+")).filter { it.isNotEmpty() }
        if (words.isEmpty()) return emptyList()
        return items.filter { i -> title(i).lowercase().let { t -> words.all { it in t } } }
            .sortedWith(compareByDescending<T> { title(it).lowercase().startsWith(words[0]) }.thenByDescending(modifiedMs))
    }

    /** What the keyboard's action does: open the first result, or make a note from the typed words when there is none. */
    sealed interface Go {
        data class Open(val index: Int) : Go
        data class CreateNote(val title: String) : Go
        data object Nothing : Go
    }

    fun go(resultCount: Int, query: String): Go = when {
        resultCount > 0 -> Go.Open(0)
        titleOf(query).isNotEmpty() -> Go.CreateNote(titleOf(query))
        else -> Go.Nothing
    }
}

/** "Edited 2 h ago" for the Continue card, and the time or date under a card. */
object HomeTime {
    private val clock12 = DateTimeFormatter.ofPattern("h:mm a", Locale.ENGLISH)
    private val clock24 = DateTimeFormatter.ofPattern("HH:mm", Locale.ENGLISH)
    private val monthDay = DateTimeFormatter.ofPattern("MMM d", Locale.ENGLISH)
    private val monthDayYear = DateTimeFormatter.ofPattern("MMM d, yyyy", Locale.ENGLISH)

    /** "just now", "5 min ago", "2 h ago", then "yesterday", "3 d ago" up to a week, else the date. */
    fun ago(millis: Long, now: Long, zone: ZoneId = ZoneId.systemDefault()): String {
        val elapsed = now - millis
        if (elapsed < 60_000) return "just now"
        val minutes = elapsed / 60_000
        if (minutes < 60) return "$minutes min ago"
        val hours = minutes / 60
        if (hours < 24) return "$hours h ago"
        val days = java.time.temporal.ChronoUnit.DAYS.between(Instant.ofEpochMilli(millis).atZone(zone).toLocalDate(), Instant.ofEpochMilli(now).atZone(zone).toLocalDate())
        return when {
            days <= 1 -> "yesterday"
            days < 7 -> "$days d ago"
            else -> date(millis, now, zone)
        }
    }

    /** The time for a document of today, the date for any other day (the year only when it is not this year). */
    fun stamp(millis: Long, now: Long, zone: ZoneId = ZoneId.systemDefault(), is24Hour: Boolean = false): String {
        val then = Instant.ofEpochMilli(millis).atZone(zone)
        val today = Instant.ofEpochMilli(now).atZone(zone).toLocalDate()
        return if (!then.toLocalDate().isBefore(today)) (if (is24Hour) clock24 else clock12).format(then) else date(millis, now, zone)
    }

    private fun date(millis: Long, now: Long, zone: ZoneId): String {
        val then = Instant.ofEpochMilli(millis).atZone(zone).toLocalDate()
        return if (then.year == Instant.ofEpochMilli(now).atZone(zone).year) monthDay.format(then) else monthDayYear.format(then)
    }
}
