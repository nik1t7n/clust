# Feed engine bake-off (stages 1-2), 2026-12-04

Decision record for how the chat feed is rebuilt. Meter and contract: `docs/perf/feed-bench.md`.

## Problem

The owner sees the feed jump, teleport, overlap rows and lag, and Clust uses 300-500 MB. The question
for this stage: which engine fixes that, measured on the owner's real sessions, not guessed.

## Method

- Fixtures: frozen copies of two real sessions, last 1500 messages each: `heavy` (331 rows) and
  `clust` (336 rows). Window 1291x860, viewport 671.5 pt, column 740 pt.
- Scenarios (feed-bench.md): open, flick up/down, drag, streaming at the end, reading while
  streaming, send mid-turn, resize, expand, idle. Streaming is replayed locally (no model calls).
- Each frame is one tick of a 120 Hz timer; a hitch is a tick later than 12.5 ms; "hitch ms/s" is
  the time lost to hitches per second. Jumps are content moves no input explains (one-tick latency
  that the next frame cancels is counted as late, not as a jump; scroll clamps at the first or last
  row and frames that scrolled past a whole screen are not jumps). Breaks are overlaps or holes
  between neighbouring rows.
- Engines: `swiftui` (today's feed), `appkit` (prototype in `AppKitFeed.swift`: off-main TextKit 1
  layout per row cached by width, prefix-sum positions, recycled row views, one position owner),
  `gpui` (Rust GPUI 0.2.2 prototype, branch `worktree-agent-a1c157df7ce9371a2`,
  `proto/gpui-feed/`, its own `NOTES.md`).
- SwiftUI timing comes from runs with probes off (probes cost about half the frame time); its
  correctness (jumps, breaks) from runs with probes on.
- Fast pass: every scenario on `heavy`; scroll, streaming and resize on `clust` to confirm.

## Results (heavy; clust agrees unless noted)

| scenario | swiftui | appkit | gpui |
|---|---|---|---|
| flick, hitch ms/s | 28-70 | 24-48 | 0 |
| flick, jumps | 34-45, up to 96 pt | 0 | 0 |
| streaming at end, hitch ms/s | 445 (p95 31 ms) | 254 in app, 30 fed directly | 0 |
| streaming at end, jumps | 63-71, up to 493 pt (clust 143) | 0 | 0 |
| reading while streaming, ms/s | 357 | 208 in app, 2 fed directly | 0 |
| send mid-turn, ms/s / jumps | 867-920 / 10, up to 322 pt | 233 / 0 | 0 / 0 |
| resize, ms/s / jumps / breaks | 942, worst frame 1.5 s / 8, up to 435 pt / clust 14 overlaps + 13 holes | 23-30 / heavy 1 (93 pt) / 0 | 0 / 0 / 0 |
| expand, ms/s / jumps | 350, worst 643 ms / 1 (492 pt) | 26 / 1 (138 pt) | 0 / 0 |
| memory | 114-242 MB | 70-110 MB (236 right after resize) | 48-91 MB |
| idle CPU | 0.6% | 0.4% | ~0% |

## What the profiles showed

1. Streaming lag is mostly not the feed. Sampling the main thread during streaming (appkit engine,
   in app): 61% busy, and most of it is SwiftUI re-evaluating the whole window on every word
   (`MainWindowView.body`, sidebar rows, composer) plus rebuilding all 1500 messages into rows
   (`FeedBuilder.buildRows`) and comparing them. Feeding the same words straight into the appkit
   engine, bypassing the app state (`bench direct on`), dropped streaming hitches from 254 to 30
   ms/s and reading-while-streaming from 208 to 2. This cost sits in the state flow and is paid by
   any engine embedded in the current app, GPUI included if it read the same state.
2. The appkit engine's remaining scroll hitches are CPU rasterization: 47% of main-thread time in a
   flick is Core Animation committing row backing stores (CoreGraphics software paths and glyph
   bitmaps). `drawsAsynchronously` moved part of it off the main thread (flick up 38 -> 24 ms/s).
   GPUI draws text from a GPU glyph atlas, which is why it has no scroll hitches.
3. SwiftUI's jumps and overlaps come from LazyVStack's estimated heights and several scroll-position
   owners; they show in every moving scenario and in both fixtures.

## Caveats

- GPUI runs alone, with simplified rows (no selection, hover, syntax colours) and no app around it;
  its default frame is the CPU frame without the Metal submit (with the submit: 2 hitches in a
  flick, worst 21 ms). The Swift engines run inside the whole Clust window.
- Hidden test window: no display link, frames are timer ticks; absolute numbers are relative to
  each other, not to what a visible window shows.
- Repeats vary by a few hitches; single hitches are noise.

## Options

- Keep SwiftUI's LazyVStack: rejected. Jumps and overlaps are built into estimated heights.
- AppKit feed inside the SwiftUI app: no jumps or breaks on real data, half the memory, the rest of
  the app unchanged. Needs (a) streaming state that updates one row instead of the whole window,
  measured to remove about 90% of streaming lag; (b) GPU-friendly row drawing (cached layer
  contents or Core Text into layers) to close the scroll gap; (c) the two anchor bugs below.
