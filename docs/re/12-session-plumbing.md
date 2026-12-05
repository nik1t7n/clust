# 12. Session plumbing: Remote Control, folder, quit, signals, ultrareview, feedback, Chrome

Code: `SessionPlumbing.swift` (logic), `SessionPlumbingViews.swift` (UI). Shared files got small hooks
only: `EnvironmentPanelView` (row and folder menu), `MainWindowView` (`.sessionPlumbing()`),
`ComposerStore` (slash interception, draft hook), `ComposerView` (host commands in the slash menu),
`DaemonClient` (null answers).

## What Claude.app really sends (read in `~/.claude-native/re/current`, version of 2026-12-03)

Claude.app sends only part of the 17 commands. Which ones, and from where:

| Command | Claude.app trigger (main bundle `index.chunk-DR6-VtTC.js` unless noted) | Clust |
|---|---|---|
| `remote_control` | per-session toggle (Environment panel, `/remote-control`, `/rc`); passes the session title as `name`; waits with a timeout; "Turning on Remote Control...", "Failed to turn on Remote Control" | wired |
| `set_cwd` | `/cd`, "Choose folder" of a started session (`sessionCwdMover`); `needs_trust` is answered by a trust question and the same call with `trust_accepted` + `trusted_directory`; `rejected` carries a message | wired |
| `end_session` | `reason: desktop_app_quit`, sent ahead of the close when the app quits with a turn in flight (`index.chunk-B6VjxwPS.js`, `Et`); also `desktop_ssh_stop` (ssh only) | wired on quit |
| `set_message_waiting` | true when a user message is held mid-turn (queue or steer), false when none is held; sticky off after the CLI answers "Unsupported" | wired |
| `set_host_prompt_open` | only for Remote Control sessions with a live process, when a permission prompt opens or closes; same sticky off | wired |
| `ultrareview_launch` | `/ultrareview args` (renderer calls `LocalSessions.launchUltrareview`, main `Nfe`); first `confirm:false`; statuses `needs-confirm` (dialog "Run ultrareview in the cloud?", billing note, initial focus on Cancel), `launched`, `blocked`, `error` (`reason: not_git_repo` has its own text) | wired |
| `submit_feedback` | `/feedback` and the account menu; main `QF`: refuses with "Feedback works once this session starts..." when no CLI process; `surface: "ccd"` | wired, never sent in tests |
| `get_chrome_dialog`, `get_chrome_browsers`, `select_chrome_browser` | Claude.app does NOT send them (SDK methods exist, no caller). Its picker talks to the Chrome extension's own tools (`switch_browser`, list/select browser). Clust shows the CLI's own data in a `/chrome` sheet with the strings of Claude.app's picker | wired as `/chrome` |
| `prompt_draft_activity`, `set_prompt_suggestions_paused` | SDK methods only, no caller in Claude.app. The CLI answers `prompt_draft_activity` with "Unsupported" (2.1.308) and `set_prompt_suggestions_paused` with null | wired to typing (below) |
| `claim_session` | no caller; the CLI accepts it only for a process started with `--await-claim` (warm spare pool): "not_a_spare" otherwise | not wired |
| `seed_read_state`, `read_file` | no caller for local sessions (`read_file` is Claude.app's `readFileThroughOwnCli`, used for remote hosts); CLI answers null and `{absPath, contents}` | not wired |
| `set_chrome_browser_hints` | no caller, body keys unknown (open object) | not wired |
| `submit_survey_feedback` | follow-up box of the CLI's feedback survey (`survey_response`, `appearance_id`); the survey itself is a CLI event of unknown shape that cannot be provoked | not wired |

## Choices

- Signals must be cheap. `SessionSignals` listens to the tab list through one Combine pipe
  (`removeDuplicates` then 200 ms debounce) and sends only changes; typing costs one dictionary
  lookup per keystroke. `prompt_draft_activity` goes at most once per 5 s while a draft exists;
  `set_prompt_suggestions_paused` only when the draft goes empty or non-empty. Signals are sent only
  to sessions with a live process (never a probe process). A subtype the CLI refuses as unsupported
  is switched off for the run, as Claude.app does per query: one refused call, then silence.
- The slash commands the host handles (`ultrareview`, `feedback`, `cd`, `chrome`, `remote-control`) are
  listed in the slash menu, because Return accepts the highlighted menu entry first.
- `end_session` on quit is followed by `hibernate_session`; the wait is bounded (1.5 s, run loop kept
  alive). Tab close is unchanged: Claude.app does not end a session on tab close.
- Root cause fixed on the way: `DaemonClient` crashed (uncatchable Objective-C exception, SIGABRT) when
  a control command answered `null` (`remote_control`, `set_prompt_suggestions_paused`, `seed_read_state`);
  now `.fragmentsAllowed`.

## Tests (test copy, own session under /private/tmp/clust-lane-e)

- Probe processes (no session): `get_chrome_dialog` (object: installed, connected, allowed, urls...),
  `get_chrome_browsers` ("Claude in Chrome is not connected in this session"), `read_file`,
  `seed_read_state`, `set_prompt_suggestions_paused`, `remote_control {enabled:false}` (null),
  `prompt_draft_activity`, `set_message_waiting`, `set_host_prompt_open` ("Unsupported"),
  `ultrareview_launch` in a non-git folder (`reason: not_git_repo`), `set_cwd`, `claim_session`.
- Live session: `/cd /private/tmp/...` -> `needs_trust` -> trust sheet -> "Trust workspace" -> folder
  and Environment row updated. `/ultrareview` in a non-git folder -> notice, draft restored.
  `/feedback` (no session yet) -> sheet with Claude.app's text. `/chrome` -> sheet, listing error
  shown. Environment panel contains the Remote Control row. Typing into a live session sent
  `set_prompt_suggestions_paused`, then `prompt_draft_activity` once and it was switched off.
  `end_session` answered null and the CLI process ended.
- Not run on purpose: `remote_control enabled:true` (registers the owner's account), any
  `submit_feedback`, `ultrareview_launch confirm:true` and the `needs-confirm` path (a git repo could
  launch a billed review), `select_chrome_browser`, the quit hook itself.
