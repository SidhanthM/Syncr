#!/bin/sh
# Fails when a release executable carries debug code: the debug control (`DebugControl`), what only it drives (`DebugSync`,
# `NoteViewDebug`), the hitch recorder (every `Hitch…` type), the replay, pointer trace and latency types, or a debug member of a
# type the app keeps. bundle.sh runs it on each release executable it wraps.
# Usage: check-release-symbols.sh [executable]   (default: .build/release/SyncrMac)
set -eu
bin=${1:-"$(dirname "$0")/.build/release/SyncrMac"}
raw=$(nm "$bin")
symbols=$(printf '%s\n' "$raw" | xcrun swift-demangle)
# Without the app's own symbols there is nothing to judge, and finding no debug symbol would prove nothing.
printf '%s\n' "$symbols" | grep -q 'SyncrMacKit\.' || { echo "$bin has no SyncrMacKit symbols to check (stripped?)" >&2; exit 1; }
# Types that must be absent altogether, by the start of their name.
types='DebugControl|DebugSync|NoteViewDebug|Hitch|ReplayKind|ReplayStep|ReplayPlan|ReplayGenerator|ReplayDriver|PointerTrace|PointerRecorder|LatencyStats'
# Members that must be absent from types the release app keeps, by their whole name. Not every `debug…` member: the card layer's
# and `LiveInkCoordinator.debugRequested` stay in release. A private name is demangled as `(name in _HASH)`, hence `\(?`.
members='CompanionController\.\(?(debugMode|debugScript|debugStrip|debugRecord|debugCancel|debugCanvasCard|debugHour|debugReport|debugProvider|debugScriptSource|bindScript|scriptProvider)'
members="$members"'|DocumentEditor\.\(?(debugDragWidth|debugDragFree|debugSetText|debugMenu|debugPanel|onTextReplaced)'
members="$members"'|MarkdownTextView\.\(?debugClick'
members="$members"'|LiveInk\.\(?(latency|phoneLatency|stages|recordPresented|recordStage|resetLatency|describeStages)'
members="$members"'|LiveInkCoordinator\.\(?(driver|replay|disconnect)'
members="$members"'|LinkController\.\(?(debugArmPointer|debugDisarmPointer|debugPad|debugScroll|logLatency)'
members="$members"'|RemotePointer\.\(?debugArm|PointerInjector\.\(?armRecording|MacPadSession\.\(?debug|MeshRenderer\.\(?frameTimes'
# A private type is demangled as `SyncrMacKit.(Name in _HASH)`, hence the optional bracket.
found=$(printf '%s\n' "$symbols" | grep -oE "SyncrMacKit\.(\(?($types)[A-Za-z0-9_]*|($members)([^A-Za-z0-9_]|\$))" |
  sed 's/^SyncrMacKit\.//; s/(//g; s/[^A-Za-z0-9_]*$//' | sort -u)
[ -z "$found" ] || {
  echo "$bin has debug code (a latency harness or hitch build). Run: swift build -c release --product SyncrMac. Found:" $found >&2
  exit 1
}
