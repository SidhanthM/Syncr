#!/bin/sh
# Fails when a release executable carries debug code: the debug control (`DebugControl`), what only it drives (`DebugSync`,
# `NoteViewDebug`) or the hitch recorder (every `Hitch…` type). bundle.sh runs it on each release executable it wraps.
# Usage: check-release-symbols.sh [executable]   (default: .build/release/SyncrMac)
set -eu
bin=${1:-"$(dirname "$0")/.build/release/SyncrMac"}
raw=$(nm "$bin")
symbols=$(printf '%s\n' "$raw" | xcrun swift-demangle)
# Without the app's own symbols there is nothing to judge, and finding no debug symbol would prove nothing.
printf '%s\n' "$symbols" | grep -q 'SyncrMacKit\.' || { echo "$bin has no SyncrMacKit symbols to check (stripped?)" >&2; exit 1; }
# A private type is demangled as `SyncrMacKit.(Name in _HASH)`, hence the optional bracket.
found=$(printf '%s\n' "$symbols" | grep -oE 'SyncrMacKit\.\(?(DebugControl|DebugSync|NoteViewDebug|Hitch)[A-Za-z0-9_]*' | sed 's/.*\.(*//' | sort -u)
[ -z "$found" ] || {
  echo "$bin has debug code (a latency harness or hitch build). Run: swift build -c release --product SyncrMac. Found:" $found >&2
  exit 1
}
