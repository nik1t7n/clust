# 03 - Chat transcript (Code tab) reverse engineering

Sources: bundle `.../claude-ion/extracted/assets/v1/` (abbreviated `ion/`). Real jsonl: `~/.claude/projects/*/*.jsonl`. Desktop metadata: `~/Library/Application Support/Claude/claude-code-sessions/*/*/local_*.json`. Screenshots: `reference/main/chat_default_1512x949_dark.png` (@2x; pt = px*0.635 on that capture), `reference/states/hover_assistant_message_actions_*.png`, `audit/ours/main_now.png`.
Items marked NOT TRACED were not found in code; do not guess them.

## 1. Item catalogue

Transcript items (built in `ion/cd4f82e77-CZdFlNn6.js`) have kinds: `tools` (grouped runs), `text`, `thinking`, `event`, `peer`, `chapter`, `hook_notice`, `task_event`, `cwdMove`, `turn_wrap_up` and others.

### 1.1 Tool-run summary row ("Ran 6 commands (1 failed) >")
Rendered by `ml` / `TurnStatus` (export `tn`, `ion/shared-36-IXiEXHIE.js`, `data-cds="TurnStatus"`), expandable `ml.Step`. Props: `label, meta, state(busy|done|failed|blocked), trailing, open, actions`. Row classes: `inline-flex min-w-0 items-center text-secondary`, hover `group-hover/status:text-primary`, text `min-w-0 overflow-x-clip text-ellipsis whitespace-nowrap`, timer `shrink-0 text-secondary tabular-nums`. Muted gray, trailing chevron ">" , left edge = assistant text left edge.

Summary text is built by `Qe` in `ion/c24951e9f-BKGsIIRM.js` (`He` = verb/meta per category), joined by `ion/c003ca39e-CK3GBTf_.js`:
`function t(e,t=", "){return e.map((e,n)=>{let r=n===0?i(e.verb):e.verb, a=(e.isError?e.failedMeta??e.meta:e.meta)?.trim(), o=a!==void 0&&a!==""?`${r} ${a}`:r; return n===0?o:`${t}${o}`})}` -> first verb capitalised, separator ", ".

| Category | Verb | Meta (singular / plural) |
|---|---|---|
| read | read | a file / # files |
| view | viewed | a file / # files |
| write | created | a file / # files |
| edit | edited | a file / # files |
| notebook_edit | edited | a notebook / # notebooks |
| staged_edit | proposed a change to / proposed changes to | a file / # files |
| delete_file | deleted | a file / # files |
| bash | ran | a command / # commands |
| code | ran | code |
| grep | searched | code |
| glob | searched | for files |
| web | searched | the web / the web # times |
| web_fetch | fetched | a page / # pages |
| task | ran | a subagent / # subagents |
| todo, plan | updated | todos |
| exit_plan_mode | proposed | a plan |
| artifact_read / artifact_write | read / updated | an artifact / # artifacts |
| worktree_enter / exit | moved to / left | a worktree / the worktree |
| peer_message | messaged | another session / # other sessions |
| push_notification | sent | a notification / # notifications |
| started_session | started | a session / # sessions |
| memory_listing | "Checked memory" | none |
| memory_recall / save | recalled / saved | a memory / # memories |
| uncategorized | used | a tool / # tools |

