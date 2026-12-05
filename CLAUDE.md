# Clust (claude-native)

Native SwiftUI clone of Claude.app's Code tab: `app/` (Swift client, the app is called Clust),
`daemon/` (Rust `clauded`), `tools/re/` (extraction from Claude.app), `docs/` (decisions).

## Testing: read docs/TESTING.md before the first test

- Test only with `tools/ax/t.sh` (build, start, press, focus, type, snap, crashes, stop). It runs an
  invisible copy of THIS checkout that never comes to the front.
- Never open, drive, activate or kill `/Applications/Clust.app` or `/Applications/ClaudeNative.app`
  (the owner's app), never pkill/killall by name, never `open` the app by hand, no screencapture,
  no global events, no computer use on Claude.app or Clust.
- After every scenario run `tools/ax/t.sh crashes`; stop your copy when done.

## Rules

- Lengths in views follow the UI zoom (`.z`); `tools/re/zoomlint.py` runs in every build.
- No em dash in code, comments, docs or UI text; use "-".
- Commit locally on your branch; never push.
- Install for the owner only from the main checkout, with `app/update-app.sh`: it builds, quits Clust
  without ending running sessions, installs, restarts clauded only if it changed and reopens Clust on
  the session that ran it. No need to ask the owner to quit or relaunch.
