package dev.syncr.prototype.ui

import androidx.compose.foundation.background
import androidx.compose.ui.graphics.Color
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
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
        LinkRadio.BOTH -> "Bluetooth keeps your ink moving when Wi-Fi stalls."
        LinkRadio.WIFI -> "Your ink waits when Wi-Fi stalls."
        LinkRadio.BLUETOOTH -> "No network needed. What you write goes straight into the note on your Mac; this phone's copy catches up when you're back on Wi-Fi."
    }
    val trouble = if (!ui.connected || radio != ui.radio || radio == LinkRadio.WIFI) null else when (ui.bluetooth) {
        BluetoothInk.CONNECTED -> null
        BluetoothInk.SEARCHING -> "Looking for the Mac by Bluetooth…"
        BluetoothInk.NOT_FOUND -> "The Mac isn't near enough for Bluetooth, or its Bluetooth is off. Looking again soon."
        BluetoothInk.RADIO_OFF -> "Bluetooth is off on this phone."
        BluetoothInk.NOT_ALLOWED -> "Syncr isn't allowed to use Bluetooth on this phone. Choose this again to allow it."
        BluetoothInk.UNSUPPORTED -> "Bluetooth needs Android 13."
        BluetoothInk.OFF, null -> "Bluetooth is off in Syncr on the Mac (Settings, Connection)."
    }
    return listOfNotNull(does, trouble).joinToString(" ")
}

/** What the note's "More" sheet says about the Mac: the link's real state, and that notes are copied when it is up. */
internal fun macSectionText(ui: LinkUi): String = when {
    !ui.enabled -> "The Mac link is off. Turn it on in Settings to copy your notes to the Mac."
    ui.connected && ui.overBluetooth -> "Connected to ${ui.status.macName ?: "your Mac"} by Bluetooth only. Notes are copied when you're back on Wi-Fi."
    ui.connected -> "Connected to ${ui.status.macName ?: "your Mac"}. This note is copied to the Mac after you change it."
    else -> "${linkSummary(ui)}. Notes are copied to the Mac once the link is up."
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
    var wanted by remember { mutableStateOf(LinkRadio.BOTH) }
    val askNearby = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { result ->
        if (result.values.all { it }) link.setRadio(wanted)
    }

    Text("Shows your writing on your Mac as you write, and keeps a copy of your notes there. Wi-Fi is not encrypted here: use a network you trust.",
        style = Syncr.type.caption, color = c.muted)
    SettingsSwitch("Link to Mac", null, ui.enabled) { link.setEnabled(it) }
    if (ui.enabled) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.s)) {
            LinkMark()
            Text(linkSummary(ui), style = Syncr.type.title, color = c.ink)
        }
        linkPath(ui)?.let { Text("Over $it", style = Syncr.type.caption, color = c.muted, modifier = Modifier.padding(top = Space.xs)) }

        if (ui.status.phase == Phase.NEEDS_CODE) {
            Text(ui.status.message ?: "Type the four digits your Mac is showing.", style = Syncr.type.caption, color = c.muted,
                modifier = Modifier.padding(top = Space.s))
            ui.status.triesLeft?.let {
                Text(if (it == 1) "1 try left" else "$it tries left", style = Syncr.type.caption, color = c.destructive)
            }
            Row(Modifier.fillMaxWidth().padding(top = Space.s), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(Space.m)) {
                SyncrTextField(code, { value -> code = value.filter(Char::isDigit).take(4) }, Modifier.weight(1f), singleLine = true,
                    label = "Code", keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword, imeAction = ImeAction.Done))
                TextAction("Pair", { link.submitCode(code); code = "" }, enabled = code.length == 4)
            }
        } else if (!ui.connected && (ui.pairedMac == null || ui.radio != LinkRadio.BLUETOOTH)) {
            ui.status.message?.takeIf { ui.pairedMac == null }?.let {
                Text(it, style = Syncr.type.caption, color = c.destructive, modifier = Modifier.padding(top = Space.xs))
            }
            if (ui.found.isEmpty()) {
                Text("Looking for Macs with Syncr open on this Wi-Fi…", style = Syncr.type.caption, color = c.muted,
                    modifier = Modifier.padding(top = Space.s))
            }
            ui.found.forEach { mac -> MenuRow(mac.name, null, icon = SyncrIcons.Laptop, onClick = { link.connect(mac) }) }
            val typed = address
            if (typed == null) MenuRow("My Mac isn't listed", "Type its address instead.", onClick = { address = "" })
            else Row(Modifier.fillMaxWidth().padding(top = Space.s), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(Space.m)) {
                SyncrTextField(typed, { address = it; addressError = null }, Modifier.weight(1f), singleLine = true,
                    label = "Address, as the Mac's Pair window shows it", placeholder = "192.168.1.20:5050", error = addressError,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Go))
                TextAction("Connect", { addressError = link.connectManual(typed) }, enabled = typed.isNotBlank())
            }
        }

        if (BleInkCarriers.supported) SettingsChoices("Connect by", LinkRadio.entries, ui.radio, label = ::radioName, detail = { radioText(ui, it) },
            // The first pairing shows its code over Wi-Fi.
            enabled = { it != LinkRadio.BLUETOOTH || ui.pairedMac != null }) { radio ->
            if (radio != LinkRadio.WIFI && !BleInkCarriers.granted(context)) { wanted = radio; askNearby.launch(BleInkCarriers.permissions) }
            else link.setRadio(radio)
        }
    }
    // Forget is local storage cleanup: it must work even if the link is off or the Mac is unreachable.
    ui.pairedMac?.let { mac ->
        MenuRow("Forget $mac", "You will need its code to pair again. Notes stay on both.", tone = ActionTone.DESTRUCTIVE, onClick = { link.forget() })
    }
}
