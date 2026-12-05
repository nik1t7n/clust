# 04 - Sidebar, top bar, right panels, menus (reverse engineering)

Scope: Code tab of the Claude desktop app (Electron, React/Tailwind). Everything below is read from the extracted bundle, the Electron main bundle, on-disk metadata and the reference screenshots. Nothing under app/ or daemon/ was touched. No credential or token files were read.

Path shorthand used in sources:
- `ION` = `/var/folders/vj/wfty3f_x36d273_1djtprxc00000gn/T/re/claude-ion/extracted/assets/v1/` (renderer bundle)
- `MAIN` = `/var/folders/vj/wfty3f_x36d273_1djtprxc00000gn/T/re/claude-app/extracted/.vite/build/` (Electron main)
- `AS` = `~/Library/Application Support/Claude/`
- `REF` = `<repo>/reference/`

Screenshot scale. Reference PNGs are 3024x1964 for a 1512x982 pt screen (2x). The original window runs with `windowControlsZoomFactor = 1.2` (`AS/config.json`), so 1 CSS px = 1.2 pt = 2.4 device px. All CSS values below are in CSS px; multiply by 1.2 for SwiftUI points if the clone is meant to look pixel-identical to these shots (or use the CSS values directly if the clone applies its own 1.2 zoom). Measured: sidebar 573/2380 of the shot width = 364 pt = 304 css px (matches stored `sidebarWidth: 304`); row pitch 41 pt = 34 css (32 row + 2 stack gap); header 44 css.

---------------------------------------------------------------------------------------------------

## 1. Where sections, membership, order, pins, collapse state and nesting live

### 1.1 The key finding

The sidebar sections feature (the "Work", "Enterprise Projects" groups) is NOT stored in `claude-code-sessions/*/local_*.json`, and NOT in any Electron-main file. It is renderer state, persisted by Chromium localStorage (zustand `persist`) in:

```
AS/Local Storage/leveldb/          (LevelDB, snappy-compressed .ldb tables + .log WAL)
origin key prefix:  "_https://claude.ai\x00\x01<key>"
```

Evidence that main does not own it: the MCP tool descriptions in `MAIN/index.chunk-hCXm84wp.js` say `list_sections` "Fails while no app window has reported them yet" and `list_groups` "Fails while no app window is open" - main asks a renderer window for the state. The only on-disk copy is the localStorage leveldb. A stale-key `ccd-sync-pending:ccd/dframe-store` exists in the same DB (renderer to main sync marker).

Reading it read-only from the daemon: copy `Local Storage/leveldb/` to a temp dir first (Chromium holds a LOCK and appends to `.log`), then read `.ldb` tables (snappy blocks) and replay the `.log`. Newest sequence number wins per key. Value byte 0 is the Chromium localStorage encoding tag: `0x01` = latin1/utf8-safe, `0x00` = UTF-16LE (Cyrillic section names such as "Дневник" can appear in the `0x00` form, so handle both). I decoded the tables with a ~60-line python leveldb+snappy reader (`/private/tmp/claude-501/sp/ldb.py`); Rust crates `rusty-leveldb` or `rocksdb` (reads leveldb) plus `snap` do the same.

### 1.2 The keys that matter (all in that origin)

| localStorage key | content | notes |
|---|---|---|
| `dframe-store` | zustand persist: `{"state":{...},"version":1,"shared":2}` | the master sidebar store |
| `LSS-persisted.dframe-code-sections` | `{"value":{<scope>:{sections:[...],migratedFrom:1,prefsSeeded:true}},"tabId":"","timestamp":N}` | mirror of `state.codeSidebarByScope` (LSS = local-sync-storage wrapper) |
| `LSS-persisted.dframe-group-scopes` | `{"value":{<scope>:{groups,assignments,order,...}},...}` | mirror of `state.customGroupsByScope` |
| `LSS-persisted.dframe-local-slice` | `{"value":{"pinnedOrder":[...],"homeProjectsPinnedOrder":[]}}` | pins |
| `LSS-persisted.starred-local-code-sessions` | `{"value":["local_<uuid>",...]}` | legacy stars (also `isStarred` in session json, 8 files) |
| `epitaxy-unread-v1` | `{"state":{"unreadIds":["local_<uuid>",...]},"version":0}` | manual and computed unread flags |
| `epitaxy-awaiting-ack-v1` | `{"state":{"ackedAt":{"local_x":ms}},"version":0}` | acknowledged "needs input/failed" dots |
| `epitaxy.sessionRailSections` | right-panel fold state, see section 5 | |
| `persisted.epitaxy.sessionRailShown` | `{"state":{"shown":false,"shownOverScene":false},"version":1}` | env/activity panel visibility |
| `epitaxy-rail-context-body-px` | `{"full":560.9,"brief":0}` | context list body height |
| `epitaxy.railOutputs.v1`, `epitaxy.railNoConnectors.v1` | per-session cached counts | |
| `epitaxy.sidePaneStore.v1`, `epitaxy.terminalTabs.v1` | drawer tabs per session | section 5.4 |

`<scope>` = `"<accountUuid>/<orgUuid>"`, here `50f6b79b-0fd7-468a-a53b-a8ea0e77aa29/577ac55d-ad57-49b2-9202-4fcb6d1efcd5` (also `state.lastSidebarScopeKey`).

### 1.3 `dframe-store.state` (real values from this machine)

```json
{
  "collapsed": true,                       // sidebar hidden
  "sidebarWidth": 304,                     // clamped 200..420, default 288
  "lastKnownMode": "code",
  "pinnedOrder": ["code:local_76aac3c4-...", "code:local_a5c90c68-..."],
  "groupByByMode": {}, "sortByByMode": {},
  "recentsTypeFilter": "all", "recentsStatusFilter": "active",
  "recentsScheduledFilter": "shown", "routinesSidebarPlacement": "inline",
  "interfaceFont": "anthropic",
  "collapsedGroups": ["recents", "project-owner/test-web"],   // header folds
  "openedGroups": [],
  "collapsedFamilies": ["code:local_08024bf0-...", "open:code:local_f61d767b-...", ...], // parent rows folded
  "customGroupsByScope": { "<scope>": { ...see 1.5 } },
  "codeSidebarByScope":  { "<scope>": { "sections": [ ...see 1.4 ] } },
  "lastSidebarScopeKey": "<scope>"
}
```
Sources: persist/partialize at `ION/shared-1-CG879od8.js` @341060 (`partialize:e=>({collapsed,sidebarWidth,lastKnownMode,pinnedOrder,...})`); width clamp `var sR={MIN:200,MAX:420,DEFAULT:288};function cR(e){return Math.min(sR.MAX,Math.max(sR.MIN,e))}` @~314700; actions `toggleGroupCollapsed`, `setFamiliesCollapsed`, `assignToCustomGroup` @332400-334600.