Rules:
- git commit/push inside bash becomes a `leads:true` part: "committed" / "pushed" / "committed and pushed".
- Failure suffix: "{meta} (N failed)", "(N blocked)", "(N failed, M blocked)", "(N stopped)", "(N failed, M stopped)". If all calls failed (`failed >= count`) verb becomes "tried to read/write/edit/delete/run/fetch/search/message" and `failedMeta` is used.
- Event parts: "received a message" / "# messages", "compacted the session", "ran scheduled task {name}", "routine {name}", "# CI events", "# GitHub events", "# scheduled check-ins", "# code review events", "received an event(s)", "suggested a task / # tasks". Background tasks: "finished a background command" (position = first call of that task; seen in reference "Ran 5 commands, finished a background command").
- Order: `leads` parts first, then categories by first appearance (memory/store categories sorted first), uncategorised "used a tool" last.
- Folding `Je(e,t,n)`: keep first `a=max(3,lastLeadsIndex+1(+1 if compaction part follows))` parts; if `parts.length >= a+2` the rest becomes `{verb:"and N more actions", rest:true}` ("and N more actions, N failed" with failures).
- Single-file run: label = verb ("Edited"), name = filename as link (`HE`: `{label,labelParts,name,file:{path,preferDiff}}`).
- Right side of the row can show thumbnail chips (images read in the run) - seen in hover reference ("Ran 4 commands, read 2 files >" + 2 thumbs). Image file names appear as the name when single ("read t2000-....png").
- Roll-up kinds (`L` table, `ion/c0e09f8bd-CVhYeRz7.js`): rolls-up = plain, peer_send, worktree_move, subagent, push_notification, unsettled_standalone, slack_post, design_connector, offer_brief; stands-alone (own card between runs) = cedar_leaf, ask_user_question, exit_plan_mode, send_to_user, turn_wrap_up, workflow, artifact_surface, report_findings, claude_design, credential_stub, connector_suggestion, plugin_or_skill_card, skill_proposal, env_help, mcp_app, vouched_registry_card, verification_code, side_session_viewed, started_session, own/streaming/cloud_session_start, coordinator_spawn, simulator_tool_card, unplaced_suggestions; lifted-out = mark_chapter (`mcp__ccd_session__mark_chapter` | `MarkChapter`, `ion/c5da7eb42`); own-run = suggested_task, parasol_call; as-words = user_message.
- Background labels (`ion/ce461fba7`): "Background command|subagent|workflow|monitor|task started|completed|failed|stopped"; counts "# background command(s) running/completed/failed/stopped".

Source shape: assistant `message.content[]` blocks `tool_use` (+ matching user `tool_result`), grouped by consecutive tool_use between text blocks. Counts in real data: assistant 133k, user 76k, tool_use 71k, thinking 51k blocks.

### 1.2 Thinking block ("Thought process >")
`sK` in `ion/c1c1ec7b9-vM1Im3Y_.js`: `ml.Step` label "Thought process". Shown only in Thinking and Verbose modes (`iu(mode)`). Open state `i||(a??!0)` (i = verbose); persisted per-key default, reference shows collapsed. Actions slot: copy button label "Copy as quote" (icon Copy -> Check), copies `> **Thinking** (~N tok)\n>\n> ...`, N=round(len/4); a11y group "Thinking actions". Duration variant (chat surface): "Thought for {s}s" / "Thought for {m}m {s}s".
jsonl: assistant content block `{type:"thinking",thinking:"..."}`.

### 1.3 Todo / plan card
`Hn` in `ion/c3a6295ec-C9u2P6dY.js`, list `$f` in `ion/cb6930dae-CYF6dUO1.js`: `<ul class="flex flex-col text-body select-text gap-xs py-xs">`, `<li class="flex items-start gap-3">`.
| status | icon | colour |
|---|---|---|
| completed | CheckCircleFilled (mutedDone) else Check | text-muted when mutedDone; line-through if !mutedDone |
| in_progress | DotsCircle (spinner if spinning) | text-primary |
| pending | Placeholder (dashed circle) | text-secondary |
Mark box `text-prose h-[1lh] shrink-0 w-[calc(1rem*rem-scale)] flex items-center justify-center`. sr-only: "done", "in progress", "not done". Reference: rounded bordered card, row pitch about 33.7pt, in-progress white, others dimmer. jsonl: TodoWrite tool_use input `todos[{content,status,activeForm}]`.

## 2. System / status rows

