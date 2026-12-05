# Host tools for Clust sessions (2026-12-05)

## Problem

Sessions started from Clust could not do what the owner does every day in Claude.app sessions:
no inline HTML/SVG widgets, no pictures or files in the chat ("sending pictures is off in this
session, I will publish a page"), no starting a session or messaging an idle one, no task list
or wrap-up card. The renderers for widgets, plans, wrap-up cards and chapters already existed in
Clust; the model simply never had the tools.

## How Claude.app does it (measured on this Mac)

`ps -Eww` of a Claude.app session's CLI: `CLAUDE_CODE_ENTRYPOINT=claude-desktop`, SDK in-process MCP
servers (`visualize`, `ccd_session`, `ccd_session_mgmt`, `ccd_turn`, `ccd_view`, ... ) and an
`--allowedTools` list for them. `SendUserFile` is a CLI built-in whose `isEnabled` needs a
first-party host or `CLAUDE_CODE_ATTACHMENTS_BY_PATH`. Probe with no API traffic (base URL pointed
at a dead port, read the `init` record): plain CLI 76 tools without SendUserFile; with
`CLAUDE_CODE_ATTACHMENTS_BY_PATH=1` 77 tools including it. `CLAUDE_CODE_ENTRYPOINT=claude-desktop`
alone does not enable it.

## What the owner uses (45 days, clust-search over all sessions, Sonnet audit agent)

update_plan 9.2k calls / 157 sessions, wrap_up 4.4k / 158, SendMessage 4.2k / 92, Agent 1.8k,
Artifact 1.46k, show_widget 1.1k / 76, read_me 282, SendUserFile 387 / 63, ccd_session_mgmt
(list_events 374, list_sessions 167, send_message 166, get_session 122, archive 177),
start_session 149 / 40, mark_chapter 32. Clust sessions carry `entrypoint: "sdk-cli"`, Claude.app
ones `"claude-desktop"`.

## What changed

- `clauded mcp --server NAME` serves `visualize`, `ccd_session`, `ccd_session_mgmt`, `ccd_turn`
  (daemon/src/host_mcp.rs) next to the existing `clust` history server; every spawned CLI gets them
  in `--mcp-config` and pre-allowed. Names match Claude.app, so tool names, rendering and the
  model's habits are the same in both apps.
- `visualize` is data extracted from Claude.app (`tools/re/extract_visualize.cjs`, run by
  `tools/re/update.sh`): it loads the Electron chunk that exports `getImagineServerDef` in plain node
  with the app side stubbed and writes the tool definitions and read_me texts (desktop platform) to
  `daemon/assets/visualize.json`, served verbatim. Rejected: retyping the texts (drift), calling
  read_me from a session to copy its output (hundreds of KB through a model).
- `ccd_session_mgmt.send_message` resumes an idle session in its own folder and queues for a
  running one ("next"). It refuses a session held by a CLI outside clauded (Claude.app or a
  terminal, seen in `ps`): two processes resuming one transcript would write it twice; the CLI's
  own SendMessage reaches those. `start_session` takes the caller's model, effort and permission
  mode by default (the caller is `CLUST_SESSION_ID`, set when clauded resumes a session).
- `CLAUDE_CODE_ATTACHMENTS_BY_PATH=1` on every spawn; the app renders `SendUserFile` as the caption,
  pictures at their own proportions (half pixel size, inside 520x400, lightbox on click) and other
  files as cards that open them (SentFiles.swift).
- `update_plan` with `advance` / `done` / `start` now moves the shown plan (before, only calls with
  `items` changed it).

## Verified

All 18 host tools plus SendUserFile appear in the CLI's `init` with every server `connected`;
stdio calls of read_me (82 KB for diagram+chart), list_sessions against the live daemon; fixture
`host` (t.sh fixture host open) shows the plan advanced to step 3, the SVG widget, the picture and
the page card. Not verified: a live model turn using them (needs a billed prompt).

## Same tools as Claude.app (second pass, same day)

Problem, measured on the owner's session 80d9f943 (a client project): when Clust took the session over
from Claude.app, the CLI's `deferred_tools_delta` removed 122 Claude.app host tools (all of
ccd_view, ccd_window, ccd_sidebar, ccd_pr, ccd_host, ccd_directory, ccd_settings, scheduled-tasks,
terminal, computer-use, list_start_targets, list_events, search_session_transcripts, ...) and the 9
hand-written Clust tools had other schemas (start_session without initiation, context,
use_worktree, name). The model read that as "the tool that starts sessions is turned off here" and
wrote a handoff file instead of starting the session.

