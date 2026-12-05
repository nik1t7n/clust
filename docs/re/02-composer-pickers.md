# 02. Composer, footer, pickers, context and usage

Reverse-engineering notes for the Claude desktop "Code" tab, written so the SwiftUI clone can be built from them.

Source roots (short names used below):
- RENDERER = `/var/folders/vj/wfty3f_x36d273_1djtprxc00000gn/T/re/claude-ion/extracted/assets/v1/`
- MAIN = `/var/folders/vj/wfty3f_x36d273_1djtprxc00000gn/T/re/claude-app/extracted/.vite/build/`
- SHOTS = `<repo>/reference/`

Confidence tags: [code] read from the bundle, [live] captured from the local `claude` CLI, [shot] measured from a screenshot, [low] inferred or not found. The bundle is older than the running app: the screenshots show strings ("to send now", "Auto-compact at") that the bundle lacks. Where they differ, screenshots win.

## 0. Engineering rationale

Problem: the clone must match the real composer and its pickers. The hard part is that the model list, effort options and badges are not in the CLI. Method: grep the minified renderer with small windows, read the Electron main process for the exact control requests, run the local CLI for real payload shapes, and measure screenshots by pixel. Rejected alternative: hardcoding a model list in the clone. The real app takes it from the claude.ai server per account, so a hardcoded list would be wrong for any other plan and would never show the CVP badge. The clone should fetch the same catalog or fall back to the CLI `initialize.models` list.

## 1. CVP badge (the question asked first)

What it is: the Cyber Verification Program "Defense Access" grant. It is a badge string that comes from the server model catalog. It is not computed in the client.

Where it comes from [code]:
- Endpoint `/api/organizations/{org}/model_selector/{surface}` (RENDERER `shared-27-DJRlmq7Y.js`), also pre-seeded in the bootstrap field `model_selector_config`. Each model entry may carry `badge` and `selector_badge`, each `{message, ...}`.
- Footer trigger badge (RENDERER `shared-34-DtnDXPfK.js`):
  `function L0({model:e,loading:t,catalog:n}){return!t&&n.models.length>0&&e?.selector_badge?.message?e.selector_badge:null}`
  It renders `R0`, a `span.flex.max-w-[12ch].shrink-0` that holds the badge component `a0`. So the footer shows the text from `selector_badge.message` (here "CVP"), clipped to 12 characters, next to the model name.
- Picker rows use `badge.message` (here "CVP: Defense Access") through the same `a0` component, on the model row `d0`.

Condition: it appears only when the selected model's catalog entry has the field, which the server sets for accounts or orgs with the CVP grant and for the models the grant covers. Catalog must be loaded (`!loading`) and non-empty. No flag in the client, no literal "CVP" anywhere in the bundle or i18n (searched). The other CVP strings (`c21f11e6d`, `c510a8de1`, `c771ee647`, `shared-22`) are refusal and admin messages, not this badge.

Interaction: not clickable. It is a static label inside the trigger, so a click anywhere on it opens the model popover like the rest of the trigger. Tooltip: rows may have `tooltip` text from the catalog; the badge itself has no own tooltip text in the client [low, text is server data].

Clone behavior: render a small pill after the model name when the entry has `selector_badge.message`; in rows show `badge.message`. If the clone has no catalog access, show it only if the account is known to have it (setting a local override). Never hardcode "CVP" for all users.

## 2. Composer shell

Source: RENDERER `cc3935490-DouchUZr.js` (CDS ChatComposerEditor), `c360a9e1c-Bsr7hqai.js` (Code composer).

Props seen on the CDS editor [code]: `placeholder`, `enableQueueVsSteer`, `swapToSendOnDraft`, `idleSendAction`, `showStop`.