Keys are session ids with a type prefix: `code:local_<uuid>` (code session). Family folds use the same id; the `open:` prefix variant is the same fold for the "opened" pane copy (`fx()` helper in `ION/shared-46-TtDJ89w3.js` @250400).

### 1.4 Sections: `codeSidebarByScope[scope].sections[]`

Real data:
```json
{"id":"pinned","kind":"pinned","v":2,"name":"","order":0,"sortBy":"recency","ascending":false,
 "show":{"metadata":false,"emptyGroups":false,"sideChats":false,"slack":true},"collapsed":false,"shown":true}
{"id":"routines","kind":"routines","order":1,"collapsed":true,"shown":false, ...}
{"id":"cg-2337e812-88c2-49c0-ac55-30146a764fcf","kind":"manual","name":"Work","order":2,
 "sortBy":"recency","ascending":false,"collapsed":false,"shown":true,"members":[]}
{"id":"cg-dfae5045-...","kind":"manual","name":"Enterprise Projects","order":3,...}
{"id":"cg-4c67fea1-...","kind":"manual","name":"PERSONAL","order":4,...}
{"id":"cg-c1602450-...","kind":"manual","name":"Lucky Socks Manufacturing","order":5,...}
{"id":"sessions","kind":"sessions","order":6,...}      // headed "Recents" or by its group_by
```
- Render order = ascending `order`. Built-ins have `name:""` (the app supplies "Pinned"/"Recents"/"Scheduled" labels). Pinned has NO visible header in the screenshot (`REF/sidebar/open_*.png`: top five rows are pinned, each with a leading `</>` glyph).
- `kind`: `pinned | routines | manual | sessions` (`list_sections` description, `MAIN/index.chunk-hCXm84wp.js`, `ly=`...). `shown:false` hides a section (Group and sort > Show). `collapsed` is the header fold. `show.emptyGroups:false` hides empty manual sections.
- `members` is always `[]` here; membership is NOT in this array, see 1.5.
- Section view fields: `sortBy` in `recency | alpha | created`, `ascending`; a section whose rows were dragged reports `sortBy:"user_order"` (`var Y="user_order"` in `ION/c4cf0164c-CF7__l3l.js` @4405). Manual-section default is `recency` descending.

### 1.5 Membership, order and nesting overrides: `customGroupsByScope[scope]`

```json
{"groups":[{"id":"cg-2337e812-...","name":"Work","mode":"code"}, ...],
 "assignments":{"code:local_a5c90c68-...":"cg-2337e812-...", ...},      // session -> section id
 "order":{"cg-2337e812-...":["code:local_a5c90c68-...","code:local_29e90e3f-...", ...]}, // dragged order per section
 "filedApart":[ "code:local_..." ]                                       // optional: sessions filed away from their parent
}
```
Sources: `ION/shared-37-BYb4cB3t.js` @56200 (`Ul()` builds `groupOf` from `assignments` keys that start with `code:` and whose group exists; `Vl()` reads `filedApart`), `assignToCustomGroup` @334600 (writes `assignments[key]`, moves the id between `order[oldGroup]` and `order[newGroup]`). New section ids are `cg-<uuid>` (`addCustomGroup`, @333100). Name limit 1-200 chars, batch move limit 100 (`Uv=200, Wv=100` in MAIN).

Rule: a nested child lives in its parent's section ("A nested session would leave its own section and go back under its parent", `ION/c4cf0164c`), so only top-level rows carry an `assignments` entry unless the child is in `filedApart`.

### 1.6 Pins

`dframe-store.state.pinnedOrder` (also mirrored as `dframe-local-slice`): ordered array of `code:<sessionId>`. The Pinned section lists exactly these (plus their nested children), in array order, above all other sections. Filing a pinned session into a section unpins it (MAIN description of `move_sessions`). A pinned session is excluded from auto-archive (`set_pinned` description). Menu shortcut `P`.

### 1.7 Unread / status

`epitaxy-unread-v1.state.unreadIds` = manual "Mark as unread" plus computed unread-after-turn. Dot semantic = function `FX`/`RX` and map `IX={error:"error",blocked:"awaiting",working:"running",unread:"ready",idle:"idle"}` (`ION/shared-47-Dg2deUk6.js` @338100-339900) + CSS `.status-dot` (`ION/shared-styles-CIGh7RfD.css`):

| status | dot kind | look | tooltip (`DV`/`jX`) |
|---|---|---|---|
| working | running | 6x6 circle, `--cds-solid-muted` (gray), opacity blink .3-1, 1.2s ease-in-out infinite | "Running" |
| blocked (needs input or permission) | awaiting | 6x6 circle `--cds-fill-warning` (amber/orange) | "Awaiting input" / "Awaiting answer" |
| unread (finished turn not yet seen) | ready | 6x6 circle `--cds-fill-accent` (blue) | "Unread response" |
| error / failed | error | `--cds-fill-danger` (red) | error text |
| idle | none | no dot | |
| clay (brand spark) | clay | `--cds-clay` #d97757, 3s pulse, used by the in-session activity mark, not the list | |

Desktop-side inputs in `local_*.json`: `postTurnSummary.status_category` (`completed | blocked | review_ready`; counts in this profile: completed ~40, blocked ~17, review_ready 4), `interruptedAwaitingPerson`, `error/errorAt/errorCategory` (error shows only if `errorAt` < 7 days old, `lX` in `ION/shared-19-WLS-hbwS.js` @298900), live process state (`isRunning`, `pendingToolPermissions` => requires_action). While a session works, its unread dot is held back until the turn ends. "Mark as completed" acknowledges needs-input/failed (`epitaxy-awaiting-ack-v1`). Orange dots in the reference shot = blocked; gray = running; blue = unread; none = idle/completed.

Amber/red warning triangle (icon `Warning`, `ION/shared-45-DZgApD8U.js` @240700, map `yB/bB/xB`): an error-state decoration at the row end. Mapping by error category: `rate_limit` -> `UsageGaugeHigh` (red), `network_error|bridge_offline|bridge_computer_unreachable|bridge_host_exit|session_host_waiting` -> `CloudSlash` (secondary), any other error -> `Warning` (class `text-danger`, rendered amber/red). Info -> `Info`, waiting -> `Clock`. Tooltip is the error title. In the shot, "AI-ACCOUNTANT" shows it.

