package dev.syncr.prototype.ui

import dev.syncr.prototype.notes.SETTINGS_FILE
import android.content.Context
import android.content.SharedPreferences
import androidx.core.content.edit
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** What holding the pen's side button does while writing. */
enum class SideButtonAction { WHEEL, ERASE, OFF }


/** How long finger touches are ignored after the pen lifts (design §8.4, palm rule v1). */
enum class PalmDelay(val millis: Long) { SHORT(150), NORMAL(300), LONG(500) }

/**
 * Local pen, gesture and tool-bubble preferences. Like [dev.syncr.prototype.notes.InkPreferences] they
 * change only how this phone behaves, never a note. [bubbleX]/[bubbleY] are the dragged bubble's centre as
 * fractions of the safe viewport; NaN means "not moved yet", which puts it in the handed default corner.
 */
data class AppPreferences(
    val sideButton: SideButtonAction = SideButtonAction.WHEEL,
    val twoFingerUndo: Boolean = true,
    val doubleTapFit: Boolean = true,
    val palmDelay: PalmDelay = PalmDelay.NORMAL,
    val leftHanded: Boolean = false,
    /** The home page shows documents as a list of rows rather than cards (flow-v1 H.11). */
    val homeList: Boolean = false,
    /** The folders panel on the home page is open (flow-v1 R1.2), and the kind filter and sort under the find line. */
    val homeSidebar: Boolean = false,
    val homeKind: HomeKind = HomeKind.ALL,
    val homeSort: HomeSort = HomeSort.RECENT,
    val bubbleX: Float = Float.NaN,
    val bubbleY: Float = Float.NaN,
    /** The Tablet pad's bubble, apart from the notes': NaN until moved, which puts it in the pad's margin. */
    val padBubbleX: Float = Float.NaN,
    val padBubbleY: Float = Float.NaN,
)

/** The few reads and writes the store needs, so it is unit-tested without Android. */
interface PreferenceValues {
    fun string(key: String): String?
    fun boolean(key: String, default: Boolean): Boolean
    fun float(key: String, default: Float): Float
}

interface PreferenceWriter {
    fun putString(key: String, value: String)
    fun putBoolean(key: String, value: Boolean)
    fun putFloat(key: String, value: Float)
    fun remove(key: String)
}

/** Process-wide store over the shared [SETTINGS_FILE] preferences, observable by views and Compose. */
object AppPreferencesStore {
    private const val APPEARANCE = "appearance"
    // Bubble keys predate this store (FloatingChrome); keep them so a dragged position survives the update.
    private const val BUBBLE_X = "bubble-x"
    private const val BUBBLE_Y = "bubble-y"
    private const val PAD_BUBBLE_X = "pad-bubble-x"
    private const val PAD_BUBBLE_Y = "pad-bubble-y"
    private var flow: MutableStateFlow<AppPreferences>? = null

    fun state(context: Context): StateFlow<AppPreferences> = synchronized(this) {
        flow ?: MutableStateFlow(read(values(prefs(context)))).also { flow = it }
    }.asStateFlow()

    fun update(context: Context, change: (AppPreferences) -> AppPreferences) {
        val next = change(state(context).value)
        prefs(context).edit {
            val editor = this
            write(next, object : PreferenceWriter {
                override fun putString(key: String, value: String) { editor.putString(key, value) }
                override fun putBoolean(key: String, value: Boolean) { editor.putBoolean(key, value) }
                override fun putFloat(key: String, value: Float) { editor.putFloat(key, value) }
                override fun remove(key: String) { editor.remove(key) }
            })
        }
        synchronized(this) { flow!!.value = next }
    }

    /** Back to the handed default corner (and the pad's bubble back to the pad's margin). */
    fun resetBubble(context: Context) = update(context) { it.copy(bubbleX = Float.NaN, bubbleY = Float.NaN, padBubbleX = Float.NaN, padBubbleY = Float.NaN) }

    fun read(values: PreferenceValues): AppPreferences {
        val d = AppPreferences()
        return AppPreferences(
            // A new key: every save wrote the old default (ERASE), so the old key cannot tell a choice from the default; everyone starts on the wheel.
            sideButton = SideButtonAction.entries.firstOrNull { it.name == values.string(SIDE_BUTTON_KEY) } ?: d.sideButton,
            twoFingerUndo = values.boolean("gesture-two-finger-undo", d.twoFingerUndo),
            doubleTapFit = values.boolean("gesture-double-tap-fit", d.doubleTapFit),
            palmDelay = PalmDelay.entries.firstOrNull { it.name == values.string("pen-palm-delay") } ?: d.palmDelay,
            leftHanded = values.boolean("bubble-left-handed", d.leftHanded),
            homeList = values.boolean("home-list", d.homeList),
            homeSidebar = values.boolean("home-sidebar", d.homeSidebar),
            homeKind = HomeKind.entries.firstOrNull { it.name == values.string("home-kind") } ?: d.homeKind,
            homeSort = HomeSort.entries.firstOrNull { it.name == values.string("home-sort") } ?: d.homeSort,
            bubbleX = values.float(BUBBLE_X, Float.NaN).fraction(),
            bubbleY = values.float(BUBBLE_Y, Float.NaN).fraction(),
            padBubbleX = values.float(PAD_BUBBLE_X, Float.NaN).fraction(),
            padBubbleY = values.float(PAD_BUBBLE_Y, Float.NaN).fraction(),
        )
    }

    fun write(p: AppPreferences, out: PreferenceWriter) {
        out.putString(SIDE_BUTTON_KEY, p.sideButton.name)
        out.putBoolean("gesture-two-finger-undo", p.twoFingerUndo)
        out.putBoolean("gesture-double-tap-fit", p.doubleTapFit)
        out.putString("pen-palm-delay", p.palmDelay.name)
        out.putBoolean("bubble-left-handed", p.leftHanded)
        out.putBoolean("home-list", p.homeList)
        out.putBoolean("home-sidebar", p.homeSidebar)
        out.putString("home-kind", p.homeKind.name)
        out.putString("home-sort", p.homeSort.name)
        fun position(x: Float, y: Float, keyX: String, keyY: String) {
            if (x.fraction().isNaN() || y.fraction().isNaN()) { out.remove(keyX); out.remove(keyY) }
            else { out.putFloat(keyX, x.fraction()); out.putFloat(keyY, y.fraction()) }
        }
        position(p.bubbleX, p.bubbleY, BUBBLE_X, BUBBLE_Y)
        position(p.padBubbleX, p.padBubbleY, PAD_BUBBLE_X, PAD_BUBBLE_Y)
    }

    /** A stored fraction outside 0..1 (or not finite) is treated as "not moved". */
    private fun Float.fraction() = if (isFinite() && this in 0f..1f) this else Float.NaN

    /** The phone's appearance setting, as the notes screen and the pad both read it. */
    fun appearance(context: Context): Appearance = Appearance.fromStored(prefs(context).getString(APPEARANCE, null))

    fun setAppearance(context: Context, value: Appearance) = prefs(context).edit { putString(APPEARANCE, value.name) }

    private fun prefs(context: Context) = context.applicationContext.getSharedPreferences(SETTINGS_FILE, Context.MODE_PRIVATE)

    private fun values(prefs: SharedPreferences) = object : PreferenceValues {
        override fun string(key: String) = prefs.getString(key, null)
        override fun boolean(key: String, default: Boolean) = prefs.getBoolean(key, default)
        override fun float(key: String, default: Float) = prefs.getFloat(key, default)
    }
}

private const val SIDE_BUTTON_KEY = "pen-side-button-2"
