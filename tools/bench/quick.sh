#!/usr/bin/env bash
# Spot bench in seconds: tools/bench/quick.sh [appkit|swiftui] [scenarios] [heavy|clust|mix]
#   default: appkit flick,stream,grow,width heavy (short flick_up, stream_end, expand, resize)
#
# Why (2026-12-04): run.sh starts a fresh copy, loads the 1500-message fixture, runs the full
# scenarios (flick_up alone is 3100 frames, 26 s) and samples idle CPU for 5 s: about 45 s per
# run, minutes per A/B. Here the copy stays warm with the fixture loaded and is restarted only
# when the binary changed (a build) or the engine or fixture differs; "flick" and "stream" are
# 3 s and 2 s versions of flick_up and stream_end. One warm run takes the scenario time plus
# about a second. run.sh stays for acceptance numbers.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
T="$ROOT/tools/ax/t.sh"
ENGINE="${1:-appkit}"; SCEN="${2:-flick,stream,grow,width}"; FIX="${3:-heavy}"
case "$FIX" in
  heavy) SID=b6cc158d-c531-52e0-bb5e-98c17e5ec8ba;;
  clust) SID=05b19141-a9a6-554e-8534-27358fac59f1;;
  mix) SID=7b1802b1-1753-55f0-b1b3-d0768b02c07f;;
  *) echo "unknown fixture $FIX" >&2; exit 2;;
esac
BIN="$ROOT/dist/Clust.app/Contents/MacOS/Clust"
WARM="$ROOT/.test/bench-warm"
PID="$(cat "$ROOT/.test/pid" 2>/dev/null || true)"
KEY="$ENGINE $FIX $(stat -f %m "$BIN") ${NATIVETEXT:-} $PID"
wait_for() { for _ in $(seq 1 600); do s="$("$T" bench status)"; case "$s" in *"$1"*|*err*) return;; esac; sleep 0.1; done; echo "timeout: $s" >&2; }
if [ -z "$PID" ] || ! kill -0 "$PID" 2>/dev/null || [ "$(cat "$WARM" 2>/dev/null)" != "$KEY" ]; then
  "$T" start >/dev/null
  "$T" size 1291 860 >/dev/null
  "$T" bench engine "$ENGINE" >/dev/null
  [ -n "${NATIVETEXT:-}" ] && "$T" bench nativetext "$NATIVETEXT" >/dev/null
  [ "$FIX" = mix ] && "$T" fixture mix >/dev/null
  for _ in $(seq 1 100); do case "$("$T" bench prepare "$SID" 1500)" in ok*) break;; esac; sleep 0.1; done
  wait_for ready
  PID="$(cat "$ROOT/.test/pid")"
  echo "$ENGINE $FIX $(stat -f %m "$BIN") ${NATIVETEXT:-} $PID" > "$WARM"
fi
"$T" bench run "$FIX" "$SCEN" >/dev/null
wait_for done
python3 "$ROOT/tools/bench/analyze.py" /private/tmp/clust-bench/traces 2>&1 \
  | awk -v e="$ENGINE" -v f="$FIX" -v s=",$SCEN," '($1==e && $2==f && index(s, ","$3",")) {print $3, "hitch="$6, "cpu="$7, "ovl="$13, "jumps="$17}'
"$T" crashes
