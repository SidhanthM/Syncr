package dev.syncr.prototype.ui

import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.Color
import dev.syncr.prototype.notes.CanvasCallbacks
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.canvas.CanvasMode
import dev.syncr.prototype.notes.PageViewSettings
import dev.syncr.prototype.notes.NotesState
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.TouchTarget
import dev.syncr.prototype.ui.theme.floatingSurface

private enum class CanvasPopup { NONE, WAYPOINTS }

/**
 * The infinite canvas (P3): the same paper-and-pen note view with no edges, a quiet bar for zoom, Fit all, the minimap,
 * and waypoints, and the same tool bubble and typing as a note. The app picks this or [NoteScreen] by the note's kind.
 * It has no title band: a canvas has no masthead.
 */
@Composable
fun CanvasEditorScreen(vm: NotesViewModel, state: NotesState, dark: Boolean, tools: ToolState, actions: NoteActions,
    banner: @Composable () -> Unit) {
    val snapshot = state.snapshot ?: return
    val context = LocalContext.current
    val mode = remember(context) { CanvasMode(context) }
    val editor = rememberEditorState(snapshot.noteId)
    var percent by remember(snapshot.noteId) { mutableIntStateOf(100) }
    var minimap by remember { mutableStateOf(mode.minimapOn) }
    var popup by remember { mutableStateOf(CanvasPopup.NONE) }

    EditorShell(vm, state, dark, tools, PageViewSettings(), actions, editor, CanvasCallbacks(onZoomPercent = { percent = it }), canvasMode = mode,
        chrome = {
            Column(Modifier.align(Alignment.TopCenter).fillMaxWidth().safeDrawingPadding().padding(horizontal = Space.l, vertical = Space.s),
                verticalArrangement = Arrangement.spacedBy(Space.s)) {
                banner()
                if (editor.contentId == null && editor.selected == 0) CanvasBar(percent, minimap,
                    onOut = { editor.view?.zoomStep(false) }, onIn = { editor.view?.zoomStep(true) }, onFit = { editor.view?.fitAll() },
                    onMinimap = { minimap = !minimap; editor.view?.setMinimap(minimap) },
                    onWaypoints = { popup = CanvasPopup.WAYPOINTS },
                    modifier = Modifier.align(Alignment.End))
            }
        })
    when (popup) {
        CanvasPopup.WAYPOINTS -> WaypointsSheet(vm, snapshot, editor.view) { popup = CanvasPopup.NONE }
        CanvasPopup.NONE -> Unit
    }
}

/** Zoom out, the zoom, zoom in, Fit all, the minimap switch, and waypoints: one quiet pill. */
@Composable
private fun CanvasBar(percent: Int, minimap: Boolean, onOut: () -> Unit, onIn: () -> Unit, onFit: () -> Unit, onMinimap: () -> Unit,
    onWaypoints: () -> Unit, modifier: Modifier = Modifier) {
    val c = Syncr.colors
    Row(modifier.floatingSurface().padding(horizontal = Space.xs).semantics { contentDescription = "Canvas controls" },
        verticalAlignment = Alignment.CenterVertically) {
        BarButton(SyncrIcons.Minus, "Zoom out", onOut)
        Text("$percent%", style = Syncr.type.label, color = c.ink, maxLines = 1,
            modifier = Modifier.width(48.dp).semantics { contentDescription = "Zoom $percent percent" }, textAlign = androidx.compose.ui.text.style.TextAlign.Center)
        BarButton(SyncrIcons.Plus, "Zoom in", onIn)
        BarButton(SyncrIcons.Fit, "Fit all", onFit, art = PenArtData.FIT)
        BarButton(CanvasIcons.Map, if (minimap) "Hide minimap" else "Show minimap", onMinimap, on = minimap)
        BarButton(CanvasIcons.Waypoint, "Waypoints", onWaypoints)
    }
}

@Composable
private fun BarButton(icon: androidx.compose.ui.graphics.vector.ImageVector, label: String, onClick: () -> Unit, on: Boolean = false, art: PenArt? = null) {
    val c = Syncr.colors
    Box(Modifier.size(width = 44.dp, height = TouchTarget).clickable(onClickLabel = label, role = androidx.compose.ui.semantics.Role.Button, onClick = onClick)
        .semantics { contentDescription = label }, contentAlignment = Alignment.Center) {
        if (art != null) PenAction(art, if (on) c.accent else c.ink, size = 26.dp)
        else SyncrIcon(icon, if (on) c.accent else c.ink, size = 22.dp)
    }
}

/** The canvas editor's glyphs, in the app's vocabulary (24 x 24, 1.5 stroke, round caps): straight and centred, no wobble. */
private object CanvasIcons {
    /** The minimap: a frame and the view inside it. */
    val Map = icon("Map", "M5.5 5h13A1.5 1.5 0 0 1 20 6.5v11a1.5 1.5 0 0 1-1.5 1.5h-13A1.5 1.5 0 0 1 4 17.5v-11A1.5 1.5 0 0 1 5.5 5z",
        "M9 9.5h6v5H9z")
    /** A waypoint: a flag on a pole. */
    val Waypoint = icon("Waypoint", "M7 20V4", "M7 5h10.5l-2.5 3.5 2.5 3.5H7")

    private fun icon(name: String, vararg strokes: String): ImageVector {
        val builder = ImageVector.Builder(name, 24.dp, 24.dp, 24f, 24f)
        strokes.forEach {
            builder.addPath(addPathNodes(it), stroke = SolidColor(Color.Black), strokeLineWidth = 1.5f,
                strokeLineCap = StrokeCap.Round, strokeLineJoin = StrokeJoin.Round)
        }
        return builder.build()
    }
}