Placeholder logic [code, c360a9e1c]:
`placeholder: uf ?? (dl ? ll ?? fl : Ot ?? (sl ? "Describe something to build, change, or fix" : ll ?? "Describe a task or ask a question"))` with `fl` = "Type / for commands".
Reading: a running session shows "Type / for commands" (or a override); the empty new-session state shows "Describe something to build, change, or fix"; an idle existing session shows "Describe a task or ask a question". Queue state adds hints from `{queueKey} to queue` and `{sendKey} to send, {queueKey} to queue for later`.

Keys [code, `cd707be34-iC3y5Pb9.js`]: defaults `{send: cmd+enter, queue: cmd+alt+shift+enter}`; a setting "Enter starts a new line" flips plain Enter to newline and makes Cmd+Enter send. Default behavior: Enter sends, Shift+Enter newline, Cmd+Enter in the "send now" role while a turn is running (steer).

Queue and steer [code]: queued messages go to the CLI with `priority:"later"`; steering ("send now") sends `priority:"next"` (MAIN `index.chunk-DR6-VtTC.js`: `ge=b&&!he?"next":_` and `P?{priority:"later"}`). A queued message can be withdrawn with control request `cancel_async_message {message_uuid}`. Queued UI rows and the "Send now" button (shortcut Cmd+Enter, plural "Send # now") are in `c81c42cdb`, `c80ec48f8`, `cf7fce8a8`. Shot text "to send now" confirms the key hint.

Geometry [shot, `main/chat_default_*`, `states/empty_new_session_*`]: a rounded card, radius about 20pt, 1px hairline border using the border token, internal padding about 12 to 16pt, text area grows with content, footer row inside the card under the text. Focus changes the border to a slightly stronger token, no glow [low on exact values; exact CSS tokens were not found, measure from the shots when styling].

Buttons: "+" at the left of the footer row; model selector, effort and mode on the right; a circular send button at the far right when there is a draft; stop (square) replaces send while a turn runs and the draft is empty (`showStop`, `swapToSendOnDraft`: with a draft the send button wins) [code]. Whether an up-arrow glyph is used for send [low, check `composer_*` shots].

Attachments and paste: "Add files or photos" (Cmd+U) in the plus menu (`c57bb7d88-CZdK9wy-.js`, action `file_upload`). Dropped or pasted files become chips above the text; pasted images become image thumbnails; large pasted text becomes a "pasted text" chip (`dV(d,H,a?.pastes,...)` in MAIN carries pastes) [low on chip visuals].

## 3. Footer

Order, left to right [shot + code]: "+" button, then (right side) model trigger with optional CVP pill, effort, permission mode, usage ring and context indicator. Separators are subtle dots or gaps, not lines [low].

Model trigger label: model display name from the catalog entry plus the effort label when the entry supports effort (for example "Opus 4.x  Extra high") [shot `menus/model_picker_*`].

Effort labels [code, `c41507aab-CgPYBexs.js`, const `be`]: ids `low, medium, high, xhigh, max` map to Low, Medium, High, Extra high, Max. Which ids are offered per model comes from `thinking.effort_options` in the catalog, or CLI `supportedEffortLevels`. Descriptions per effort are server text [low].

Permission mode labels [code, `shared-34` `lU`]: `default` Manual (label "Ask permissions" family in the picker), `acceptEdits` Accept edits, `plan` Plan mode, `auto` Auto, `bypassPermissions` Bypass permissions, `dontAsk` Don't ask. Mode lists per surface (`GH`): `local:["default","acceptEdits","plan"]`, `remote:["default","plan"]`, cowork and hub `["default"]`; auto and bypass are appended only when the CLI/account allows (`supportsAutoMode`, bypass setting). Exact label strings: take from the `permission_picker_*` shots [low in code, good in shots].

## 4. Model picker popover

Source: RENDERER `shared-34-DtnDXPfK.js` (`F0` root, `I0` trigger, `d0` row, `p0` list, `q1` digits), `shared-35-BAGfrQy7.js` (`RO` popup, "More models" submenu `model-selector-more-models`), `shared-18-DCLMW8aC.js` (normalization).

