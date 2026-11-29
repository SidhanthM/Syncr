# BLE probe (Bluetooth ink v1, B.0 spike)

Throwaway measurement, not product code. The phone's "Syncr BLE probe" screen (its own app, the `probe` build type,
`code/android/app/src/probe/.../bleprobe/`) sends 60-byte stamped packets at 240 a second for 60 s by Bluetooth LE,
and the same packets by UDP over Wi-Fi. This Mac receiver reports each path's arrival gaps in the hitch trial's
buckets, the packets lost, and the connection interval the phone saw.

Run: `code/shared/ble-probe/run.sh <mode> [--note "text"]`, then tap the same mode on the phone. The script wraps the
binary in a small app so macOS asks for Bluetooth for the probe itself. Results are appended to
`~/Library/Logs/Syncr/ble-probe/results.md`, with raw arrivals beside it as CSV.

| Mode | Phone | Mac | Bluetooth transport |
|---|---|---|---|
| `p-notify` | peripheral | central | GATT notifications |
| `p-l2cap` | peripheral | central | L2CAP channel |
| `c-write` | central | peripheral | GATT write without response |
| `c-l2cap` | central | peripheral | L2CAP channel |

The Mac scans for, and advertises, only the probe's own service (`5c1d0000-…`). No pairing or bonding.

Packet, little endian: magic `0x5359` (u16), kind (u8: 0 data, 1 end), path (u8: 0 Bluetooth, 1 UDP), mode (u8),
reserved (u8), connection interval in 1.25 ms units (u16, 0 unknown), sequence (u32), generated µs (u64, phone
`elapsedRealtimeNanos`), handed-to-stack µs (u64), packets the phone dropped so far (u32), phone Wi-Fi MHz (u16),
Bluetooth payload (u16), packets in the run (u32), zero to 60 bytes.

Lateness is arrival minus generation across two clocks, shown relative to the run's quickest packet (clock drift
over 60 s, tens of ppm, adds a few ms at most). Self-test without the radio: `--no-bluetooth` takes UDP only, and
packets marked path 0 count as Bluetooth.