- GPUI for the whole app: best numbers in every scenario. Costs: no accessibility in 0.2.2, no text
  selection in its text elements, the composer (IME, dictation, paste, mentions) built from scratch,
  every other view rewritten in Rust, web content (widgets, artifacts) needs a separate bridge,
  needed two private API patches already. Embedding GPUI in a SwiftUI window has no supported path.

## Known appkit prototype defects

- Expand on a row near the viewport top moves content by 138 pt; resize moved it 93 pt once on
  heavy. Both are the anchor kept across a height change of the anchor row itself; GPUI hit the same
  case (`splice` resets the anchor offset) and fixed it by choosing the anchor below the change.

## Next step (owner's decision)

Stage 3 candidates, in order of measured gain: the streaming state flow (engine-independent, about
90% of streaming lag), then the engine choice above.

## Stage 3a: streaming state and row pictures (2026-12-04)

Streaming state. A token that extends an existing block now goes to `StreamText` (an observable
outside `AppState.tabs`); the next non-delta event writes the text into the tab in one change. The
AppKit engine subscribes to it and reads the live rows itself, so SwiftUI does not run per token;
the SwiftUI feed observes it through `LiveFeedRows` only. `FeedRowsCache` rebuilds only the rows of
the growing last text block (`FeedBuilder.streamTextRows`) instead of all messages.

| heavy, hitch ms/s | before | after |
|---|---|---|
| appkit, streaming at end | 254 | 21-28 |
| appkit, reading while streaming | 208 | 25 |
| appkit, send mid-turn | 233 | 20 |
| swiftui, streaming at end (probes off) | 445 | 56 |

No jumps in any of them; the streamed text was checked on a snapshot.

Scroll. The layout queues now drain autorelease pools per work item (`autoreleaseFrequency:
.workItem` plus a pool around each row build); before, objects from off-main layout piled up and
were freed in bursts. Row layers draw asynchronously.

Rejected: pre-rendered row pictures (rows near the viewport drawn into bitmaps off the main thread,
shown as layer contents). A/B in the same build, two repeats each, heavy:

| flick, hitch ms/s / memory | pictures off | pictures on |
|---|---|---|
| flick down | 0.0-0.2 / 129-160 MB | 11-16 / 169-174 MB |
| flick up | 1.9 / 124-160 MB | 15-16 / 171-177 MB |

Pictures cost memory and added hitches (setting new layer contents is not cheaper than drawing the
row), so the code was removed.

## Same look in both engines (2026-12-04)