- Data: catalog from `/api/organizations/{org}/model_selector/{surface}`; selection state `/model_selector_state/{surface}`. Entry fields: `name, description, section, badge, selector_badge, tooltip, notice, disabled_reason, fast_mode, context_window, thinking{effort_options, mode_options, description}`.
- Fallback source (and what the CLI really runs): `initialize` response `models[]` with `value, resolvedModel, displayName, description, supportsEffort, supportedEffortLevels, supportsAdaptiveThinking, supportsFastMode, supportsAutoMode, supportsThinkingOff` [live, `/private/tmp/_init.json`, scratch].
- Structure [shot]: sections from `section`, each row = name, description, checkmark on the selected one, optional badge; a trailing "More models" row opens a submenu with the rest; an "Effort" row opens a submenu with the effort options; a Fast mode toggle appears for models whose entry has `fast_mode`.
- Number shortcuts [code `q1`]: `/^(?:Digit|Numpad)([1-9])$/` clicks `[data-number-key=N]` inside `[data-cds-model-selector-digits]`, so keys 1-9 pick the Nth row while the popover is open.
- Disabled rows show `disabled_reason`; `notice` shows under the list.

Wiring to the `claude` process (MAIN `index.chunk-CJ57LhJ1.js` and `index.chunk-DR6-VtTC.js`):

| Action | Control request or flag | Snippet |
|---|---|---|
| Spawn with model | `--model`, option `model: i.model \|\| "default"` | DR6 spawn options |
| Spawn with effort | `--effort <id>` unless inherited | `effort:i.effortInherited?void 0:jr` |
| Change model live | `set_model {model}` | `async setModel(e){await this.request({subtype:"set_model",model:e})}` |
| Change effort live | `apply_flag_settings {settings:{effortLevel, ultracode?}}` | `sy` builds, `cy` pushes via `applyFlagSettings` |
| Fast mode | `apply_flag_settings {settings:{fastMode:bool}}`; spawn `settings:{fastMode}` | `setFastMode` |
| Thinking | `--thinking=adaptive` at spawn, `set_max_thinking_tokens` live | Query class |
| Permission mode | `set_permission_mode {mode, answers_bypass_switch_back}` | `setPermissionMode` |

Permission popover: a short list of the modes above with checkmark, description line each, and the bypass option behind the setting; switching sends `set_permission_mode`. Bypass-held texts live in `cc0051c10-qNpOIP9n.js`.

## 5. "+" menu, "/" popup, "@" popup

- "+" menu [code `c57bb7d88`, shot `menus/composer_plus_*`]: "Add files or photos" (Cmd+U), then slash-command entry, connectors and plugins entries, each with its message string from the i18n table.
- "/" popup [code `cc183b3ab-BSfwYmAD.js`, shot `states/composer_slash_popup_*`]: registry of commands with description and availability gates (some hidden by surface, session state or account). The list is the registry plus the CLI `initialize` commands and skills. Layout: a floating list above the composer, name left, description right-muted, selected row highlighted. Filtering is prefix-or-fuzzy on the name [low]. Keys: Up/Down move, Enter or Tab accept, Esc closes [low, standard].
- "@" popup [shot `states/composer_at_popup_*`]: file and folder mentions from the session cwd plus other providers; provider ordering and exact fuzzy rules [low].

## 6. Environment selectors

"This computer" and "Choose folder" chips sit above the composer in the empty new-session state [shot `states/empty_new_session_*`, `panels/env_context_expanded_*`]. Source: `c360a9e1c` env bar, folder chip, env panel with `environment-row-model`. "This computer" opens a menu of environments (local, remote, worktree variants); "Choose folder" opens a recent-folders list plus a native folder picker. Blocked-start messages are in `cc0051c10`.

## 7. Usage ring

Source: RENDERER `c080e4a8b-hr1guAFt.js` (UsageRing, context mode), `c146b936d` (HeaderUsageRing: 14pt ring, 360pt popover, "View usage limits", "{percent}% used"), `shared-35` helpers.