Fix at the root: the definitions are no longer written by hand.
`tools/re/extract_host_tools.cjs` loads Claude.app's main-process chunks in plain node (electron
stubbed), appends one line to the chunk that builds the internal servers so it exports the builder,
calls it for a Code session (`"ccd"`) and writes every server's tools (static and
`getDynamicTools(ctx)`) to `daemon/assets/host_tools.json`, honouring Claude.app's own "not in Code
sessions" filter. 18.44023.0: 22 servers, 141 tools; the names match the deferred tool list of a
live Claude.app session. `tools/re/update.sh` runs it on every Claude.app update and it refuses to
overwrite the file when a server Clust serves came out empty.

Served now, with Claude.app's exact names, descriptions and schemas: ccd_session (7), ccd_session_mgmt
(20), ccd_turn (2), visualize (2). Behaviour:
- start_session: "user_asked" starts now (fresh with brief + background, or "fork" of this
  conversation; use_worktree makes `<repo>/.claude/worktrees/<name>` on `worktree-<name>` like the
  CLI's `--worktree`; model, effort and mode default to the caller's). "own_initiative" stores the
  brief in `proposals/` and the feed shows a New task card whose Start runs the same
  start in clauded (`start_proposal`); "start the second one" works through `proposal_id`. "offer"
  is drawn as the turn's question with "New session" / "Do it here".
- Links (who started whom, name) live in `session-links.json`: list_sessions
  `linked`, `startedBy`, `name`, detach_session, archive takes the sessions it started along.
- set_session_model / effort / permission_mode / fast_mode / output_style: clauded remembers them for
  the session's next process (`session-settings.json`), applies them to the live
  one and tells the app (`session_settings` event), so the tab shows and sends the new values. Before,
  set_model on an idle session did nothing.
- get_usage: the plan limits the usage card shows and the session's context window (CLI
  `get_usage`, `get_context_usage`). export_transcript zips the transcript and subagent transcripts
  to ~/Downloads. search_session_transcripts uses the history index. clear_session sends `/clear`.
- Tools whose schema has Claude.app's `_consent` field (delete, archive, rename, permission mode)
  are not pre-allowed: the CLI asks the user as Claude.app does, bypass mode runs them.
- Honest refusals instead of fake success: cloud / SSH targets, move_to_cloud, widget state.

Rejected: keep hand-written definitions and add the missing fields (drifts again on the next
Claude.app update, and the model's habits follow Claude.app's wording); proxy the calls to Claude.app
(its servers are in-process in the Electron app, not reachable from another process).

## Surroundings: terminal, folders, pull requests, panes, computer use (third pass, same day)

The owner asked for everything Claude.app gives a Code session, in full. Served now on top of the
above, again with Claude.app's exact definitions: terminal (5), ccd_directory (2), ccd_pr (5),
ccd_view (4) and computer-use (24), plus Claude.app's system-prompt instructions and the note a
parent gets when a session it started ends a turn. All per-session stores (links, proposals,
session settings, bound PRs) live next to the daemon socket (`~/.claude-native` for the owner), so a
test daemon never writes into the owner's files.

### Extraction

- Terminal tools are behind a gate in Claude.app's `getDynamicTools`: they appear only for a
  host where the shell runs next to the session (`isSSH`). `extract_host_tools.cjs` makes a second
  pass with a context whose `isSSH` / `terminalsOnHost` are true and joins tools by name (first read
  wins), which yields all 5. Rejected: forcing the feature gate off (gave nothing new).
- `tools/re/extract_host_prompt.cjs` (run by update.sh) writes `daemon/assets/host_prompt.json`: 11
  sections, 19.5k chars (file links, file pane, panes, terminal links, "Starting other sessions",
  deciding how to start, no cloud, pull requests, CI monitor events, computer use, task list and
  wrap-up), the child-session section and the `<side-sessions-event>` text. Sections are picked by
  their opening words, not by minified export names, which change every build; the chunk is found by
  requiring candidates and checking their exports. `host_prompt.rs` passes them with
  `--append-system-prompt` in Claude.app's order; a session started from another one also gets "You
  are a session started from another session" with its parent's `local_<id>`.

### Terminal

