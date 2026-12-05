# 11. Settings, status and slash dialogs (lane D)

Roots: MAIN = `~/.claude-native/re/current/app/.vite/build/`, ION = `~/.claude-native/re/current/ion/assets/v1/`.
Code: `HostCommands.swift` (commands, status data), `HostViews.swift` (card, dialogs), `HostSettingsViews.swift`
(Settings rows), `HostWatch.swift` (reloads, thinking display). Hooks in shared files are one-liners:
`ComposerStore.sendCurrentDraft` (intercept), `afterTurnRefresh` (watch), `MessageListView` (`.hostCard` row),
`MainWindowView` (sheets), `ComposerView` (`/permissions` tick, closes "/" popup when the draft empties).

## Problem and method

The clone sent 7 of Claude.app's 62 control commands. For the 14 of this lane the question was not "how do we call
them" but "where does Claude.app show them". Method: read MAIN for every call site of the SDK method, read ION's
slash registry (`cc183b3ab`: names, gates, `terminalAction`) and the handlers (`ce21b32e2` host commands, `c360a9e1c`
composer dispatch), then probe each command on the test daemon with `tools/ax/ctl.py --shape`.

## What Claude.app does, per command (measured)

| Command | Claude.app | Clone |
|---|---|---|
| get_status | not used by the UI. `/status` injects a user row and a system row `<session-status/>`; the card is built in the renderer from session metadata (`kB` in `c1c1ec7b9`): groups Session / Environment / Account, 520px card, `p-lg`, rows `text-footnote`, copy buttons. Busy turn: "Session info is available when Claude finishes this turn." | `HostCardView` in the feed (row `.hostCard`). Rows come from the tab plus `get_status` (MCP servers, email, organization), `get_binary_version`, `get_sandbox_dialog` |
| get_binary_version | main reads `version`, `oldestDesktopSdk` to gate old CLIs | version row of the card |
| get_sandbox_dialog | main: sandbox lists popover of the card (`lists:true`) | "Sandbox On/Off" row; Settings row status |
| get_memory_dialog | main: auto-memory folder. `/memory` dialog itself reads `get_context_usage` memoryFiles | `MemoryDialogView` (two panes like `states/memory_modal`): files, "Saved by Claude", file text, "Auto memory is on. Change in Settings" |
| get_skills_dialog | no call site; `/skills` opens the Customize > Skills page | `SkillsDialogView`, a list from this command |
| get_plan | no call site; the plan pane reads the transcript | `/plan open` shows `PlanDialogView` when `exists` |
| get_settings | main reads sandbox/memory/folder settings | Output style current value |
| update_settings | defined, never called by Claude.app. The CLI accepts one key only: `outputStyle` (probed: sandbox, permissions, model, hooks, autoMemoryEnabled, enabledPlugins refused) | Output style row on Settings > Code |
| get_hooks_listing, list_permission_rules | main-internal gates (command guard, folder instructions, host permission-rule lock); no dialog | not wired to UI (nothing in Claude.app shows them); verified on the daemon only |
| reload_skills / reload_plugins / reload_output_styles | main pushes when its stores change (`nw()`, output style pick) | `HostWatch`: folders checked on app activation and turn end, no timers |
| set_max_thinking_tokens | main flips `thinking_display` summarized/omitted with the transcript view (`oy()`), forces thinking for some model+effort pairs (`ay()`) | transcript view change: Thinking and Verbose send summarized, others omitted |

Slash commands (ION `cc183b3ab`): `/status`, `/memory`, `/skills`, `/config` (alias settings), `/sandbox`,
`/permissions` (opens the mode picker), `/plan [open|text]` (switch to plan mode; text is then sent; empty/open shows the
plan). `/config` and `/sandbox` open Settings > Claude Code; `/sandbox` highlights "Local sandbox" (`#local-sandbox`).
Rows with arguments fall through to the CLI like Claude.app's `noArgs`.

## Decisions and rejected alternatives

- Local sandbox is shown read-only. Claude.app writes the setting in its main process; the CLI refuses the key, and
  rewriting `~/.claude/settings.json` with a JSON round trip would reorder the owner's file. Rejected: direct write.
- Output style writes the user scope in the app; in test mode only the project-local scope inside a `/private/tmp` cwd
  (guarded twice: scope and cwd prefix). `~/.claude/settings.json` mtime was checked after the probes.
- Status data comes from what the app already knows, plus three CLI reads in parallel, as the card shows session facts,
  not the CLI's own text. Rejected: showing `get_status` verbatim (its rows differ from Claude.app's groups).
- Popups: the "/" popup closes when the draft becomes empty. A sent command used to leave it open.

## Verification (test copy, own session under /private/tmp/clust-lane-d, `crashes` clean after each)

`/sandbox` opens Settings > Code with the row; `/config` shows Output style, Local sandbox, settings.json; `/memory`
loads from the CLI in a few seconds and shows the files; `/skills` lists 114 skills; `/permissions` opens the picker;
`/plan` switches the footer to Plan; `/status` adds the card (version, model, mode, session id, folder, MCP, sandbox,
account). `snap` now also writes a sheet window as `<name>-sheet.png`.
`update_settings {outputStyle}` verified on a temp project; reload_* and set_max_thinking_tokens answered on the daemon.

Not verified: HostWatch end to end (test turns fail on an expired OAuth session, so no turn end fires), thinking display
flip from the UI, `/plan` with text, `/plan open` with an existing plan, the Output style menu click, copy buttons.

## Later

