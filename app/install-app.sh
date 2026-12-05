#!/usr/bin/env bash
# Install the built app as a normal Mac app: /Applications/Clust.app, registered with
# LaunchServices (Launchpad / Apps, Spotlight, Finder show its icon) and pinned in the Dock
# right after Claude.app. Safe to run again: the bundle is replaced, the Dock tile is added once.
# The pre-rename /Applications/ClaudeNative.app is removed and its Dock tile reused.
#
# Why a separate step and not part of build-app.sh: agents build in their own worktrees and
# test their dist/ copies; only a build from the main checkout should replace the installed app.
#
# Usage: app/install-app.sh            (after app/build-app.sh)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/dist/Clust.app"
DST="/Applications/Clust.app"
OLD="/Applications/ClaudeNative.app"
[ -d "$SRC" ] || { echo "no $SRC, run app/build-app.sh first" >&2; exit 1; }

# A running installed copy keeps its old code; replacing its bundle under it can break it, so
# leave it and say so. Test copies run from dist/ folders and are not affected.
running_from() {
  for p in $(pgrep -x Clust || true) $(pgrep -x ClaudeNative || true); do
    case "$(ps -o command= -p "$p")" in "$1/"*) echo "$p"; return;; esac
  done
}
r="$(running_from "$DST")$(running_from "$OLD")"
if [ -n "$r" ]; then
  echo "Clust from /Applications is running (pid $r): quit it, then run this again" >&2
  exit 1
fi

rm -rf "$DST.new"
ditto "$SRC" "$DST.new"
rm -rf "$DST" "$OLD"
mv "$DST.new" "$DST"
touch "$DST"  # new mtime: Finder and the Dock drop their cached icon
LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREG" -u "$OLD" 2>/dev/null || true
"$LSREG" -f "$DST"
echo "installed $DST"

# History search for any shell (Claude.app sessions, Codex, scripts): `clust-search "query"`.
# Sessions Clust starts get the same search as MCP tools; this covers everything else.
BIN="$HOME/.local/bin"
mkdir -p "$BIN"
cat > "$BIN/clust-search" <<'SH'
#!/bin/sh
# Search every Claude Code session on this Mac (Clust's index). `clust-search --help` for filters.
exec /Applications/Clust.app/Contents/MacOS/clauded search "$@"
SH
chmod +x "$BIN/clust-search"
echo "clust-search: $BIN/clust-search"

# After a compaction every Claude Code session (Clust, Claude.app, the CLI) is told that what the
# summary dropped is still in its indexed log, and how to search it (docs/SEARCH.md, "After a
# compaction"). One SessionStart hook with the `compact` matcher in ~/.claude/settings.json,
# added once; anything else in the file is left as it is.
python3 - "$BIN/clust-search" <<'PY'
import json, os, sys
path = os.path.expanduser("~/.claude/settings.json")
cmd = sys.argv[1] + " --compact-hook"
try:
    with open(path) as f:
        d = json.load(f)
except FileNotFoundError:
    d = {}
starts = d.setdefault("hooks", {}).setdefault("SessionStart", [])
if not any(h.get("command") == cmd for g in starts for h in g.get("hooks", [])):
    starts.append({"matcher": "compact", "hooks": [{"type": "command", "command": cmd, "timeout": 10}]})
    tmp = path + ".clust.tmp"
    with open(tmp, "w") as f:
        json.dump(d, f, indent=2, ensure_ascii=False)
        f.write("\n")
    os.replace(tmp, path)
    print("compaction hook added to", path)
PY

# Dock tile, once, next to Claude.app; a tile of the old name is turned into this one.
python3 - "$DST" "$OLD" <<'PY'
import plistlib, subprocess, sys
url = lambda p: "file://" + p.replace(" ", "%20") + "/"
new, old = url(sys.argv[1]), url(sys.argv[2])
dock = plistlib.loads(subprocess.check_output(["defaults", "export", "com.apple.dock", "-"]))
apps = dock.setdefault("persistent-apps", [])
tile = {"tile-type": "file-tile", "tile-data": {
    "file-data": {"_CFURLString": new, "_CFURLStringType": 15},
    "file-label": "Clust", "bundle-identifier": "dev.nik1t7n.claudenative"}}
urls = [a.get("tile-data", {}).get("file-data", {}).get("_CFURLString") for a in apps]
if new in urls and old not in urls:
    print("Dock: already pinned")
    sys.exit(0)
if old in urls:
    apps[urls.index(old)] = tile
    apps[:] = [a for i, a in enumerate(apps) if urls[i] != new]
    msg = "Dock: old tile renamed to Clust"
else:
    claude = "file:///Applications/Claude.app/"
    apps.insert(urls.index(claude) + 1 if claude in urls else len(apps), tile)
    msg = "Dock: pinned"
subprocess.run(["defaults", "import", "com.apple.dock", "-"], input=plistlib.dumps(dock), check=True)
subprocess.run(["killall", "Dock"], check=True)
print(msg)
PY
