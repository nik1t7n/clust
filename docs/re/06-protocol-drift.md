# 06. Protocol drift check

## Problem

The clone drives the official `claude` CLI over its stream-json control protocol the way
Claude.app does. Three things move between releases and break parity silently: the control
requests Claude.app sends (a new feature in Claude.app is usually a new `subtype`), the shape
of the CLI's `initialize` answer (models, effort levels, commands, fast mode state, which the
pickers read), and what the clone itself handles.

## Decision

`tools/re/protocol_drift.py` snapshots all three into `design/protocol.json`, which is
committed, so a new release shows up as a git diff and as a printed report. It runs at the end
of `tools/re/update.sh`.

- Claude.app side: every `subtype:"..."` literal in the unpacked Electron main bundle
  (`~/.claude-native/re/current/app/.vite/build`).
- CLI side: the CLI is started with only an `initialize` control request, so no prompt is sent,
  no model call is made and no usage is spent. Only key paths and JSON types are stored, never
  values (the answer carries the account e-mail).
- Clone side: subtype literals in `daemon/src` and `app/Sources`.

The report lists the CLI version change, added, removed and retyped `initialize` key paths,
Claude.app subtypes added or dropped, and the backlog of subtypes Claude.app sends that the clone
does not use yet (`-v` prints the names).

Rejected alternatives: grepping the CLI binary for strings (a compiled bundle; noisy and gives
no shapes), a full live turn (costs usage and is slow), comparing raw JSON (values change every
run and contain personal data).

## First snapshot (2026-12-03)

CLI 2.1.308, 53 `initialize` key paths, Claude.app sends 104 subtypes, the clone uses 5
(initialize, interrupt, set_model, set_permission_mode, success). Run time about 3 s.

## Automatic drift check after a Claude.app update (2026-12-03)

Problem: the checks above only ran when someone remembered `tools/re/update.sh`, so the clone
drifted silently between releases. Host slash commands had no check at all (the registry in the
bundle gained commands and aliases that the table in `HostSlash.swift` never saw).

What runs when: `tools/re/drift_check.py` is the one entry point. It reads the installed
Claude.app version from `Info.plist`. If `docs/re/drift/<version>.md` exists it exits in about
30 ms. Otherwise it runs `update.sh --no-drift` (unpack, tokens, fonts, Swift codegen), then
`drift.py`, `protocol_drift.py -v` and the host slash check, writes the report, and shows a
macOS notification with the verdict and the report path. The LaunchAgent
`com.clust.drift-check` starts it at login and whenever Claude.app's `Info.plist` changes
(WatchPaths; it waits 30 s so a half-installed update settles, and a lock stops double runs).
A run on a new version takes about 10 s with the live CLI probe.

Host slash commands: the registry is the array literal next to the `HOST_SLASH_COMMANDS
duplicate` check in the ion bundle, found structurally (no hashed file or minified names), parsed
into `design/host_slash.json` (committed snapshot, so the next release is a diff). The report
lists commands added, removed, renamed (same description key) or with changed aliases since the
snapshot, and what the clone's table lacks or has extra. Table commands missing from the registry
are reported as "check", since some are handled by other paths in Claude.app.

Where the report lands: `docs/re/drift/<version>.md`, verdict line first, then sections for design
tokens (the ones Swift uses first), control requests, host slash commands, CLI `initialize`
shape, and the working-tree status. Nothing is committed: regenerated files stay as a diff to
review. A failed update.sh writes no report (so the next trigger retries) and notifies.
`initialize` account fields (email, organization, subscription) appear or vanish with the login
state of the CLI, so such a change alone is not a Claude.app move.

Install / uninstall (from the main checkout; the agent points at the checkout it is run from):

```bash
tools/re/install-drift-agent.sh              # copy plist to ~/Library/LaunchAgents and bootstrap
tools/re/install-drift-agent.sh --uninstall  # bootout and remove
tools/re/drift_check.py --force              # rerun by hand for the current version
```

Logs: `~/.claude-native/drift-check.log`. Rejected: a cron or `fswatch` daemon (WatchPaths is
built in and costs nothing while idle), parsing `update.sh` output (each tool is called
directly instead), committing from the agent (the owner reviews first).
