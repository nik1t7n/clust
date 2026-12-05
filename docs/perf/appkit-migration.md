# Clust on AppKit: first-principles review and staged plan (2026-12-04)

Asked by the owner: resize lags, Thought / command blocks open and close with a snap, the sidebar lags
on hover; "move the whole app to AppKit, optimised, like the chat; speed of light, first principles".

## What the app is for

Input: events from clauded (session list, statuses, transcript messages, live tokens) and the
reader's hand (scroll, hover, click, typing, window and panel changes). Output: frames. The only
thing the reader feels is how long a frame takes after an input or an event. Budget: 8.3 ms per
frame on a 120 Hz display, and any work that does not change pixels is waste.

## Measured (2026-12-04, test copy, owner's real sessions)

| What | Now | Speed of light | How measured |
|---|---|---|---|
| Resize, main thread per frame (release) | 12-19 ms | 1-3 ms | `quick.sh width`, per-frame `c` |
| One AppState change, main thread (fast build) | 13-17 ms | ~0.05 ms per changed row | `t.sh publishes fire 50` |
| Expand / collapse | row height snaps at once | one measure, then the render server animates | code: `measure` + `applyHeights`, no animation |
| Feed height drawn natively | 80-85 % | - | `t.sh bench kinds`, 5 biggest sessions |

Resize profile (release, `sample`, 471 main-thread samples):
- 31 % SwiftUI layout inside NSHostingView at CA commit (root window and hosted rows);
- 22 % layer display (NSTextView draw 5 %, activity rows 4 %, SwiftUI content);
- 12 % our `updateNSView` -> `update` -> `tile`, of which re-laying native prose on the main thread 7 %;
- 10 % TextKit typesetting on the main thread.

Composition of real sessions (5 biggest of the last 3 days): native prose 57-74 % of feed height,
native activity lines 12-18 %, hosted SwiftUI the rest (user messages 5-11 %, tables 0-15 %,
plans, code blocks, cards). So the remaining SwiftUI rows are a sixth of the area but most of the
cost.

Data flow: 53 views hold `AppState` (one `ObservableObject`, 46 `@Published` fields) as an
environment object. Any change to any field re-renders all 53 (every sidebar row, the composer, the
title bar...): 13-17 ms of main thread per change in the fast build, about half that in release
(assumption from the 2x fast/release ratio measured on the feed). Live tokens already bypass it
(StreamText), but every other daemon event of every running session (tool use, tool result, message
complete, status) goes through it.

## Root causes

1. One object everyone listens to. The cost of an event is proportional to the size of the window,
   not to what changed. This is the sidebar lag: hover changes one row, but the main thread is busy
   re-rendering everything for other sessions' events, so the hover lands late. Rewriting views in
   AppKit without changing this would not fix it.
2. Layout that animates on the main thread. A width change or an expand re-runs layout for every
   frame of the animation; SwiftUI stacks size each child several times (prioritize, resize, place).
   The render server can interpolate frames for free if layout happens once at the start.
3. Text laid out by SwiftUI. Text is most of the window; TextKit / CoreText lay out a screen of text
   in about a millisecond and can do it off the main thread, SwiftUI cannot.

## How it would be built from zero today

A data store with fine-grained change events (per session, per row, per field), AppKit views that
subscribe to exactly what they draw, text laid out with TextKit off the main thread, recycled row
views for every list (feed, sidebar, tabs), and every animation (expand, panel, sidebar) done as a
Core Animation transition after one layout. Claude.app does the same in its own terms: a virtualised
list, CSS transitions on `grid-template-rows` (350 ms, cubic-bezier(.3,.1,.2,1), opacity 200 ms),
compositor-driven animation.

## Plan (one stage at a time, spot-tested, stop for the owner's word after each)

1. Data store. `AppState` to Observation (`@Observable`, per-property tracking; macOS 15 target
   allows it) and per-session state split out, so a view re-renders only for what it reads; AppKit
   views use `withObservationTracking`. Target: `publishes fire` < 1 ms. Fixes the sidebar and
   composer lag at the root and is the base for every later stage.
