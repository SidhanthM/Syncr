#!/usr/bin/env bash
# Compare two builds with alternating latency passes (deepen-link-v2 H.3).
#
#   code/shared/latency/ab.sh <checkout A> <checkout B> [workloads]
#   PASSES=6 FORCE=1 NOBUILD=1 code/shared/latency/ab.sh ../Syncr-flow-base . text pad pointer
#
# Each pass runs the latency harness once in A and once in B, the order swapping every pass (A B, B A, A B, ...) so a drifting machine
# favours neither. Latency numbers are only comparable inside one alternating run: session-to-session drift is about +-0.4 ms.
# The harness is each checkout's own `code/shared/latency/run.sh` (so each side measures what its own tree can). A workload one side
# does not have (the trackpad `pointer` workload on an older tree) is left out of the comparison for both sides and said so.
#
# Prints, per metric, the median and the min-max of the per-pass p50 and p95 for each side, and the median difference B - A. The
# metrics named `receive-to-...` are the Mac's own stage times from the socket read: they have no clock offset in them, so a shift
# there is real and a shift only in a `send-to-...` metric may be the offset's (on loopback the ping offset is off by up to several ms
# while the true one is 0; `...-offset0` rows read the phone's stamp against the Mac's clock with no offset, valid on loopback only).
#
# Refuses to start on battery or with the display asleep or the screen locked (`pmset -g batt`; FORCE=1 overrides, and then every
# table is headed "on battery: presented times are not valid"). Runs are wrapped in `caffeinate -dims`. Each checkout's Mac
# release build and phone classes are refreshed first (unless NOBUILD=1); the Rust core is never built here: the checkouts must
# already have theirs. One JSON summary is written to <A>/code/.latency/ab-<stamp>.json.
#
# Variables: PASSES (6), FORCE (0), NOBUILD (0), KEEP (0, keep the per-pass folders), SYNCR_JOIN_FAULTS (0: no random cuts or soak).
# A_ENV / B_ENV: environment for one side's runs, `NAME=value` words, so one checkout can be both sides (two Mac builds copied out
# with their library, each named by SYNCR_MAC_BIN; SYNCR_HITCH_OFF=1 leaves the phone's hitch recorder out), e.g.
#   NOBUILD=1 A_ENV="SYNCR_MAC_BIN=/tmp/off/SyncrMac SYNCR_HITCH_OFF=1" B_ENV="SYNCR_MAC_BIN=/tmp/on/SyncrMac" code/shared/latency/ab.sh . . pad
set -uo pipefail

