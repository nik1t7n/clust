# 13. Host slash commands, second batch (23 left by the drift report of 18.21953.0)

Roots: ION = `~/.claude-native/re/current/ion/assets/v1/`. Registry and gates: `cc183b3ab` (`HOST_SLASH_COMMANDS`).
Session commands (own components, `SESSION_COMMANDS`): `ce21b32e2`. Composer dispatch (`/model`, `/fork`, `/add-dir`,
`/resume`, terminal actions `effort`, `copy-reply`, `get-support`, `context-popover`): `c360a9e1c` near offsets
402000-408000 (terminal actions) and 1077000-1087000 (typed commands). Code: `HostSlash.swift` (table, 32 rows now),
`HostSlashSession.swift` (what each row does, two dialogs). Earlier batches: docs/re/08, 10, 11, 12.

## Method

Per command: read its registry row (name, aliases, `noArgs` or `argumentHint`, gate), then its handler, then asked
what Clust already has that does the same thing. The descriptions in the menu are the registry's `defaultMessage`
strings. Rows with `noArgs` take no argument here either (typed with one, the text goes to the CLI, as in Claude.app).

## Per command

| Command | Claude.app does | Source | Clust now | Verified |
|---|---|---|---|---|
| `/model [id]` | no arg: opens the model picker; with one: validates it against the model list, applies it, else "X isn't an available model." | c360a9e1c 1077486 | no arg: composer model popup opens; arg: matches name, value or alias (exact, then a unique partial), `set_model`; unknown: the same error toast; refused while a turn runs | yes: popup, `haiku`, `opus`, unknown |
| `/effort [level]` | `terminalAction effort`: no arg opens the picker's Effort menu, a level sets it, anything else goes to the CLI | c360a9e1c 404932 area | popup opens with the Effort flyout out; a level the model offers sets it (`apply_flag_settings effortLevel`); any other text goes to the CLI | yes: flyout, `medium` (footer follows) |
| `/fork [prompt]` | new session from this one; the prompt is prefilled and sent in the fork | c360a9e1c 1081800, 1201400 | `forkActiveSession`, then the prompt is sent in the new tab; no session yet: "Fork isn't available for this session." | yes without prompt (new "(fork)" tab); prompt not tried (model call) |
| `/copy [N]` | copies the latest reply, N-th from the end; toasts for bad number, still replying, none yet, too few | c360a9e1c 405000 | the same, replies = last assistant text of each turn, plain text to the pasteboard | yes: copy, `2`, `x`, none yet (clipboard restored after) |
| `/help` | opens `support.claude.com/articles/9015913-how-to-get-support` (`get-support`) | c360a9e1c 404932 | opens that URL in the browser; a test copy shows a toast with it instead of opening the owner's browser | toast only |
| `/usage` (aliases `stats`, `cost`) | opens Settings > Usage (account page) | ce21b32e2 `Ki` | Clust has no account usage page; the composer ring card has the same facts (plan windows with reset times, context breakdown), so it opens, after a `get_usage` refresh | yes |
| `/autocompact [auto\|N]` | opens the context popover; with an argument it goes to the CLI (`argsToCli`); before a session: toast | c360a9e1c 405724 | ring card; argument goes to the CLI; before a session the same toast | yes: card, toast |
| `/theme [system\|light\|dark]` | sets the appearance and toasts "Appearance set to X"; no or unknown word opens Settings > General at Theme | ce21b32e2 `Ti`, c2319015e | `appearanceMode` and the toast; otherwise Settings > Appearance | yes (original value restored) |
| `/diff` | toggles the Changes side pane | ce21b32e2 `Vi`, `zi` | `toggleWorkspaceDrawer(.changes)` | yes |
| `/tasks` (alias `bashes`) | opens the Tasks pane | ce21b32e2 `Vi` | `toggleWorkspaceDrawer(.tasks)` | yes (toggles shut on the second call) |
| `/workflows` (alias `workflow`) | opens the Tasks pane with the Finished section unfolded | ce21b32e2 `Vi`, `Bi` | opens the Tasks pane (never toggles shut) and unfolds Finished | pane yes; the unfold not seen (no finished task) |
| `/resume [search]` | dialog of CLI terminal sessions from this computer, query prefilled | c360a9e1c 1085200 | the session switcher (all sessions the daemon lists), query prefilled | yes |
| `/add-dir [path]` | folder picker or path; main process mounts the folder (`addFolderToSession`) | index.chunk-BH6LU5gl `addFolderToSession` | the CLI has no /add-dir in this mode ("isn't available in this environment", probed). `apply_flag_settings` with `permissions.additionalDirectories` works and lasts for the session only; it is used with the current list plus the new folder. No arg: folder panel | yes: added, "already part of this session", not a folder |
| `/output-style [style]` | picker; an argument sets it for this session; toasts "Output style set to X." | ce21b32e2 `Li` | dialog of `reload_output_styles` with the current one ticked; set per session with `apply_flag_settings outputStyle` (no settings file written) | yes: list, `concise`, tick moved; reverted |
| `/advisor [model]` | dialog "Advisor" (fable, opus, sonnet, off) with Apply; Apply sends `/advisor X` to the CLI; an argument goes straight to the CLI | ce21b32e2 `Ci`, `Si` | the same dialog and the same send | dialog yes; Apply not pressed (the CLI writes the owner's settings file) |

## Left to the CLI, and why

| Command | Why |
|---|---|
| `/context` | Claude.app does not answer it in the Code tab (`gate: projectRail && contextCommand`, `contextCommand:false` in the composer). The CLI answers with a table that the feed renders (checked: 12%, 47.3k of 400k). The ring card already has the same numbers. |
| `/plugin` (aliases `plugins`, `marketplace`) | opens Settings > Plugins, the plugin browser; Clust has no plugin or marketplace UI and building it is not small |
| `/storage` | dialog gated by a flag; it measures Claude.app's own folders, which Clust does not have |
| `/logs` | needs a Slack thread link, builds a bundle in Downloads for an organization workspace |
| `/subtask`, `/send-to-project`, `/auto-mode-setup` | behind flags, labelled "Ant only" or project-rail only, no public description |
| `/stats` | not a row of its own: its gate is always false; `/usage` lists it as an alias (done above) |
| `/create-pr`, `/reset-limits` | hidden in the registry |

Still not answered by the host table after this batch: `auto-mode-setup`, `context`, `create-pr`, `logs`, `plugin`,
`reset-limits`, `send-to-project`, `storage`, `subtask`. All reach the CLI as typed.

## Other changes found on the way

- The slash popup listed matches in table order, so typing `/model` and Enter picked `/status` (its text mentions a
  model). Matches are now ranked: exact name, name prefix, name contains, then description. Root cause, not a rule.
- The fixed CLI list in the popup had `fork`, `model`, `effort`, `cost` with other words; now only the host rows.
- Descriptions of `rewind`, `export`, `plan`, `cd`, `mcp` follow the registry's wording.
- `dispatchMessage(skipHost:)` sends a slash command to the CLI although the table has a row for it.

## Not verified

`/fork <prompt>`, `/advisor` Apply, `/help` opening the browser, the Finished unfold of `/workflows`, the `/add-dir`
folder panel (a test copy cannot show a native panel), `/resume` against terminal-only sessions.
The test copy shares the user defaults domain of the owner's app: `/theme` was set back to System after the check.