| Row | Source | Visible text |
|---|---|---|
| Compaction (live) | working state (`ion/c1c1ec7b9`) | "Compacting session…" + " · " + wait words: "Usually 1–2 minutes" after 5 s, "Longer than usual" after 180 s; timer (`jJ`, narrow units e.g. "1m 3s") shown when elapsed >= 2 s; 4 orange dots spinner left |
| Compaction (done) | jsonl `{"type":"system","subtype":"compact_boundary","content":"Conversation compacted","compactMetadata":{"trigger":"auto","preTokens":368751,"postTokens":23003,"durationMs":77252}}` | catalogue: "Compacted session", "Compacted session · from {tokens} tokens", "Compacted session · saved {tokens} tokens", "Earlier messages were compacted", "Compaction failed" |
| informational | `{"subtype":"informational","content":"Compacted using a summary written while you were away...","level":"notice"}` | content verbatim |
| Working / stopping | TurnStatus | "Working…", "Stopping…", "Stopping when the session starts…", "Needs your input", "{count} tasks finished", "{count} subagent(s) working", "{count} task(s) running" |
| API retry | jsonl `{"type":"system","subtype":"api_error","error":{"formatted":"Can't reach the API server - check your internet or DNS (ENOTFOUND)","isNetworkDown":true},"retryInMs":600,"retryAttempt":1,"maxRetries":10}`; fn `n$e` | `${cause} · ` + "Retrying ({attempt}/{maxRetries})" / "Trying once more, for up to {minutes} min" (noResponse and maxRetries 1) / "Next try {time}" (delay 60s..24h, hour numeric minute 2-digit) / "Still trying" (attempt > max). Hint `nCe` when attempt>=3, unknown error, no httpStatus: "Check the network, proxy, or firewall on {host}." |
| Errors | catalogue | "Rate limited. Try again in a moment.", "You've hit your spend limit · Try again {time}", "Model overloaded", "API overloaded", "Server error", "Request failed", "An API error occurred" |
| Interrupted | catalogue | "Session was interrupted", "You stopped Claude's response", "You stopped this reply.", "Interrupted session", "Continued after an interruption", "Claude was interrupted when your computer went to sleep." (jsonl user text `[Request interrupted by user]`; desktop meta `interruptedAwaitingPerson`) |
| Session moved | desktop meta `cwdMoves:[{at(ms),directory,files?,byPerson?}]` (NOT in jsonl); item `kind:"cwdMove"`, id `cwdMove:`+at, sorted by `at`, row estimate 36px; comp `Dqe` | `ml.Step data-testid="cwd-move"`, label "Session moved to", meta = directory in `font-mono-ui`; state done, failed when outcome tooMany/failed; trailing: all "Copied {count} file(s)", some "Copied {count} of {total} item(s)", tooMany "Too many files to copy", failed "Couldn't copy files". Expandable detail (`text-footnote text-secondary line-clamp-3 bg-alpha-1` + show-all): "{count} file(s) wasn't copied. Its name was already in this folder.", skipped (.env, .git), "Ask Claude if you need it/them." |
| Hook summary | jsonl `{"subtype":"stop_hook_summary","hookCount":1,"hookInfos":[{"command":"callback"}],"hookErrors":[],"preventedContinuation":false,"hasOutput":false}` (3696 in data) | row text NOT TRACED; render only when `hookErrors` non-empty or `hasOutput` |
| Local command | `{"subtype":"local_command","content":"<local-command-stdout>...</local-command-stdout>","commandRun":{...}}` | stdout text, NOT TRACED styling |
| Task notification | attachment `queued_command` with `commandMode:"task-notification"`, prompt `<task-notification>...` | surfaces as "finished a background command"-style event part and "received a message"; NOT TRACED card |
| Model/mode switch | attachments `model` (`identity.marketingName`), `{"type":"mode","mode":"normal"}` | NOT TRACED visible text |
| Peer / side session | desktop meta `peerMessaged/peerReceipts/sideSessionNotes`; tool "messaged another session" | row text per 1.1; card NOT TRACED |
| Chapter | `mark_chapter` tool_use | `h3.text-body-semibold text-primary select-text scroll-mt-[56px] line-clamp-2`, wrapper `ps-[var(--cds-assistant-message-text-inset,0px)] epitaxy-chapter-title`; double-click renames (input aria "Chapter title") |
| wrap_up | tool `turn_wrap_up` stands alone | card; desktop meta `turnWrapUp`, `lastTurnReport` |

Spinner: 4 orange dots in 2x2 grid left of the label (measured). CSS `.cds-dot` 3px, `cds-dot-pulse` 1.8s linear infinite, opacity .2857->1, nth-child delays .2s/.4s; `cds-working-dot-halo` 2.5s scale 1.5 opacity .3; shimmer text `cds-shimmer-text-shine`.

