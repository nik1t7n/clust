# Feed bench: one meter for every feed engine

Why (2026-12-04): the owner reports the chat feed jumps, teleports, overlaps and lags, and Clust uses
300-500 MB. Before choosing how to rebuild the feed (SwiftUI today, an AppKit engine, or Rust GPUI)
every candidate is measured on the same real sessions, the same scripted scenarios and the same
metrics. This file is the contract every engine follows.

## Data

Fixtures are frozen copies of two real sessions (owner's, read only, never sent anywhere):

| name | session id (copy) | source | size |
|---|---|---|---|
| heavy | b6cc158d-c531-52e0-bb5e-98c17e5ec8ba | a large client workspace | 477 MB, 111k records |
| clust | 05b19141-a9a6-554e-8534-27358fac59f1 | claude-native b3f3ef77 (Clust dev session) | 118 MB |

Both live in `~/.claude/projects/-private-tmp-clust-fx-bench/`. The Swift engines open them through the
daemon like any session and load the last `N` messages (`bench load N`, default 1500). The rows the
feed shows are exported once per fixture as `rows.json` so an engine outside the app (GPUI) renders
exactly the same rows:

`/private/tmp/clust-bench/fixtures/<fixture>/rows.json`

```json
{"fixture": "heavy", "column_pt": 740, "font_pt": 16, "mono_pt": 14, "spacing_pt": 6,
 "rows": [
  {"i": 0, "id": "u-...",  "kind": "user",     "text": "...", "images": 1},
  {"i": 1, "id": "ap-...", "kind": "prose",    "text": "markdown source"},
  {"i": 2, "id": "ac-...", "kind": "code",     "lang": "swift", "text": "code"},
  {"i": 3, "id": "ag-...", "kind": "activity", "text": "Ran 3 commands", "detail": "text shown when expanded"},
  {"i": 4, "id": "at-...", "kind": "table",    "text": "| a | b |\n|---|---|\n| 1 | 2 |"},
  {"i": 5, "id": "...",    "kind": "block",    "text": "label", "height_pt": 320},
  {"i": 6, "id": "...",    "kind": "line",     "text": "one line notice / chapter / card title"}
 ]}
```

Rendering subset, the same in every prototype: `user` a right-aligned rounded bubble (max 85% of the
column) with its text, plus a 96x72 grey box per image; `prose` markdown paragraphs, headings, bold,
italic, inline code, bullet and numbered lists, block quotes, links as coloured text; `code` a
monospace box with a 1 px border, no syntax colours; `activity` one secondary-colour line, collapsed,
expanded shows `detail` in a monospace box under it; `table` monospace text in a box; `block` an empty
box of `height_pt` (mermaid, widgets, cards); `line` one secondary-colour line. Selection, hover
buttons, syntax highlighting and live widgets are out of scope for the prototypes (the SwiftUI
baseline does them, so it carries more work; the report says so).

## Frames

The test window is invisible (alpha 0, off screen), so there is no display refresh to follow. A frame
is a tick of a 120 Hz timer on the main thread (8.33 ms). Each tick: (1) read where the visible rows
are, (2) write a trace line, (3) apply the scenario's action for this tick. The work the engine does
after the action (layout, text, drawing) delays the next tick; `dt` is the real time between ticks.
A frame with `dt > 12.5 ms` is a hitch (a 120 Hz display would have missed a refresh).

## Trace (JSONL), one file per engine, fixture and scenario

`/private/tmp/clust-bench/traces/<engine>-<fixture>-<scenario>.jsonl`

```
{"ev":"meta","engine":"swiftui|appkit|gpui","fixture":"heavy","scenario":"flick_up","rows":3120,"viewport_h":690,"column_pt":740,"spacing_pt":6}
{"ev":"frame","k":0,"t":0.0,"dt":8.3,"input":0,"rows":[[812,-40.0,120.5],[813,86.5,48.0]]}
{"ev":"mark","name":"ready","t":231.0}
{"ev":"mem","name":"after","mb":142.1}
{"ev":"end","t":5012.4}
```

- `t`, `dt`: ms since the scenario started, ms since the previous tick.
- `rows`: every row that intersects the viewport: `[i, y, h]`, `i` the row index in `rows.json`,
  `y` its top in viewport points (0 = viewport top, down is positive), `h` its height. Rows added by
  the scenario get indexes after the fixture's last row, in the order they are added.
- `input`: the scroll applied right after this line, in points; positive moves towards the end (the
  content moves up). Scenario edits (text appended, rows added, width changed, row toggled) are
  `{"ev":"edit","k":..,"what":"..."}` lines.
- `mem`: physical footprint (`task_vm_info.phys_footprint`) of the engine's process, MB.

## Scenarios

All start with the fixture shown at its end, after a 1 s settle. Scroll inputs are exact point
deltas applied to the engine's scroll offset (for an NSScrollView: a continuous, pixel-unit
scroll-wheel event, which the view applies 1:1).

| scenario | actions | what must hold |
|---|---|---|
| `open` | open the fixture, show its end | `ready` mark = first frame with rows; mem after |
| `flick_up` | flicks towards the start: velocity 50 pt/tick decaying x0.97 per tick to < 1, repeated until the top or 3000 ticks | rigid motion = input every frame; no overlaps |
| `flick_down` | the same towards the end | same |
| `drag` | scrollbar-drag speed: 400 pt/tick towards the start for 100 ticks, then back | same; worst frame |
| `stream_end` | at the end: every 3 ticks append the next word of a real reply to a growing prose row; every 240 ticks finish it, add an `activity` row and a new prose row; 960 ticks | the last row's bottom stays at the same distance from the viewport bottom |
| `stream_reading` | scroll 1500 pt towards the start, 30 ticks rest, then `stream_end` for 600 ticks | visible rows do not move at all |
| `send_midturn` | `stream_end` for 240 ticks, add a `user` row (the owner's message sent mid-turn), keep streaming 360 ticks | as `stream_end`; no overlaps |
| `resize` | scroll 3000 pt towards the start, then the column width goes 740 -> 520 -> 740 pt over 120 ticks | the top visible row keeps its top (`y`) within 1 pt |
| `expand` | scroll 3000 pt towards the start; toggle the first collapsed `activity` row in the lower half of the viewport open, 60 ticks, closed, 60 ticks | rows above it do not move |
| `idle` | nothing for 360 ticks | no hitch; CPU |

## Metrics (tools/bench/analyze.py)

- frames, hitches (`dt > 12.5`), hitch time ms per s (sum of `dt - 8.33` over hitches / seconds),
  p95 / p99 / worst `dt`;
- layout breaks: in a frame, consecutive visible rows must sit `spacing` apart:
  `y[i+1] - (y[i] + h[i])` within 0.5 pt of `spacing`; overlaps (gap < spacing - 0.5) and holes
  (gap > spacing + 0.5) are counted with their worst size;
- unprompted motion: between frames, the first row visible in both moves by `m`; expected
  `-input` of the previous frame (0 when there is none, the last row's bottom fixed in `stream_end`
  and `send_midturn`); the error is `|m - expected|`, summed and worst;
- memory at `mem` marks; open time at `ready`.