- Measures plan usage: the maximum utilization across the account's windows (`limits[]` kinds: 5-hour limit, Weekly all models, Weekly per product) from the usage API; the CLI equivalent is `get_usage` [live]. Selection logic in `c51de9054`, `c1564829c`.
- Color thresholds [code]: `function BF(e){return e>=90?"critical":e>=75?"warning":"normal"}`; colors `--cds-fill-accent` (normal), `--cds-fill-warning`, `--cds-fill-danger`. Ring `KF`: size 12, stroke 2, track `--cds-border-strong`.
- Tooltip formats: `"{limit}: {pct}%"` and `"{pct}% of 5-hour limit"`. Popover body shows each window with a bar and reset time; reset time formatting rules [low].
- Motion (`c403c4b83`): entrance, beat and comet animations. Skip in v1.

## 8. Context indicator and breakdown

- Data: control request `get_context_usage` [live, `/private/tmp/_cu.json`]; renderer reader `fr()` in `ccf8a4d36-ZL8Djmze.js` reads `rawMaxTokens, autoCompactThreshold, isAutoCompactEnabled, autocompactSource` and the autocompact buffer category.
- Ring shows used percent of the context window; hover shows a tooltip, click opens the breakdown panel [shot `states/hover_context_ring_*`, `panels/env_context_expanded_*`]. Categories come straight from the CLI response (system prompt, tools, memory files, messages, free space, autocompact buffer), each a colored segment with token count and percent.
- Auto-compact: setting `autoCompactWindow` (value at least 100000, or "auto" per model), command `/autocompact` [code `cba10fde5`]. The "Auto-compact at" row appears in the shots; the dropdown option list [low, not in the bundle].

## 9. Gaps to resolve while building

Exact CSS radius, padding and focus tokens; effort descriptions (server text); auto-compact options; reset-time formatting; slash fuzzy rules; @ provider order; paste chip visuals; send-glyph shape. The `menus/effort_picker_*` shot shows another app and must not be used.

## 10. Where things live

Scratch captures (may be cleared): `/private/tmp/_init.json`, `/private/tmp/_cu.json`. Everything else is in the RENDERER and MAIN roots above. Nothing under `app/` or `daemon/` was changed.

## 11. Implementation notes (ClaudeNative composer)

Files: `ModelCatalog.swift` (catalog reader), `ComposerStore.swift` (drafts, usage, state and actions), `ComposerMenus.swift` (menus), `ComposerView.swift` (footer, queue strip), daemon `protocol.rs`, `claude_proc.rs`, `session_mgr.rs`, `main.rs`.

Decisions, with the alternatives rejected:

- Model list, sections, descriptions and the CVP badge come from the server catalog `model_selector/ccd` that Claude.app caches in its own IndexedDB blob (Blink wrapper, Snappy, V8 structured clone). Read generically, only the `model_selector_config` entry, no cookies or tokens. Rejected: a hardcoded list (goes stale), calling the API (needs the OAuth token, forbidden). If the cache is missing or the format changes the picker falls back to the CLI `initialize` models and shows no badges.
- Live changes use the CLI control requests `set_model`, `apply_flag_settings` (effortLevel, fastMode) and `set_permission_mode`; spawn flags `--model`, `--effort`, `--settings` carry the same for a cold start.
- Queue and steer are owned by the CLI: Enter sends with `priority:"later"`, Cmd+Enter with `priority:"next"`, each with a message uuid; `command_lifecycle` events move the row out of the queue, `cancel_async_message` withdraws it. Rejected: a local queue drained on turn end (duplicates the CLI, loses order on resume).
- Drafts live in `DraftStore`, not in AppState `@Published tabs`, so a keystroke invalidates only the composer. Measured in a background test copy: 200 characters typed in 124 ms including a 31 ms control round trip, about 0.4 ms per keystroke; transcript and sidebar do not redraw.
- Usage (`get_usage`) and context (`get_context_usage`) are fetched on turn end, on popover open and at launch, off the main thread, with a short throttle. No timers.
- Menus are floating overlays, not NSPopover. The menu hangs from the bottom-right corner of a zero-size anchor at the trigger's top-right, so it always opens upward whatever its measured height (an alignment-guide version rendered downward because the height was measured late). The Effort and More models flyouts are a sibling column to the left of the menu, clamped to the menu's height, so they paint above all rows and count inside the outside-click frame.
- Footer trigger uses `ViewThatFits`: label plus effort plus badge, then without the badge, then name only; the badge is `fixedSize`, so it follows the label directly with no gap.

