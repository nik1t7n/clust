#!/usr/bin/env bash
# Build, install and reopen Clust in one step, and come back to the session that asked for it.
#
# Why (2026-12-04): updating meant quitting Clust, typing app/install-app.sh in a terminal and
# opening it again, and a daemon left from the old build kept old behaviour until killed by hand.
# Now an agent (or the owner) runs this and the rest happens by itself:
#
#   1. build (app/build-app.sh: signed with the local certificate, so macOS keeps the microphone
#      permission);
#   2. ask the running Clust to quit for an update (SIGUSR1: running sessions stay alive in
#      clauded, a normal quit would end them);
#   3. install (app/install-app.sh);
#   4. restart clauded only if its code changed (that ends running sessions, so the session is
#      then told to continue);
#   5. open Clust on the same session (--open-session).
#
# Steps 2-5 run detached, so they finish even when this script was started by a session that
# lives in the Clust being replaced.
#
# Usage: app/update-app.sh [--session <id>] [--no-build]
#   --session  the session to reopen; by default the Claude Code session this runs under.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$HOME/.cargo/bin:$PATH"
APP=/Applications/Clust.app
SOCK="$HOME/.claude-native/clauded.sock"
LOG="$HOME/.claude-native/update.log"
SID=""; BUILD=1
while [ $# -gt 0 ]; do
  case "$1" in
    --session) SID="$2"; shift 2;;
    --no-build) BUILD=0; shift;;
    *) echo "unknown argument $1" >&2; exit 2;;
  esac
done
mkdir -p "$HOME/.claude-native"

# The session this runs under: Claude Code puts it in the environment of every command it runs
# (it survives a detached start, whose parent chain no longer reaches claude); else the nearest
# `claude ... --resume <id>` among the parents.
CLAUDE_PID_ENV="${CLAUDE_PID:-}"; CLAUDE_PID=""
if [ -z "$SID" ] && [ -n "${CLAUDE_CODE_SESSION_ID:-}" ]; then
  SID="$CLAUDE_CODE_SESSION_ID"; CLAUDE_PID="$CLAUDE_PID_ENV"
  kill -0 "$CLAUDE_PID" 2>/dev/null || CLAUDE_PID=""
fi
if [ -z "$SID" ]; then
  p=$$
  while [ "$p" -gt 1 ]; do
    cmd="$(ps -o command= -p "$p" 2>/dev/null || true)"
    if [[ "$cmd" == *claude*--resume* ]]; then
      SID="$(sed -E 's/.*--resume[ =]([0-9a-f-]{36}).*/\1/' <<<"$cmd")"; CLAUDE_PID="$p"; break
    fi
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ' || echo 1)"
  done
fi
# How that session runs (model, effort, mode, folder), to continue it the same way.
MODEL=""; EFFORT=""; MODE=""; CWD=""
if [ -n "$SID" ]; then
  [ -n "$CLAUDE_PID" ] || CLAUDE_PID="$(pgrep -f -- "--resume[ =]$SID" | head -1 || true)"
  if [ -n "$CLAUDE_PID" ]; then
    cmd="$(ps -o command= -p "$CLAUDE_PID")"
    arg() { sed -nE "s/.*--$1[ =]([^ ]+).*/\1/p" <<<"$cmd"; }
    MODEL="$(arg model)"; EFFORT="$(arg effort)"; MODE="$(arg permission-mode)"
    CWD="$(lsof -a -p "$CLAUDE_PID" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)"
  fi
fi

if [ "$BUILD" = 1 ]; then
  echo "building..."
  "$ROOT/app/build-app.sh" > "$HOME/.claude-native/update-build.log" 2>&1 || {
    tail -20 "$HOME/.claude-native/update-build.log" >&2; echo "build failed, nothing installed" >&2; exit 1; }
  echo "built in ${SECONDS} s"