[[ $# -ge 2 ]] || { sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
A="$(cd "$1" && pwd)" || exit 2
B="$(cd "$2" && pwd)" || exit 2
shift 2
WANTED=("$@")
[[ ${#WANTED[@]} -gt 0 ]] || WANTED=(text pad pointer)
PASSES="${PASSES:-6}"
export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@21}"
export SYNCR_JOIN_FAULTS="${SYNCR_JOIN_FAULTS:-0}"

for ck in "$A" "$B"; do
  [[ -f "$ck/code/shared/latency/run.sh" ]] || { echo "no code/shared/latency/run.sh in $ck"; exit 2; }
done

# ---- power and display: presented times mean nothing on battery or with the display off
POWER="$(pmset -g batt 2>/dev/null | awk -F"'" 'NR == 1 { src = $2 } NR == 2 { split($0, a, "\t"); sub(/;.*/, "", a[2]); pct = a[2] } END { printf "%s (%s)", src, pct }')"
SCREEN="$(printf '%s\n' 'import CoreGraphics' 'let d = CGSessionCopyCurrentDictionary() as? [String: Any]' \
  'print("asleep=\(CGDisplayIsAsleep(CGMainDisplayID())) locked=\((d?["CGSSessionScreenIsLocked"] as? Bool) ?? false)")' | swift - 2>/dev/null)"
ON_BATTERY=0; [[ "$POWER" == "AC Power"* ]] || ON_BATTERY=1
SCREEN_OFF=0; [[ "$SCREEN" == *"asleep=0 locked=false"* ]] || SCREEN_OFF=1
echo "power: $POWER; display: ${SCREEN:-unknown}"
if (( ON_BATTERY || SCREEN_OFF )) && [[ "${FORCE:-0}" != 1 ]]; then
  (( ON_BATTERY )) && echo "refusing to start: the Mac is on battery (FORCE=1 runs anyway; presented times are then not valid)"
  (( SCREEN_OFF )) && echo "refusing to start: the display is asleep or the screen is locked (FORCE=1 runs anyway)"
  exit 1
fi
(( ON_BATTERY )) && echo "on battery: presented times are not valid; only the CPU-side stages (through published) can be compared"

free="$(df -g /System/Volumes/Data | awk 'NR == 2 { print $4 }')"
[[ "$free" -ge 4 ]] || { echo "only ${free} GB free; the release builds need at least 4 GB"; exit 1; }

# ---- the workloads both sides have
has_workload() { grep -Eq "(^|[|[:space:]])$2(\||\))" "$1/code/shared/latency/run.sh"; }
COMMON=()
for w in "${WANTED[@]}"; do
  if has_workload "$A" "$w" && has_workload "$B" "$w"; then COMMON+=("$w"); else echo "note: workload '$w' is not in both checkouts' run.sh: left out"; fi
done
[[ ${#COMMON[@]} -gt 0 ]] || { echo "no workload both checkouts have"; exit 1; }

T="$(mktemp -d "${TMPDIR:-/tmp}/syncr-ab.XXXXXX")"
cleanup() { if [[ "${KEEP:-0}" == 1 ]]; then echo "kept: $T"; else rm -rf "$T"; fi; }
trap cleanup EXIT

# ---- refresh each checkout: the Mac release build, and the phone's classes. The probe runs the unit tests' classpath, whose copy of the
# app's classes (bundleDebugClassesToRuntimeJar) the compile tasks do not refresh: after a branch switch it ran old classes.
if [[ "${NOBUILD:-0}" != 1 ]]; then
  for ck in "$A" "$B"; do
    echo "== refresh $ck"
    (cd "$ck/code/mac" && swift build -c release --product SyncrMac -Xswiftc -DSYNCR_DEBUG_CONTROL 2>&1 | grep -E "error:|Build complete" | tail -2) || { echo "FAIL release build in $ck"; exit 1; }
    (cd "$ck/code/android" && ./gradlew -q --console=plain :app:compileDebugUnitTestKotlin :app:bundleDebugClassesToRuntimeJar -PsyncrNativeHost=true >"$T/refresh.log" 2>&1) \
      || { tail -20 "$T/refresh.log"; echo "FAIL phone classes in $ck"; exit 1; }
  done
fi

# ---- the passes
pass_of() { echo "$T/$1-$2"; }   # side, pass
run_side() {  # side checkout pass
  local side="$1" ck="$2" n="$3" out; out="$(pass_of "$side" "$n")"; mkdir -p "$out"
  local envs; if [[ "$side" == A ]]; then envs="${A_ENV:-}"; else envs="${B_ENV:-}"; fi
  echo "== pass $n: $side ($ck${envs:+ with $envs}) power: $(pmset -g batt 2>/dev/null | awk -F"'" 'NR == 1 { print $2 }')"
  # shellcheck disable=SC2086 # envs is NAME=value words on purpose
  (cd "$ck" && env $envs OUT="$out" RUNS=1 NOBUILD=1 SYNCR_JOIN_FAULTS="$SYNCR_JOIN_FAULTS" caffeinate -dims bash code/shared/latency/run.sh "${COMMON[@]}" > "$out/run.log" 2>&1)
  local status=$?
  ls "$out"/latency-*.json >/dev/null 2>&1 || { echo "pass $n $side: no summary (exit $status):"; tail -15 "$out/run.log"; }
}
for ((n = 1; n <= PASSES; n++)); do
  if (( n % 2 == 1 )); then run_side A "$A" "$n"; run_side B "$B" "$n"; else run_side B "$B" "$n"; run_side A "$A" "$n"; fi
done

# ---- the table
STAMP="$(date +%Y%m%d-%H%M%S)"
mkdir -p "$A/code/.latency"
python3 - "$T" "$PASSES" "$A" "$B" "$POWER" "$ON_BATTERY" "$A/code/.latency/ab-$STAMP.json" "${COMMON[*]}" <<'PY'
import glob, json, statistics, sys
t, passes, a, b, power, on_battery, out, workloads = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6] == '1', sys.argv[7], sys.argv[8]
series = {'A': {}, 'B': {}}   # side -> metric -> [(p50, p95)] per pass
fails = {'A': 0, 'B': 0}
for side in 'AB':
    for n in range(1, passes + 1):
        files = glob.glob(f'{t}/{side}-{n}/latency-*.json')
        if not files: fails[side] += 1; continue
        d = json.load(open(files[0]))
        for name, v in d.get('distribution', {}).items():
            if v.get('p50_median') is None: continue
            series[side].setdefault(name, []).append((v['p50_median'], v['p95_median']))
names = sorted(set(series['A']) | set(series['B']))
head = f"power: {power}" + ("   on battery: presented times are not valid (the presented, gpu-done and pump-to-presented rows are for the record only)" if on_battery else "")
print('\n' + head)
import os
print(f"A = {a} {os.environ.get('A_ENV', '')}\nB = {b} {os.environ.get('B_ENV', '')}\n{passes} alternating passes each ({fails['A']} of A and {fails['B']} of B gave nothing); per pass the harness's own p50 and p95; median [min-max] over passes, ms\n")
def cell(vs):
    if not vs: return f"{'-':>20}"
    return f"{statistics.median(vs):7.3f} [{min(vs):.3f}-{max(vs):.3f}]".rjust(26)
print(f"{'metric':<46} {'A p50':>26} {'B p50':>26} {'d p50':>8} {'A p95':>26} {'B p95':>26} {'d p95':>8}")
rows = []
for name in names:
    pa50 = [x[0] for x in series['A'].get(name, [])]; pa95 = [x[1] for x in series['A'].get(name, [])]
    pb50 = [x[0] for x in series['B'].get(name, [])]; pb95 = [x[1] for x in series['B'].get(name, [])]
    d50 = statistics.median(pb50) - statistics.median(pa50) if pa50 and pb50 else None
    d95 = statistics.median(pb95) - statistics.median(pa95) if pa95 and pb95 else None
    zero = name.endswith('-offset0')   # the phone's ts read against the Mac's clock with no offset: exact on loopback only
    free = '.receive-to-' in name or name.endswith('pen-to-write') or zero   # no ping offset in it
    f = lambda v: f"{v:+8.3f}" if v is not None else f"{'-':>8}"
    print(f"{name:<46} {cell(pa50)} {cell(pb50)} {f(d50)} {cell(pa95)} {cell(pb95)} {f(d95)}" + ("  (loopback only: assumes offset 0)" if zero else "" if free else "  (uses the ping offset)" if ('send-to' in name or 'pump-to' in name) else ""))
    rows.append(dict(metric=name, offset_free=free, A=dict(p50=pa50, p95=pa95), B=dict(p50=pb50, p95=pb95), d_p50=d50, d_p95=d95))
json.dump(dict(harness='code/shared/latency/ab.sh', A=a, B=b, passes=passes, workloads=workloads.split(), power=power, on_battery=on_battery,
               display_figures_valid=not on_battery, failed_passes=fails, rows=rows), open(out, 'w'), indent=1)
print(f"\nsummary: {out}")
sys.exit(0 if not any(fails.values()) else 1)
PY