## 3. User bubble
CSS (`ion/c6a992d55`) `[data-cds=UserMessage]`: radius `calc(var(--cds-radius)+.25rem*rem-scale)` = 12px (cds-radius .5rem=8px); pad-x `--cds-pad-lg` 1rem, pad-y `--cds-pad-md` .75rem; measure 85%; bg `--cds-bg-user-message`; enter animation `code-user-bubble-enter` (origin right, `--cds-dur-slow`, `--cds-ease-overshoot`). rem-scale = 16/17. Reference measurement: bubble ~554pt wide, 52.7pt tall single-line, text inset ~19pt, right aligned, hugs content up to 85% of column.
Hover actions (`ME`, `ion/ce461fba7`): Copy message, Copy link, Reply, Edit, Reaction, "Rewind to here" ("Takes this message and everything after it out of the conversation."), "Fork from here" ("Starts a new session from this point. This one stays as it is."), More. Disabled: "Rewind is unavailable while Claude is working", "Edit is unavailable while Claude is working."
Queued state (`Re`, `ion/c81c42cdb`): row under bubble, right aligned: ghost icon buttons (edit in composer, copy-ish, remove X) then ghost xs button "Send now" (shortcut cmd+enter; "Send {count} now"); tooltip "Stops Claude's current response." / "Stops Claude's current step so it reads this message next."; menu: "Edit in composer", "Send now", "Remove from queue" (danger, separator). Aria "Queued message actions". Receipts (`dH`): "Sent", "Runs after this turn", "read", "unread", class `text-caption text-secondary flex min-h-control items-center self-center ps-sm`. Composer placeholder while queued: "⌘⏎ to send now". Failure: "{count} message(s) not delivered. Retry or discard below." jsonl: `{"type":"queue-operation","operation":"enqueue"}`, attachment `queued_command`.
Attachments/pasted-text chips/quotes: NOT TRACED.

## 4. Assistant message
Typography (`.epitaxy-transcript-typography`): `--chat-body` = prose 15px (.9375rem), `--chat-line` 1.3125rem (21px), `--chat-turn-gap` = line*.75, `--chat-item-gap` = line*.5. Footnote .8125rem, caption .75rem/1.0625rem, body .875rem/1.25rem. Measure: data-transcript-width s 768 / m 960 / l 1280, default `--chat-column-measure` 56rem. Text inset `--cds-assistant-message-text-inset` 4px. Reference measured: text left 321pt, line pitch ~25.5pt, row centre gap ~46pt. Markdown/code-block styling: NOT TRACED (use existing MarkdownRenderer).
Hover action bar (`HX`, `mt-1 flex items-center`, opacity var `--cds-message-actions-opacity`, reveal-in delay .1s): order Reaction, Copy (plain+rich HTML), Copy link, Fork, Reply, Pin ("Pin as chapter"/"Unpin chapter"), thumbs up/down, Read aloud ("Read aloud"/"Pause"/"Resume"), Run in background, More ("Message actions"), model label (`text-caption text-secondary ps-sm`), " · ", timestamp (caption secondary, relative: "Just now", "{duration} ago", "today at {time}", "yesterday at {time}"; exact thresholds NOT TRACED). Reference shows only copy, fork, pin, read-aloud + "Just now".

## 5. Minimap, scroll, working indicator
Ticks are CHAPTERS, not turns (`ion/cf74bc599-B1GyIsS8.js` `uI`): `nav.epitaxy-toc absolute top-[20px] bottom-[32px] start-0 z-[11]`, `ol ps-[calc(var(--chat-gutter)*3/16)] py-1.25`, each `li h-[8px] flex items-center > span block h-[2px] rounded-full w-[calc(var(--chat-gutter)*3/8+2px)]`; active `bg-alpha-8`, inactive `scale-x-[calc(9/14)] bg-alpha-3`, `duration-base`. Hover/focus popover: `rounded-lg w-max min-w-[232px] max-w-[320px] max-h-full overflow-y-auto py-sm`, rows with "Loading earlier messages…" / "Couldn't load earlier messages". `--chat-gutter` = clamp(16px,(100cqw - measure - 16px)*.4+16px,32px). aria "Session chapters". Chapters come from mark_chapter and user "Pin as chapter".
Scroll: pin-to-bottom store; stays pinned within 2px of bottom; wheel/touch/pointer sets user-moved. Unread line `data-unread-line` with count + goToLine. Catalogue: "↓ Latest", "Jump to last message", "Jump to previous prompt", "Jump to next prompt". No dedicated floating button found in code.
Working timer: see section 2 (turn status row at the tail, "Working…" + timer).

## 6. View modes
`ru=["focus","normal","thinking","verbose"]` (`ion/c03935b01-XD2nN3ye.js`); thinking falls back to normal if unavailable; storage `epitaxy.transcriptMode`; setting `code_default_transcript_view`; cycle action `cycleTranscriptMode`; `/focus [on|off]`.
- Normal: tool-run summary rows (collapsed), text, no thinking.
- Thinking: + "Thought process" blocks (`showThinking`).
- Verbose (`kC()`): thinking open by default, `expandPrompts`, `showRawPayloads`, `verboseToolBodies`.
- Focus: hides tool runs and narration text (`narration===true`); shows only each turn's closing reply (`closingsOf`, `focusClosing`) plus a files-edited summary card (`focusEditsCard`). Exact filter code not fully traced.
Toasts: "Switched to Normal/Thinking/Verbose view"; switching thinking mid-session: "Change thinking mode?".

