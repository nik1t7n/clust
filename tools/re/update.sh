#!/usr/bin/env bash
# One command to follow a new Claude.app release:
#   1. unpack the installed Claude.app bundles into ~/.claude-native/re/<version>/
#   2. re-extract design tokens -> design/tokens.json
#   3. convert bundled fonts -> ~/.claude-native/fonts (local only, never committed)
#   4. regenerate app/Sources/ClaudeNative/Generated/DesignTokens.swift
#   5. show what changed (git diff of tokens) so a release is reviewed, not guessed
# Usage: tools/re/update.sh [--no-drift | --unpack-only] [/Applications/Claude.app]
#
# Normally run by tools/re/drift_check.py (docs/re/06-protocol-drift.md), which calls it with
# --no-drift, runs the drift checks itself and writes docs/re/drift/<version>.md. Running it by
# hand still works and prints the two drift reports at the end.
set -euo pipefail

DRIFT=1
UNPACK_ONLY=0
if [ "${1:-}" = "--no-drift" ]; then DRIFT=0; shift; fi
# --unpack-only: just unpack the version (used by tools/re/snapshot.py check; it must not touch
# design/tokens.json or the generated Swift, which other work may be editing)
if [ "${1:-}" = "--unpack-only" ]; then UNPACK_ONLY=1; shift; fi
APP="${1:-/Applications/Claude.app}"
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
VERSION="$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo unknown)"
OUT="$HOME/.claude-native/re/$VERSION"

if [ ! -d "$OUT/ion" ]; then
  echo "==> Unpacking Claude.app $VERSION into $OUT"
  mkdir -p "$OUT"
  npx --yes @electron/asar extract "$APP/Contents/Resources/app.asar" "$OUT/app" >/dev/null
  npx --yes @electron/asar extract "$APP/Contents/Resources/ion-dist.asar" "$OUT/ion" >/dev/null
  echo "$VERSION" > "$OUT/ion/.claude-app-version"
fi
ln -sfn "$OUT" "$HOME/.claude-native/re/current"
if [ "$UNPACK_ONLY" = 1 ]; then echo "==> Unpacked only: $OUT"; exit 0; fi
# A fresh clone has none of the generated folders (they are git-ignored, NOTICE.md)
mkdir -p "$REPO/design" "$REPO/daemon/assets" "$REPO/app/Sources/ClaudeNative/Generated"

echo "==> Design tokens"
python3 "$REPO/tools/re/extract_tokens.py" "$OUT/ion" "$REPO/design/tokens.json"
# The visualize MCP server Clust serves to its sessions, verbatim from this Claude.app (docs/perf/host-mcp.md)
node "$REPO/tools/re/extract_visualize.cjs" "$OUT/app/.vite/build" > "$REPO/daemon/assets/visualize.json"
# Every host MCP server Claude.app gives its Code sessions (tool names, descriptions, schemas)
node "$REPO/tools/re/extract_host_tools.cjs" "$OUT/app/.vite/build" "$REPO/daemon/assets/host_tools.json"
node "$REPO/tools/re/extract_host_prompt.cjs" "$OUT/app/.vite/build" "$REPO/daemon/assets/host_prompt.json"
node "$REPO/tools/re/extract_cu_apps.cjs" "$OUT/app/.vite/build" "$REPO/app/Sources/ClaudeNative/Generated/ComputerUseApps.swift"

echo "==> Fonts"
if [ ! -x "$REPO/tools/re/.venv/bin/python" ]; then
  python3 -m venv "$REPO/tools/re/.venv" && "$REPO/tools/re/.venv/bin/pip" install -q fonttools brotli
fi
"$REPO/tools/re/.venv/bin/python" "$REPO/tools/re/extract_fonts.py" "$OUT/ion" >/dev/null && echo "fonts -> ~/.claude-native/fonts"

echo "==> Swift codegen"
python3 "$REPO/tools/re/gen_swift.py"
python3 "$REPO/tools/re/gen_icons.py" "$OUT/ion"
python3 "$REPO/tools/re/gen_control.py"

if [ "$DRIFT" = 1 ]; then
echo "==> Drift vs last committed snapshot"
python3 "$REPO/tools/re/drift.py" || true

echo "==> Protocol drift (Claude.app control requests, CLI initialize shape, clone coverage)"
python3 "$REPO/tools/re/protocol_drift.py" || true
fi