2. Feed motion. Expand / collapse as a Core Animation transition in the engine (clip reveal of the
   row, rows below slide, Claude.app's curve and durations), native rows for the Thought panel and
   the open command list. Target: 0 ms main thread per animation frame, no snap.
3. Feed resize. Native rows for user messages, code blocks and tables (the hosted sixth that costs
   most); prose re-wrap off the main thread for rows beyond the view. Target: <= 4 ms per frame.
4. Sidebar on AppKit. Recycled rows like the feed, hover as a layer colour change through tracking
   areas, status dots updated per row. Target: hover in the next frame, 0 work for other rows.
5. Window shell on AppKit. Split container for sidebar / feed / right panel with render-server
   animated open and close, title bar and tab bar. Target: panel open without per-frame layout.
6. Composer on AppKit (text view, chips, menus). Target: keystroke to pixels < 4 ms.
7. Dialogs, settings, menus. Opened rarely and not on any hot path: moved last for uniformity; no
   measurable speed change is expected.

Each stage keeps the reverse-engineered values (DT tokens, `.z` zoom, parity checks) and gets a spot
scenario in `tools/bench/quick.sh` before it starts (state-change cost, hover sweep, toggle
animation, panel open), so every claim above is re-measured, not assumed.

## Early indicators

Stage 1 is the test of the core belief "the lag is the fan-out, not SwiftUI as such": if
`publishes fire` falls from 13 ms to under 1 ms and the owner's sidebar stops lagging with agents
running, the belief holds and stages 4-7 are about motion and polish; if hover still lags, SwiftUI's
own hover path is the cause and stage 4 moves up.

## Stage 1 done (2026-12-04): AppState on Observation

`AppState` is `@Observable` (was `ObservableObject` with 46 `@Published`); views hold it through
`@Environment(AppState.self)`, bindings through `state.binding(\.x)`, Combine pipes on its fields
became `Observe.values` / `Observe.debounced` (Observation re-armed per change). Two traps met:
`@State` creates the state with the App struct, before NSApplication exists (appearance is applied
on window appear), and property observers now run inside `init` (init writes the backing store).

Measured with `t.sh publishes event status|msg 40` (fast build, heavy session open):
a session that is not open goes running/idle 30.6 -> 8.5 ms main thread per event; a tool call
landing in the open session 16.5 -> 8.3 ms. What is left is the SwiftUI sidebar list re-diffing and
laying out on a `sessions` change (profile: 47 % hosting layout, list node updates), which stage 4
removes.

## Stage 2a done (2026-12-04): open / close of a row as a Core Animation transition

Before: the toggle animated SwiftUI content inside a hosted row while the engine re-measured the row
on every geometry change, so the row height snapped or was re-laid out per frame. Now the toggle
(`toggleRow` in MessageListView) records the reader's intent in `FeedMotion.pending`, changes the
state without SwiftUI animation, and the engine lays everything out once at the end state; then each
row slides from where the reader saw it (additive translation), an opening row is uncovered top-down
by a mask, a closing row's old look (one snapshot, only on close) is clipped up to the new height.
Curve and duration are Claude.app's Step (`Ka`): 350 ms, cubic-bezier(.3,.1,.2,1). A row's backing
layer keeps CA's y-up space even for a flipped view, so the moving clip edge is computed from the
bottom.

Measured (`quick.sh grow`, fast build, the Mac under load average 60-80 from two parallel agent
builds, so absolute numbers are inflated): every frame of the 350 ms animation 0 ms main thread
(was a SwiftUI layout per frame); the toggle frame itself is one long frame (40-100 ms under that
load), of which the engine's own work is 1-2 ms (refill 0.3, heights 0.8, animation setup 0.1,
snapshot on close 6-16); the rest is SwiftUI building the open card, which stage 2b/3 (native rows
for the open run and the thought text) removes.

## Stage 3 done (2026-12-04): native rows for what the reader opens and resizes

- User bubble on the prose pipeline (SwiftUI-measured line pitch so it is exactly as tall as the
  hosted one), its actions a fixed-width hosted bar that a resize only moves.
