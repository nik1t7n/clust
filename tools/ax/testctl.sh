#!/usr/bin/env bash
# Drive a background test copy (TestHooks.swift) without touching the owner's screen.
# Usually called through tools/ax/t.sh <command...>, which knows this checkout's pid.
# Usage: tools/ax/testctl.sh <pid> <command...>   e.g.  testctl.sh 1234 snap /tmp/a.png
# Commands: snap <png> | find <text> | press <text> | menu <title> | click x y | move x y |
#           scroll x y dy | type <text> | key return|escape|tab|up|down|delete | size w h | focus | info
set -euo pipefail
pid="$1"; shift
dir="/private/tmp/claude-native-test/$pid"
[ -d "$dir" ] || { echo "no test copy with pid $pid (start one with tools/ax/t.sh start)" >&2; exit 1; }
# find / press go through external Accessibility (SwiftUI only builds its element tree for an
# external client); everything else runs inside the app.
case "${1:-}" in
  find|press|ax)
    here="$(cd "$(dirname "$0")" && pwd)"
    [ "$here/axq" -nt "$here/axq.swift" ] || swiftc -O "$here/axq.swift" -o "$here/axq" 2>/dev/null
    op="$1"; shift
    [ "$op" = ax ] && op=dump
    exec "$here/axq" "$pid" "$op" "$@";;
esac
rm -f "$dir/out"
printf '%s' "$*" > "$dir/cmd.tmp" && mv "$dir/cmd.tmp" "$dir/cmd"
for _ in $(seq 1 200); do
  if [ -f "$dir/out" ]; then cat "$dir/out"; echo; grep -q '^ok' "$dir/out"; exit $?; fi
  sleep 0.05
done
echo "timeout waiting for the app" >&2; exit 1
