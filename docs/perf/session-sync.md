# One session, two apps: Clust and Claude.app in sync (2026-12-05)

## Problem

The owner opens the same session in Claude.app and in Clust, writes from both, and wants Remote
Control from the phone to keep working whichever app runs it. Before this change clauded started a
CLI process for a session without looking whether another app already ran one. Measured case, same
day: the updater's "continue" started pid 92661 on session b3f3ef77 while Claude.app held it with pid
39445; both processes wrote the transcript and it forked. Clust also never yielded, never showed what
Claude.app wrote, and had no Remote Control at all.

## What we measured (reverse engineering, live probes)

- The CLI keeps a registry `~/.claude/sessions/<pid>.json` with `sessionId`, `status` (busy/idle),
  `entrypoint`, `hostSessionId` (Claude.app's `local_...`), `bridgeSessionId` (Remote Control) and
  removes it on exit. Claude.app reads it (`CliLivenessRegistry`, chunk `index.chunk-DKW89pPz.js`)
  and refuses import, rename and `/resume` of a session "in use by a Claude Code process", but not
  the respawn of its own Code-tab session.
- Exit codes of an idle stream-json CLI: SIGINT 0, SIGTERM 143, SIGHUP 129. Claude.app logs an exit
  0 as `query iterator completed`, shows no error and does not respawn: tested by sending SIGINT to an
  idle Claude.app process and watching the registry for 20 s. It starts the process again on the next
  message typed there (`Resuming session ...`, `Enabling remote control for session ...`).
- Remote Control is a control request: `{subtype:"remote_control", enabled, reattach_session_id,
  keep_session_on_exit, name}` (Claude.app sends the same fields). The answer carries `session_url`
  and `bridge_session_id`; `system/bridge_state` goes ready, then connected. Reattach works across
  processes with either id form (`cse_...` from the answer, `session_...` from the registry), with or
  without `keep_session_on_exit`: the second process got the same `session_url`.
- Claude.app turns Remote Control on for every session it starts (all 9 live Claude.app processes had
  a `bridgeSessionId`) and keeps idle processes 1800 s (`[WarmLifecycle] ... 1800s`).
- `--replay-user-messages` (Claude.app passes it) echoes every user message the process takes in,
  with the uuid it was sent with and `isReplay: true`: messages from the phone become visible.

## Design: one writer per session

clauded (`daemon/src/registry.rs`, `session_mgr.rs`):

1. Before starting a process on a session it reads the registry. Processes that descend from clauded
   are its own (parent chain via `proc_pidinfo`); a zombie counts as gone.
2. Another app holds it and the person sent from Clust: an idle holder gets SIGINT (clean exit 0),
   clauded waits for it to be gone, then starts its own process. A busy holder is waited for: the
   message is queued and goes out (taking over) as soon as the holder is idle or gone.
   Automated sends (`if_free`: the updater's continue, auto-resume, another session's message) never
   take a held session; they fail with "held elsewhere".
3. A watcher reads the registry once a second: it tells the app who holds which session
   (`session_holder`), yields clauded's own process when another app opens the same session (the
   person is there now; SIGINT, transcript whole), sends queued messages, and reports transcript growth
   of held sessions (`transcript_changed`) so the open tab re-reads the tail.
4. Remote Control: every clauded process turns it on after initialize with `keep_session_on_exit` and
   reattaches the session's last bridge (the holder it took over from, or `~/.claude-native/bridges.json`,
   which the watcher fills from every registry entry). Claude.app reattaches the same one when it takes
   the session back, so the phone stays in one conversation across apps. A process with Remote Control
   stays up 1800 s between turns like Claude.app's, outside the warm-worker cap. On by default, per
   session switch in `~/.claude-native/remote-control.json`.
5. Processes end with SIGINT, then a kill after 3 s, instead of an immediate kill.

The app (`SessionSync.swift`): a bar above the composer ("Open in Claude.app", "· responding",
"Sends when Claude.app finishes its reply", "Take over here" / "Take over now"), the tab follows the
other app's writes, echoed user messages replace their local copy by uuid (phone messages are new
rows), and Share has Claude.app's "Turn on/off Remote Control", "Copy Remote Control Link", "Open on
claude.ai", "Take Over Here".

## Safety audit (same day): nothing of the owner's is lost

- Work in progress is never killed to take a session over: a holder counts as working when it is
  mid-turn, has a shell below its process (every Bash tool command and Monitor runs through the
  user's shell) or a subagent transcript written in the last 90 s. Such a send waits; only "Take over
  now" stops it. Checked on the live machine: idle Claude.app processes have only their Python MCP
  child, the one with a background job has a zsh below it.
- clauded never yields a process of its own that has background tasks running.
- Another app merely opening a session (Claude.app starts a process for it) does not cut a turn of
  ours short: we let go when that app starts a turn or ours ends.
- Edits of a transcript another app writes are refused, as Claude.app refuses its own: delete
  session, undo rewind, mutating control probes (`rewind_files` and the like); a rename keeps the
  title in Clust's store and skips the transcript line. Delete now stops our own process and waits
  before removing the file (it used to remove it while the process could still write).
- A worker that exits removes only its own registry entry in clauded, never a newer process of the
  same session that took over meanwhile.
- Test daemons (t.sh copies) never open Remote Control sessions on the owner's account.
- Cost: one registry read a second (about 10 small files, a few syscalls each); the process tree is
  walked only when a send or a queued message needs the decision.

## Alternatives rejected

- Relay Clust's message to Claude.app's process instead of taking over: the per-process messaging
  socket delivers `<cross-session-message>` wrappers, not the person's own turn; going through the
  claude.ai bridge API would mean calling private endpoints with the owner's token.
- Lock files of our own: Claude.app would not read them; the CLI registry is the one both sides see.
- ps-based check (`--resume <id>` in the command line, the old `live_elsewhere`): misses sessions the
  CLI resumed without that flag and processes of a terminal; the registry has status and bridge too.

## Verification

- `cargo test`: 67 passed (registry parsing, ownership, zombie, shell below a process).
- Live test after the safety audit: 17/17 (adds: delete and undo refused while held, transcript intact).
- Live test, test daemon, throwaway session in /private/tmp, Haiku: 14/14 checks
  (`scratchpad/sync_test.py`): holder seen; send takes over, holder exits 0; the same Remote Control
  `session_url` after takeover (ready, connected); exactly one registry entry; the echo arrives; the
  other app reopening makes clauded yield in 2.4 s; a send during the other app's turn waits and goes
  out after it; `if_free` refuses; the transcript has 33 records and no branch points.
- Test copy (`t.sh`): the bar "Open in another app / Take over here" shows while another process holds
  the session; sending from the copy takes over (holder exit 0), the answer shows, no duplicate user
  row (msgs 4), Remote Control `connected`; no crashes.

## Not covered yet

- Claude.app's own window does not refresh what Clust wrote until it resumes the session (its own
  behaviour, out of reach).
- Another session's `send_message` to a session Claude.app holds is refused, not delivered.
