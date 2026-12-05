# 10. MCP servers (lane C)

Claude.app's MCP UI for a session and the ten control commands behind it: `mcp_status`,
`mcp_toggle`, `mcp_reconnect`, `mcp_authenticate`, `mcp_clear_auth`, `mcp_oauth_callback_url`,
`mcp_read_resource`, `mcp_set_servers`, `set_mcp_permission_mode_override`, `channel_enable`.

Sources (bundle 18.21953.0, `~/.claude-native/re/current`): RENDERER = `ion/assets/v1/`,
MAIN = `app/.vite/build/`.

## What Claude.app has

The UI is one dialog, "MCP servers" (`epitaxy_session_mcp_dialog`, RENDERER `cff0db614-Cxrpkcau.js`,
export `SessionMcpServersDialogBody`; row/status helpers `c9081d688`, `cd8ea49e5`, sign-in flow
`ce38f2fa6` fn `j`). Entry points found: typing exactly `/mcp` in the composer
(`c360a9e1c`: `v.trim()==="/mcp"` clears the draft and opens it; `c5cd1b4dc` preloads the chunk).
The Connectors rows in the environment panel are a different thing: the connectors *used* in the
session (`ce5658dc8`, category `connectors`), not this dialog.

Dialog layout (from `zn`, `sr`, `lr`, `wn`):

| Part | Content |
|---|---|
| header | title "MCP servers"; in a detail view a back button "All servers" and the server name |
| list | table Server / Type / Status; sorted: needs-auth or failed first, then connected, then the rest, by name |
| Type cell | badge Project, User, Local, Managed, Agent, App, Plugin from the CLI `scope` |
| Status cell | connected: check; pending: spinner; needs-auth/failed: secondary "Manage" button; disabled: "Turned off" |
| detail | status sentence ("Connected · N tools", "Needs authentication", "Failed to connect: {error}"), verb buttons, source line ("Configured in this project's .mcp.json" ...) |
| footer | left "Manage connectors", right "Done" (primary; the roles swap when the list is empty) |
| empty | "Connect apps to give Claude more tools in this session." |

Verbs per server state (`h` in `c9081d688`, CLI on this computer): needs-auth or failed ->
Reconnect (+ Connect for http/sse); connected stdio -> Reconnect; connected http/sse ->
Re-authenticate, Clear authentication; disabled -> Turn on. Clear authentication asks first
("Clear authentication for {name}?", destructive confirm). Verbs wait while a turn runs
("Available when the current turn finishes").

Wire (MAIN `index.chunk-CJ57LhJ1.js` ~277800, the SDK `Query` methods, one control request each):
`reconnectMcpServer` = `mcp_reconnect`, `toggleMcpServer` = `mcp_toggle {serverName, enabled}`,
`mcpAuthenticate` = `mcp_authenticate {serverName, redirectUri}`, `mcpClearAuth`,
`mcpSubmitOAuthCallbackUrl` = `mcp_oauth_callback_url {serverName, callbackUrl}`,
`mcpServerStatus` = `mcp_status` (answer `mcpServers[]`).

Sign-in flow (`ce38f2fa6` fn `j`, MAIN `startSdkMcpOAuth` in `index.chunk-DR6-VtTC.js`):
phase "Opening sign-in..." -> `mcp_authenticate` answers `{authUrl, callbackExpected, redirectScheme,
state}` or `{error}` -> authUrl must be https -> browser -> "Complete sign-in in your browser..."
-> redirect arrives (Claude.app: a `claude://` deep link) -> `mcp_oauth_callback_url` ->
`mcp_reconnect`. No authUrl means the CLI finished by itself: reconnect only.

Commands with no button in this bundle (read: no caller outside the SDK wrapper):
`channel_enable` (`enableChannel`), `set_mcp_permission_mode_override`
(`setMcpPermissionModeOverride`, only listed in the key-rewrite set `In`, MAIN `index.chunk-B6VjxwPS.js`),
`mcp_set_servers` (used by the app to push desktop and connector servers into a live CLI, not by the
dialog; "Reload servers" there is `reloadMcpServers`, which reads claude_desktop_config.json),
`mcp_read_resource` (only `ui://` URIs, MCP Apps views: `JA` in the main process, 30 s, size cap).

## What the clone does

Files: `MCPServers.swift` (model, store, loopback listener), `MCPServersDialog.swift` (UI).
Small edits: `AppState.showMCPDialog`, a `.sheet` in `MainWindowView`, `/mcp` in
`sendCurrentDraft` and as a built-in slash command, a button in the environment panel's Connectors
header (position is inferred; the screenshot shows an icon there).

Choices:
- **Secrets**: `mcp_status` carries each server's config (URL, headers, env). `MCPServer.init` copies
  only name, status, scope, transport type, tool count and the error text; the answer is dropped
  after parsing. Error text goes through `redact`: any URL keeps scheme, host and port only.
- **Sign-in redirect**: Claude.app uses a deep link; Clust has no URL scheme. It listens on a
  loopback port (`MCPLoopback`, 127.0.0.1, ephemeral), passes `http://localhost:PORT/callback` as
  `redirectUri`, opens the https `authUrl`, waits up to 120 s for the redirect, then runs the same
  callback and reconnect calls. Not tested against a real OAuth server (rule: never authenticate real
  servers); tested against a local server that answers 401, which the CLI rejects at registration.
- **"Manage connectors"** has no destination in Clust; it reveals the project's `.mcp.json`, or
  `~/.claude.json` without one.
- **Permission override**: the CLI accepts only `default`, `auto` or `null` (tighten-only); other
  modes are refused (`rejected 'acceptEdits'`).
