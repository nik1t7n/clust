#!/usr/bin/env bash
# The one Swift build of Clust: optimized, incremental, one cache per checkout. Prints the path of
# the built binary on stdout; compiler errors go to stderr.
#
# Why (2026-12-04): `swift build -c release` compiles the whole module as one unit (whole-module
# optimization) and has no incremental mode, so every change recompiled all 30k lines: about
# 4 minutes with three agents building at once, 74 s alone. The debug configuration with -O
# optimizes each file and recompiles only the files a change touches: 4.2 s after a one-file edit,
# 71 s cold. The code has no #if DEBUG, so the build differs from release only by
# cross-file inlining. Measured 2026-12-04 before the AppKit moves, the per-file build hitched more on the
# heavy feed bench (resize 249 vs 116 ms/s); measured again after the feed, header and shell moved to
# AppKit, the two are within run-to-run noise (docs/perf/updater.md). So every build is this one: tests,
# benches and the installed app (app/build-app.sh). RELEASE=1 builds the old whole-module way into
# app/.build, kept only for an A/B of the two builds.
#
# Disk: the cache lives in app/.build-fast (about 300 MB). The old release cache app/.build is
# removed here, so a checkout never holds two.
set -euo pipefail
cd "$(dirname "$0")"
../tools/re/ensure-generated.sh
if [ "${RELEASE:-0}" = 1 ]; then
  swift build -c release 2>&1 | grep -E "error|warning: unre|Build complete" | tail -15 >&2
  echo "$PWD/.build/release/ClaudeNative"
  exit 0
fi
rm -rf .build
swift build -c debug -Xswiftc -O --build-path .build-fast 2>&1 \
  | grep -E "error|warning: unre|Build complete" | tail -15 >&2
echo "$PWD/.build-fast/debug/ClaudeNative"