Verification (test copy, snapshots in the scratchpad): model menu with CVP badges, Effort flyout (Low, Medium Recommended, High checked, Extra high, Max with usage badge), More models flyout, permission menu (Auto, Manual, Accept edits, Plan, Bypass with checkmark and number keys), context card with real CLI numbers (322.5K of 400.0K, 81%) and weekly plan usage, at 840 and 1100 and 1380 wide. Not verified live: the queue strip against a running turn (it would resume the owner's session), and the Fast mode toggle on an account that has credits.

Known test-tool limits: synthetic events bypass `NSEvent` local monitors, so Esc and outside click closing is not exercisable with testctl; a click within the window edge hysteresis zone can hang the app until mouse up (observed at 29 points from the bottom edge).

## 12. Foundation pass (2026-12-03, lane 2)

Verified against ion and fixed:
- Composer shell: `bg-surface-popover rounded-composer shadow-composer` (+ `focus-within:shadow-composer-focus`, shared-27): opaque popover surface, `--cds-radius-composer`, 1px ring `--cds-ring-color` (focus `--cds-border-strong`), shadow 0 4 20 black 3.5% (7.5% focused). Was a 15pt radius with a 0.92 alpha surface. Not done: the hover ring and the light-theme outer (rather than inner) ring.
- Send / stop (cc3935490 `jS`, `AS`): ghost icon button, glyph `ArrowReturn` / `StopFilled`, icon size md (20px). Was a 16px arrow and a hand-drawn square.
- Slash ranking (shared-31 `GY`): name only (never the description), exact 0, prefix 2, contains 4, registry order for ties, no cap, query over 50 characters lists nothing.
- Up / Down in the composer (cd707be34 shortcuts `reuse_message` up, down): earlier prompts of the session; Down past the newest restores the empty draft.
Still open: slash trigger after a space (`allowedPrefixes: [" "]`, `startOfLine:false`), Esc Esc to edit the last message (Esc is a menu key equivalent for interrupt), @ provider order, paste chip visuals, effort descriptions (server text), auto-compact options, usage reset-time format.

Second pass (same day):
- Light composer ring drawn outside, ring colour switches to border-strong on hover and focus (shared-27 `--cmp-ring`, `--cmp-ring-active`). Snapped dark and light.
- Slash menu opens after a space too, 50 character query limit, Escape dismisses for that trigger until it is retyped (shared-36 `Xz`, `iB`). Checked: "run /com" lists compact first.
- @ rows: file name as label, folder as secondary text (cc3935490 `rE`); provider order sessions then files as `XT` builds it.
- Image tile remove button as shared-21 `fD`: 20px circle, popover surface, card ring, X icon, 8px outside the corner, shown on tile hover.
- Usage reset text "Resets at 3:30 PM" / "Resets Thu, Dec 4, 3:30 PM" (c030972c1 `un`); ring tooltip "{tokens} until auto-compact" / "Auto-compacts soon" (c080e4a8b `Xr`, `Zr`).
- "Enter starts a new line" (c518a31cc `cmdEnterSends`): behaviour in the composer behind Prefs key composer.cmdEnterSends; no settings toggle yet.
- Not found in ion: an "Auto-compact at" dropdown (the string is not in this bundle), a Code-tab chip for large pasted text or dropped files (only an oversized-paste refusal). Esc Esc not done (Esc is the menu interrupt key equivalent).