### 1.8 PR glyph + number (purple fork-looking icon with a count)

Component `CX` in `ION/shared-47-Dg2deUk6.js` @336300:
```
<span data-pr-glyph={state} class="flex h-[var(--df-row-ctl)] min-w-[var(--df-row-ctl)] items-center justify-end gap-0.5 ... text-footnote text-secondary">
  <PrIcon state size=16/> {entries.length>1 && <span class="tabular-nums">{entries.length}</span>}
</span>
```
- It is NOT a fork icon. It is the git "merged" glyph `GitMergedSimple`. Number = how many PRs the session (including its rolled-up family) touched; shown only when more than 1. Hover opens a preview card listing each PR (`#number`, title, +adds -dels, CI state, repo), `bX/mX`.
- The state shown is the single most important state among all PRs, by priority table `CB` (lowest wins; `ION/shared-45-DZgApD8U.js` @241300):
  `conflicting 0 < changesRequested 1 < open 2 < approved 3 < draft 4 < queued 5 < merged 6 < closed 7 < none 8`. Derived per PR by `SB(state, reviewDecision, conflicting)`.
- Icon + colour per state (`Jz` map and `gE` in `ION/cef2c69fb-CWCLzogQ.js` @142500):

| state | icon name | colour class (token) |
|---|---|---|
| open | GitPullRequest | `text-git-added` (green) |
| approved | CheckCircle | text-git-added (green) |
| changesRequested | XCircle | `text-git-closed` (red) |
| conflicting | GitMergeConflict | `text-git-conflicting` |
| draft | GitPullRequestDraft | `text-git-draft` (gray) |
| queued | GitMergeQueue | `text-git-modified` |
| merged | GitMergedSimple | `text-git-merged` (purple) |
| closed | GitPullRequestClosed | text-git-closed (red) |

- Data: `local_*.json.prs[]` = `{prNumber,repo,host,provider,url,branch,state:"OPEN|MERGED|CLOSED|DRAFT",own,baseRef,autoFix?}`. Verified against the reference: project A has 17 MERGED -> purple glyph + "17"; project B 2 MERGED + 1 OPEN -> green + "3"; project C 6 MERGED -> purple + "6". Note `prs` is re-polled live from GitHub (state can differ from the file); refresh interval 25 s to 5 min while tools are active (`lB` in shared-45).
- Position: trailing slot of the row, vertically centred, `min-width = row-ctl (24px)`. On hover/focus/menu-open it fades out and the "•••" button takes its place.

### 1.9 Nesting (parent/child) rule

Function `Wl(e,t)` `ION/shared-37-BYb4cB3t.js` @56800 (+ `KN` in `ION/c5da7eb42-c0Esh43s.js` @158200):
```
if (s.lineageDetached) -> top level
parent = s.lineage (valid sessionId, kind in {side_session,hand_off,suggested_task,fork}, initiator claude|user)
       ?? (s.spawnedFrom?.sideSession ? {id: spawnedFrom.sessionId, kind:"side_session"})
       ?? (s.forkedFromSessionId ? {id: forkedFromSessionId, kind:"fork"})
if spawnedFrom.userFork === true -> no nesting
```
Only `side_session` and `hand_off` kinds render as nested rows (`Nl`). The child is nested only if the parent exists in the visible list; archived parents are skipped (walks up to 32 levels, `Pl`). Manual overrides: menu "Detach to top level" (sets `lineageDetached` / filedApart), submenu "Move under..." (`move_under`, sets `displayParentSessionId`). Verified against the reference: AI CFO DICT -> AI CFO DEMO -> MERIDIAN LABS; DICT also parents MERIDIAN IDENTICS, Универсальная телеметрия, AI-ACCOUNTANT, RP CFO, KNOW-HOW KB.

Fold state: `collapsedFamilies` contains the parent id when its children are hidden. Chevron is shown right after the title only on parents (right `>` collapsed, down `v` expanded). Hidden-children summary strings: "{n} nested", "{n} need input", "{n} failed", "{n} unread", "{n} working" (`$L` in `ION/shared-47` @198900). A parent with hidden children that need input gets the awaiting dot on itself.

### 1.10 Ordering

Within a section (and for the built-in Recents): `sortBy:"recency"`, `ascending:false` => newest first. Recency timestamp = `lastActivityAt` snapped to the minute and bounded by the last turn edge: `max(a - a%60000, min(lastTurnEdgeAt, a))` (`oX` in `ION/shared-19-WLS-hbwS.js` @299000). Nested families: recency uses the "best member" (the family sorts by its newest descendant); alpha/created sort by the parent only (`UJ={recency:"best-member",alpha:"parent",created:"parent"}`, `ION/shared-46` @308900). `alpha` compares titles; `created` uses `createdAt`. When the user dragged rows (`order[sectionId]` exists and `orderedGroups` includes it) the section reports `sortBy:"user_order"` and follows `order[]`. Pinned section follows `pinnedOrder`. Group-by options for the Recents section: `date|state|project|environment|none|custom`; status filter `active|archived|all` (default active: archived sessions are hidden; they show on the Sessions page).

### 1.11 Session json fields the sidebar reads (`AS/claude-code-sessions/<acct>/<org>/local_<uuid>.json`)

Directory also has: `archived-sessions.idx` = `{"v":1,"archived":["local_...",...]}` and tombstones `deleted_<uuid>` (file containing a unix-ms timestamp, e.g. `1794635732461`) for hard-deleted sessions; `backlog/` dir.

Relevant keys (counts over 149 files): `sessionId, cliSessionId, cwd, originCwd, title, titleSource ("user"|"tool"), titleSetAtMs, previousTitles, createdAt, lastActivityAt, lastTurnEdgeAt, lastFocusedAt, isArchived, archiveSetAtMs, isStarred, model, effort, permissionMode, prs[], branch/sourceBranch, worktreeName/worktreePath, spawnedFrom{sessionId,taskId,title,sideSession,sharedFolder,name,userFork?,deletedParent?}, forkedFromSessionId, lineage?, lineageDetached, postTurnSummary{status_category,status_detail,needs_action}, turnWrapUp, lastTurnReport, error/errorAt/errorCategory, scheduledTaskId, recordKind ("ccd"), completedTurns, publishedArtifacts, envScopeId`.

---------------------------------------------------------------------------------------------------