- **Roles in the dialog** use cds tokens: fill primary/secondary buttons, `DT.L.cdsHControl` heights,
  `.z` lengths. Widths of the Type (120) and Status (168) columns are estimates; Claude.app uses
  w-52 and w-48 inside a dialog whose width was not found.

Bugs found on the way:
- `DaemonClient.handleLine` crashed (SIGABRT, `NSJSONSerialization dataWithJSONObject`) when a
  control answer was a bare `null`: `mcp_reconnect`, `mcp_toggle`, `set_mcp_permission_mode_override`
  answer `null`. `try?` does not catch an Objective-C exception. Fix: `.fragmentsAllowed`. This
  affected every lane that sends a command whose answer is not an object.
- The test harness could not photograph a sheet (separate window); `snap` now also writes
  `<name>-sheet.png`, and `find`/`press` walk the sheet.

## Tests (2026-12-03, test copy, folder /private/tmp/clust-lane-c, own session)

Throwaway servers: a python stdio server (2 tools, 2 resources) and a local HTTP endpoint that
answers 401 (CLI status `failed`, "Dynamic Client Registration rejected").

| Command | Result |
|---|---|
| `mcp_status` | dialog list: names, scope badge, status, tool counts; spinner for `pending` (a server still connecting) then check |
| `mcp_reconnect` | stdio: "Reconnecting..." then "Connected · 2 tools"; failed http: error sentence shown |
| `mcp_toggle` | live session: off gives status `disabled` ("Turned off" row), on restores; dialog "Turn on" works |
| `mcp_authenticate` | Connect on the 401 server: "Couldn't start sign-in ... Dynamic Client Registration rejected" (error path only) |
| `mcp_clear_auth` | answers `{}` on the throwaway server; confirm dialog wired, not clicked |
| `mcp_oauth_callback_url` | answers "No active OAuth flow" (expected without a flow); the success path is untested |
| `mcp_read_resource` | `ui://` read returns contents; refused by the CLI while the server is disabled |
| `mcp_set_servers` | adds the throwaway server (`added`, `errors {}`) |
| `set_mcp_permission_mode_override` | `default` accepted (`null`); `acceptEdits` refused (tighten-only) |
| `channel_enable` | CLI: "server is not plugin-sourced"; works only for marketplace plugin servers |

Later: the real OAuth round trip.

## Tool list and "Reload servers" (2026-12-03)

What Claude.app does. The MCP dialog itself shows only a count ("Connected · N tools", chunk `cff0db614`).
The list of tools per server lives in the connector approval card (chunk `caa47d26c`, fns `ne`/`re`):
an expandable row per connector (name, "N tools", caret), inside it one row per tool with the tool
name (caption, secondary) and a tag at the end: "Read-only" (secondary) when `annotations.readOnlyHint`
is true, "Write/delete" (danger) when the tool has an annotations object without that hint, nothing
without annotations; write tools sort first, then read-only, then untagged.
"Reload servers" is a secondary button in the dialog footer, between "Manage connectors" and "Done"
(`wn` in `cff0db614`): it calls `LocalSessions.reloadMcpServers(sessionId, endWork)` in the main process
(`McpConfigReload.reload`, chunk `index.chunk-DR6-VtTC.js`), which re-reads claude_desktop_config.json,
and restarts the session's CLI so it also re-reads `.mcp.json` and the user config. Answers: `reloaded`,
`busy` ("Claude is busy. Try again in a moment."), `ends_work` (confirm "Restart Claude Code?": background
tasks and loops stop, MCP servers restart), `applies_on_next_start`, `taken_not_restarted`,
`config_unreadable`. The button is disabled with a reason while a turn runs. A footnote appears when a
config file changed on disk ("An MCP config file changed. Reload servers to apply the change.").

What Clust does.
- Tool list: `MCPServer.tools` is read from `tools[]` of the same `mcp_status` answer (no extra call, no
  network). Only `name`, `description` (when present) and the access tag are copied; the config stays
  dropped. The detail view of a server shows a collapsible "Tools N" section under the source line,
  rows in Claude.app's order. Measured on this CLI: a tool is `{name, annotations}` only (no description),
  and annotations are shortened to `{readOnly: true}`, `{destructive: true}` or `{}` (a false hint is
  dropped). Claude.app's rule "annotations object means write" would tag every tool here (`{}` is an
  object), so a tag needs a real hint: read-only true gives "Read-only", destructive true or
  `readOnlyHint: false` gives "Write/delete", nothing else is tagged. Both the shortened and the MCP
  spellings are read.
- Reload servers: Clust cannot restart a session's CLI, so `MCPSessionStore.reloadAll` sends
  `mcp_reconnect` to every server that is on (not `disabled`, not `needs-auth`, which would only fail
  again), all at once, then reads `mcp_status`. Stdio servers are spawned again (a rebuilt binary or a
  changed script is picked up, the tool list refreshes), http servers open a new connection. A changed
  `.mcp.json` still needs a new session; that is the one thing Claude.app's restart covers and this does
  not. Disabled while a turn runs, like the verbs. A test copy reloads only servers of project and local
  scope, so the owner's own user and organisation servers are never contacted from a test.
- Verified (test copy, folder /private/tmp/clust-settings-a, a python stdio server with three tools):
  tool rows "remove_note Write/delete", "read_note Read-only", "ping" untagged, order write first; after
  adding a fourth tool to the script and pressing Reload servers the header read "Connected · 4 tools" and
  the new row appeared. `crashes` clean.
- Not done: the "ends_work" confirm and the "config changed" footnote (no CLI restart to protect).
