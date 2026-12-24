package dev.syncr.prototype.ui

import androidx.compose.foundation.background
import androidx.compose.ui.graphics.Color
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import androidx.activity.compose.LocalActivity
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import dev.syncr.prototype.link.BluetoothInk
import dev.syncr.prototype.link.Phase
import dev.syncr.prototype.link.android.BleInkCarriers
import dev.syncr.prototype.link.android.LinkController
import dev.syncr.prototype.link.android.LinkUi
import dev.syncr.prototype.tablet.LinkRadio
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr

/** One line for the Mac link's state, in sentence case. */
internal fun linkSummary(ui: LinkUi): String = when {
    !ui.enabled -> "Off"
    ui.status.phase == Phase.CONNECTED -> "Connected to ${ui.status.macName ?: "your Mac"}"
    ui.status.phase == Phase.NEEDS_CODE -> "Enter the code shown on your Mac"
    ui.pairedMac != null && ui.blocked != null -> ui.blocked.words
    ui.status.phase == Phase.CONNECTING -> ui.status.message ?: "Connecting…"
    ui.pairedMac != null -> ui.status.message ?: "Looking for ${ui.pairedMac}…"
    else -> ui.status.message ?: "Not connected"
}

/** What the link runs over now, in words; null while no Mac is connected. */
internal fun linkPath(ui: LinkUi): String? = when {
    !ui.connected -> null
    ui.overBluetooth -> "Bluetooth only"
    ui.bluetooth == BluetoothInk.CONNECTED -> "Wi-Fi and Bluetooth"
    else -> "Wi-Fi"
}

internal fun radioName(radio: LinkRadio) = when (radio) {
    LinkRadio.BOTH -> "Wi-Fi and Bluetooth"; LinkRadio.WIFI -> "Wi-Fi only"; LinkRadio.BLUETOOTH -> "Bluetooth only"
}

/** What each way to connect does; under the chosen one, why its Bluetooth is not carrying ink, when it is not. */
internal fun radioText(ui: LinkUi, radio: LinkRadio): String {
    val does = when (radio) {
        LinkRadio.BOTH -> "Ink keeps moving when Wi-Fi stalls."
        LinkRadio.WIFI -> "Ink waits when Wi-Fi stalls."
        LinkRadio.BLUETOOTH -> "No network needed. This phone's copy of the note catches up on Wi-Fi."
    }
    val trouble = if (!ui.connected || radio != ui.radio || radio == LinkRadio.WIFI) null else when (ui.bluetooth) {
        BluetoothInk.CONNECTED -> null
        BluetoothInk.SEARCHING -> "Looking for the Mac by Bluetooth…"
        BluetoothInk.NOT_FOUND -> "The Mac isn't near enough for Bluetooth, or its Bluetooth is off. Looking again soon."
        BluetoothInk.RADIO_OFF -> "Bluetooth is off on this phone."
        BluetoothInk.NOT_ALLOWED -> "Syncr isn't allowed to use Bluetooth on this phone. Choose this again to allow it."
        BluetoothInk.UNSUPPORTED -> "Bluetooth needs Android 13."
        BluetoothInk.OFF, null -> "Bluetooth is off in Syncr on the Mac (Settings, Phone)."
    }
    return listOfNotNull(does, trouble).joinToString(" ")
}

/**
 * The Mac link's state is the Tablet mark's colour, everywhere: green while connected, red while not. There is no separate
 * dot. [linkTint] is that colour, for a control that is the Tablet mark already (the home page's button).
 */
@Composable
internal fun linkTint(): Color {
    val context = LocalContext.current
    val ui by remember(context) { LinkController.get(context).state }.collectAsState()
    return if (ui.connected) Syncr.colors.linked else Syncr.colors.destructive
}

/** What the Tablet mark's colour means, in words, for a spoken description. */
@Composable
internal fun linkSpoken(): String {
    val context = LocalContext.current
    val ui by remember(context) { LinkController.get(context).state }.collectAsState()
    return "Mac link: ${linkSummary(ui)}"
}

/** The small Tablet mark for chrome that is not the Tablet button: coloured by [linkTint]. Nothing is drawn while the link is off. */
@Composable
fun LinkMark(modifier: Modifier = Modifier) {
    val context = LocalContext.current
    val ui by remember(context) { LinkController.get(context).state }.collectAsState()
    if (!ui.enabled) return
    val description = linkSpoken()
    Box(modifier.semantics { contentDescription = description }) { PenAction(PenArtData.TABLET, linkTint(), size = 20.dp) }
}

/** Whether Android would still show its "Nearby devices" question after a refusal. */
internal fun Activity.nearbyRationale() = BleInkCarriers.permissions.any(::shouldShowRequestPermissionRationale)

/** Android refused without asking: the only place left to allow it is Syncr's page in the phone's settings. */
@Composable
internal fun NearbyRefusedDialog(onDismiss: () -> Unit) {
    val context = LocalContext.current
    SyncrDialog(onDismiss, title = "Allow Bluetooth for Syncr",
        confirm = {
            PrimaryAction("Open settings") {
                onDismiss()
                context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null)))
            }
        },
        dismiss = { TextAction("Not now", onDismiss) }) {
        DialogText("Android no longer asks. In Syncr's app settings, open Permissions and allow Nearby devices.")
    }
}