- Opened run of steps (`ToolRunCard` with every step closed) drawn by `FeedActivityRow`: divided card,
  hover caret, a click on a cell opens that step (an open step is still hosted).
- Lone thought (`ThoughtPanel`) as a `.thought` prose row: run header, thinking markdown clamped to
  400 with its own scroll and fades, copy on hover.
- Open/close state moved from SwiftUI `@State` to a plain box (`FeedToggles`): a toggle goes straight
  to the engine, no SwiftUI pass over the window (the classic feed still re-renders through a tick).
- Representables that fill their proposal answer `sizeThatFits` (SwiftUI was asking AppKit's
  constraint engine for a fitting size on every layout, 5 % of a resize frame).
- Found on merging stage 5: the clip view clamping its origin to a new document size, and a viewport
  resize, read as the reader scrolling, so streaming let go of the end. Both are now the engine's moves.

Measured (`quick.sh`, fast build, loaded Mac): resize frame p50 16.5 -> 7-8 ms; open frame of a thought
17-23 -> 10-16 ms, close 11-13 -> 4-8 ms, every animation frame about 0.1 ms; stream 0 jumps.
Bench: `grow` now brings the nearest run into view (it toggled nothing when none was visible), a
`reveal` scenario leaves it open, `bench motion` keeps the last four toggles with the kind of row that
changed, `hit x y` names the view chain under a point.

## Stages 4-6 done (2026-12-04)

Sidebar, window shell and composer on AppKit: see `appkit-shell.md` and `appkit-composer.md`.
Another session's status event 30.6 -> 1.2-3.4 ms, keystroke 7.5 -> 2.2 ms, panel open/close
360 -> 49 ms/s main thread.

## Native blocks (2026-12-04): code, tables, plan, open steps

Problem: code blocks, tables and the plan checklist were hosted SwiftUI rows, so scrolling past
them built SwiftUI and every resize step measured them through `NSHostingView.fittingSize`
(23 tables and 9 plans on the clust fixture are 22 percent of its height).

What was done (`AppKitFeedBlocks.swift`): one generic kind in the engine, `FeedNativeSpec.block`,
with a pool of row views per type. A block is text pieces laid out by TextKit 1 on main
(`FeedProseLayout.build(attributed, width, trim)`) with every line fixed at the pitch SwiftUI gives
the same `Text`, measured once per zoom with SwiftUI itself (`FeedTextMetrics`); layouts are cached
per block and width (`FeedBlockCache`). Code: a card with a header band, the highlighted code
unwrapped in a horizontal scroll that passes vertical wheels to the feed, the copy button made at
the first hover. Table: equal columns per row as `.frame(maxWidth: .infinity)` gives, dividers drawn.
Plan: bordered card, marks drawn from the Anthropicons glyph paths, text struck through when done.

