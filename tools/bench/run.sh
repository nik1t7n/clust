#!/usr/bin/env bash
# Feed bench run (docs/perf/feed-bench.md): a fresh test copy, one engine, one fixture, the scenarios.
#   tools/bench/run.sh <swiftui|appkit> <heavy|clust> [scenarios] [messages]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
T="$ROOT/tools/ax/t.sh"
ENGINE="$1"; FIX="$2"
SCEN="${3:-open,flick_up,flick_down,drag,stream_end,stream_reading,send_midturn,resize,expand,idle}"
N="${4:-1500}"
case "$FIX" in
  heavy) SID=b6cc158d-c531-52e0-bb5e-98c17e5ec8ba;;
  clust) SID=05b19141-a9a6-554e-8534-27358fac59f1;;
  *) echo "unknown fixture $FIX" >&2; exit 2;;
esac
wait_for() { for _ in $(seq 1 400); do s="$("$T" bench status)"; case "$s" in *"$1"*|*err*) echo "$s"; return;; esac; sleep 0.5; done; echo "timeout: $s"; }

"$T" stop >/dev/null 2>&1 || true
"$T" start >/dev/null
"$T" size 1291 860 >/dev/null
"$T" bench engine "$ENGINE" >/dev/null; [ -n "${PROBES:-}" ] && "$T" bench probes "$PROBES" >/dev/null; [ -n "${DIRECT:-}" ] && "$T" bench direct "$DIRECT" >/dev/null
[ -n "${NATIVE:-}" ] && "$T" bench native "$NATIVE" >/dev/null
[ -n "${NATIVETEXT:-}" ] && "$T" bench nativetext "$NATIVETEXT" >/dev/null
for _ in $(seq 1 40); do r="$("$T" bench prepare "$SID" "$N")"; case "$r" in ok*) break;; esac; sleep 0.5; done
wait_for ready
[ -n "${EXPORT:-}" ] && "$T" bench export "$FIX"
"$T" bench run "$FIX" "$SCEN" >/dev/null
wait_for done
# CPU of the copy over 5 s with nothing happening (seconds of CPU per second)
P="$(pgrep -f "^$ROOT/dist/Clust.app/Contents/MacOS/Clust" | head -1 || true)"
if [ -n "$P" ]; then
  c0="$(ps -o time= -p "$P")"; sleep 5; c1="$(ps -o time= -p "$P")"
  python3 -c "import sys
def s(t):
    p=[float(x) for x in t.strip().replace('-',':').split(':')]; v=0
    for x in p: v=v*60+x
    return v
print('idle_cpu_pct=%.1f' % ((s(sys.argv[2])-s(sys.argv[1]))/5*100))" "$c0" "$c1" | tee "/private/tmp/clust-bench/traces/cpu-$ENGINE-$FIX.txt"
fi
"$T" crashes
"$T" stop >/dev/null
