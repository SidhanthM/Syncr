package dev.syncr.prototype.ui

import org.junit.Assert.*
import org.junit.Test
import java.time.DayOfWeek
import java.time.LocalDateTime
import java.time.ZoneId

/** Flow-v1 H: shelves with an injected clock, the find rules and the two create rows' behaviour. */
class HomeModelTest {
    private val zone = ZoneId.of("America/New_York")
    private fun ms(y: Int, m: Int, d: Int, h: Int = 12, min: Int = 0) = LocalDateTime.of(y, m, d, h, min).atZone(zone).toInstant().toEpochMilli()
    private class Doc(val title: String, val at: Long)
    private fun labels(docs: List<Doc>, now: Long, weekStart: DayOfWeek = DayOfWeek.MONDAY) =
        Shelves.group(docs, { it.at }, now, zone, weekStart).map { it.label to it.of<Doc>().map(Doc::title) }

    // 2026-11-18 is a Wednesday: this week starts Monday the 16th, this month on the 1st.
    private val now = ms(2026, 11, 18, 15)

    @Test fun midnightDecidesTodayAndYesterday() {
        val docs = listOf(Doc("a", ms(2026, 11, 18, 0, 0)), Doc("b", ms(2026, 11, 17, 23, 59)), Doc("c", ms(2026, 11, 17, 0, 0)), Doc("d", ms(2026, 11, 16, 23, 59)))
        assertEquals(listOf("Today" to listOf("a"), "Yesterday" to listOf("b", "c"), "Earlier this week" to listOf("d")), labels(docs, now))
    }

    @Test fun theWeekStartsOnTheGivenDay() {
        val docs = listOf(Doc("sun", ms(2026, 11, 15, 12)), Doc("sat", ms(2026, 11, 14, 12)))
        assertEquals(listOf("Earlier this week" to listOf("sun"), "Earlier this month" to listOf("sat")), labels(docs, now, DayOfWeek.SUNDAY))
        assertEquals(listOf("Earlier this month" to listOf("sun", "sat")), labels(docs, now, DayOfWeek.MONDAY))
    }

    @Test fun aWeekThatBeganLastMonthStillCountsAsThisWeek() {
        val tuesday = ms(2026, 12, 1, 9)
        val docs = listOf(Doc("sunday", ms(2026, 11, 29, 20)), Doc("last", ms(2026, 11, 20, 8)))
        assertEquals(listOf("Earlier this week" to listOf("sunday"), "November 2026" to listOf("last")), labels(docs, tuesday, DayOfWeek.SUNDAY))
    }

    @Test fun theFirstOfTheMonthStartsEarlierThisMonthAndOlderMonthsGetTheirOwnShelf() {
        val docs = listOf(Doc("nov1", ms(2026, 11, 1, 0, 0)), Doc("oct31", ms(2026, 10, 31, 23, 59)), Doc("oct1", ms(2026, 10, 1)), Doc("old", ms(2025, 3, 9)))
        assertEquals(listOf("Earlier this month" to listOf("nov1"), "October 2026" to listOf("oct31", "oct1"), "March 2025" to listOf("old")), labels(docs, now))
    }

    @Test fun aTimeInTheFutureIsToday() = assertEquals(listOf("Today" to listOf("f")), labels(listOf(Doc("f", ms(2026, 11, 19, 1))), now))

    @Test fun shelvesComeNewestFirstWhateverTheInputOrder() {
        val docs = listOf(Doc("older", ms(2026, 11, 18, 8)), Doc("newer", ms(2026, 11, 18, 14)))
        assertEquals(listOf("newer", "older"), Shelves.group(docs, { it.at }, now, zone, DayOfWeek.MONDAY).single().of<Doc>().map { it.title })
    }

    @Test fun nothingMakesNoShelves() = assertTrue(Shelves.group(emptyList<Doc>(), { it.at }, now, zone).isEmpty())

