package dev.syncr.prototype.bleprobe

import android.Manifest
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Bluetooth ink v1 B.0: a throwaway screen in development builds only ("Syncr BLE probe" in the launcher). Pick the
 * mode that matches the Mac probe's, keep this screen open, and read the results on the Mac.
 */
class BleProbeActivity : ComponentActivity() {
    private val lines = mutableStateListOf<String>()
    private val status = mutableStateOf("idle")
    private var probe: BleProbe? = null
    private var pending: Mode? = null
    private val clock = SimpleDateFormat("HH:mm:ss", Locale.US)

    private val ask = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { granted ->
        val mode = pending ?: return@registerForActivityResult
        if (granted.values.all { it }) begin(mode) else log("Nearby devices refused: the probe cannot run")
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        setContent {
            MaterialTheme {
                Surface(Modifier.fillMaxSize()) {
                    Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text("BLE probe (B.0)", style = MaterialTheme.typography.titleLarge)
                        Text("Start the same mode on the Mac: code/shared/ble-probe/run.sh <mode>", fontSize = 13.sp)
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Mode.entries.take(2).forEach { m -> Button(onClick = { choose(m) }) { Text(m.label) } }
                        }
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Mode.entries.drop(2).forEach { m -> Button(onClick = { choose(m) }) { Text(m.label) } }
                        }
                        OutlinedButton(onClick = { finishProbe() }) { Text("Stop") }
                        Text(status.value, fontFamily = FontFamily.Monospace, fontSize = 12.sp)
                        LazyColumn { items(lines) { Text(it, fontFamily = FontFamily.Monospace, fontSize = 12.sp) } }
                    }
                }
            }
        }
        refresh()
    }

    private fun refresh() {
        window.decorView.postDelayed({
            probe?.let { status.value = it.status }
            if (!isDestroyed) refresh()
        }, 500)
    }

    private fun choose(mode: Mode) {
        if (Build.VERSION.SDK_INT < 33) return log("needs Android 13 or later")
        finishProbe()
        pending = mode
        ask.launch(
            arrayOf(
                Manifest.permission.BLUETOOTH_SCAN,
                Manifest.permission.BLUETOOTH_CONNECT,
                Manifest.permission.BLUETOOTH_ADVERTISE,
            ),
        )
    }

    private fun begin(mode: Mode) {
        if (Build.VERSION.SDK_INT < 33) return
        lines.clear()
        probe = BleProbe(this, mode, ::log).also { it.start() }
    }

    private fun finishProbe() {
        probe?.stop()
        probe = null
    }

    private fun log(text: String) {
        val line = "${clock.format(Date())} $text"
        runOnUiThread { lines.add(0, line); if (lines.size > 60) lines.removeAt(lines.size - 1) }
    }

    override fun onDestroy() {
        finishProbe()
        super.onDestroy()
    }
}