## 7. Mismatches vs `audit/ours/main_now.png` and Swift code
Swift refs: `MessageListView.swift` (1325 lines), `MarkdownRenderer.swift`.
1. User bubble: ours `RoundedRectangle(cornerRadius: 15)`, padding 16x10, `maxWidth: 540` (lines ~794-805); original radius 12, pad 16x12, width = 85% of column and hugging content. Screenshot shows a larger, wider card.
2. Queued state absent: no "Send now" action row, receipts or composer hint "⌘⏎ to send now".
3. Todo card: ours cornerRadius 12, padding 16x14 (lines ~839-846), unfilled circles; original uses filled check for completed, DotsCircle for in-progress, dashed circle for pending, `gap-xs` rows ~33.7pt pitch, in-progress primary (not bold).
4. Compaction/working row: no 4-dot orange 2x2 spinner, no "Compacting session… · Usually 1–2 minutes" wait words, no timer format "1m 3s".
5. Minimap ticks: ours uses longer 2-step dashes; original 2px-high bars, width gutter*3/8+2, 8px pitch, inactive scaled 9/14 at alpha-3, active alpha-8; ticks must come from chapters (mark_chapter / pinned), with hover popover list.
6. Summary rows: verify verbs/order/folding ("and N more actions"), "(N failed)" suffix, "finished a background command", and trailing image thumbnail chips; ours shows "Ran 11 commands, read ...png" style which matches the format but folding at >=5 parts is needed.
7. Thought process: ours labels "Thinking"/"Thought process" (line 528) - OK, but must only render in Thinking/Verbose modes and add "Copy as quote" action.
8. Missing rows: "Session moved to" card (cwdMoves from desktop meta), API retry text, interrupted rows, compaction done rows with token counts.
9. Column: ours `maxWidth 740` + horizontal padding 36 (lines 653-657) vs original measure 56rem (896px) with 4px assistant inset and data-transcript-width s/m/l.
10. Hover bar: verify order copy, fork, pin, read aloud, then relative timestamp "Just now".

## 8. Fixed-height blocks and details (2026-12-03)

Complaint: thinking and command output were printed in full, Claude.app shows fixed-size boxes with an inner scroll. Sources: `ion/cb6930dae-CYF6dUO1.js` (tool bodies), `ion/shared-36-IXiEXHIE.js` (Step row), `ion/c6a992d55-OVvlmLUa.css` (utilities), `ion/ca194e357-CEueM1f5.js` and `ion/cf09e520e-B_kvNYUC.js` (thinking item and its markdown).

### 8.1 Clamp component `Z` (cb6930dae)
`function Z({label,className,dir,style,clamp,slot,children})`: `<div role="group" tabIndex=0 aria-label=label|"Tool output" className=cn(clamp,className)>`. Default `clamp = "max-h-[400px] overflow-y-auto"`; `clamp={false}` turns it off. Constants: `bS = "max-h-[calc(var(--cds-leading-code)*10.5)] overflow-y-auto"`, `xS = "whitespace-pre-wrap break-words"`.

| Block | slot | clamp | text classes |
|---|---|---|---|
| Bash command (`zS`) | bash-command | `bS` = 10.5 code lines (17.88px each = 187.8px) | `text-code` |
| Bash output (`KS`) | bash | default 400px | `xS` + `text-secondary` (`text-danger` on error) |
| Bash error text (`QS`) | bash | default 400px | `xS text-danger` |
| Tool call input (`iC`) | details-input | `max-h-40` (160px) | `text-code` |
| Tool call details | details / found-scope | default / `max-h-20` | |
| Hook reason (`LS`: >300 chars or >10 lines) | hook-reason | `bS` + `scroll-fade-y scroll-fade-size-3` | |
| Owned tool body | owned-tool-body | `bS` | |
| Code card body (`ES`) | code | default 400px | `epitaxy-code-card rounded-lg overflow-clip` |
| Diff (`FC`) | | `max-h-[200px] overflow-y-auto` | |

Output height helpers (`TS`, `wS`): `min(lines * lineHeight, 400)`, used to reserve height before the code card paints.