fi
NEW_D="$(cat "$ROOT/dist/Clust.app/Contents/Resources/clauded.sha256")"
# Builds before the hash file carry the daemon as cargo made it, so its own hash compares.
OLD_D="$(cat "$APP/Contents/Resources/clauded.sha256" 2>/dev/null || shasum -a 256 "$APP/Contents/MacOS/clauded" 2>/dev/null | cut -d' ' -f1 || echo none)"
DAEMON_CHANGED=0; [ "$NEW_D" != "$OLD_D" ] && DAEMON_CHANGED=1

STEP="$(mktemp -t clust-update)"
cat > "$STEP" <<EOF
set -u
exec >>"$LOG" 2>&1
echo "== \$(date) update, session=${SID:-none} daemon_changed=$DAEMON_CHANGED"
now() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }
T0="\$(now)"; lap() { echo "\$1 \$(perl -e "printf '%.1f', \$(now) - \$T0") s"; T0="\$(now)"; }
# Clust may run with arguments (--open-session after an update), so match the binary, not the line.
app_pid() { pgrep -f -- "^$APP/Contents/MacOS/Clust( |\\\$)" | head -1; }
daemon_pid() { pgrep -f -- "^$APP/Contents/MacOS/clauded --socket $SOCK\\\$" | head -1; }
p="\$(app_pid)"
if [ -n "\$p" ]; then
  kill -USR1 "\$p"
  for i in \$(seq 1 100); do kill -0 "\$p" 2>/dev/null || break; sleep 0.1; done
  kill -0 "\$p" 2>/dev/null && { echo "Clust \$p did not quit for the update; stopping it"; kill -TERM "\$p"; sleep 1; }
fi
lap quit
"$ROOT/app/install-app.sh" || { echo "install failed"; open "$APP"; exit 1; }
lap install
if [ "$DAEMON_CHANGED" = 1 ]; then
  d="\$(daemon_pid)"
  if [ -n "\$d" ]; then
    echo "restarting clauded \$d (its code changed)"
    kill -TERM "\$d"; for i in \$(seq 1 50); do kill -0 "\$d" 2>/dev/null || break; sleep 0.1; done
    kill -0 "\$d" 2>/dev/null && kill -KILL "\$d"
  fi
fi
if [ -n "$SID" ]; then open "$APP" --args --open-session "$SID"; else open "$APP"; fi
lap opened
if [ "$DAEMON_CHANGED" = 1 ] && [ -n "$SID" ] && [ -n "$CWD" ]; then
  # The restart ended the turn that started this update; tell the session to go on.
  python3 -I - "$SOCK" "$SID" "$CWD" "$MODEL" "$EFFORT" "$MODE" <<'PY'
import json, socket, sys, time
sock, sid, cwd, model, effort, mode = sys.argv[1:7]
# if_free: a session another app holds (Claude.app ran this update) was not interrupted by the
# restart, so it is not "continued" here (that started a second writer on it, 2026-12-05).
req = {"op": "send_message", "id": "update-resume", "session_id": sid, "cwd": cwd, "if_free": True,
       "text": "Clust обновлён и перезапущен (фоновый процесс тоже, ход прервался). Продолжай с того места, где остановился."}
for k, v in (("model", model), ("effort", effort), ("permission_mode", mode)):
    if v: req[k] = v
for _ in range(150):
    try:
        s = socket.socket(socket.AF_UNIX); s.connect(sock); break
    except OSError:
        time.sleep(0.2)
else:
    sys.exit("no daemon to resume the session")
time.sleep(2)  # let the app attach to the session first
s.sendall((json.dumps(req) + "\n").encode())
s.settimeout(15)
buf = b""
while b'"kind":"response"' not in buf:
    chunk = s.recv(65536)
    if not chunk: break
    buf += chunk
resp = [l for l in buf.decode(errors="replace").splitlines() if '"kind":"response"' in l]
print("resume:", (resp[0] if resp else "no answer")[:200])
PY
fi
echo "== done"
EOF
nohup bash "$STEP" >/dev/null 2>&1 &
disown
echo "update started: Clust closes, installs and reopens${SID:+ on session $SID}; log $LOG"
[ "$DAEMON_CHANGED" = 1 ] && echo "clauded changed: running sessions restart${SID:+, this one is told to continue}"
exit 0