## 2. Sidebar geometry

Tokens (CSS px; `--cds-rem-scale` = 1 by default). Source: `.dframe-root,.df-sidebar-geometry{...}` in `ION/shared-styles-CIGh7RfD.css`:

| token | value | meaning |
|---|---|---|
| `--df-sidebar-width` | 288 default, user value 200..420 (stored 304) | resizable by dragging the right edge ("Resize sidebar"); committed by `commitSidebarWidth` |
| `--df-sidebar-left` | 8 px | outer inset: the sidebar floats 8 px from the window edge in the default (non-wco) layout; in the mac shot it is flush (0) |
| `--df-row-h` | 32 px (`2rem`) | session/nav row height |
| `--df-row-px` | 2 px | row leading padding |
| `--df-row-gap` | 4 px in the dframe root, 8 px inside `.df-sidebar-geometry` | gap between leading slot, title, trailing |
| `--df-row-stack-gap` | 2 px | vertical gap between rows (`gap-px pt-px` in the nest container) |
| `--df-row-ctl` | 24 px (`1.5rem`) | "•••" button / PR glyph slot size |
| `--df-row-font` | 14 px (`.875rem`) | row title |
| `--df-group-font` | 13 px (`.8125rem`) | section header |
| `--df-icon-size` | 20 px | leading glyph |
| `--df-leading-slot` | 28 px | leading slot width |
| `--df-group-pt` | 16 px | top padding above a section header |
| `--df-radius-pill` | 8 px | row corner radius |
| `--df-footer-btn-size` | 32 px; `--df-footer-gap` 6 px | footer account button |
| `--df-header-h` / chrome bar | 44 px (`--df-chrome-bar-height:44px` when `data-wco`) | top bar height, same for sidebar header and main title bar |
| `--df-row-indent` | per nesting: `calc(var(--df-nest-base) + 20px)` for level 1, `+40px` level 2; i.e. 20 px per level | |
| `--df-iconless-pad` | `calc(2px + .375rem)` = 8 px | left pad when the row has no leading icon |
| `--df-traffic-light-spacer` | 74 px | space reserved for traffic lights |
| narrow viewport | `max-width: max(700, sidebarWidth+330-1)` px collapses the sidebar into an overlay | `lR()` in shared-1 @314900 |

Measured from the reference shot (pt, then css):
- Rows: pitch 41 pt (34 css). Text x of a top-level row in a section = 34 disp -> 12 pt after the row's left edge; level-1 child text +20 css, level-2 +40 css (verified: x 34 -> 72 -> 110 in the 2380px preview).
- Pinned rows (top block) have a leading `</>` code glyph in a 28 px leading slot; section rows have no leading slot and start at `--df-iconless-pad`.
- Section header: label 13 px, `text-secondary`, chevron right after the label (`v` expanded `>` collapsed), 16 px top padding, ~24 px content; click toggles `collapsed` (`dframe-code-sections[].collapsed`).
- Selected row: filled `--df-selected` rounded 8; hover: `--df-hover` = `--cds-alpha-1` (a 4-6% white overlay in dark mode). Classes: `hit-row group flex h-[var(--df-row-h)] items-center gap-1 rounded-[var(--df-radius-pill)] ps-[var(--df-row-px)] hover:bg-[var(--df-hover)] focus-within:bg-[var(--df-hover)] data-[selected=focused]:bg-[var(--df-selected)] data-[selected=focused]:text-primary` (`ION/index-Ca4ahb0r.js` @984000, nav row `vnn`/`xnn`). Selected-but-unfocused uses the lighter selected token. Text is `text-primary`, size 14.
- "•••" button: 24x24 ghost icon button at the row end (inset `(row-h - row-ctl)/2` = 4 px), `opacity-0 pointer-events-none`, becomes visible on `group-hover`, `group-focus-within`, `data-menu-open=true`; end marks (PR glyph, status dot, warning) get `group-hover:opacity-0` so they swap. The row title right padding grows by `row-ctl + spacing` when a decoration or the button is present, so titles truncate with an ellipsis at the decoration (see "ведущий плана дан..." in the shot).
- Decoration order (trailing, right to left in the shot): status dot / warning triangle at the far right, PR glyph (+count) to its left; the hover "•••" overlays both.
- Scroll area bottom has a hairline separator; footer is 44 px with the account button: avatar circle (orange "N", 24 px), name "Ada" + dim " · Ultra", trailing chevron `v` (opens account menu). Footer button is 32 px high with `--df-radius-pill`.
- Sidebar background is a translucent material (`--df-sidebar-bg`, tint share 0-90%, `--df-sidebar-tint-mixed`), so absolute colours vary with the wallpaper; use tokens: bg `--cds-surface-2/3` mixed, text `--cds-text-primary/secondary`, hover `--cds-alpha-1`, divider `--cds-alpha-2`.

