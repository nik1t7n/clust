#!/usr/bin/env bash
# Launch the built app in the background with the sharpness self-check (RenderAudit.swift)
# and print its report. Exit 1 if any text/vector bitmap is stretched.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$(mktemp -t render_audit)"
# Runs in this checkout's invisible test copy (tools/ax/t.sh), never in the owner's app.
CLAUDE_NATIVE_RENDER_AUDIT="$OUT" "$ROOT/tools/ax/t.sh" start >/dev/null
for _ in $(seq 1 30); do [ -s "$OUT" ] && break; sleep 0.5; done
"$ROOT/tools/ax/t.sh" stop >/dev/null
cat "$OUT"
head -1 "$OUT" | grep -q " stretched=0$"
