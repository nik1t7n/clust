#!/usr/bin/env bash
# Does the AppKit feed show a chat exactly as the classic SwiftUI feed does?
#   tools/bench/similar.sh <heavy|clust|mix|session-id> [messages] [threshold-percent]
# For each engine: a fresh invisible test copy, the same window size, the same fixture, snapshots at
# the same fixed positions (the end, rows counted back from the end, the middle, the top; `bench
# scrollto` puts a row at the viewport top in either engine). Then tools/bench/imgdiff.swift compares
# each pair per region (8 bands x 3 columns) and writes side-by-side and diff PNGs over the threshold.
# Output: /private/tmp/clust-similar/<fixture>/{swiftui,appkit}-<pos>.png, <pos>-side.png, <pos>-diff.png.
# Method and results: docs/perf/feed-engine-bakeoff.md "Same look in both engines".
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
T="$ROOT/tools/ax/t.sh"
FIX="$1"; N="${2:-1500}"; THR="${3:-0.5}"
case "$FIX" in
  heavy) SID=b6cc158d-c531-52e0-bb5e-98c17e5ec8ba;;
  clust) SID=05b19141-a9a6-554e-8534-27358fac59f1;;
  mix) python3 "$ROOT/tools/ax/fixtures.py" mix >/dev/null; SID=7b1802b1-1753-55f0-b1b3-d0768b02c07f; N=200;;
  *) SID="$FIX";;
esac
OUT="/private/tmp/clust-similar/$FIX"
mkdir -p "$OUT"; rm -f "$OUT"/*.png
SETTLE="${SETTLE:-2.5}"
DIFF="$ROOT/tools/bench/imgdiff"
[ "$DIFF" -nt "$ROOT/tools/bench/imgdiff.swift" ] || swiftc -O "$ROOT/tools/bench/imgdiff.swift" -o "$DIFF"

wait_ready() { for _ in $(seq 1 400); do s="$("$T" bench status)"; case "$s" in *ready*|*err*) echo "$s"; return;; esac; sleep 0.5; done; echo "timeout: $s"; }

shoot() {  # engine
  local E="$1"
  "$T" stop >/dev/null 2>&1 || true
  "$T" start >/dev/null
  "$T" size 1291 860 >/dev/null
  "$T" bench engine "$E" >/dev/null
  for _ in $(seq 1 40); do r="$("$T" bench prepare "$SID" "$N")"; case "$r" in ok*) break;; esac; sleep 0.5; done
  wait_ready
  sleep 2
  local rows; rows="$("$T" bench rowcount | awk '{print $2}')"
  echo "$E rows=$rows" >&2
  POS="end $((rows-6)) $((rows-15)) $((rows-30)) $((rows/2)) top"
  for p in $POS; do
    a="$("$T" bench scrollto "$p")"; sleep "$SETTLE"
    a2="$("$T" bench scrollto "$p")"; sleep 0.5      # second jump: rows measured after the first one moved
    echo "$E $p: $a2" >&2
    "$T" snap "$OUT/$E-${p/#-/m}.png" >/dev/null
  done
  echo "$POS" > "$OUT/positions"
  "$T" crashes >&2 || true
  "$T" stop >/dev/null
}

shoot swiftui
shoot appkit
printf '\n%-8s %s\n' position "max-region% mean% worst(band,col) regions"
for p in $(cat "$OUT/positions"); do
  q="${p/#-/m}"
  printf '%-8s %s\n' "$q" "$("$DIFF" "$OUT/swiftui-$q.png" "$OUT/appkit-$q.png" "$OUT/$q" "$THR")"
done
echo "pictures: $OUT"
