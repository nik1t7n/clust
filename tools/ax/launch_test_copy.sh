#!/usr/bin/env bash
# Kept for old notes and scripts: launches this checkout's invisible test copy through
# tools/ax/t.sh start and prints its pid. Use tools/ax/t.sh directly (docs/TESTING.md).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
"$ROOT/tools/ax/t.sh" start >/dev/null
cat "$ROOT/.test/pid"