Settings segmented control wraps ("Norm al") in the existing modal; MCP value in the card carries the CLI's
"/mcp" hint; sandbox lists popover ("Show"); Strict sandbox mode switch (below).

## Memory editing and the sandbox switch (2026-12-03)

### /memory: edit in place and open in an editor, both

Chunk `c33497182` (`EpitaxyMemoryDialogHost`, strings object `F`). The dialog is two panes (list left, file pane
right on widths of 640 px and up). The file pane is Claude.app's shared file viewer (`Ie`, `defaultView: "source"`)
with `onDirtyChange`: the text is edited in place and saved by the viewer. Around it:
- header buttons "Open in files pane" (the app's own files pane) and "Open in {editor}" (the editor the user
  chose; `editorItems`), the second also for files outside the session folder: "Outside this session's working
  directory, so it can't open here. Open it in {editor} instead.";
- "view only" next to files the dialog cannot edit, "Managed by your organization" for managed ones;
- a user or project file that does not exist shows "not created yet" and a "Create file" button
  (`createSessionFile`, then the file opens; failure: "Couldn't create {name}. You can select Create file again or
  ask Claude to create it.");
- unsaved edits: leaving the file or closing asks "Discard unsaved changes?" with "Keep editing" and "Discard";
- row subtitles "N lines read at session start" or "read when Claude works in that folder".

Clust (`MemoryDialog.swift`, replaces the read-only dialog that lived in `HostViews.swift`): same list from
`get_memory_dialog`; the right pane is a plain monospaced text view. A file is editable when it is not
managed, not one of the memories Claude saved, and lives inside the session folder or in `~/.claude`
(the user CLAUDE.md); anything else is "view only" with "Open in {editor}" still available. Save (Cmd-S) and
Revert appear under the editor, Save writes through a temporary file beside the target, follows a symlink and
keeps the permissions. A dirty row gets a dot. Switching file or the close button with unsaved edits asks
"Discard unsaved changes?". "Create file" makes an empty file (and its folder) for a missing project or user
file. "Open in {editor}" opens the file with its default app (name read from LaunchServices); "Open in files
pane" shows for files inside the session folder.
Only the picked file is ever written. A test copy additionally refuses to write or even offer editing for any
path whose real path is not under /private/tmp (`realpath`, since `URL.resolvingSymlinksInPath` turns
/private/tmp into /tmp). Not copied: the line-count subtitles, the two-pane to one-pane collapse below 640 px,
the shared viewer's source and preview toggle.
Verified on the test copy (folders /private/tmp/clust-settings-a and -b): typing into the editor marks the row and
enables Save; Save wrote the text to the project CLAUDE.md on disk; the user CLAUDE.md showed "view only" in the
test copy; the discard alert appears with the right text when switching file (its buttons cannot be pressed by the
AX harness, so the Discard branch itself was not clicked); "Create file" created an empty CLAUDE.md in -b.

### Local sandbox: a file write to the user settings, not a control request

App chunk `index.chunk-B4640nE0.js`, fn `S` = `setLocalSandboxEnabled` (settings row `localSandbox`,
`storage: desktopIpc ClaudeCode.setLocalSandboxEnabled`). Order: refuse (`Unavailable`) when managed settings fix
`sandbox.enabled`; when turning on, ask the CLI `sandbox status` and refuse when the source is `forced` or
`policy`; then `patchUserSettings` (`index.chunk-BAf5mqql.js`, `aCi`): read `~/.claude/settings.json`, parse, merge
`{sandbox: {...existing, enabled}}`, stringify with two spaces, write in place or through a temporary file. So:
setting `sandbox.enabled`, scope USER (`~/.claude/settings.json`), by a file write in the main process. The CLI's
`update_settings` still refuses the key (only `outputStyle` passes), so no control request exists for it. Text of the
row: "Runs commands from Claude Code in an isolated sandbox. Applies to new sessions." A second row, "Strict sandbox
mode" (`setStrictSandboxMode`), writes `sandbox.allowUnsandboxedCommands: false` the same way plus a project-folder
step; not built here.

Clust (`SandboxSetting.swift`, `JSONTextEdit.swift`): the switch is live. State comes from `get_sandbox_dialog`
(`enabled`, `locked`, `supported`); it is disabled with a tooltip when `locked` (policy) or not `supported`.
Toggling writes `sandbox.enabled` in `~/.claude/settings.json` like Claude.app, but as a text edit: the new member is
inserted or the value replaced and every other byte of the file stays (key order, indentation, trailing newline);
Claude.app's parse and stringify round trip, and the same in Swift, would reorder the owner's keys, which was the
reason lane D left the row read-only. A file that is not a JSON object is left untouched with an error line. After
the write the row reads `get_sandbox_dialog` again; if the effective value differs (a project or managed file wins)
the row says another settings file keeps it on or off.
Test copies write `<folder>/.claude/settings.local.json` of the active tab, and only when the folder is under
/private/tmp; otherwise the switch is disabled. Verified (folder /private/tmp/clust-settings-c with an existing
settings.local.json holding env and permissions): switching on added `"sandbox": {"enabled": true}` at the end and kept
the other members as they were; `get_sandbox_dialog` then answered `enabled: true, enabled_in_settings: true`; switching
off flipped the value to false; the mtime of `~/.claude/settings.json` was identical before and after. The user-scope
path itself (app, not test copy) was not run, by rule. The text editor was checked offline on nine shapes (empty
object, empty `sandbox`, nested sandbox with other keys, string values containing braces and quotes, tabs, a
non-object, broken JSON).