### 8.2 Card around a tool (`Q`, `DS`, `kS`)
`kS = "epitaxy-code-size gap-md text-code"`. `Q({standalone})`: row `relative flex w-full px-md py-sm` inside `DS` = `shadow-[inset_0_0_0_1px_var(--cds-border)] rounded-lg flex flex-col` (no fill). Header line `flex items-center px-md py-sm` with label "Bash" `flex-1 text-body text-secondary` and the copy action. Tokens: `px-md` 11.29px, `py-sm` 7.53px, `gap-md` 11.29px, `rounded-lg` 8px, `text-code` 12.24px / 17.88px mono (`--cds-font-mono` SF Mono first), `text-body` 13.18px / 18.82px.

### 8.3 Scroll fade (`.scroll-fade-y`, `.scroll-fade-size-3`)
`--cds-scroll-fade-size: calc(var(--spacing)*3)` = 12px. Vertical mask `linear-gradient(to bottom, transparent, #0d at .15*top, #26 at .3, #4d at .45, #80 at .6, #b3 at .75, #d9 at .87, #000 at top, #000 until 100%-bottom, mirrored back to transparent)`. `top` and `bottom` come from the scroll timeline: top fade is 0 at scrollTop 0 and grows to 12px, bottom fade is 0 at the end. So a block that does not overflow shows no fade at all.

### 8.4 Thinking ("Thought process")
Item `Ic` (ca194e357) and `ys` (live/streamed) render `At.Step` (= `ml.Step`). Streaming: `state:"busy"`, label is the last summary or "Thinking…" with shimmer. Detail body goes through `dJ` (shared-36): `flex min-w-0 items-start gap-xs font-sans text-body font-normal text-secondary not-italic`, spacing `row` = `pt-xs`, content is markdown with `typography:"inherit"` (so 13.18px secondary, not prose size), `whitespace-pre-wrap break-words`. Panel: `ps-[var(--cds-assistant-message-text-inset,0px)]` (4px) with `h-auto overflow-visible transition-none`; no left rail. Actions slot ("Copy as quote") is `h-[1lh]` and reveals on hover (`Wq.step`: opacity-0 -> `group-hover/step:opacity-100`).
NOT FOUND: a max-height on the thinking detail itself in this bundle version. The Step panel is `overflow-visible`. The clone applies the shared text-block clamp (400px, scroll-fade, stick to bottom while live) because the owner asked for a fixed-height thinking box; if a screenshot of Claude.app shows otherwise, change only `ClaudeClamp.output` at the thinking call site.

### 8.5 Step row (`pJ`/`xJ`)
Row: `group/step flex min-w-0 gap-xs text-start font-sans text-body font-normal`, `px-xs`, `ms-[calc(inset - outset-x)]`, hover affordance chevron `DisclosureCaret size xs` (`inline-flex h-[1lh] items-center text-secondary`). Focus ring `inset 0 0 0 1px var(--cds-fill-accent)`, radius `--cds-row-radius`. Open run of steps in a card: `flex flex-col divide-y overflow-y-clip rounded-card shadow-card-ring`, cells `px-md py-sm`; `rounded-card` = radius + 4px = 12px.

### 8.6 Implemented in Swift
- `ClampedScroll.swift`: `ClaudeClampedScroll` (max height, eased fade mask driven by scroll offset, `defaultScrollAnchor(.bottom)` incl. `.sizeChanges` for stick-to-bottom while streaming) and `ClaudeClamp` constants (`output` 400, `command` 10.5 code lines, `input` 160, `fadeSize` 12).
- `MessageListView.swift` `expandedStepCard`: thinking uses `.body` (was footnote), clamped; tool card uses `px-md py-sm`, `rounded-lg`, 1px `--cds-border` ring, no fill, `text-body` name, `text-code` command (10.5 lines) and output (400px); removed the 2px left rail; sub-agent card prompt/result clamped; truncation raised from 800-1800 chars to 20000 since the clamp scrolls.

### 8.7 Later (not done)
- Cell-card grouping of an open run (`divide-y` card, 8.5).
- Copy buttons in the card header and "Copy as quote" for thinking.
- Markdown rendering of thinking text (Claude renders it as markdown with inherit typography).
- Exit-code / "No output" / "Showing the first N of M" lines (`KS`, `GS`) and the background states (`WS`).
- Expanded-step diff card styling (`ES`, `epitaxy-code-card`) and the 200px diff clamp.
- Visual check against Claude.app on screen (window was not reachable in this session).

## 9. Transcript completion (2026-12-03, second pass)