Method. `tools/bench/similar.sh <heavy|clust|mix>` starts a fresh test copy per engine, opens the
same frozen fixture at 1291x860, jumps to fixed positions (`bench scrollto end|top|<row>`: the end,
rows 6, 15 and 30 back from the end, the middle, the top; row top at the viewport top, SwiftUI
scrolled with wheel events towards the row's measured frame) and snaps each. `tools/bench/imgdiff.swift`
scores each pair per region (8 bands x 3 columns, share of pixels off by more than 24/255) and writes
`<pos>-side.png` (swiftui | appkit | diff) under `/private/tmp/clust-similar/<fixture>/` when a region
passes 0.5 %. The `mix` fixture (`tools/ax/fixtures.py mix`) has attached images, mermaid, a widget,
code and a table.

Found and fixed. The AppKit document was 6 pt (one `spacing`) taller than the classic feed at the
bottom, because the row loop adds spacing after the last row too; at the end every row sat about 8 px
too high. End position on clust: worst region 24.0 % -> 10.3 %.

Not fixed (time box). (1) Positions away from the end do not line up: the classic feed's lazy stack
estimates unbuilt rows, so its total height was 46044-75489 pt against 43088 pt in AppKit and the
same row index lands at different offsets (these diffs are the classic feed's own jumping, not a
row look difference). A fair comparison needs a position that both engines can name from built rows
only (near the end). (2) Rows near the end still differ 10 % in the right-hand column: not yet
analysed (see end-side.png; candidates: text rendering of hosted rows, environment values such as
the row's colour scheme or tooltip centre). (3) `heavy` and `mix` were not run.

## Stage 3b: native rows for the hot kinds (2026-12-04, unfinished)

Profile first (sample of a flick, hosted engine): 38% of main-thread time is `NSHostingView.layout`
(SwiftUI rendering of hosted rows), so the fix is fewer hosted rows, not faster hosting.

Built: `AppKitFeedProse.swift` (assistant prose: storage, `ProseLayoutManager` and container laid out on a
background queue, handed to a recycled `SelectionTextView` with `container.textView = view`; same
attributed string via `RenderedTextCache.renderAnswer`, same paddings, action bar stays a small hosted
view, links and selection pill through hosting callbacks; `SelectionTextView.makeProse` is shared with the
classic `SelectableProse`) and `AppKitFeedActivity.swift` (collapsed activity header drawn by the row, hover
and pressed fills, accessibility button). Heights: `bench audit` compares native and hosted height for every
native row: 240 rows, 0 differ. Resize no longer builds rows ahead while the width is changing, and prose
re-wraps in place (`relayout`). Bench gained a main-thread CPU column (`cpu`, `busy%`) because other agents'
builds make wall-clock hitches unreliable (same build, same fixture: flick 164 to 289 ms/s between runs).

| heavy, hitch ms/s (cpu ms/s) | hosted all (A) | activity native only (final) | prose + activity native (B) |
|---|---|---|---|
| flick_up | 95 (82) | 136 (123), noisy | 38 (31) |
| stream_end | 130 (95) | 78 (65) | 71 (59) |
| resize | 301 (264) | 290 (260) | 248 (211) |

Known defect: in B, native prose rows draw no text (snapshot shows blank where prose should be), so B's
flick and stream numbers are not valid. Native prose is therefore OFF by default (`FeedBench.nativeProseText`,
`bench nativetext on` to test); activity rows are native and look the same in a snapshot. Not done: the
blank-prose cause (suspect: container swap leaves the text view without display or layout), pixel diff of
activity rows against hosted, resize below 40, stream_end jumps (2 of 98 pt, present before this change),
targets (stream_end 35, flick 20, resize 40) not met.

## Stage 3c: parity merge, fixes and builds (2026-12-04)

The work of the three agents was merged: agent C (feature checks, four fixes), agent B (similarity
tool `tools/bench/similar.sh`, `imgdiff`), and agent A (native activity rows, native prose rows).
Then these fixes were made:

- Native prose rows drew blank. The probe (`bench proseprobe`) showed that the text view had no
  container even though the row's container named it. The view's previous container, which was
  freed later, set the view's container to nil. The fix is that the view now drops its old
  container before it takes the row's. With native prose on, flick_up measured 24-39 ms/s against
  39-64 with all rows hosted (per-file build, two runs each). Native prose is now on by default.
- Mermaid cards, widgets and images grew after they were measured (one mermaid row went from
  244 to 459 pt), and they drew over the rows next to them. NSHostingView re-lays its content out
  without calling invalidateIntrinsicContentSize. The fix: a hosted row checks its ideal height in
  `layout()` and asks to be measured again; this is skipped while the width is changing. On the
  `mix` fixture the stale rows went from 3 to 0, and the similarity diffs left are pixel offsets,
  plus the widget chart that the classic feed draws blank.
- Builds. Tests now use an incremental per-file -O build (`app/swift-build.sh`): 4-5 s after an
  edit instead of minutes. The installed app stays a whole-module release build, because the
  per-file build hitched about twice as much on the heavy bench: resize 249 vs 116, flick 93 vs
  64, stream_end 95 vs 75, expand 85 vs 59 ms/s. (Later the same day, after the feed, header and
  shell moved to AppKit, the gap was gone and the installed app moved to the per-file build too:
  docs/perf/updater.md.)
- The "New" line from Claude.app (`app/Sources/ClaudeNative/UnreadLine.swift`), with the
  reverse-engineering notes in that file's header.

Still open: resize is still 116 ms/s (release) against the 40 target, the stream_end jumps of
2 x 49 pt still happen (the working tail row while pinned), and the AppKit text sits about 1 pt
off the classic feed.

## Stage 3d (2026-12-04): spot tests in seconds, the stream "jump", opening at the New line

Spot loop. `tools/bench/quick.sh` keeps one test copy warm with the fixture loaded and restarts it
only when the binary changed. Spot scenarios settle 15 ticks instead of 120 and move for 180 ticks:
`flick` (flick up), `stream` (a reply streams at the end), `grow` (a tool run opens and closes),
`width` (the column narrows and widens). Measured: a warm run of all four takes 5.3 s, one scenario
3 s, an incremental build 4-9 s; a cold start adds about 4 s. Full `run.sh` scenarios stay for
acceptance only.

Stream jumps 7 -> 0. The 49 pt "jump" when a reply starts was the measurement: the bench tracked
only real rows, not the feed tail (the working row), so the content moving up when the tail grew
looked like a jump. With the tail tracked, following the end while a reply starts shows no jump;
nothing in the feed changed.

Opening where the reader left off. Claude.app (`NKe` lineIsAhead / bringLineUp, 18.21953.0): when the
"New" line is more than 48 px below the top on return, the view is brought so the line is at the top
and "New messages" is announced. Clust now does the same in the AppKit feed: when a session opens
(no row in common with the previous one) and it has a line, the line row goes to the top; if the new
replies fit on the end screen, the clamp keeps the view at the end (pinned). Root cause found on the
way: `scroll(toRow:)` measured only rows below the target, and unmeasured rows above take no room, so
the target sat at the top of the document and the view opened at row 0. It now measures a band above
too, which also fixes search reveal into unmeasured history. Spot check: 60 rows back opens on the
line (line top 1395, view 1380); 2 rows back stays pinned at the end with the line in view. A/B on
grow and width, 3 runs each: no regression (noise dominates; width 195-218 before, 63-103 after).

Snapshot of Claude.app merged (agent branch): `tools/re/check.sh` diffs the installed app against
`design/snapshot` in about 1 s when nothing changed and about 12 s on a new version; see
`docs/re/15-snapshot.md`.
