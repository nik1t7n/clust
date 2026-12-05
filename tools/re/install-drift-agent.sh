#!/usr/bin/env bash
# Install (or remove with --uninstall) the LaunchAgent that runs tools/re/drift_check.py when
# Claude.app's Info.plist changes and once at login. Idempotent. Run it from the main checkout:
# the agent points at the checkout this script lives in.
# Usage: tools/re/install-drift-agent.sh [--uninstall]
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
LABEL="com.clust.drift-check"
DEST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
if [ "${1:-}" = "--uninstall" ]; then
  rm -f "$DEST"
  echo "removed $LABEL"
  exit 0
fi

mkdir -p "$HOME/Library/LaunchAgents" "$HOME/.claude-native"
sed -e "s#@REPO@#$REPO#g" -e "s#@HOME@#$HOME#g" "$REPO/tools/re/com.clust.drift-check.plist" > "$DEST"
plutil -lint "$DEST" >/dev/null
launchctl bootstrap "$DOMAIN" "$DEST"
echo "installed $LABEL (repo $REPO, log ~/.claude-native/drift-check.log)"
