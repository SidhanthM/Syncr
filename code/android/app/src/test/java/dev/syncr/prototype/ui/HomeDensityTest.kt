package dev.syncr.prototype.ui

import org.junit.Assert.*
import org.junit.Test

/** Flow-v1 H.11: the Home density choice is kept with the other local preferences and defaults to Cards. */
class HomeDensityTest {
    private class Memory : PreferenceValues, PreferenceWriter {
        val map = HashMap<String, Any>()
        override fun string(key: String) = map[key] as? String
        override fun boolean(key: String, default: Boolean) = map[key] as? Boolean ?: default
        override fun float(key: String, default: Float) = map[key] as? Float ?: default
        override fun putString(key: String, value: String) { map[key] = value }
        override fun putBoolean(key: String, value: Boolean) { map[key] = value }
        override fun putFloat(key: String, value: Float) { map[key] = value }
        override fun remove(key: String) { map.remove(key) }
    }

    @Test fun cardsAreTheDefault() = assertFalse(AppPreferencesStore.read(Memory()).homeList)

    @Test fun listRoundTrips() {
        val memory = Memory()
        AppPreferencesStore.write(AppPreferences(homeList = true), memory)
        assertTrue(AppPreferencesStore.read(memory).homeList)
        AppPreferencesStore.write(AppPreferences(homeList = false), memory)
        assertFalse(AppPreferencesStore.read(memory).homeList)
    }

    @Test fun sidebarKindAndSortRoundTrip() {
        val memory = Memory()
        assertEquals(HomeKind.ALL, AppPreferencesStore.read(memory).homeKind)
        AppPreferencesStore.write(AppPreferences(homeSidebar = true, homeKind = HomeKind.CANVASES, homeSort = HomeSort.TITLE), memory)
        val p = AppPreferencesStore.read(memory)
        assertTrue(p.homeSidebar); assertEquals(HomeKind.CANVASES, p.homeKind); assertEquals(HomeSort.TITLE, p.homeSort)
    }
}
