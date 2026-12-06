# Session reliability audit (2026-12-06)

Three read-only audits compared Clust with Claude.app (its main-process code in
`~/.claude-native/re/current/app/.vite/build`): the session lifecycle, models and settings, and the
host tools. About 30 findings came back. This page records what was fixed, how it was checked, and
what waits.

## Fixed

| Problem | Root cause | Fix |
|---|---|---|
| A reopened session showed Manual while its CLI resumed in bypass | the session list took the mode only from Claude.app's records | the transcript probe keeps the mode the CLI stamps on each user record |
| Effort and fast mode came back as High and off after a restart; a warm process kept the old effort | they lived only in the open tab; a warm send synced only the mode | every send stores model, effort, mode and fast mode (`session-settings.json`, stamped `updated_ms`); the list prefers the newer of Clust's and Claude.app's record; a warm send applies effort and fast mode through `apply_flag_settings` |
| `session-settings.json` could be erased | its own read-modify-write took an unreadable file for an empty one | it goes through `json_store` (flock, never overwrites an unparsable file) |
| A stdout line could be lost, leaving a tab "running" forever | `line.clear()` at the top of a `select!` loop dropped a line half read when a command arrived | `read_until` into a buffer emptied only after a whole line |
| A CLI that exited on its own was invisible | EOF only hibernated the session; stderr went to debug logs | the last 40 stderr lines are kept; an unexpected exit sends "Claude Code process exited with code N" with the stderr tail, resolves pending permission cards, and ends a side session's turn so its parent hears of it |
| A permission card stayed after the CLI withdrew it (answered on the phone, Esc) | `control_cancel_request` was not handled | it removes the card and puts the session back to running |
| `delete_session` deleted working or pinned sessions, stopped halfway on an error, and asked no one in bypass | none of the description's checks were implemented | per-session checks (self, at work, pinned, dirty worktree unless `force_worktree_cleanup`), at most 25 ids, one approval card in the app in every mode, a result naming what was deleted, skipped and why |
| `archive_session` stopped a session mid-turn and reported "archived" | no check of the target | a session at work (mid-turn, waiting, background tasks) or pinned is not archived, and the result says so |
| `stop_session` reported "Stopped" for an idle session | no check | only a turn in flight is interrupted |
| Closing an idle tab killed its background tasks | `hibernate` ignored live tasks, unlike the idle reaper | `hibernate_session` keeps such a process unless `force` (explicit Hibernate, quitting) |
| A failed `start_session` left a phantom child link | the link was written before the start | it is removed when the start fails |

"At work" comes from the live process (`list_active_sessions` now carries `background_tasks`), not
from the stored record.

## Checked in the test copy

- A session sent with effort low lists as low; a warm send with medium makes the CLI's
  `get_settings` answer `effortLevel: medium`; the reopened tab shows Medium.
- `hibernate_session` without force on an idle session with a 90 s background command answers
  `hibernated: false` and the process stays.
- From a bypass session: `stop_session` on an idle session, `archive_session` on a session with a
  background task and `delete_session` (card shown, Cancel pressed) each returned an honest result.
- A CLI killed with SIGKILL shows "Claude Code process was killed by signal 9." in its tab.
- Daemon tests: 81 passed.

## Later

- The idle reaper ignores which tabs are on screen (120 s, two warm); Claude.app reaps only hidden
  tabs after 15 minutes. Needs the app to report visible sessions.
- The reaper can race a send between choosing a worker and shutting it down.
- New sessions always pass model, effort and mode flags, so `~/.claude/settings.json` defaults never
  apply, and the picker has no "Default" row.
- UI setting changes do not check the CLI's answer; a rejected change still shows as applied.
- Output style and thinking display are not passed at spawn.
- The model catalog is read once and ignores `disabledReason`; `[1m]` variants are not shown.
- `set_session_*` tools do not validate model ids or modes.
- `list_events` pages around the cursor, not before it.
- `dismiss_task` does not update the proposal card; proposals never expire.
- SIGTERM ends the daemon without stopping its CLI processes.
- `registry::working` treats any child process named `*sh` as work.
- A session whose tab closes before its first turn ends gets no auto title.
