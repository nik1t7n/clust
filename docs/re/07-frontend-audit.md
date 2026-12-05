# 07 Front-end audit (ClaudeNative vs Claude.app)

Evidence: bundle CSS and JS under ~/.claude-native/re/current, reference screenshots, measurements with PIL (zoom normalised), checks through tools/ax/t.sh only.

## Fixed

| Area | Claude.app does | Clone did | Status |
|---|---|---|---|
| Usage ring | Warm theme accent fill (measured on reference) | Bundle blue accent token | Fixed: `ClaudeTheme.themeAccentFill/Text`, used by ring, checkmarks, usage bar, toggles, modal and drawer tint |
| Usage ring tooltip | Shared tooltip bubble below the ring, title plus muted detail, max 240 css px | Private hover overlay | Fixed: shared `claudeTooltip(_:detail:)`, one placement code, opacity+scale 0.98 motion |
| Env panel context percent | `get_context_usage` result | Used / 200000 heuristic | Fixed: real usage per tab, `ContextDetails`, refresh on expand |
| Composer menus Esc / outside click | Close | Close | Verified working, no change |
| Click hang 29 pt above the bottom edge | n/a | Test-hook artifact: synthetic mouse-down on the window resize edge deadlocked the AppKit tracking loop | Fixed in the test hook (frame-based flip, 4 pt edge guard, up queued before down); app code was fine |
| Sidebar header | Segmented Chats / Code switcher, 35x27 css per segment, radius 8 | Two ghost buttons | Fixed |
| Hover in tests | n/a | Could not be driven in an invisible window | Fixed: `claudeOnHover` with an env-gated test channel |
| Prose height | Cached per width | Re-measured every pass | Fixed: per-width cache plus identity check in `SelectableProse` |
| Markdown | `.prose` CSS: flow 0.75em, li gap 0.333 flow, heading scale 1.75/1.375/1.125/1, hr margin 2 flow, breaks:true, links accent underlined, strikethrough, nested lists | Line parser with raw unzoomed spacing, hardcoded colours, only bold/code/links | Fixed: MarkdownProse.swift on Foundation's markdown parser, em-based spacing (follows zoom), DT colour tokens |

## Performance

| Case | Before | After | Note |
|---|---|---|---|
| bench 60, 1400x860, zoom 1.2, rewrapping | median 20-40 ms, p95 40-100 ms | median about 7 ms when no rewrap, unchanged when rewrapping | Noisy machine, prose cache helps repeat widths only |
| sbench 60 at 1400 wide | median 7-10 ms, p95 25-50 ms | not improved | |
| sbench 60 at 1000 wide (rewrap each step) | median 27-70 ms | not improved | CoreText shaping plus LazyVStack re-layout |
| Prose measure per step | 2.2-5 ms, 5-9 calls | fewer repeat calls | 3 distinct widths per block |

## Left, with reason

| Item | Reason |
|---|---|
| Live resize p95 17 ms target, sidebar drag under 8 ms | Cost is CoreText shaping and SwiftUI text layout on rewrap. Next step is freezing or quantising the transcript width during a live drag, or an AppKit-backed list. Not done. |
| Markdown lists, headings, blockquote, hr visual check | Renderer builds and renders plain paragraphs without crashes; the invisible test window cannot scroll to a message with lists, so list indent and heading spacing are not visually verified. Blockquote bar and hr are glyph based, not a drawn border/line. Inline code has square background corners. |
| List and code line heights | Not measured against CSS |
| Selection pill, copy feedback | Not visually verified |
| Env panel layout compare, workspace drawer, modals, empty landing, light theme, zoom levels, narrow/wide windows, tool steps, thinking, notices, minimap, jump-to-bottom, model picker Fast mode row | Not audited in this pass |

## Performance pass 2 (2026-12-03)

Measured on the owner's 240 MB session (300 rows, the tail the app loads), test copy, 1291x860,
`/private/tmp/.../ab.sh` = scroll up through the chat, then `sbench 120` x3 and `bench 60` x2
(main-thread ms per frame). The machine runs Claude.app and agents, so single runs vary.

| Case | Before | After | What changed |
|---|---|---|---|
| Sidebar drag, p95 | 25-70 ms (worse once the chat was scrolled through) | 7-10 ms | Column width held during the drag (FeedFreeze), one re-wrap at the end |
| Window live resize, median / p95 | 17-50 / 31-58 ms | 8 / 10 ms | Same hold during live resize; `FeedColumn` and `FeedBarrier` layouts stop SwiftUI's alignment walk through every row |
| Scroll, rows already built | 0.2 ms median | 0.2 ms | unchanged |
| Scroll, first pass up a chat | p95 27-35, max 50-270 ms | same | open: cost of building a row (SwiftUI graph of FeedRowView) |
| Memory after one pass | 124 -> 169-230 MB | same | LazyVStack keeps built rows |

