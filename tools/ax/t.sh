#!/usr/bin/env bash
# The one way to test Clust: build, launch an invisible copy of THIS checkout, drive it, stop it.
# Full guide: docs/TESTING.md. The owner's Clust (/Applications/Clust.app) is never opened,
# driven, activated or killed by anything here.
#
#   t.sh build [full]   swift-only rebuild into dist/Clust.app, incremental (app/swift-build.sh;
#                       full = app/build-app.sh)
#   t.sh start          stop this checkout's previous copy, launch a new one, wait until it answers
#   t.sh stop           stop this checkout's copy
#   t.sh status         pid, binary, idle time
#   t.sh crashes        crash reports written since the last start
#   t.sh gc             remove dead test folders; stop test daemons when no test copy is alive
#   t.sh fixture <kind>|all [open]   write realistic test sessions (chat tools todos subagent compact errors thinking long); open = show it in the copy
#   t.sh parity <area>  compare Claude.app's values with this copy (feed composer sidebar chrome theme all)
#   t.sh dump <area>    the measured values of tagged elements as JSON
#   t.sh lint           zoomlint + prefslint + colorlint + uilint (also run by every build)
#   t.sh <command...>   drive the copy (snap, find, press, click, move, hover, scroll, type, key,
#                       menu, size, focus, open, session, bench, info); see testctl.sh
#
# Why it is built this way (2026-12-03): copies used to be found by "the ClaudeNative pid that
# was not there before", which picks another agent's copy or the owner's app when two start
# together; the pid sat in one $TMPDIR/pid shared by every agent, so agents drove and killed
# each other's copies; a fixed sleep stood in for "ready"; a rebuilt binary was copied over the
# launched one, and the kernel killed the next launch (Code Signature Invalid); forgotten copies
# kept running and slowed the Mac. Now: a one-off launch token, the pid kept per checkout, a
# ready handshake through the command channel, rm-then-copy rebuilds, and copies that quit
# after 15 idle minutes.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HERE="$ROOT/tools/ax"
APP="$ROOT/dist/Clust.app"
STATE="$ROOT/.test"
BASE=/private/tmp/claude-native-test
mkdir -p "$STATE" "$BASE/runs"
# One test daemon per checkout: a worktree never talks to a daemon built from other code.
SOCK="${CLAUDE_NATIVE_TEST_SOCKET:-$BASE/d-$(printf %s "$ROOT" | shasum | cut -c1-10)/clauded.sock}"

ours() {  # is $1 a live test copy launched from this checkout?
  local p="$1"
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null && [ -d "$BASE/$p" ] &&
    case "$(ps -o command= -p "$p")" in "$APP/Contents/MacOS/"*) return 0;; *) return 1;; esac
}
pid() { cat "$STATE/pid" 2>/dev/null || true; }

stop() {
  local p; p="$(pid)"
  if ours "$p"; then
    kill "$p"
    for _ in $(seq 1 40); do kill -0 "$p" 2>/dev/null || break; sleep 0.05; done
    kill -0 "$p" 2>/dev/null && kill -9 "$p"
    rm -rf "${BASE:?}/$p"
  fi
  rm -f "$STATE/pid"
}

daemon_pids() { pgrep -f -- "clauded --socket $SOCK\$" || true; }

