# Sidebar and window shell on AppKit (stages 4 and 5 of appkit-migration.md)

## Stage 4 done (2026-12-04): the sidebar list on AppKit

### Problem and how it was measured

The owner feels the sidebar lag on hover. `t.sh publishes event status 40` (a session that is not open
goes running / idle, one dot changes) cost 8.5 ms of main thread in the fast build after stage 1; the
profile showed the SwiftUI list re-diffing and laying out every row. Speed of light: one row's dot,
about 0.1 ms; hover is a layer colour change in the next frame and no work for any other row.

### What was built (`SidebarAppKit.swift`, `SidebarTree.swift`, `SidebarView.swift`)

- `SidebarListController`: an NSScrollView over a flipped document view. The list is a flat array of
  `SidebarEntry` (section header, group header, row) with fixed heights, so every position is
  arithmetic: nothing is measured, nothing is estimated. Only rows within 120 px of the viewport have
  views, recycled from three pools (row, header, group), the same idea as the chat feed engine.
- Data: `Observe.values` reads exactly what the list draws (the tree keyed by `sidebarRevision`, search
  query and project filter; the active session; which open tabs have an unread completion; the
  sidebar model's order). A change rebuilds the entries, diffs them by id and re-configures only the
  views whose entry changed (`SidebarEntry` is Equatable).
- Hover: one tracking area on the document view. The controller finds the row by binary search over the
  tops and flips `hovered` on that row alone; the row's `updateLayer` sets the layer background. The
  trailing "..." button, its own hover fill and the title colour change with it. In test copies the same
  path is driven by `t.sh hover` (needs `CLAUDE_NATIVE_TEST_HOVER=1` at start, as the SwiftUI hover did).
- Rows are passive: all mouse handling is in the document view (click, drag, context menu), so a click
  never depends on which subview is under the cursor. A click is decided from the row's own regions
  (chevron, "...", the rest opens the session). No nested tracking loops.
- Drawing: titles are labels (`SidebarLabel`), icons are `GlyphView` (the Anthropicons outline from
  `ClaudeIconFont` in a CAShapeLayer, recoloured in `updateLayer`), the status dot is a CALayer; the
  running dot blinks with a CABasicAnimation (0.3 to 1, 0.6 s autoreversing, as the CSS keyframes), so
  it costs no main-thread time.
- Menus: `SidebarMenus` builds the session menu ("..." and right click) and the "Group and sort" menu as
  NSMenu with the same items, order and single-key shortcuts as the SwiftUI menus. `t.sh sbmenu` prints
  both without showing them (a shown menu blocks the main thread in its tracking loop).
- Reorder: dragging a top-level row starts an NSDraggingSession (own pasteboard type, drag image from the
  row layer); the document view is the destination, highlights the target row and writes the new order
  through `sidebarEdit("reorder")`, the same call and rule as before (same section, top level only).
- Accessibility: a row is a group whose children are buttons, as the SwiftUI row was: the whole-row open
  button named by the title, the nested-sessions chevron ("Hide nested sessions" / "Show nested sessions,
  2 need input") and "More options". `t.sh find` / `press` and the `strings` parity item work unchanged.
  The elements are kept by the row (the system does not retain them: without that, `find` saw empty
  nodes).
- Reverse-engineered values: every length is `.z` (SidebarMetrics: row 32, radius 8, indent 20, slot 28,
  control 24, pad 10, section header 40 with 16 above, group header 28, gap 2, side 8), fonts come from
  `ClaudeFonts.nsFont(ClaudeType...)`, colours from the `DT.C.*NS` tokens; zoomlint, colorlint and
  prefslint pass in every build. The row carries the `sidebar.row` parity probe.
- Deleted: the SwiftUI list, `SidebarSessionRow`, `SidebarSectionHeader`, `SidebarGroupHeader`,
  `SectionViewMenuItems`, `SessionContextMenuItems`, `RowReorder`, `RunningDot`, `SidebarItemsCache`
  (about 850 lines). `SidebarTree` (the pure tree builder) moved unchanged to its own file.

### The second root cause: "another session changed" re-rendered the window

After the list was AppKit, `publishes event status 40` still cost 10.9 ms (it had been 15 ms with the
first AppKit build, the old SwiftUI list was not the only reader). The profile (`sample`, main thread)
showed a SwiftUI update of the whole window per event: `windowBody`, `UnifiedHeaderBar` and
`ComposerView` were re-evaluated, plus a full `NSHostingView.layout`. Causes, each a general class:

1. Readers of the whole `sessions` array that only need one session: `activeSessionSummary` (title bar,
   pin button), `activeBreadcrumbs` (read by the window body to decide whether the breadcrumb bar shows)
   and the breadcrumb rows. Fix: one `@Observable SessionCell` per session summary
   (`AppState.sessionSummary(_:)`, cells synced in the `sessions` observer, created on first read so a
   view that asks early still hears about it). A view that shows one session now depends on that cell
   only; the sidebar is the one reader of the whole list.
2. Writes of an unchanged value. Observation notifies on every write, and a status event does
   `sessions[i].status = status` and refetches `get_info` into `daemonInfo`, which the composer, the
   title bar and the account footer read. Fix: `sessions` status is written only when different;
   `DaemonInfo` is Equatable and `setDaemonInfo` stores only a different value (4 call sites).

### Measured (fast build, test copy, `chat` fixture open, owner's real session list)

| What | Before | After |
|---|---|---|
| `publishes event status 40`, process CPU per event | 8.5 ms (stage 1 report); 10.9-15.6 ms with the AppKit list and the window still invalidated | 1.7-1.9 ms |
| of which the sidebar (entries rebuild + diff), from `sample` | not separable (SwiftUI list) | about 0.4 ms |
| hover change incl. display flush, `t.sh sbhover` | not measured (SwiftUI hover path) | median 0.16 ms, p95 0.3 ms |
| `publishes event msg 40` (tool call in the open session) | 8.3 ms | 13.1-13.3 ms, but not comparable: every run appends 40 rows to the fixture, and the sample shows `ComposerView`, `UnifiedHeaderBar` and `LiveFeedRows` (the open tab's own changes), the sidebar is about 10 ms of 4 s |

The remaining 1.7 ms is process-wide CPU: the `get_info` round trip and JSON decode on a background
thread, and the entries rebuild. The main thread is idle between events in the sample (all samples in
the run loop wait, apart from about 67 ms of sidebar rebuild over 165 events).
Numbers are from a machine with load 10-70 (other agents building); compare only against runs of the
same kind.

### Parity

`t.sh parity sidebar`: 2 of 2 ok (row height 32, radius 8). `t.sh parity strings`: 6 of 6 ok (the
nested fold string is found through the AX tree). Visual: the list renders with the old geometry and
colours (title ink at 0.92 alpha, active and hover fills, 6 px dots, PR glyph with count, caret after the
title, pinned `</>` slot, group and section header offsets); a screenshot diff against the previous build
was not made (no second build of the old code was available while the machine was loaded).

### Alternatives rejected

- NSTableView / NSOutlineView: rows are fixed height and the data is a flat array, so a table adds
  cell reuse machinery, selection styling to fight and the NSTableView AutoLayout crash seen before
  (commit e6616b6), for nothing the arithmetic does not give.
- A tracking area per row: recycled rows would need re-adding, and a scroll without mouse movement
  leaves stale hover; one area plus arithmetic is simpler and costs nothing per row.
- Rows as NSButton or NSControl subviews: each needs its own hit testing and VoiceOver wiring and the
  click depends on the subview under the cursor; passive rows plus one mouse owner is smaller.
- Drawing text with `draw(_:)`: labels are already layer backed, hold the truncation and AX, and are
  few (a screen of rows). Revisit if a profile ever shows them.
- Diffing in the observer instead of rebuilding: the tree build is about 0.4 ms for the real list;
  rebuilding and comparing entries is simpler and exact.

### Left out on purpose

- The title row (back / forward / search / new session) and the account footer stay hosted SwiftUI
  above and below the list; they change rarely and move with the window shell in stage 5, where the
  custom tooltips (a SwiftUI overlay in the window root) can be replaced in one place.
- The width drag handle stays the SwiftUI `SidebarResizeHandle` and `SidebarWidth`; stage 5's split
  container owns the width. `t.sh sbench` (the drag) measures 11 ms per tick, all window layout.
- No autoscroll while dragging a row near the list edge; no animation of expand / collapse of a family
  (the SwiftUI list had none either; stage 2's Core Animation transition work can add it).

### Not verified

- Drag reorder end to end: a synthetic event cannot start an AppKit drag session; the destination and
  the reorder arithmetic are the previous ones, the session start and drop were not driven.
- Right click and the "..." button open the NSMenu only by a real click (a shown menu blocks the test
  copy); the menus' contents were verified with `t.sh sbmenu`, their actions were not clicked.
- Light appearance and zoom other than 1.095 were not looked at (colours are dynamic NSColors, lengths
  are `.z`, a zoom change rebuilds the tree through `.id(uiZoom)` and so makes a new controller).

## Stage 5: window shell

### Problem

One root `NSHostingView` held the whole window, so any `@State` change in `MessageListView` (jump
button, find, reading position) or any width change re-laid out the whole SwiftUI graph: about 15
percent of a resize frame, 15-30 ms per row open/close or panel toggle (coordinator's measurement).

### Design (`WindowShell.swift`, `MainWindowView.swift`)

- `ShellView` (flipped NSView, one `NSViewRepresentable`) owns the frames of the panes: sidebar,
  title bar plus tab bar (`CenterHeader`), feed pane (`FeedPane`: feed, composer, find bar), the
  Environment panel, the workspace drawer, peek sidebar, hover strip, zoom HUD. Each pane is its own
  `PaneHost` (`NSHostingView`, `sizingOptions = []`, `safeAreaRegions = []`), so a state change in one
  pane lays out only that pane. A pane that is not shown has an empty root (no live SwiftUI graph).
- Frames are plain arithmetic from the model (`showSidebar`, panels, peek, hud) read through
  `Observe.values`; the header height comes from `ShellMetrics` (`onGeometryChange`; the hosting
  view's intrinsic size did not follow content that appears later).
- Open / close: frames are final after one layout; the panes slide with additive
  `transform.translation.x` (+ opacity for the side panes) on their layers, `DT.E.cdsEaseOut` over
  `DT.T.cdsDurBase`. The center column keeps its old width while it shrinks and is re-wrapped once at
  the end (timer at duration + 20 ms); closing panes are hidden then.
- Tooltips: one shared `TooltipCenter`, every pane reports anchors offset by its origin in the shell
  (`tooltipOrigin`, `paneRoot`); the `TooltipLayer` stays on the root.
- Narrow-window collapse (< 1160 px) kept.

### Alternatives rejected

- Keeping one hosting view and only moving the feed state out: the root graph still re-lays out on
  every width change and panel toggle.
- `NSSplitView`: its divider and collapse animation own frames we need to compute ourselves (hold the
  center width, peek overlay, responsive rules), so a plain frame calculation is shorter and exact.

### Measurements (`tools/bench/quick.sh appkit panel,grow,width heavy`, loaded Mac, same build flags)

| scenario | main-thread ms/s before | after | hitches before / after |
| --- | --- | --- | --- |
| panel open/close | 360 | 49 | 28 / 3 |
| row open/close (grow) | 117 | 25 | 4 / 1 |
| width resize | 395 | 61 | 55 / 11 |

`t.sh publishes event status 40`: 1.2 ms per event (was 1.7-2.3, 8.5 at the start of stage 4).
`sbench`: 9.4 ms per tick (11 before): the drag still re-wraps the feed column each tick.

### Not verified / left out

- The slide itself: the invisible test copy does not tick Core Animation, so snapshots show the
  start state of an animation; the end state (frames, hidden panes, re-wrap) is by timer and was checked.
  The look of the motion was not seen in a visible window.
- Peek sidebar, hover strip and zoom HUD ported by the same arithmetic, driven only partly.
- Parity: `t.sh parity all` 51 items, 0 off (one dark-theme row is skipped by the tool).
