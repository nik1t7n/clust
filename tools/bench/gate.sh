#!/usr/bin/env bash
# Fast automated quality gate for Clust (~15-20 s on a built copy).
# Checks everything we have caught more than once: lints, native-vs-hosted height audit,
# incremental FeedRowsCache equality, live event CPU cost, Claude.app parity, and zero crashes.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
T="$ROOT/tools/ax/t.sh"
fail=0

echo "=== 1/6 lint ==="
"$T" lint

echo "=== 2/6 feed bench + native height audit (clust) ==="
"$T" stop >/dev/null 2>&1 || true
"$ROOT/tools/bench/quick.sh" appkit flick clust
AUDIT="$("$T" bench audit)"
echo "$AUDIT"
case "$AUDIT" in
  *"differ=0"*) ;;
  *) echo "FAIL: closed-row native height audit had diffs" >&2; fail=1;;
esac

echo "=== 3/6 incremental rows equality ==="
RC="$("$T" rowscheck)"
echo "$RC"
case "$RC" in
  *"equal=yes"*) ;;
  *) echo "FAIL: rowscheck mismatch" >&2; fail=1;;
esac

echo "=== 4/6 live event cost (heavy) ==="
"$ROOT/tools/bench/quick.sh" appkit flick,stream,reveal heavy
echo "$("$T" publishes event msg 40)"
echo "$("$T" publishes event status 40)"

echo "=== 5/6 parity all (fresh copy) ==="
"$T" start >/dev/null
PARITY="$("$T" parity all || true)"
echo "$PARITY" | tail -n 5
if echo "$PARITY" | grep -Eq " off *$"; then
  echo "FAIL: parity regressions detected" >&2
  echo "$PARITY" | grep -E " off *$" >&2
  fail=1
fi

echo "=== tooltips: every tooltip in the window ==="
"$T" fixture chat open >/dev/null; sleep 1
TIPS="$("$T" tooltips)"
echo "$TIPS" | head -n 12
case "$TIPS" in
  ok*) ;;
  *) echo "FAIL: tooltip audit" >&2; fail=1;;
esac

echo "=== contract: behaviour any engine must keep (tools/ax/contract.py) ==="
if ! "$T" contract; then
  echo "FAIL: behaviour contract" >&2; fail=1
fi

echo "=== 6/6 crashes ==="
CRASH="$("$T" crashes)"
if [ -n "$CRASH" ]; then
  echo "FAIL: crashes found:" >&2
  echo "$CRASH" >&2
  fail=1
else
  echo "crashes: 0"
fi

"$T" stop >/dev/null 2>&1 || true
exit "$fail"