Root causes: (1) a width change re-wrapped the text of every built row, every frame; (2)
`.frame(maxWidth: .infinity)` made SwiftUI ask the column, and through the stack every row, for
alignment guides on each layout.

Rejected, measured: a windowed feed after Claude.app's TanStack virtualizer (only on-screen rows,
heights cached per width, anchor-corrected scrolling). Rows are expensive to build and SwiftUI
cannot reuse them, so rebuilding them on scroll cost more: scroll 12 ms median vs 0.2, resize 35
vs 13, memory 250 vs 169 MB. Windowing pays off only with cell reuse (NSTableView or
NSCollectionView with reusable text views), which is the candidate for the first-scroll stalls
and for bounded memory.

## Performance pass 3: first-scroll stalls, memory, older history (2026-12-03)

Problem, from a sample profile of scrolling the owner's 240 MB session: the worst first-scroll
stalls (40-290 ms) were PNG decoding inside Core Animation's commit on the main thread. Rows built
`NSImage` from base64 or from disk inside their bodies, at full size (screenshots are often 3000 px
wide), for 96x72 and 34x22 thumbnails. Second, glyph rasterising of long selectable text on the
main thread.

Changes:

- `Thumbnails.swift`: ImageIO thumbnails at the shown pixel size, decoded on a background queue,
  an NSCache with a 48 MB cost limit (only thumbnails are kept, never the files), de-duplicated
  waiters. The full image is decoded only when the lightbox opens.
- Selectable text views draw asynchronously (`layer.drawsAsynchronously`).
- History pages: the daemon's `get_transcript` answers `has_more`; the app loads the last 300
  messages and asks for 300 more when the reader scrolls up to within a screen of the top
  (`AppState.loadOlderMessages`, a spinner over the feed while it loads).
- Keeping the reading place across an insert: `FeedInsertKeeper` adds every growth of the
  document view to the scroll offset while the page settles (0.6 s). Rejected after measuring:
  `scrollPosition(id:)` alone, `ScrollViewReader.scrollTo(oldTopRow)`, `defaultScrollAnchor(.bottom,
  for: .sizeChanges)` (all left the view at the top or bounced back), and one distance-from-end
  restore after the insert (landed thousands of points off, because the document height at that
  moment uses estimates for rows not built yet). Also found: `.scrollTargetLayout()` sat on the
  column wrapper from pass 2, so rows were not scroll targets and `topRowId` was always nil; it is
  on the LazyVStack again.
- When the page settles while the view is still near the top, the next page is asked at once (a
  view resting at offset 0 sends no further scroll events).

Measured (test copy, 1291x860, session eeb123ff, `scrollbench 1270 400 300 40` = trackpad steps):

| | before | after |
|---|---|---|
| scroll up, median / p95 / max ms | 2.5 / 9.5 / 60 | 2.0-2.6 / 7.2-9.2 / 30 |
| RSS after open + scroll | 169-239 MB | 133 MB (300 messages), 188 MB (1200 loaded) |
| older pages | none past 300 | 300 -> 600 -> 900 -> 1200, top row kept |

Later: the first build of a never-seen row still costs 15-30 ms for the heaviest rows (long tool
output); a cheaper first build of those rows is the next step if it is still felt.

## Performance pass 4: streaming, start-up, speed and memory (2026-12-03)

Measured on the test copy (1291x860), fixtures under /private/tmp/clust-fx (a 60-message session
and a 2000-message one; the app loads the last 300), the machine busy with other agents, so single
runs vary by a factor of 1.5. New probes (`PerfProbe.swift`, reached as `t.sh perf ...`):
`perf boot` (milestones since the kernel started the process), `perf switch <id>...` (open each
session: ms to the answer, to the settled paint, and the marks in between), `perf close`, `perf
mem`, `perf rpc` (per-op wait and decode), `perf hitch start|stop` (a thread pings the main queue
every 4 ms), `perf stream <secs> <hz>` (fake token deltas and a message every 2 s into the active
test tab, like the daemon while a turn runs; answers main-queue latency).

