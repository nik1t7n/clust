#!/usr/bin/env bash
# Makes sure the files Clust builds from Claude.app exist. The repository carries the generated
# design data (tokens, icon table, CLI control requests, computer-use app lists), but not
# Anthropic's own text: the host instructions and the host tool descriptions Clust serves to its
# sessions (NOTICE.md). The first build extracts that text from the installed Claude.app. Without
# Claude.app the build goes on, and the daemon serves no Claude.app host tools until it is installed
# and this runs again. Prints progress on stderr only, since app/swift-build.sh answers with the
# binary's path on stdout.
#   tools/re/ensure-generated.sh [/Applications/Claude.app]
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
APP="${1:-/Applications/Claude.app}"

GENERATED=(
  app/Sources/ClaudeNative/Generated/DesignTokens.swift
  app/Sources/ClaudeNative/Generated/ClaudeIcons.swift
  app/Sources/ClaudeNative/Generated/CLICommands.swift
  app/Sources/ClaudeNative/Generated/ComputerUseApps.swift
)
for f in "${GENERATED[@]}"; do
  [ -s "$REPO/$f" ] || { echo "$f is missing: restore it from git or run tools/re/update.sh" >&2; exit 1; }
done

ASSETS=(host_tools host_prompt visualize)
missing=0
for a in "${ASSETS[@]}"; do [ -s "$REPO/daemon/assets/$a.json" ] || missing=1; done
# Claude.app's fonts and icon font, read by the app at launch from ~/.claude-native/fonts
FONTS="$HOME/.claude-native/fonts"
[ -n "$(ls -A "$FONTS" 2>/dev/null)" ] || missing=1
[ "$missing" = 0 ] && exit 0

if [ ! -d "$APP" ]; then
  echo "note: Claude.app is not installed, so Clust builds without Claude.app's fonts and host tools (system fonts, no session or task list tools). Install it and build again to add them." >&2
  exit 0
fi
echo "==> Extracting Claude.app's fonts and host tools from $APP (first build only)" >&2
bash "$REPO/tools/re/update.sh" --unpack-only "$APP" >&2
if [ ! -x "$REPO/tools/re/.venv/bin/python" ]; then
  python3 -m venv "$REPO/tools/re/.venv" && "$REPO/tools/re/.venv/bin/pip" install -q fonttools brotli >&2
fi
"$REPO/tools/re/.venv/bin/python" "$REPO/tools/re/extract_fonts.py" "$HOME/.claude-native/re/current/ion" >/dev/null
BUILD="$HOME/.claude-native/re/current/app/.vite/build"
mkdir -p "$REPO/daemon/assets"
node "$REPO/tools/re/extract_visualize.cjs" "$BUILD" > "$REPO/daemon/assets/visualize.json"
node "$REPO/tools/re/extract_host_tools.cjs" "$BUILD" "$REPO/daemon/assets/host_tools.json"
node "$REPO/tools/re/extract_host_prompt.cjs" "$BUILD" "$REPO/daemon/assets/host_prompt.json"
for a in "${ASSETS[@]}"; do
  [ -s "$REPO/daemon/assets/$a.json" ] || { echo "extraction did not produce daemon/assets/$a.json" >&2; exit 1; }
done
[ -n "$(ls -A "$FONTS" 2>/dev/null)" ] || { echo "extraction did not produce $FONTS" >&2; exit 1; }
