package dev.syncr.prototype.ui

import dev.syncr.core.InkColour
import dev.syncr.core.Oklch
import dev.syncr.prototype.notes.Ink
import dev.syncr.prototype.notes.InkPreferences
import dev.syncr.prototype.notes.InkTool

/** The head that shows [tool]. */
fun InkTool.head(): Head = when (this) {
    InkTool.FOUNTAIN -> Head.FOUNTAIN
    InkTool.BALLPOINT -> Head.BALLPOINT
    InkTool.FINELINER -> Head.FINELINER
    InkTool.HIGHLIGHTER -> Head.HIGHLIGHTER
}

/** Where the picker opens when the tool's ink is a named one: the last custom ink used, or a calm blue. */
fun InkPreferences.pickerStart(tool: InkTool): Oklch = (inkFor(tool) as? Ink.Custom)?.oklch ?: recentInks.firstOrNull() ?: Oklch(0.62f, 0.13f, 255f)

/** An OKLCH ink in words, for the tray's spoken labels: "soft blue", "deep red", "grey". */
fun Oklch.inkName(): String {
    if (c < 0.03f) return when { l < 0.25f -> "black"; l > 0.9f -> "white"; else -> "grey" }
    val hue = when (((h % 360f) + 360f) % 360f) {
        in 15f..45f -> "red"; in 45f..80f -> "orange"; in 80f..115f -> "yellow"; in 115f..170f -> "green"
        in 170f..215f -> "teal"; in 215f..270f -> "blue"; in 270f..325f -> "purple"; else -> "pink"
    }
    return when { l >= 0.75f -> "soft $hue"; l < 0.42f -> "deep $hue"; else -> hue }
}

/** A named preset ink in words. */
fun InkColour.inkName(): String = if (this == InkColour.INK) "default" else name.lowercase()