| Case | Before | After |
|---|---|---|
| Stream 40 deltas/s into a 300-row feed: main-queue latency median / p95 / pings over 16 ms | 45-48 / 277-357 ms / 1316 of 1684 | 0.5-1.6 / 16-25 ms / 96-250 (one per frame) |
| Same at 100 deltas/s | not reachable (main thread saturated: 242 of 320 deltas applied in 8 s) | 800 of 800 applied, p95 16 ms |
| Same, 60-row feed | median 2.6, p95 14 ms | median 0.1, p95 16 ms |
| Launch to window | 200-510 ms | 190-205 ms (SwiftUI scene is the floor) |
| Launch to newest transcript in state | 392-707 ms | 270-370 ms |
| Open a session not open yet, to settled paint (60 / 300 rows) | 146-321 / 164 ms | 83-90 / 106-124 ms |
| Switch between open tabs (feed is rebuilt) | 48-105 ms | unchanged (feed lane) |
| `get_transcript` 300 rows, app side wait | 50 ms (daemon 9-20) | 22-30 ms |
| Idle CPU, app and daemon, a session open | 0.0-0.1 % (the only wakeups are the test copy's own 50 ms command poll) | same |
| Memory, 10 sessions opened then closed, four rounds | 82 / 83 / 84 / 84 MB after close, 129-132 open (no growth) | same |
| `bench 60`, `sbench 60`, `scrollbench` | 8-11 / 6-10 / 0.2 ms | 10.9 / 6.5 / 0.2 ms (no change) |

Root causes and what changed:

- Streaming: every token delta was applied to `tabs` at once, and every apply re-ran the feed row
  builder over the whole transcript (`FeedRowsCache` keys on the streaming text, so it missed every
  time) plus the composer and every sidebar row. A sample showed 70 % of the tick in
  `MarkdownRenderer.splitSegments` and `formatRelativeTimestamp` (a new `ISO8601DateFormatter` per
  message per rebuild), then `NSRegularExpression` compiled per call. Now: deltas of one block are
  joined per frame and applied once (`AppState.receive`, any other event flushes first, order kept);
  `splitSegments` is remembered by text (bounded, the streaming block is not stored), timestamps are
  parsed once, formatters and the LaTeX regex are static. Cost of one applied frame is now the
  feed's SwiftUI update, about 16 ms, and it no longer repeats per token.
- Start-up: the connection and the first-screen questions started only after the window existed,
  and ran twice (`connect()` and the connection callback both refreshed). Now `AppState.init`
  starts `bootConnect()` on a background task (`StartupPrefetch.swift`): connect, ask `get_info`,
  `list_sessions`, `list_active_sessions` together, and the transcript of the session the app opens
  first; the main thread takes the answers when it is free. Opening a session sends its
  `get_transcript` before the tab renders, not after.
- Daemon socket reader: each 64 KB chunk rescanned the whole buffer for a newline (quadratic for a
  2 MB answer) and every answer was parsed, re-serialised and decoded. Now only new bytes are
  scanned, and the payload is cut out of the fixed `{"kind":"response","id":..,"ok":true,"data":..}`
  line (other shapes take the old path).
- Plan usage ring: with no live session the daemon starts a whole `claude` process (8 s, a node
  process) at every launch. The last answer is now kept (`planUsageRaw.v1`); at launch it is shown
  at once and the process is started only when it is older than ten minutes, three seconds after
  start instead of inside the first paint. Not measurable in the test copy (its preferences are
  reset on each start), seen as `control` wait 7.5 s moving from launch to launch + 3 s.

Checked and found fine, no change: daemon idle (no watchers, one 15 s reaper tick), `list_sessions`
(about 20 ms warm, dominated by stat of about 1900 transcripts, runs off the main thread),
`get_transcript` in the daemon (9 ms for the tail of a 2000-message file), app idle (no timers
outside tests), memory after closing tabs.

Rejected or left:

- Per-message row cache with an index offset (cut the transcript at the last human message and
  rebuild only the tail): risk of merging notices across the cut and of id changes; memoising the
  two pure hot calls got the same result.
- Hover prefetch of a session's transcript from the sidebar: sidebar file is another lane's, and
  the open already overlaps the request with the render; would save about 25 ms.
- Splitting streaming state out of `tabs` so the sidebar and composer do not re-evaluate per frame
  (about 25 % of an applied frame): needs a new observable per tab, touches every view that reads
  `tabs`; later.
- Disk or file-watch cache for `list_sessions`: 20 ms off the main thread, not needed.
- Cached tab switch (48-105 ms) and the 60 ms first layout of a 300-row feed belong to the feed
  (`MessageListView` keeps one list for the active tab and rebuilds it on a switch); the fix is the
  feed lane's (keep a list per recent tab, or reusable cells).
