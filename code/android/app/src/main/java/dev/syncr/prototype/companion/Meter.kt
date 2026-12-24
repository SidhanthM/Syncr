package dev.syncr.prototype.companion

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.time.LocalDate
import kotlin.math.roundToInt

/** The day's count of what Syncr asked of the account: the Mac's `BudgetMeter`, with its numbers. */
data class Meter(
    val day: String,
    val tokenLimit: Int = 100_000,
    val requestLimit: Int = 100,
    /** No limit and no half. The two limits stay, for when this is switched off again. */
    val unlimited: Boolean = false,
    val tokens: Int = 0,
    val requests: Int = 0,
    /** Requests that never said what they cost: cancelled, cut off, or still out. */
    val unmetered: Int = 0,
    /** Of the counts above, what was spent on answers Syncr began by itself. */
    val selfTokens: Int = 0,
    val selfUnmetered: Int = 0,
) {
    val reached get() = !unlimited && (tokens >= tokenLimit || unmetered >= requestLimit)

    /** Whether one more request may not be made. What Syncr begins by itself also stops at half of either limit. */
    fun reached(byItself: Boolean) = reached || byItself && !unlimited &&
        (selfTokens >= tokenLimit - tokenLimit / 2 || selfUnmetered >= requestLimit - requestLimit / 2)

    fun on(today: String) = if (day == today) this else Meter(today, tokenLimit, requestLimit, unlimited)

    /** A request is about to go out: counted now, as one without a count, so that nothing that happens to it loses it. */
    fun sent(byItself: Boolean) =
        copy(requests = requests + 1, unmetered = unmetered + 1, selfUnmetered = selfUnmetered + if (byItself) 1 else 0)

    /** The request said what it cost. */
    fun metered(cost: Int, byItself: Boolean) = copy(
        tokens = tokens + cost, unmetered = (unmetered - 1).coerceAtLeast(0),
        selfTokens = selfTokens + if (byItself) cost else 0,
        selfUnmetered = (selfUnmetered - if (byItself) 1 else 0).coerceAtLeast(0))

    /** The limit as answers, and how many of them today has used: how Settings says it (the Mac's `DailyAnswers`). */
    fun answers(): Pair<Int, Int> {
        val counted = requests - unmetered
        // shortcut: today's requests only, with the cheap reads averaged in, as on the Mac.
        val cost = if (counted > 0 && tokens > 0) maxOf(1, tokens / counted) else 2_500
        val whole = maxOf(1, tokenLimit).toDouble() / cost
        val limit = if (whole < 5) maxOf(1, whole.roundToInt()) else (whole / 5).roundToInt() * 5
        val share = maxOf(tokens.toDouble() / maxOf(1, tokenLimit), unmetered.toDouble() / maxOf(1, requestLimit))
        return limit to (limit * share).roundToInt()
    }
}

/** The phone's meter, kept across restarts in the companion's plain preferences: counts are not a secret. */
object MeterStore {
    private var flow: MutableStateFlow<Meter>? = null

    private fun prefs(context: Context) = context.applicationContext.getSharedPreferences("companion", Context.MODE_PRIVATE)

    private fun held(context: Context): MutableStateFlow<Meter> = flow ?: prefs(context).let { p ->
        fun count(key: String, or: Int = 0) = p.getInt("meter.$key", or)
        MutableStateFlow(Meter(p.getString("meter.day", null).orEmpty(), count("tokenLimit", 100_000), count("requestLimit", 100),
            p.getBoolean("meter.unlimited", false), count("tokens"), count("requests"), count("unmetered"),
            count("selfTokens"), count("selfUnmetered"))).also { flow = it }
    }

    @Synchronized fun state(context: Context): StateFlow<Meter> {
        now(context)
        return held(context).asStateFlow()
    }

    /** Today's meter. */
    @Synchronized fun now(context: Context): Meter = held(context).value.on(LocalDate.now().toString()).also { held(context).value = it }

    @Synchronized fun update(context: Context, change: (Meter) -> Meter) {
        val next = change(now(context))
        held(context).value = next
        prefs(context).edit().putString("meter.day", next.day).putInt("meter.tokenLimit", next.tokenLimit)
            .putInt("meter.requestLimit", next.requestLimit).putBoolean("meter.unlimited", next.unlimited)
            .putInt("meter.tokens", next.tokens).putInt("meter.requests", next.requests).putInt("meter.unmetered", next.unmetered)
            .putInt("meter.selfTokens", next.selfTokens).putInt("meter.selfUnmetered", next.selfUnmetered).apply()
    }
}
