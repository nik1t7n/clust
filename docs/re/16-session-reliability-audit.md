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

| The idle reaper closed the tab the user was looking at after 2 minutes | it knew nothing about the screen; Claude.app's WarmLifecycle reaps only hidden tabs, after 15 minutes | the app reports the session on screen (`set_visible_sessions`: the active tab while the window is visible and not minimized or covered, again every 2 minutes); the reaper keeps it warm and reaps the rest after 15 minutes. A report older than 10 minutes counts as nothing on screen, so a crashed app does not pin processes |
| The reaper could kill a session a message had just been sent to | it chose idle workers, unlocked, then sent Shutdown | the worker gets `ReapIfIdle` and checks again under the lock (same process, idle, no tasks) before it exits |
| Stopping clauded (SIGTERM, update) left its CLI processes running | only Ctrl-C was handled, and nothing stopped the workers | SIGTERM is handled like Ctrl-C and every worker is shut down, waiting up to 4 s |
| `set_session_model {model:"sonnet-5"}` answered "Changed" and broke the session's next turn | no tool checked its value | the model must be one the picker offers (alias or full id), else the result lists them; an effort the model does not offer is lowered to the nearest one it does and the result says so; fast mode on a model without it, an unknown mode or output style are refused with the list; a mode that does more without asking, or any mode change of a session the caller did not start, waits for an Allow/Deny card in every mode |
| A model, effort, mode or fast mode the CLI refused still showed as applied in the composer | the composer fired the control request and ignored the answer | composer changes go through `set_session_settings`, which awaits each control answer; a refusal puts the old value back and shows a toast. The value is stored only once the CLI accepted it |
| The output style chosen for a session was lost when its process ended | it was set only on the live process | it is stored with the session's settings and passed in `--settings` when the process starts again |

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
- A daemon with a 15 s idle limit and two idle sessions, one reported on screen: after 45 s only
  the one on screen was still warm. SIGTERM stopped it in 0.6 s and left no CLI process behind.
- From a Haiku session in bypass, `set_session_model "sonnet-5"` was refused with the list,
  `claude-sonnet-4-6` was set, effort `xhigh` became `high` with a note, fast mode was refused for
  Sonnet 4.6, style "Pirate" was refused with the list, "Explanatory" and mode "plan" were set.
- From a session in Accept edits, a switch of itself to bypass showed the Allow/Deny card; Deny
  answered "The user declined" and the mode stayed.
- After hibernating, the session's new process started with `--settings {"outputStyle":"Explanatory"}`
  and the CLI's `get_settings` reported Explanatory.
- `set_session_settings` with an unknown model or mode on a live session returns the CLI's error
  and stores nothing; Plan picked in the composer reached the live process and was stored.
- Daemon tests: 82 passed.

## Later

- New sessions always pass model, effort and mode flags, so `~/.claude/settings.json` defaults never
  apply, and the picker has no "Default" row.
- Thinking display is not passed at spawn.
- The model catalog is read once and ignores `disabledReason`; `[1m]` variants are not shown.
- `list_events` pages around the cursor, not before it.
- `dismiss_task` does not update the proposal card; proposals never expire.
- `registry::working` treats any child process named `*sh` as work.
- A session whose tab closes before its first turn ends gets no auto title.
