#!/bin/bash
# Bluetooth ink v1 B.0: build the Mac BLE probe, wrap it in a small app (so macOS asks for Bluetooth for the probe
# itself, not for the terminal) and run one mode. Results: ~/Library/Logs/Syncr/ble-probe/results.md.
# Usage: run.sh <p-notify|p-l2cap|c-write|c-l2cap> [--note "text"] | run.sh state
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE"
swift build -c release --product BleProbe 2>&1 | grep -vE 'search path .* not found' | tail -2
APP="$HERE/.build/BleProbe.app"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/BleProbe "$APP/Contents/MacOS/BleProbe"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.syncr.bleprobe</string>
<key>CFBundleName</key><string>Syncr BLE probe</string>
<key>CFBundleExecutable</key><string>BleProbe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>The Syncr BLE probe receives the same packets over Wi-Fi to compare the two.</string>
<key>NSBluetoothAlwaysUsageDescription</key><string>The Syncr BLE probe measures how steadily your phone's pen packets arrive over Bluetooth.</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1
OUT="$(tty 2>/dev/null || true)"
[[ -n "$OUT" && "$OUT" != "not a tty" ]] || OUT="$HERE/.build/probe.log"
trap 'pkill -INT -x BleProbe || true' INT
open -W -n --stdout "$OUT" --stderr "$OUT" "$APP" --args "$@" &
wait $! || true