/** Settings, "Mac link": the switch, how it connects, pairing (the four-digit code, Macs found, a typed address) and forget. */
@Composable
fun MacLinkSection() {
    val c = Syncr.colors
    val context = LocalContext.current
    val link = remember(context) { LinkController.get(context) }
    val ui by remember(link) { link.state }.collectAsState()
    var address by remember { mutableStateOf<String?>(null) }
    var addressError by remember { mutableStateOf<String?>(null) }
    var code by remember { mutableStateOf("") }
    // Bluetooth is asked for at the moment it is chosen; refused, the link stays on Wi-Fi.
    var wanted by rememberSaveable { mutableStateOf(LinkRadio.BOTH) }
    // Android could still ask when the question went out: a "no" after that is the person's own, and nothing more is said.
    var couldAsk by rememberSaveable { mutableStateOf(false) }
    var refused by rememberSaveable { mutableStateOf(false) }
    val activity = LocalActivity.current
    val askNearby = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { result ->
        if (result.values.all { it }) link.setRadio(wanted)
        else if (!couldAsk && activity?.nearbyRationale() == false) refused = true
    }
    if (refused) NearbyRefusedDialog { refused = false }

    // While the code is asked for, only the switch, the state, the field and the tries left show.
    val asking = ui.enabled && ui.status.phase == Phase.NEEDS_CODE
    if (!asking) Text("Your writing shows on your Mac as you write, and your notes are copied there. Wi-Fi isn't encrypted here, so use a network you trust.",
        style = Syncr.type.caption, color = c.muted)
    SettingsSwitch("Link to Mac", null, ui.enabled) { link.setEnabled(it) }
    if (ui.enabled) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.s)) {
            LinkMark()
            Text(linkSummary(ui), style = Syncr.type.title, color = c.ink)
        }
        linkPath(ui)?.let { Text("Over $it", style = Syncr.type.caption, color = c.muted, modifier = Modifier.padding(top = Space.xs)) }

        if (asking) {
            ui.status.triesLeft?.let {
                Text((ui.status.message?.plus(" ") ?: "") + if (it == 1) "1 try left." else "$it tries left.",
                    style = Syncr.type.caption, color = c.destructive)
            }
            FieldRow("Code", "Pair", code.length == 4, { link.submitCode(code); code = "" }) {
                SyncrTextField(code, { value -> code = value.filter(Char::isDigit).take(4) }, Modifier.weight(1f),
                    singleLine = true, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword, imeAction = ImeAction.Done))
            }
        } else if (!ui.connected && (ui.pairedMac == null || ui.radio != LinkRadio.BLUETOOTH)) {
            ui.status.message?.takeIf { ui.pairedMac == null }?.let {
                Text(it, style = Syncr.type.caption, color = c.destructive, modifier = Modifier.padding(top = Space.xs))
            }
            if (ui.found.isEmpty()) {
                Text("Looking for Macs with Syncr open on this Wi-Fi…", style = Syncr.type.caption, color = c.muted,
                    modifier = Modifier.padding(top = Space.s))
            }
            ui.found.forEach { mac -> MenuRow(mac.name, null, icon = PenArtData.LAPTOP, onClick = { link.connect(mac) }) }
            val typed = address
            if (typed == null) MenuRow("My Mac isn't listed", "Type its address instead.", onClick = { address = "" })
            else FieldRow("Address, as the Mac's Pair window shows it", "Connect", typed.isNotBlank(), { addressError = link.connectManual(typed) }) {
                SyncrTextField(typed, { address = it; addressError = null }, Modifier.weight(1f),
                    singleLine = true, placeholder = "192.168.1.20:5050", error = addressError,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Go))
            }
        }

        if (!asking && BleInkCarriers.supported) SettingsChoices("Connect by", LinkRadio.entries, ui.radio, label = ::radioName, detail = { radioText(ui, it) },
            // The first pairing shows its code over Wi-Fi.
            enabled = { it != LinkRadio.BLUETOOTH || ui.pairedMac != null }) { radio ->
            if (radio != LinkRadio.WIFI && !BleInkCarriers.granted(context)) {
                wanted = radio; couldAsk = activity?.nearbyRationale() == true
                askNearby.launch(BleInkCarriers.permissions)
            }
            else link.setRadio(radio)
        }
    }
    // Forget is local storage cleanup: it must work even if the link is off or the Mac is unreachable.
    ui.pairedMac?.takeIf { !asking }?.let { mac ->
        MenuRow("Forget $mac", "You will need its code to pair again. Notes stay on both.", tone = ActionTone.DESTRUCTIVE, onClick = { link.forget() })
    }
}

/** A label over a field and its button: the label sits outside the row, so the button stands level with the field's box. */
@Composable
private fun FieldRow(label: String, action: String, enabled: Boolean, onAction: () -> Unit, field: @Composable RowScope.() -> Unit) {
    Label(label, Modifier.padding(top = Space.s, bottom = Space.xs))
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(Space.m)) {
        field()
        TextAction(action, onAction, enabled = enabled)
    }
}
