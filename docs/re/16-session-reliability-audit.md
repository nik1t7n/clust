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
| `list_events` with `before_uuid` showed messages around the cursor, from it on | it reused read_session's "around" view | the last `limit` messages before the cursor (default 40, as Claude.app), most recent last, with the cursor for the next page back; when one page is too long the oldest go to the next page instead of the newest being cut; reading the calling session itself is refused |
| A session held by another app counted as working forever when its CLI ran an MCP server from a shell script or had `ssh` open | any process below the CLI whose name ended in "sh" counted | only a direct child shell given a command (`-c`), which is how the CLI runs Bash tool commands and Monitor, counts (process arguments read with `KERN_PROCARGS2`) |
| A card withdrawn with `dismiss_task` still offered Start; a dismissed card came back after a restart; proposals never expired | the card never asked clauded; nothing kept a proposal's age | the card asks clauded (`proposal_state`) when it appears and as the feed grows: withdrawn cards are hidden, a start by the model shows Open, a proposal older than a week shows Expired and cannot be started |
| A session whose tab closed before its first turn ended, or one started while the app was quit, kept its first-message title | the auto title lived in the tab (an in-memory store keyed by tab) | clauded titles a new session after its first completed turn (`generate_session_title`, as Claude.app), stores it, renames the live process and tells the app; a title set meanwhile (rename, start_session) is kept |
| A new session started in Manual, Opus and High whatever `~/.claude/settings.json` said (here `defaultMode: dontAsk`), and High was not the CLI's own default effort | new tabs took fixed values and always passed them as flags | a new tab asks the CLI for the folder's settings (`get_settings`, as Claude.app): the model and effort the CLI applies (`applied`) and `permissions.defaultMode`, where a mode that does more without asking counts only from settings the user owns (Claude.app's rule: bypass and auto not from project or local files, Accept edits not from project files) |
| New processes started without `--thinking-display`, and only tabs open in the app heard when the transcript view changed | the app pushed the flip to its own tabs | clauded keeps the display the view wants: every live process is told, new ones get `--thinking-display`, and the app reports it on every connection |
| The picker put models the CLI lists under "More models" (Mythos 5.2) among the main rows | the fallback guessed main rows by model family | the CLI's own `overflow` flag decides |
| A message sent right after a session was put to sleep was lost | the process told to shut down stayed in the map until it exited and took the message | a closing process is marked; a send waits for it to go (0.6 s in the test) and starts a new one |

The model catalog: Claude.app no longer keeps the server catalog (`model_selector_config`) on disk; it is
empty in its IndexedDB cache and absent from the HTTP cache and Local Storage (checked 2026-12-06).
Badges, `disabled_reason` and `[1m]` rows came only from that catalog, and the CLI's own list has
none of them, so the picker is built from the CLI list. The cache reader stays: it costs one small
read at connect and picks the catalog up again if Claude.app stores it.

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
- A new session sent with no tab open was titled "Capital of Kyrgyzstan" after its first turn.
- `list_events` with limit 1 gave the last reply and a cursor; the cursor gave the message before
  it and no further cursor.
- A card withdrawn with `dismiss_task` was not shown; the open one showed Start and Dismiss; after
  Dismiss and a restart of the copy it did not come back. Expiry is covered by a unit test.
- New tabs: a folder whose project file sets bypass opened in Manual (the project's bypass is
  ignored, as in Claude.app), one with `plan` in Plan, one with no file in Don't ask (the user's
  setting); all with Opus 5.5 and Medium, the CLI's own default. The process the Plan tab started
  ran with `--model opus --effort medium --permission-mode plan --thinking-display omitted`.
- `set_thinking_display summarized` gave a new process `--thinking-display summarized` and a
  thinking summary in its transcript; after `omitted` the resumed process had the flag and wrote no
  thinking text. A bad value is refused.
- Hibernate and an immediate send: the send waited 0.6 s and its reply ("five") is in the transcript.
- Daemon tests: 83 passed.

## Later

Nothing from the audit is left open. Not done on purpose: 1M-context rows and disabled-model reasons
need the server catalog, which Clust does not fetch (it never uses the account session).