Evidence is bundle `ion/` files named below; all behaviour here was read from code, the expanded states were not compared with a live Claude.app window.

### 9.1 User text and HTML comments (root cause)
`<!-- reply 1 -->` is not stray text: it is the composer protocol (`ion/c4d199b75` `L`, `V`, `et`, `K`). Quote-reply sends `<!-- reply N -->\n> quote\n\ncomment`, repeated as `<!-- reply -->`; attached context is `<!-- attach: label | tab:id -->\n> text`. Claude.app parses these into quotes and chips and never prints a marker. Clone: `UserPrompt.parse` (TranscriptText.swift) does the same (quotes get a 2 px rail and `footnote` secondary text, attachments are chips; visuals of the original card NOT TRACED). Every other comment goes through `HTMLComments.strip`, one rule for user and assistant text (fences and inline code kept), replacing two whole-line-only filters in MarkdownRenderer.
### 9.2 Grouping and wording
`ToolRunSummary` (ToolSteps.swift) implements 1.1 exactly: categories, verbs, "(N failed)", "tried to ...", single file name, fold into "and N more actions" at 5+ parts. An opened run is `ToolRunCard`: one card `rounded-card` (11.3 px), 1 px `--cds-border`, cells `px-md py-sm` divided by 1 px lines, each cell a step row (label `text-body`, hover chevron) that opens its body. Thinking opens by default in Thinking/Verbose.
### 9.3 Copy
`Kr` (`ion/c7c73e786`): ghost icon button, xs when compact, Copy -> Check for 1200 ms, tooltip "Copy"/"Copied". Labels from the bundle: "Copy command", "Copy output" (`ion/cb6930dae` `YS`, `XS`), "Copy code" (`ion/c19e90103`), "Copy as quote", "Copy message". `ClaudeCopyButton` reveals with the container's hover. Message menu strings found in `ion/ce461fba7`: "Copy message", "Copy message as Markdown", "Attach message as context", "Pin as chapter" (not wired).
### 9.4 Command footer (`KS`, `ZS`)
Order: "Exit code N" (danger if N != 0, else muted; the CLI puts it on the first line of an error result), "No output" (muted, `text-muted-as-secondary`), the text (danger only when an error without exit code), "Stopped" for an interrupted run. Saved-output lines (`GS`) and background states (`WS`) NOT done: the jsonl carries no saved-output record.
### 9.5 Diff clamp
Verified: `FC = max-h-[200px]` is only the "Too many changes to show as a diff" fallback (removed and added text shown separately, `IC`). The normal diff card is `Z` with the default 400 px clamp, which the clone uses; the fallback and its threshold are not implemented.
### 9.6 Notices
Daemon: `type:"system"` records become `ContentBlock::Notice{subtype,level,text,data}` (text from `content` / `error.formatted` / refusal explanation / hook errors, data pruned), the compaction summary user turn (`isCompactSummary`) is dropped, and the desktop session metadata `cwdMoves` are merged in by time ("Session moved to {dir}" + copy outcome, `ion/c1c1ec7b9` `t3`, `ion/c42b103f1`). Swift (`TranscriptNotice.make`) formats from data shape: compaction sizes (`ion/c80ec48f8` `yt`: saved / from tokens), retry counters ("Retrying (a/m)", "Still trying"), directory move, otherwise the CLI text. Consecutive notices of one subtype show once. Seen in data: stop_hook_summary (only with errors), api_error, compact_boundary, informational, local_command, model_refusal_*.
### 9.7 Selection pill
`Zo` (`ion/cc43287c9`) in the raised toolbar `Or`: "Ask in side chat" (the `/btw` command, `Nj` in shared-27), "Quote" (sends `<!-- reply -->`), a "Dictate a reply" microphone only when a dictation port is ready (clone has none, omitted). The transcript has no `::selection` rule (system highlight); the clone uses `--cds-bg-editor-selection`. Prose is an NSTextView per block (`SelectableProse`) so the settled selection is readable; a selection spans lines and paragraphs of one block, not across code blocks. Ask in side chat prefills the composer with `/btw` and the quote (AppState.askInSideChat).
### 9.8 Line height
`ClaudeType.lineSpacing` assumed a 1.2 natural line; it is now CSS line-height minus the font's real ascender+descender+leading, and markdown paragraphs use exact min/max line height. Measured on a 1.095 zoom window: prose pitch 46 px at 2x = 23.0 pt = 21 x 1.0954.
### 9.9 Resize
`MainWindowView.body` rebuilt every row on each layout pass; `FeedRowsCache` now rebuilds only when the transcript fingerprint changes. Scroll anchor is kept across width changes (`scrollPosition` top row, pinned bottom stays pinned). Bench hook `CLAUDE_NATIVE_TEST_RESIZE_BENCH`: 40 width steps on an 8.8 MB session, per step main-thread ms: cache off median 74.8 (p95 124.5); cache on median 41.7 and 28.5 in two runs; empty window floor 12.9.

