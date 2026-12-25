package dev.syncr.prototype.ui

import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.R
import dev.syncr.prototype.ui.theme.Syncr

private const val WORDMARK_RATIO = 1330f / 652f

/** The still brand wordmark in theme colours. "Notes" stays the accessibility label. */
@Composable
internal fun Wordmark() {
    Box(Modifier.height(40.dp).aspectRatio(WORDMARK_RATIO).semantics { heading(); contentDescription = "Notes" }) {
        Image(painterResource(R.drawable.syncr_wordmark_ink), null, Modifier.fillMaxSize(),
            contentScale = ContentScale.Fit, colorFilter = ColorFilter.tint(Syncr.colors.ink))
        Image(painterResource(R.drawable.syncr_wordmark_pencil), null, Modifier.fillMaxSize(), contentScale = ContentScale.Fit, colorFilter = ColorFilter.tint(Syncr.colors.accent))
    }
}