    private val library = listOf(Doc("Physics notes", 5), Doc("Notes on physics", 9), Doc("Groceries", 7), Doc("Lab report", 1))
    private fun find(q: String) = HomeFind.filter(library, q, { it.title }, { it.at }).map { it.title }

    @Test fun findMatchesEveryWordInAnyCaseWithPrefixesFirst() {
        assertEquals(listOf("Physics notes", "Notes on physics"), find("PHYSICS"))
        assertEquals(listOf("Notes on physics", "Physics notes"), find("notes phys"))
        assertEquals(listOf("Lab report"), find("lab rep"))
    }

    @Test fun anEmptyOrBlankQueryMatchesNothing() { assertTrue(find("").isEmpty()); assertTrue(find("   ").isEmpty()) }

    @Test fun nothingMatchingIsEmpty() = assertTrue(find("zebra").isEmpty())

    @Test fun theKeyboardActionOpensTheFirstResultOrMakesANote() {
        assertEquals(HomeFind.Go.Open(0), HomeFind.go(3, "phys"))
        assertEquals(HomeFind.Go.CreateNote("Trip to Rome"), HomeFind.go(0, "  Trip   to Rome "))
        assertEquals(HomeFind.Go.Nothing, HomeFind.go(0, "   "))
    }

    @Test fun aTitleMadeFromTypedWordsIsCleanAndCapped() {
        assertEquals("a b", HomeFind.titleOf("a\u0007 \n b"))
        assertEquals(80, HomeFind.titleOf("x".repeat(200)).length)
        assertEquals("", HomeFind.titleOf("\u0001\u0002"))
    }

    @Test fun agoReadsInTheUnitsThatMatter() {
        assertEquals("just now", HomeTime.ago(now - 20_000, now, zone))
        assertEquals("5 min ago", HomeTime.ago(now - 5 * 60_000, now, zone))
        assertEquals("2 h ago", HomeTime.ago(now - 2 * 3_600_000L - 5, now, zone))
        assertEquals("yesterday", HomeTime.ago(ms(2026, 11, 17, 9), now, zone))
        assertEquals("3 d ago", HomeTime.ago(ms(2026, 11, 15, 9), now, zone))
        assertEquals("Oct 20", HomeTime.ago(ms(2026, 10, 20, 9), now, zone))
    }

    @Test fun theStampIsATimeTodayAndADateOtherwise() {
        assertEquals("2:05 PM", HomeTime.stamp(ms(2026, 11, 18, 14, 5), now, zone))
        assertEquals("14:05", HomeTime.stamp(ms(2026, 11, 18, 14, 5), now, zone, is24Hour = true))
        assertEquals("Nov 17", HomeTime.stamp(ms(2026, 11, 17, 14, 5), now, zone))
        assertEquals("Mar 9, 2025", HomeTime.stamp(ms(2025, 3, 9, 14, 5), now, zone))
    }

    private data class D(val t: String, val canvas: Boolean, val mod: Long, val made: Long)
    private val docs = listOf(D("b", false, 5, 1), D("A", true, 9, 2), D("c", false, 7, 9))
    private fun view(k: HomeKind, s: HomeSort) = HomeView.apply(docs, k, s, { it.canvas }, { it.t }, { it.mod }, { it.made }).map { it.t }

    @Test fun kindAndSortChooseAndOrder() {
        assertEquals(listOf("A", "c", "b"), view(HomeKind.ALL, HomeSort.RECENT))
        assertEquals(listOf("c", "b"), view(HomeKind.NOTES, HomeSort.RECENT))
        assertEquals(listOf("A"), view(HomeKind.CANVASES, HomeSort.TITLE))
        assertEquals(listOf("A", "b", "c"), view(HomeKind.ALL, HomeSort.TITLE))
        assertEquals(listOf("c", "A", "b"), view(HomeKind.ALL, HomeSort.CREATED))
    }
}
