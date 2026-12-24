package dev.syncr.prototype.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.KeyboardType
import dev.syncr.prototype.companion.MeterStore
import dev.syncr.prototype.companion.SubscriptionClient
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr

/** The two numbers behind *Daily limit*, in the Mac's words. A field is kept as soon as it holds a number in range. */
@Composable
internal fun DailyLimitPage() {
    val context = LocalContext.current
    val meter by remember(context) { MeterStore.state(context) }.collectAsState()
    var tokens by rememberSaveable { mutableStateOf(meter.tokenLimit.toString()) }
    var requests by rememberSaveable { mutableStateOf(meter.requestLimit.toString()) }
    val number = KeyboardOptions(keyboardType = KeyboardType.Number)
    fun ok(value: String, most: Int) = value.toIntOrNull()?.takeIf { it in 1..most }
    Column(verticalArrangement = Arrangement.spacedBy(Space.m)) {
        SyncrTextField(tokens, { typed ->
            tokens = typed
            ok(typed, 1_000_000_000)?.let { n -> MeterStore.update(context) { it.copy(tokenLimit = n) } }
        }, label = "Tokens", hint = "Syncr stops and asks first once it has used this many in a day.", singleLine = true,
            error = if (ok(tokens, 1_000_000_000) == null) "A whole number from 1 to 1,000,000,000." else null, keyboardOptions = number)
        SyncrTextField(requests, { typed ->
            requests = typed
            ok(typed, 1_000_000)?.let { n -> MeterStore.update(context) { it.copy(requestLimit = n) } }
        }, label = "Requests", hint = "Counted instead when tokens aren’t reported.", singleLine = true,
            error = if (ok(requests, 1_000_000) == null) "A whole number from 1 to 1,000,000." else null, keyboardOptions = number)
        Text("${meter.tokens} tokens and ${meter.unmetered} requests without a count today.", style = Syncr.type.caption, color = Syncr.colors.muted)
    }
}

/** The question an ask past the day's limit waits on, wherever it was asked from. */
@Composable
internal fun PastLimitDialog() {
    val context = LocalContext.current
    val client = remember(context) { SubscriptionClient.get(context) }
    val waiting by client.pastLimit.collectAsState()
    val answer = waiting ?: return
    fun say(yes: Boolean) { client.pastLimit.value = null; answer.complete(yes) }
    SyncrDialog(onDismiss = { say(false) }, title = "Today’s limit is used up",
        confirm = { PrimaryAction("Send") { say(true) } }, dismiss = { TextAction("Cancel", { say(false) }) }) {
        DialogText("Reading along stops until tomorrow. Send this one anyway?")
    }
}