case "${1:-}" in
  build)
    if [ "${2:-}" = full ] || [ ! -d "$APP" ]; then exec "$ROOT/app/build-app.sh"; fi
    python3 "$ROOT/tools/re/zoomlint.py"
    python3 "$ROOT/tools/re/prefslint.py"
    python3 "$ROOT/tools/re/colorlint.py"
    python3 "$ROOT/tools/re/uilint.py"
    bin="$("$ROOT/app/swift-build.sh")" || exit 1
    # A new file, not an overwrite: writing into a binary that was already launched leaves the
    # kernel a stale code signature and the next launch dies with SIGKILL.
    rm -f "$APP/Contents/MacOS/Clust"
    cp "$bin" "$APP/Contents/MacOS/Clust"
    if [ "$ROOT/daemon/target/release/clauded" -nt "$APP/Contents/MacOS/clauded" ]; then
      rm -f "$APP/Contents/MacOS/clauded"; cp "$ROOT/daemon/target/release/clauded" "$APP/Contents/MacOS/clauded"
    fi
    "$ROOT/app/signing.sh" "$APP" >/dev/null 2>&1
    echo "built $APP";;

  start)
    [ -x "$APP/Contents/MacOS/Clust" ] || { echo "no $APP: run tools/ax/t.sh build" >&2; exit 1; }
    stop
    # A daemon older than the bundled one would serve stale code: restart it on demand.
    if [ -S "$SOCK" ] && [ "$APP/Contents/MacOS/clauded" -nt "$SOCK" ]; then
      for d in $(daemon_pids); do kill "$d" 2>/dev/null || true; done; rm -f "$SOCK"
    fi
    mkdir -p "$(dirname "$SOCK")"
    token="$(uuidgen)"
    ENVARGS=(--env CLAUDE_NATIVE_TEST_WINDOW=1 --env "CLAUDE_NATIVE_SOCKET=$SOCK" --env "CLAUDE_NATIVE_TEST_RUN=$token")
    while IFS='=' read -r k v; do
      case "$k" in CLAUDE_NATIVE_TEST_WINDOW|CLAUDE_NATIVE_TEST_RUN) ;; *) ENVARGS+=(--env "$k=$v");; esac
    done < <(env | grep -E '^CLAUDE_NATIVE_(TEST_|RENDER_AUDIT=)' || true)
    # A home of its own (screenshots for docs, clean-slate checks): the copy and the daemon it
    # starts see only the sessions under that home. Pair it with CLAUDE_NATIVE_TEST_SOCKET so the
    # copy does not attach to this checkout's shared test daemon, which reads the real home.
    [ -n "${CLAUDE_NATIVE_TEST_HOME:-}" ] && ENVARGS+=(--env "HOME=$CLAUDE_NATIVE_TEST_HOME")
    t0=$(date +%s)
    touch "$STATE/started"
    # -n new instance, -g never brought to the front; the app itself stays an accessory app.
    open -n -g "${ENVARGS[@]}" "$APP"
    p=""
    for _ in $(seq 1 300); do
      [ -f "$BASE/runs/$token" ] && { p="$(cat "$BASE/runs/$token")"; rm -f "$BASE/runs/$token"; break; }
      sleep 0.05
    done
    [ -n "$p" ] || { echo "test copy did not start; crash reports:" >&2; "$0" crashes >&2; exit 1; }
    echo "$p" > "$STATE/pid"
    # Ready = the main window exists and answers `info` with ok (the channel is up before the
    # window, and early answers are "no window").
    ready=""
    for _ in $(seq 1 100); do
      if "$HERE/testctl.sh" "$p" info >/dev/null 2>&1; then ready=1; break; fi
      kill -0 "$p" 2>/dev/null || break
      sleep 0.1
    done
    [ -n "$ready" ] || { echo "test copy $p does not answer; crash reports:" >&2; "$0" crashes >&2; exit 1; }
    echo "$p ready in $(( $(date +%s) - t0 ))s";;

  stop)
    stop
    # A worktree is short-lived: its test daemon and that daemon's state (a ~1 GB search index)
    # go with the copy, so finished agents leave nothing on the disk.
    case "$ROOT" in */.claude/worktrees/*)
      for d in $(daemon_pids); do kill "$d" 2>/dev/null || true; done
      rm -rf "$(dirname "$SOCK")";;
    esac
    echo stopped;;

  status)
    p="$(pid)"
    if ours "$p"; then
      echo "pid $p  $(ps -o etime= -p "$p" | tr -d ' ') up  $APP"
      "$HERE/testctl.sh" "$p" info
    else echo "no test copy for this checkout"; fi
    echo "daemon: $(daemon_pids | tr '\n' ' ')socket $SOCK";;

  crashes)
    find ~/Library/Logs/DiagnosticReports \( -name 'Clust-*.ips' -o -name 'ClaudeNative-*.ips' \) \
      -newer "$STATE/started" 2>/dev/null | while read -r f; do
        python3 - "$f" <<'EOF'
import json, sys
head, body = open(sys.argv[1]).read().split("\n", 1)
b = json.loads(body)
print(sys.argv[1].rsplit("/", 1)[1], b.get("procPath", ""), b.get("exception", {}).get("type"), b.get("exception", {}).get("signal"))
EOF
      done;;

  gc)
    alive=0
    for d in "$BASE"/*/; do
      p="$(basename "$d")"
      [[ "$p" =~ ^[0-9]+$ ]] || continue
      if kill -0 "$p" 2>/dev/null; then alive=1; else rm -rf "${BASE:?}/$p"; fi
    done
    if [ "$alive" = 0 ]; then
      # Test daemons only: the owner's daemon listens on ~/.claude-native/clauded.sock.
      for d in $(pgrep -f -- "clauded --socket /private/tmp/" || true); do kill "$d" 2>/dev/null || true; done
    fi
    # State of daemons that no longer run (each holds a ~1 GB search index).
    for d in "$BASE"/d-*/; do
      pgrep -f -- "clauded --socket ${d}clauded.sock" >/dev/null || rm -rf "$d"
    done
    echo "gc done (test copies alive: $alive)";;

  fixture)  # fixture <kind>|all|list [open]: realistic sessions under /private/tmp/clust-fx (tools/ax/fixtures.py)
    out="$(python3 "$HERE/fixtures.py" "${2:-list}")" || exit 1
    echo "$out"
    if [ "${3:-}" = open ] && [ "${2:-}" != all ] && [ "${2:-}" != list ]; then
      # the session list loads a moment after start: retry until the copy knows the session
      sid="$(echo "$out" | awk '{print $2}')"
      for _ in $(seq 1 40); do "$0" session "$sid" >/dev/null 2>&1 && { echo "opened $sid"; exit 0; }; sleep 0.25; done
      echo "err the copy does not list $sid yet" >&2; exit 1
    fi;;

  contract)  # behaviour contract: what pointing and clicking does, read from outside (tools/ax/contract.py)
    shift; exec python3 "$HERE/contract.py" "$@";;

  parity|dump)  # parity <area>: Claude.app vs this copy; dump <area>: measured values as JSON
    exec python3 "$HERE/parity.py" "$@";;

  lint)  # the build-time lints (zoom, colour literals) without building
    python3 "$ROOT/tools/re/zoomlint.py" && python3 "$ROOT/tools/re/prefslint.py" && python3 "$ROOT/tools/re/colorlint.py" && python3 "$ROOT/tools/re/uilint.py";;

  ""|-h|help) sed -n '2,16p' "$0";;

  *)
    p="$(pid)"
    ours "$p" || { echo "no test copy for this checkout: run tools/ax/t.sh start" >&2; exit 1; }
    exec "$HERE/testctl.sh" "$p" "$@";;
esac