Header row (44 px, buttons 28x28, radius 8, 4 px gaps; reference `REF/sidebar/open_*.png`):
| item | icon | tooltip | shortcut / source |
|---|---|---|---|
| sidebar toggle | panel-left | "Hide sidebar" / "Show sidebar" (strings exist) | Cmd B (`toggle_sidebar` key `b`, `ION/shared-19-WLS-hbwS.js` @90700; Electron menu "Show/Hide Sidebar" accelerator `CmdOrCtrl+B`, MAIN `index.chunk-BAf5mqql.js`) |
| back | chevron-left | "Back" | action `back` (Go menu; chord not captured, likely Cmd [) |
| forward | chevron-right | "Forward" | action `forward` |
| surface switcher | segmented control on the right: [chat-with-magnifier] [</> code] | not captured | next/prev sidebar tab = `chorus_surface_next/prev` actions; selected mode persisted in `LSS-sidebar-selected-mode` (= "epitaxy" for Code) and `state.lastKnownMode` |
| new session | (not in the 1.2x header of the original; "New session" is a row/Cmd N) | "New session" | Electron File menu accelerator `CmdOrCtrl+N`; "Search or start a session" = Cmd K |
The segmented control is a rounded pill group (`bg alpha-1`, active item `alpha-2` + 1px border, 28 px high, icons 20 px). In the original the search/compose buttons are not in the sidebar header (ours has extra search and compose icons at 26 px: mismatch).

---------------------------------------------------------------------------------------------------

## 3. Top bar (main pane title row)

Height 44 css (`--df-header-h`), sits over the main column; a 1px hairline (`alpha-2`) under it. In the collapsed-sidebar layout the sidebar toggle, back and forward move into this bar (see `REF/states/hover_sidebar_btn_*`: toggle at x=24..48pt, back, forward, then the title).

Left: title text (session title, 16 px? measured ~15 css semibold... ratio of the shot: cap height 15 pt -> 14 css medium) + a small `v` dropdown caret. Click opens the session menu. Same component as the sidebar context menu (`ION/ce4f4374c-DE0itbV3.js`, `Dr/Un/Gn/Kn/qn`), with menu groups rendered in this order (`lt({groups:{open,edit,organize,settings,machine,staff,panes,remove}})`, @26300):

1. open: `Open PR` (shortcut G, only when a PR exists) / `Go to routine` or `Go to scheduled task` / `Open in >`
2. edit: `Pin|Unpin` (P), `Mark as unread|read` (U) or `Mark as completed` (U), `Rename` (R, not for archived/shared), `Fork` (F), `Show nested sessions|Hide nested sessions`; then (shared sessions only) `Share`, `Copy link` (C), `Export` (E), `Send feedback`
3. organize: `Move to section >` (or "Move to project/folder" in other layouts), `Move under >`, `Detach to top level` (G)
4. settings: `Transcript view >` (radio items: Normal, Thinking, Verbose + a separator row to reset to default; Ctrl+O cycles), `Output style >` (radio list + `New style...`), `Edit cloud environment`
5. machine: `Continue in cloud`, `Pause session`, `Keep computer awake` (switch, `menuitemcheckbox`)
6. panes (title menu only): add-pane entries and submenus
7. remove: `Archive` (A) / `Unarchive` (A) / `Unarchiving...`, `Delete` (D, danger red)

Title dropdown shows groups 1,2(partial),4,5,7 for the current session; the right-click sidebar menu shows 1-5,7 (see section 4). Submenu `Open in >` (`Cn`/`vn`, @14000): entries `Finder` (macOS; "Explorer" on Windows, "File manager" on Linux), installed editors (dynamic, one per detected IDE/terminal), `Split view`, `New window`, `Terminal`, `Desktop app`. (The reference captures `title_*_submenu` did not contain the menu; these item lists come from the bundle.)

Right cluster (3 icon buttons 28x28, 4 px gap, radius 8; `REF/states/hover_*`):
| button | icon | tooltip | shortcut |
|---|---|---|---|
| share | square-with-up-arrow | "Share" | no shortcut (opens share menu, `REF/menus/share_menu_*`) |
| activity panel (a.k.a. env rail / session rail) | list-with-bullets | "Activity panel" (the tooltip text; strings "Show session rail" / "Hide session rail" in cb) | Shift Cmd A (`toggleSessionRail`, `ION/c26b3c7cd-eSsueh7F.js` @3865) |
| side panel (drawer) | rounded rect with right bar | "Show side panel" / "Hide side panel" | Cmd . (tooltip shows the dot; accelerator `CmdOrCtrl+.`) |
Active state = `alpha-2` filled square behind the icon (activity button is pressed in the env shot). Tooltip: dark rounded 8 pill, 13 px text, shortcut keys right-aligned and dimmer, appears below the button after ~500 ms delay (`delay:500` in the `ae` tooltip, `ION/shared-45` @251900), right-aligned to the button.
When the drawer is open the right cluster changes: the drawer owns the far right with tabs and `expand` + `side panel` buttons (see 5.4); share and activity stay at the right edge of the chat column.

---------------------------------------------------------------------------------------------------

## 4. Session context menu (right-click and "•••")

Verbatim from the reference (`REF/menus/sidebar_context_menu_*`, a nested session that is a child) and the code in `ION/ce4f4374c-DE0itbV3.js` @23500-26300:

```
Open in                              >   (submenu)
-----------------------------------------
Pin                                  P
Mark as unread                       U      (Mark as read when unread; Mark as completed when it has a needs-input/failed dot, same U)
Rename                               R
Fork                                 F
Show nested sessions                        (only on parents; toggles "Hide nested sessions")
-----------------------------------------
Move to section                      >   (submenu: sections list, "Remove from <section>", "New section...")
Detach to top level                         (only for nested rows)
-----------------------------------------
Continue in cloud
Keep computer awake              [switch]
-----------------------------------------
Archive                              A
Delete                               D      (danger colour)
```
Style: popup min-width ~225 css (`min-w-[208px]` base), 12 px radius, item height 28, 8 px side padding, shortcut letters right-aligned in secondary colour, hotkeys work while the menu is open (`shortcut:"p"`, `"r"`, etc. - single keys). Disabled items show a reason tooltip (e.g. Mark as unread: "This session is still working or needs your input.").

What each does under the hood:
| item | effect |
|---|---|
| Pin / Unpin | `pinnedOrder` add/remove `code:<id>` in `dframe-store` (and `dframe-local-slice`); no session file change |
| Mark as unread / read | add/remove `<id>` in `epitaxy-unread-v1.state.unreadIds` |
| Mark as completed | writes `epitaxy-awaiting-ack-v1.state.ackedAt[id]=now`; clears needs-input/failed dot until the session needs attention again |
| Rename | inline edit in the row; IPC writes `title`, `titleSource:"user"`, `titleSetAtMs` and pushes the old one to `previousTitles` in `local_<id>.json` |
| Fork | creates a new local session whose json has `forkedFromSessionId=<id>` (and `spawnedFrom.userFork:true` when user initiated, so it is NOT nested) |
| Show/Hide nested sessions | `collapsedFamilies` add/remove `code:<id>` |
| Move to section | `customGroupsByScope[scope].assignments["code:<id>"]=<cg id>` and `order[...]`; "Remove from X" deletes the assignment |
| Detach to top level | marks the session `lineageDetached` (json) and/or adds to `filedApart` |
| Open in > | opens folder in Finder/editor/terminal, split view, new window, or the desktop app |
| Continue in cloud | moves the session to a cloud session (server-side) |
| Keep computer awake | per-session power-assertion toggle (stored in session settings, `keep_awake_on/off`) |
| Archive | `isArchived:true`, `archiveSetAtMs`; id appended to `archived-sessions.idx`; row leaves the sidebar (filter `active`) |
| Delete | removes `local_<id>.json` and writes tombstone file `deleted_<id>` (contains ms timestamp); confirm dialog first |

---------------------------------------------------------------------------------------------------

## 5. Right Environment (activity/session rail) panel and the Workspace drawer

### 5.1 Panel frame
Width 320 css (measured 603/2380 of shot = 383 pt / 1.2). Pinned under the 44 px bar, own vertical scroll, left edge hairline (`alpha-2`). Inner padding 16 css; row height 32; section separators are hairlines inset 16; section titles are 14 px `text-secondary` (the shot: "Environment", "Outputs", "Changes" plain, no chevron; "Context >" and "Connectors >" are collapsible, chevron right `>` collapsed and `v` expanded, trailing meta right-aligned).

Section ids and default order: `["environment","goal","settings","context","usage","flask","connectors","progress","outputs","pullRequests","servers","backgroundTasks"]` (`N=` in `ION/c030972c1-CUwXZ4MG.js` @~3600). Default collapsed ones: `connectors, context, usage, flask`. User state `epitaxy.sessionRailSections` = `{"state":{"foldsBySession":{"local_x":{"collapsed":["context"],"expanded":["connectors"]}},"startsOpen":{"backgroundTasks":true,"context":false,"connectors":true},"hidden":[],"order":[]},"version":0}`. Panel visibility `persisted.epitaxy.sessionRailShown.state.shown`. Drag handle (6-dot grip, top right of a hovered section header) reorders sections (`order`).

### 5.2 Environment section (shot `REF/panels/env_default_*`)
Rows (icon 20, gap 8, label 14 px primary): `This computer` (laptop icon; trailing "Save" underlined link = save as environment preset), working folder row `my-project . my-project...` (folder icon, truncating), branch row `exp/plan-one-step` (git-branch icon), additional folders `governor`, `Downloads` (folder icons), repo `owner/my-project` (repo icon), `Instructions` (note icon), `Memory` (brain icon, opens memory modal `REF/states/memory_modal_*`), `Remote Control` (monitor icon + switch right; the switch is amber when on). Hover: `alpha-1` rounded 8 over the whole row (`REF/states/hover_env_row_*`), cursor pointer; rows open popovers/pickers.

### 5.3 Context section (`env_context_expanded`)
Collapsed: `Context >` + right-aligned `42%` + a 40x6 pill meter with a coloured segment. Expanded (`Context v` + grip): headline `42% used` left, `167.3K / 400K` right; segmented stacked bar (height 4, radius 2: blue Messages, orange System tools, green Memory files, amber System prompt, gray rest); `Auto-compact at   400K v` (inline select); caption "Lower uses less of your limit. Claude summarizes older messages sooner."; legend rows (colour swatch 12x12 radius 3, name, tokens right, percent right): Messages 89.2K 22.3% (blue), System tools 28.9K 7.2% (orange), Memory files 14.7K 3.7% (green, underlined = clickable), System prompt 11.2K 2.8% (amber), MCP tools, Skills, MCP server instructions, Custom agents (gray swatches; underlined names are links), then a gap and `Autocompact buffer 33K 8.3%`, `Free space 199.6K 49.9%` (dim), `MCP tools (deferred)` (dim, `-` percent). Row names come from `ION/ce96f5751-DD_ZEvKc.js`: Organization instructions, Managed settings, System prompt, System tools, MCP tools, MCP server instructions, MCP tools (deferred), System tools (deferred), Custom agents, Memory files, Skills, Messages, Autocompact buffer, Compact buffer, Free space, Other, "Since last update". Row kinds `kind:"free"|"buffer"|"deferred"` (`ION/c094b416e-DmHuCpbg.js`). Body height persisted in `epitaxy-rail-context-body-px`.

### 5.4 Connectors / Outputs / Changes
- `Connectors >` + right "2 connected"; expanded lists connector rows with 20 px logo tiles (Google Drive, a custom server's letter tile), grip on the right. Empty state cached in `epitaxy.railNoConnectors.v1`.
- `Outputs` (no chevron): rows with type icon (artifact = overlapping squares, code `</>`, web globe), name, right-aligned kind label `Artifact` (secondary). Max 5 rows, then `Show more` link (secondary 14 px). Counts cached in `epitaxy.railOutputs.v1` (`{pages,files}`).
- `Changes`: row `<file icon> red-petrol... +94 -0` (green +, red -), right a split button `Create PR | v` (disabled style when none), second row with branch icon + PR/branch title and `...` more button.
- Hover on any row: `alpha-1` background, trailing action buttons appear.

### 5.5 Workspace drawer (side panel, Cmd .)
Layout from `REF/panels/drawer_*`: the drawer takes ~50% of the window (user-resizable; default split here 1196/2380 of shot). Its 44 px bar holds tabs and actions; tab = pill 32 high, radius 8, icon + text, selected has `alpha-2` fill + border; overflow `v` dropdown and `+` new tab (opens the launcher `drawer_launcher`: Changes, Files, Terminal, Browser, Artifact choices). Far right: `expand` (diagonal arrows, Shift Cmd `\`) and `side panel` toggle (Cmd .). Under the bar a 40 px sub-header (title with `v`, e.g. "Демо в айдентике Meridian v", or `main -> exp/plan-one-step v` for Changes, with search, outline-list and `...` icons). Changes tab: collapsible file header (`v <> launch.json .claude`, `+89`, circle status, open-externally arrow, `...`), diff body with 3 px green left rule and monospace line numbers 13 px. Tabs and shortcuts (defaults in `ION/c26b3c7cd-eSsueh7F.js`):
| action | shortcut |
|---|---|
| Toggle side panel | Cmd . |
| Toggle changes (diff) | Shift Cmd D |
| Toggle file list in changes/files | Shift Cmd Y |
| Toggle files | Shift Cmd F |
| Toggle browser | Shift Cmd B or Shift Cmd P |
| New browser tab | Cmd T |
| Toggle terminal | Cmd J or Ctrl ` |
| New terminal | Ctrl Shift ` |
| Next/prev terminal | Ctrl PageDown/Up |
| Close pane | Cmd \ |
| Expand/collapse pane | Shift Cmd \ |
| Go to file | Cmd P |
| Next/prev diff change | F7 / Shift F7 (Alt F5) |
| Next/prev PR comment | Alt F9 / Shift Alt F9 |
| Attach terminal selection as context | Shift Cmd L |
| Toggle side chat | Cmd ; |
| Toggle session/activity rail | Shift Cmd A |
| Reopen closed session | Shift Cmd T |
| Focus message box | Shift Cmd H |
| Open mode / model / effort menu | Shift Cmd M / Shift Cmd I / Shift Cmd E |
| Toggle fast mode | Alt Cmd F |
| Transcript view cycle | Ctrl O |
| Background tasks | Ctrl B |
| Select element / annotate in browser | Shift Cmd S / Shift Cmd X |
| Command palette | Cmd K; Search Shift Cmd K; Settings Cmd ,; Keyboard shortcuts Cmd /; Toggle sidebar Cmd B; Close tab/pane/session Cmd W; Switch recents Ctrl Tab / Ctrl Shift Tab / Ctrl Q; Stop response Esc |
Persistence: tabs `epitaxy.sidePaneStore.v1` (large, per session), terminals `epitaxy.terminalTabs.v1`, scroll `epitaxy.sessionPaneScroll.v1`.

---------------------------------------------------------------------------------------------------

## 6. Modals

### 6.1 Cmd K command palette (`REF/menus/cmd_k_*`; component `ION/ce8be540f-Ba0FdRW5.js`)
- Centered dialog, width 672 css (42rem; 1268/2380 of the shot), top offset ~110 css, height ~575 css, radius ~16, dark surface `--cds-surface-3` with 1px `alpha-2` border and large shadow; backdrop dims the app.
- Row 1: "Search" input (placeholder secondary, 16 px, 56 high) and a close X at the right.
- Row 2: type tabs `All | Artifacts | Sessions | Code | Projects | Scheduled` (pill 28 high, radius 8, selected = `alpha-2`); Left/Right arrows change type.
- Hairline, then grouped list: group label `Recents` (13 px secondary), result rows 36 high with 24 icon (`</>` code, chat bubble), title (truncates with ellipsis) then ` . <project>` in secondary; selected row `alpha-1` full-width with `...` and return-arrow hints at the right; session status dot overlays the top-right of the glyph (orange/blue); PR number `PR #256` right-aligned in secondary; group `Actions` with `New session`.
- Footer bar (40 high, top hairline): `Close [Esc]   Change type [<-][->]   Filters [/]   Actions [Alt Return]` left, `Compose [Tab]` right; keycaps = 20x20 rounded 6 bordered chips.
- Shortcuts: Cmd K opens in app; Cmd Shift K = pure "Search"; tooltips `Search or start a session`.

### 6.2 Settings (`REF/menus/keyboard_shortcuts_*`)
- Modal width 1024 css, inset ~16 css top/bottom (height window - 34), radius 16, header 44 with title "Settings" (16 px medium) and X at right; left nav 212 css wide with search field (32 high) and rows 32 high, icon 20 + label: Account, Billing, Usage, (divider) Appearance, Your Claude, Capabilities, Notifications, Privacy, Wellbeing, (divider) Plugins, Code, (divider) Desktop app (selected: `alpha-2` rounded 8); footer link `API keys` with arrow. Content pane padding 24; breadcrumb `<- Desktop app / Keyboard shortcuts`.
- Keyboard shortcuts page: search field with focus ring (amber), "Changed" filter chip, section `Recommended` (toggle "Enter starts a new line"; then rows), `All shortcuts` collapsible with groups General, Sessions, Split view, Changes and files, Browser, Terminal, Panes, Composer, In projects (`ION/c561be045-Duq2utii.js`). Row = label (+ secondary description) left, keycap chips and "or" separators right, pencil icon button to rebind (stored in `customShortcuts`).

### 6.3 Account menu (`REF/menus/account_footer_*`)
Popover above the footer button, width ~270 css, radius 12, padding 8, item height 28: header email (secondary), `Settings  Cmd ,`, `Keyboard shortcuts  Cmd /`, `Usage`, `Language`, `Get help`, `Send feedback`, `Learn more >`, separator, `View all plans`, `Get apps and extensions`, `View changelog`, separator, `Get API keys` (external-link icon), separator, `Log out` (code ids: `user-menu-settings`, `user-menu-learn-more`, `user-menu-logout`; `ION/shared-46-TtDJ89w3.js` @221000-227000). Every item has a leading 20 px icon.

---------------------------------------------------------------------------------------------------

## 7. Gaps / not verifiable from provided material
- The title-dropdown and submenu shots (`title_dropdown`, `title_open_in_submenu`, `title_transcript_view_submenu`) did not capture an open menu (the third is a different app); menu content above is from the bundle, not pixels.
- Tooltips for back/forward and the chat/code segmented control were not captured; shortcuts for back/forward were not found in main (likely Cmd [ and Cmd ]).
- Exact dark-mode token colours are blended with the wallpaper material in the shots; use `--cds-*` token roles listed above.

---------------------------------------------------------------------------------------------------

## 8. How the clone reads and edits the sidebar (implemented 2026-12-03)

### 8.1 Reader: in the daemon (Rust), read-only, no dependencies
- `daemon/src/leveldb.rs` reads the Chromium localStorage LevelDB (`AS/Local Storage/leveldb`): tables (snappy blocks, prefix-compressed entries, internal key = user key + 8 byte seq/type) and the write-ahead `.log` (32 KiB blocks, fragmented records, WriteBatch). Newest sequence wins, tombstones drop the key. Value byte 0 is the encoding tag (0 = UTF-16LE, 1 = Latin-1).
- The directory is first copied incrementally to `<state dir>/cache/claude-leveldb` (files copied only when size or mtime changed, LOCK skipped), so Claude.app's profile is never opened, locked or written. Parsed state is cached against a signature of the directory (names, sizes, mtimes).
- Why the daemon and not Swift: the daemon already scans `claude-code-sessions/*.json`, owns the session list and runs off the UI thread; the result is merged with the session list in one response (`sidebar` next to `sessions`). Swift only renders. Why no crate: `rusty-leveldb`/`rocksdb` would open the DB (lock, possible write of a MANIFEST/log); the format needs about 250 lines and no network access at build time.
- Measured on this machine (2.4 MB DB, 6 tables + log): first run incl. copy 0.43 s wall, warm parse 8.2 ms (`clauded --dump-sidebar`, field `read_ms`); unchanged DB is served from the signature cache.
- Found in the DB: master store `dframe-store.state` (sections via `codeSidebarByScope`, groups via `customGroupsByScope`, `pinnedOrder`, `collapsedFamilies`, `collapsedGroups`, `sidebarWidth`), `epitaxy-unread-v1`, `epitaxy-awaiting-ack-v1`. `LSS-persisted.dframe-*` mirrors are the fallback when `dframe-store` is absent. Scope = `lastSidebarScopeKey`. Pins append to `pinnedOrder` (`eB` in shared-1: `[...e, t]`).

### 8.2 Overlay: the clone never mirrors into Claude.app
Decision: the clone writes its own overlay `<state dir>/sidebar-overlay.json` (state dir = the daemon socket's directory, so a test daemon on another socket is isolated), per-key deltas that win over Claude.app's value for that key: `pins`, `assign` (session -> section id, "" = removed), `section_collapsed`, `families`, `unread`, `filed` (detach to top level), `acked`, `new_sections`, `removed_sections`, `renamed`. Rejected: writing into Claude.app's LevelDB (corrupts a live profile, Chromium rewrites it), mirroring into a full copy (stale the moment Claude.app changes). Trade-off: a pin made in Claude.app after the clone toggled the same session is shadowed by the overlay until the overlay entry is removed; acceptable for a clone, and edits made in Claude.app to other keys show up at once.
Titles and archive stay in `ui-state.json` (title also appended as `custom-title` to the CLI jsonl, as before). Old `pinned/unread/section` fields of `ui-state.json` are dropped (serde ignores them); `manage_sections` op is gone, `sidebar_edit` replaces it.

### 8.3 Data -> rows
- Key of a row = `code:<local session id>` (clone-only sessions: `code:<cli id>`). Daemon fills `SessionSummary.key, is_pinned, is_unread, section (name), nest_parent_session_id, dot, pr_state, pr_count`.
- Nesting (`nest_parent_session_id`): `displayParentSessionId` (empty = detached) wins; else `spawnedFrom.sessionId` when `spawnedFrom.sideSession` and not `userFork`; `lineageDetached`/`detachedFromParentAt` = top level; child shown only when the parent is in the list; filed-apart or pinned children are top level.
- Dot: error (recent `error`, not acked) > awaiting (`postTurnSummary.status_category == blocked`, not acked after last activity, or live permission request) > running (live) > unread (`unreadIds`). PR glyph: best of the session's `prs[]` states (open < draft < merged < closed), count shown when > 1.
- Tree (`SidebarTree` in SidebarView.swift): blocks by ascending section `order`; Pinned (no header, `</>` slot, `pinnedOrder`), manual sections (`order[sectionId]` when dragged else recency by family best member), Recents (header from `sessions` section; its fold is `collapsedGroups` containing "recents"), `routines` and `shown:false` hidden.
- Verified against `reference/sidebar/open_*.png` with the live data: project > sub-project > demo > lab nesting, PR glyph colours (green 3, purple 17), amber and blue dots, "Work" / "Enterprise Projects" / "PERSONAL" sections in order, fold of a family via chevron (writes overlay `families`).

### 8.4 Width
Default 288, range 200..420 (`sR`), the user's stored `sidebarWidth` (304) seeds the clone once; after a drag the clone keeps its own value (`UserDefaults sidebarWidthCss`). The live width is its own ObservableObject (`SidebarWidth`), read only by `SidebarColumn`, so a drag does not invalidate AppState observers; no animation while dragging, persisted on drag end; open/close keeps `ClaudeMotion.panel`. Handle = 8 px strip on the trailing edge with the column-resize pointer.
Measured (test hook `CLAUDE_NATIVE_TEST_DRAG_BENCH`, 240 ticks, each tick sets the width and forces layout and display, main thread): isolated width model p50 11.5 ms vs 39.5 ms when every tick also publishes an AppState change (the old design). The remaining time is the main column relayout (transcript text), not the sidebar.

### 8.5 Done in the final foundation pass (2026-12-03) and what is left
Done (source in Claude.app, how checked):
- Section `groupBy` (none, date, status, folder) is read from `codeSidebarByScope[].sections[].groupBy` and applied to every section; default is a flat list (ion/shared-1 `yI`, `II`; the "project-<repo>" claim above was wrong, the default has no `groupBy`). Date buckets Today, Yesterday, "MMM d" for days 2 to 6, Older (ion/index `SJn`); status buckets Needs input, Working, Idle (ion/index `_Yn`, ion/c360a9e1c labels). Checked with the owner's real sections through the test daemon overlay (Today and Yesterday headers rendered).
- Section "Group and sort" menu: hover button FilterLines at the header end, Group by (None, Date, Status), Sort by (Last updated, Date created, Name, Your order after a drag), Ascending / Descending (Name reads A to Z as ascending, `j` in ion/c67776d8c), Reset to defaults (ion/c9dcacf2a `SectionViewRows`, ion/index `oYn`). Edits go to the overlay (`section_view`, `reset_section_view`); a sort choice drops the dragged order like the original. Checked: edit path through the test daemon socket writes the overlay.
- Drag to reorder: Claude.app has it (`setCustomGroupOrder`, "now keeps your order", "Reset order" in ion/index `tYn`/`nYn`). Top-level rows are draggable onto another row of the same section; result is overlay `order[sectionId]` (Pinned: `order["pinned"]`, applied over `pinnedOrder`). A dragged order wins over every sort. Not exercised by a real drag (the test window ignores the mouse); overlay and daemon read-back checked.
- Hidden-children summary: folded family computes waiting / failed / unread / working counts (`rR` / `iR` in ion/shared-47): the chevron's label reads "Show nested sessions, 2 need input, 1 failed"; a parent with hidden children that need input shows the awaiting dot itself.
- Error glyph by category (`xB`, `yB`, `bB` in ion/shared-45): `rate_limit` UsageGaugeHigh, connectivity and bridge categories CloudSlash (text-secondary), anything else Warning in text-danger (the old build used the warning amber fill). The daemon now sends `error_category` (and `created_at` for the Date created sort).
- "Open in" lists the editors Claude.app lists (VS Code, Cursor, Zed, Windsurf, Xcode; main `wc` in index.chunk-DR6), only when installed (URL scheme handler, the original's own test), then Terminal and Finder. Layout entries (Split view, New window) are not in the sidebar menu here.
- Row hover, selected fill, 32 px row, truncation, trailing swap to the "..." button were already as section 2 describes. Rows show no relative time in the sidebar (only with `show.metadata`, default false).
Left:
- `show.metadata` second line under rows (`df-meta-line`: status word, text, place), default off in Claude.app.
- PR review and CI states (changes requested, approved, conflicting, queued): the session file has only OPEN, MERGED, CLOSED, DRAFT; the rest is polled from GitHub live.
- "Continue in cloud" stays disabled; family fold uses only `code:` keys.
- Sidebar background: tokens match the dframe z-levels; the reference shot is blended with the wallpaper, so no pixel check was possible.
- Status-group label wording for "Idle"/"Needs input" is taken from ion/c360a9e1c, the sidebar's own `gf` map was not located.