## 10. Final foundation pass, lane 1 (2026-12-03)

Fixed (source in brackets, checked on fixture sessions with `t.sh snap`):
- User bubble [`ion/c6a992d55` `[data-cds=UserMessage]`]: radius `--cds-message-bubble-radius` = card radius 11.3, pad `--cds-pad-lg` x `--cds-pad-md`, `fit-content` up to 85% of the column (`UserBubbleMeasure` layout), plain `--cds-bg-user-message`; the ring and shadow exist in the CSS only for tinted bubbles, so they were removed.
- Todo list [`ion/cb6930dae` `$f`, `ion/c3a6295ec` `Hn`]: Check / DotsCircle / Placeholder marks, primary text only while in progress, completed struck through and secondary, `gap-xs py-xs`, card ring like a tool run.
- Column [`ion/cd19fedd2` `transcriptWidth`, `ion/c6a992d55`]: Settings > Code "Transcript width" Narrow 768 / Medium 960 / Wide 1280 (default Narrow), `--chat-gutter` = clamp(16, (pane - measure - 16) * .4 + 16, 32). The 56rem measure belongs to the `wide` layout variant only. Assistant text inset 4 px.
- Chapter rail [`ion/cf74bc599` `uI`]: ticks come from chapter rows (`mark_chapter`), 2 px bars, 8 px pitch, active alpha-8, others alpha-3 at 9/14 width, hover list popover (232-320 wide). The old rail was turn-based and its active mark never moved.
- Working row [`ion/c1c1ec7b9`]: four-dot mark, "Working..." and the elapsed time from 2 s ("1m 3s"), at the feed tail while the turn runs.
- Interrupted request: the CLI's `[Request interrupted by user]` user line is now the row "You stopped Claude's response" [`ion/ce60b45fd` `w`], not a bubble.
- Relative time on the hover bar [`ion/c10f0af0c` `CLe`, `ion/shared-22` `Gm`]: "Just now", "{h}h {m}m ago", "today|yesterday at {time}", "{date} at {time}". Bar order copy, fork, reply, pin [`HX`].
Already right before this pass: Thought process modes and "Copy as quote", summary folding "and N more actions", compaction done row, session moved and API retry notices.
Left: live compaction row ("Compacting session... Usually 1-2 minutes", `ion/c1c1ec7b9` `h`/`He==="compacting"`) needs the CLI `system/status compacting` event forwarded by the daemon (session_mgr.rs, other lane); queued-message row under the bubble lives in the composer (`ComposerView` queue list), moving it into the feed is the composer lane's; "Pin as chapter" still pins the session.
Measured: scrollbench 300 x 40 on the 1.4 MB fixture, median 2.4-2.7, p95 8.4-9.4 ms (same as before). `rowcost` on the owner's 300-message tail: text rows 1-5 ms each, only inline widgets (web views) cost 58 ms, so there is no 15-30 ms text row to cut at the root; the earlier figure was tool-output bodies when opened (clamped, 400 px).

### 10.1 Follow-up (2026-12-03)
- Queued message [`Re` `ion/c81c42cdb`, receipts `dH`]: now a row in the feed under the last bubble (`QueuedMessageRow`): dimmed bubble, "Runs after this turn", edit in composer (withdraws it and puts the text in the draft), remove, "Send now" with the tooltip "Stops Claude's current step so it reads this message next."; the list in the composer was removed. The feed follows its growth unless the reader scrolled up.
- Live compaction [`ion/c1c1ec7b9`]: the daemon forwards the CLI's `system/status` (`compacting` or null) and `compact_boundary` as `DaemonEvent::CompactStatus` (session_mgr.rs, protocol.rs); `OpenTab.compactingSince` drives the row "Compacting session... · Usually 1-2 minutes (after 5 s) / Longer than usual (after 180 s) · timer". Checked by replaying the event with `t.sh compact on|off`; `t.sh queue <text>` adds a queued message to a /tmp test tab.
