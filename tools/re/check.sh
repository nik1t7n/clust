#!/usr/bin/env bash
# One word: what changed in the installed Claude.app since the snapshot, and what of it touches what Clust ported.
# Unpacks the installed version if it is new, builds its snapshot (cached per version), diffs it against
# design/snapshot and prints the report (also written to docs/re/snapshot/<old>-to-<new>.md).
# After porting: tools/re/snapshot.py adopt. See docs/re/15-snapshot.md.
exec python3 "$(dirname "$0")/snapshot.py" check "$@"