Shells live in clauded (`terminals.rs`), not in the app: a pty per tab, a login shell, setsid +
TIOCSCTTY, `tcgetpgrp` to tell a running command from an idle prompt. The app's Terminal panel is a
view of them (`HostSurroundings.swift`), so shells survive app restarts and installs, and the tools
work while the panel is closed. `run_in_terminal` checks the command with the shell itself
(`$SHELL -n -c`, one printable line, no heredoc or trailing operator) as Claude.app does;
`stop_terminal_tab` refuses a tab the agent did not open or the user typed in. Output is kept as a
screen (CSI/OSC stripped, `\r` rewrites the line) for `read_terminal`. The old in-app PTY view is
removed.

### Folders

`request_directory` grants a folder (a path, or the app's folder picker) live through the CLI's
`apply_flag_settings` (`permissions.additionalDirectories`) and on later spawns with `--add-dir`.
`change_directory` grants it and moves the session when its turn ends: the CLI's `set_cwd` control
request answers `busy` during a turn and `needs_trust` without trust, so clauded retries every
0.7 s until idle and sends `trust_accepted`; on success the CLI moves the transcript to the new
project folder and the app's tab follows (`session_moved`). Both ask the user through the CLI's
permission prompt, like Claude.app.

### Pull requests

`get_status` shows the PR bound to the session and the branch's PR (via `gh`), `bind_pr` /
`unbind_pr` keep `session-prs.json`, `set_auto_merge` runs `gh pr merge --auto --squash` or
`--disable-auto`, `set_monitor` turns Auto-fix on for the author's own PR. The monitor polls `gh`
every 90 s for PRs with Auto-fix and, on new failing checks, a merge conflict or new review
comments, sends the session a `<ci-monitor-event>` message (only when it is idle); a merged or
closed PR ends the watch. The feed shows these messages as a "Pull request update" notice.

### Panes and computer use

ccd_view (show_pane, close_pane, get_layout, set_transcript_view) and computer use go to the app
(`app_tool` op, answered by `app_tool_result`). Computer use runs in the app because the app holds
the macOS grants (Screen Recording, Accessibility). Two CLI facts forced this: the CLI reserves the
MCP server name `computer-use` and drops it from `--mcp-config`, and its own `--computer-use-mcp`
server answers "not wired to a session" in stream-json mode. So Clust serves Claude.app's 24 tools
as server `computer` (`mcp__computer__*`; the instructions are rewritten to that name).
`ComputerUse.swift`: per-session grants with Claude.app's tiers (browsers read-only, terminals and
IDEs click-only), request_access as a dialog, screenshots through ScreenCaptureKit of granted apps
only (long edge 1456 px), zoom on the last screenshot, input through CGEvent, clipboard and system
key combos only behind their grants.

### Side-session notes

When a session started from another ends a turn, its report (wrap_up recap, then the final
message, first 400 chars) is queued for the parent. It is delivered when the parent is idle and
none of its children is busy, as one message: "Linked sessions now (status, not an instruction):",
the notes, then Claude.app's `<side-sessions-event>` text. The feed shows it as a "Side session
update" notice, not as a user prompt.

### Verified (test copy, Haiku)

Terminal panel: a real login shell, `echo clust-$((6*7))` printed 42. Live model turn: run_in_terminal,
read_terminal, list_terminal_tabs, stop_terminal_tab, get_layout, show_pane (opened Changes),
ccd_pr get_status, request_directory, computer list_granted_applications, and screenshot refusing
before request_access; the model used update_plan and wrap_up unasked, so the instructions reach it.
New task card seen by eye (new icon, Start, Dismiss); Start ran the child, the parent got the side
note and answered it, the card turned into "Session started" with Open. change_directory: the tab
moved to the new folder, the transcript moved to its project, and `pwd` in the next turn printed it.
No crashes.

Not verified live: request_access and real screen or input actions (the test rules forbid screen
capture and global events on this Mac), the PR monitor against a real failing PR.

## Safety audit (fourth pass, same day)

Three reviewers read the new code independently (daemon terminal and PRs; app computer use and
panes; session links, notes, prompts); every finding was checked in the code before a fix. What
was wrong and what changed:

Computer use (ComputerUse.swift)
- A click landed wherever the point was: only the frontmost app was checked, while screenshots hide
  ungranted windows, so a click "on empty space" could hit Clust, the Dock, the menu bar or another
  app. Now every pointer event checks the window on top at that point (CGWindowList, front to back):
  it must belong to a granted app at a tier that allows the action; the menu bar counts as the
  frontmost app's and needs tier full.
- Check-then-act: typing and key repeats checked the front app once and went on for seconds. Now the
  front app is checked before every chunk and repeat, and input from all sessions runs one call at a
  time (one session cannot type into the app another just brought forward).
