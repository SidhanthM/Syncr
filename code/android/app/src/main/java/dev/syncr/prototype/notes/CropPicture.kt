package dev.syncr.prototype.notes

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import androidx.ink.rendering.android.canvas.CanvasStrokeRenderer
import dev.syncr.core.NoteKind
import dev.syncr.core.NoteSnapshot
import dev.syncr.core.StrokeCluster
import dev.syncr.prototype.ui.theme.PaperPalette
import java.io.ByteArrayOutputStream

/** The most pixels on the picture's long side (companion ink v1 §4). */
private const val LONG_SIDE = 768f

/**
 * The picture of [region] (sheet units) sent to the model: always the light page with dark ink, whatever the app shows,
 * its typed words, its strokes, and each cluster's number in its own red square. [sketches] and [folded] are the page's, so
 * the words sit beside the ink as they do on screen. Off the main thread.
 */
internal fun cropPicture(note: NoteSnapshot, sketches: List<SketchRoom>, folded: Set<String>, hand: HandInk, region: Bounds,
    clusters: List<StrokeCluster>): ByteArray? {
    val scale = minOf(1f, LONG_SIDE / maxOf(region.width, region.height))
    val bitmap = Bitmap.createBitmap((region.width * scale).toInt().coerceAtLeast(1), (region.height * scale).toInt().coerceAtLeast(1), Bitmap.Config.ARGB_8888)
    val canvas = Canvas(bitmap)
    canvas.drawColor(PaperPalette.paper(false))
    val toPicture = Matrix().apply { setTranslate(-region.left, -region.top); postScale(scale, scale) }
    canvas.concat(toPicture)

    val builder = NoteTextSceneBuilder(AndroidShaper())
    val page = if (note.kind == NoteKind.CANVAS) builder.buildCanvas(note, sketches = sketches, folded = folded)
        else builder.build(note, sketches = sketches, folded = folded)
    val painter = TextPainter(false)
    canvas.save()
    canvas.translate(-hand.origin.first, -hand.origin.second)
    for (p in page.prims) if (p !is Prim.Glyph && p.bottom >= region.top + hand.origin.second && p.top <= region.bottom + hand.origin.second) painter.draw(canvas, p)
    canvas.restore()

    val renderer = CanvasStrokeRenderer.create()
    val local = Matrix()
    for (ink in hand.pictured) {
        val box = ink.box
        if (box.right < region.left || box.left > region.right || box.bottom < region.top || box.top > region.bottom) continue
        val a = ink.affine
        local.setValues(floatArrayOf(a.a.toFloat(), a.c.toFloat(), a.tx.toFloat(), a.b.toFloat(), a.d.toFloat(), a.ty.toFloat(), 0f, 0f, 1f))
        canvas.save()
        canvas.concat(local)
        val strokeToPicture = Matrix(local).apply { postConcat(toPicture) }
        renderer.draw(canvas, InkBrushes.stroke(ink.preview.channels, InkBrushes.brush(ink.preview.brush, false)), strokeToPicture)
        canvas.restore()
    }

    val red = 0xFFCC1A1A.toInt()
    val square = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = 1.5f / scale; color = red }
    val number = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = red; typeface = Typeface.DEFAULT_BOLD; textAlign = Paint.Align.CENTER }
    for (cluster in clusters) {
        val t = cluster.tag
        canvas.drawRect(RectF(t.x, t.y, t.x + t.width, t.y + t.height), square)
        number.textSize = t.height * 0.72f
        canvas.drawText(cluster.number.toString(), t.x + t.width / 2, t.y + t.height / 2 - (number.ascent() + number.descent()) / 2, number)
    }
    return ByteArrayOutputStream().use { out -> if (bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)) out.toByteArray() else null }
        .also { bitmap.recycle() }
}