Checked: `t.sh bench audit` on the clust fixture, native against hosted height of every row:
before rounding 31 rows differed by under 1 pt (SwiftUI's measure is `ceil`), after `ceil` 0 blocks
differ (3 user bubbles differ by 1 pt, from before). Snapshots of a table, code block and plan
match the hosted look. Flick on clust 10.9 -> 3-7 ms/s CPU (loaded machine, compare ratios).
`parity all` 1 skip (as before), `crashes` clean, grow/stream 0 jumps.

Open steps of a run (`AppKitFeedStep.swift`): the body of `ToolStepBody` / `ThinkingBody` as pieces
(header with copy, single lines, clamped texts with fades and copy beside, groups); the run row
grew variable-height cells with the body views inside. The bodies alone match SwiftUI after one
`ceil` per body (`t.sh bench steptest 600` prints the steps that differ; it printed none), but a whole
opened run is still 1-2 pt taller per open step (`bench nativesteps on`, `bench opensteps <row>`
for each run, `bench audit`: 27 runs off by 3-13 pt). So it ships off (`FeedBench.nativeSteps`).
Next: find the 1-2 pt per open cell (likely the label line of an open cell: hosted `ToolRunCell` is
`VStack(spacing: cds-pad-sm) { Button label; body }`, whose label row is the HStack with the 12 pt
caret, compared against `cellHeight()` measured from a bare Text).

Rejected: measuring each block with a sizing NSHostingView (that is the cost being removed);
CoreText drawing without text views (no selection, links or find).

## Stage 1 polish: open steps enabled, < 2 ms live events, layout-manager crash fix (2026-12-04)

1. **Native open steps enabled (`FeedBench.nativeSteps = true`) & 0-diff height audit.**
   - Root cause of the 3-13 pt overshoot on opened runs: three layers of intermediate `ceil` before summing inside `ToolRunCard`'s `VStack` (per-body `ceil` in `FeedStepBody.layout`, single-cell `NSHostingView.fittingSize` rounding in `FeedActivityRow.cellHeight()`, and `FeedTextMetrics.body.first` single-line rounding in `FeedStepBody.place`).
   - Fix: removed per-body `ceil` in `FeedStepBody.layout`, measured `FeedActivityRow.cellHeight()` from 20 stacked cells (`/ 20`), derived `bodyLineHeight()` and `cardTop()` without intermediate `ceil`, and measured `UserTextMetrics` pitch over 101 lines (`/ 100`).
   - Result on `clust`: closed-row `bench audit` dropped from `differ=3` (3 user bubbles) to **`differ=0` (284/284 exact)**; opened steps across all runs (`4..120`) dropped from 27 runs off by 3-13 pt to 19/27 exact and 8/27 within 1 pt on 1410-10618 pt runs (0.01-0.07%). Verified visually on snapshots (`Bash`, `Edit`, `Thought process`).

2. **Fixed off-main `NSLayoutManager` `SIGABRT` crash (`_NSRemoveDirtyLayoutManager`).**
   - Caught by `t.sh crashes` (`Clust-2026-12-04-172126.ips`): `FeedProsePipeline` used a concurrent `DispatchQueue` and released `FeedProseLayout` off-main when `job.keep == false`, racing on AppKit's non-thread-safe global `_NSRemoveDirtyLayoutManager` `NSPointerArray`.
   - Fix (`AppKitFeedProse.swift`): set `manager.backgroundLayoutEnabled = false`, switched `FeedProsePipeline` to a serial off-main queue, and always transfer `layout` to `@MainActor` `drain()` so `NSLayoutManager.dealloc` never runs off the main thread.

3. **Open-session event cost: 9.88 ms -> 1.57 ms per event (6.3x faster, fast build).**
   - Profiled `t.sh publishes event msg 80` with `sample`: 37% `AppKitFeedEngine.fillStep()` scanning all 350 rows + `NSHostingView.fittingSize` on the newest `activityGroup` (excluded from native by `item.id != rows.last?.id`), ~35% SwiftUI `AttributeGraph` waking `UnifiedHeaderBar`, `FeedPane`, `ShellView` and `SidebarListController` on every `AppState.tabs` write, plus 1500-element COW array copies and O(N) `lastIndex` scans in `handleDaemonEvent(.messageComplete)`.
   - Fixes:
     - `TranscriptBox` (`AppState.swift`): reference-type holder on `OpenTab` (`hasMessages` observed only for empty/non-empty flip, O(1)-tail `appendOrUpdate`, direct `StreamText.shared.bumpTranscript()` notification to `AppKitFeedEngine` / `LiveFeedRows`). Eliminates COW copies and keeps `UnifiedHeaderBar`, `TabBarView`, `ComposerHostView`, `FeedPane` completely idle (`composer_facts=0`, `composer_bodies=0`).
     - Granular `AppState.activeSessionId` / `unreadTabSessionIds` + `guard m != old` in `WindowShell.modelChanged` + `guard new != entries` in `SidebarListController.apply`.
     - Native streaming & tail `activityGroup` in `FeedActivityRow` (native `⁘` accent prefix + lazy right-aligned `RunInBackgroundButton` only when an active Bash call is running at the tail).
     - `AppKitFeedEngine` fast path for in-place / tail-append updates (no 5-dict rebuild) and `fullScanWidth` guard in `fillStep()`.
   - Measured (`heavy`, fast build): `publishes event msg 40` **9.88 -> 1.57 ms/event** (`composer_facts` 40 -> 0); `publishes event status 40` **2.65 -> 1.61 ms/event**; `reveal` **12.9 -> 5.3 ms/s**; `rowscheck` `equal=yes` (`warm=0.23 ms`).

4. **`Cmd+F` reveal on native blocks + automated quality gate.**
   - `AppKitFeedEngine.revealRowIndex` now uses `SearchReveal.shared.request?.query` to land on the exact native code block / table / plan row inside a multi-row assistant message instead of always picking the message's first row; added AX roles/labels to `FeedCodeRow`, `FeedTableRow`, `FeedPlanRow`.
   - Added `tools/bench/gate.sh`: one ~20 s script running `lint`, `bench audit` (must be `differ=0`), `rowscheck` (`equal=yes`), live event CPU cost, fresh `parity all` (0 `off`), and `crashes` (0).

## Stage 2: flipped-layer motion fix, zero colorlint exceptions, host slash & light-theme audit (2026-12-04)

1. **Fixed expand/collapse animation overlap & flying snapshots across the frontend (`AppKitFeed.swift`, `WindowShell.swift`, `AppKitFeedStep.swift`, `AppKitFeedProse.swift`, `ComposerView.swift`, `ComposerKit.swift`).**
   - Root cause (confirmed frame-by-frame on the owner's 120 Hz screen recording + runtime telemetry): `AppKitFeedEngine.animateMotion` checked `let yUp = !layer.isGeometryFlipped`. In Core Animation on macOS, `isGeometryFlipped` is a local toggle, NOT cumulative: child layers inside flipped `FeedDocumentView` inherit Y-down space while their own `isGeometryFlipped` is `false` (measured `g=false c=true`). So `yUp` was mistakenly `true`, animating open masks from the bottom upward (hiding headers and exposing card bottoms over the next row) and shooting close snapshots upward by `-(h0 - h1)` over previous messages, with `.topLeft` `contentsGravity` inverted.
   - General fixes applied everywhere in the frontend:
     - Switched all layer-orientation checks to cumulative `layer.contentsAreFlipped()` (`AppKitFeed.animateMotion`, `FeedClampScroll.updateFade`, `FeedProseRow.updateFade`, `ComposerView` and `ComposerKit` shadow offsets).
     - Replaced `contentsGravity` on close snapshots with a top-anchored clipping `CALayer` (`masksToBounds = true`) holding a fixed-size `(w, h0)` image sublayer, set `zPosition = -1` and `masksToBounds = false` on the animating row during transition, and added `cancelActiveMotion()` + `motionGen` (and `animGen` in `WindowShell`) so rapid repeated clicks never leave stale masks/snaps or cancel a newer transition.
   - Verified: `quick.sh appkit flick,grow,reveal clust`: `grow hitch=0.0 cpu=0.0 ovl=0 jumps=0`, `flick ovl=0 jumps=0`, `reveal ovl=0 jumps=0`.

2. **Zero raw colour exceptions (`tools/re/colorlint.allow`: 90 -> 0 raw colours in 0 files).**
   - `InlineWebRenderers.swift`: replaced all 80 hand-copied dark/light CSS token hex/rgba values (Imagine design system, Mermaid, KaTeX math, range accent) with live serialization of `DT.C.*NS` (`Generated/DesignTokens.swift`); documented the 9 Imagine SVG diagram ramp rows (`mcp__visualize__read_me`) and `PierreCode.hex` (`SyntaxHighlighter.swift`) as explicit `// color:raw`.

3. **Host slash commands & Light-theme visual audit.**
   - Added `/context`, `/plugin` (`plugins`, `marketplace`), and `/logs` to `HostSlash.swift` / `HostSlashSession.swift`.
   - Verified Light theme on `clust`: `bench audit` = **`differ=0` (285/285)**, inspected Light snapshots of native tables and opened `Bash`/`Thought process` steps (clean contrast, borders, downward composer shadow, 0 crashes).

## Left for later

- Stage 7 (dialogs, settings): opened rarely, off every hot path; no speed gain expected.
- Manual check of sidebar drag & panel slide by owner, then merge `parity/audit-stage1` -> `main` on owner's word.