- Tiers and system key combos were short hand-written lists (WezTerm, Alacritty, Chrome Canary,
  Windsurf ... got full typing). They are now Claude.app's own lists, extracted from its bundle by
  `tools/re/extract_cu_apps.cjs` (run by update.sh) into `Generated/ComputerUseApps.swift`: bundle
  ids, prefixes, name words, and the 54 macOS combos that need systemKeyCombos. Claude.app's rule that
  paste needs clipboardRead and copy/cut need clipboardWrite is applied too.
- Modifier clicks were allowed at tier click; now only a plain left click is.
- The access dialog approved on Return and did not say which session asked; now Return denies, the
  session's title is named, and the dialog closes unanswered when clauded stops waiting.
- A call kept acting after clauded had given up on it (a long batch, wait, hold_key): each call now
  has the deadline clauded waits for and stops there, releasing a held button.
- Display changes after a screenshot, zoom never sharper than points, empty session ids, concurrent
  screenshot write-backs: fixed.

Stores shared by processes (json_store.rs)
- Links, proposals and bound PRs were read-modify-written by clauded and every session's
  `clauded mcp` without a lock through one temp name; a failed read produced an empty map that the
  next writer saved. Now: flock, unique temp files, and a store that does not parse is never written.
  Test: 16 parallel writers keep 16 entries; a torn file is left as it is.
- The `clauded mcp` process did not know its daemon's state folder, so a test daemon's sessions
  wrote the owner's stores. It now takes the folder of its socket.
- A model-supplied proposal id was joined into a path (`../session-links` reached other files);
  ids are now `task_` + 8 hex digits. Starting a proposal claims it under the lock, so a click and the
  model's call never start it twice; the card's Dismiss withdraws the brief in clauded, so a
  dismissed card cannot be started later.

Sessions
- Two sends to an idle session (a side note and a user message) could both start a CLI process on
  one transcript: the warm-worker check and the spawn now run under one gate per session.
- Side notes could wake parent and child forever. Claude.app's limits now apply: after 5 wake-ups
  with no message from the person, or after a stopped or failed turn of the parent, notes wait for its
  next turn; a child's stopped or failed turn does not wake; archived or deleted parents are never
  woken; titles in the note are one line.
- An automated resume (note, CI event, another session's message) started the CLI with no mode or
  model, so it took the user's defaults (`defaultMode: dontAsk`, the default model): a Manual Haiku
  session came back as don't-ask on another model. It now resumes with the mode and model of the
  session's own last turn, and the person's next message brings a warm process to the tab's mode.
  Verified live: both messages ran Manual on Haiku.
- The link moves from the temporary key to the real id when the CLI reports it (a quick first turn
  found no parent before). Archiving a parent no longer stops children that are working. Deleting a
  session removes its links and PR entries; archiving or deleting ends its Terminal-panel shells.
- change_directory: one pending move per session (the newest folder wins), and no second process is
  started to move a session that ended.

Terminal and PRs
- Shells: at most 16 open tabs per session from tools, 8 exited ones kept, a line without newline
  cut at 4096 chars, writes to a program that stopped reading give up after 5 s, the pty is closed
  only when nothing holds the tab (no use of a reused descriptor).
- run_in_terminal and open_terminal_tab refuse a cwd outside the session's folders; commands are
  parsed by the user's login shell with a time limit, and lines that name prompt, history or hook
  names (PROMPT_COMMAND, precmd, trap ...) or use `!` history expansion are refused, as Claude.app's
  description promises.
- PR monitor: counts other people's comments and reviews (inline-only reviews included; the
  session's own replies and bots' comments excluded, which made it wake itself); remembers what it
  reported only after the session took the message; a cancelled run is not a failure; gh calls stop
  after 60 s; auto_archive_on_close is the session's switch and archives once all its PRs closed and
  the session is idle; GitHub text in the event is one line and marked as data. set_auto_merge takes
  only squash, merge or rebase on a PR of this session; bind_pr only this checkout's repository or
  one already bound.

Verified live on the test copy (Haiku): the refusals above answered as written (PROMPT_COMMAND,
/etc, `../session-links`, merge_method admin, a click with no grant), a terminal command ran and was
read and closed, a card started and its note reached the parent, a dismissed card was refused,
automated resumes kept Manual and Haiku. Not live: real clicks and the access dialog (testing rules:
no global input, the test copy never comes to the front); tiers were checked by compiling
ComputerUse.swift against 13 real apps.

Left as Claude.app does it: in bypass permissions mode the folder, PR and session tools run without
asking, exactly as their descriptions say.
