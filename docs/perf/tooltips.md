# Tooltips and interaction checks (2026-12-04)

## Problem

The owner saw the Edit tooltip under a user message drawn with its text running out of a box that sat
off to the side. That was not our tooltip: it was macOS's own `.help()` bubble. Since the feed, its rows,
action bars and copy buttons moved to AppKit, each SwiftUI piece lives in its own small NSHostingView.
SwiftUI environment values and named coordinate spaces stop at each hosting view, so the tooltip modifier
inside the feed found no tooltip centre (`@Environment(\.tooltipCenter)` was nil) and did nothing, and only
the system bubble showed. Our own bubble had a second, independent bug: `.fixedSize()` around
`.frame(maxWidth: 240)` measured the box at the text's one-line width, then laid the text out at 240 and
it wrapped to more lines than the box had, and a stack could propose a hair less height and SwiftUI then
dropped the last line with "...".

## What changed

- One `TooltipCenter.shared`, no environment. The anchor is read from AppKit at hover time: a zero-size
  `TooltipProbe` NSView behind every `.claudeTooltip` control, converted into the window's tooltip layer.
  The same `hover(from: view)` serves AppKit controls (composer `CButton`). Works in any hosting view or
  scroll view; it also removed a GeometryReader + onChange per tooltip control that ran on every scroll.
- A layer per window (`.tooltipRoot()`): main window, every sheet and popover. A tip carries its window
  and only that window's layer draws it.
- `TooltipBubble` sizes with `CappedWidth` (width = natural width up to 240, height at that width) and
  each text keeps its full height (`fixedSize(vertical)`). Placement is a `Layout` that sizes and places
  in one pass through the pure `TooltipGeometry.frame` (side, flip, keep inside the window).
- No system tooltips anywhere: all `.help()` became `.claudeTooltip()`; AXHelp still comes from
  `accessibilityHint`, so `t.sh find` keeps matching tooltip text.
- Message action buttons use Claude.app's two-line variant (title, muted detail) instead of one string.

## Checks that keep it fixed

- `tools/re/uilint.py` (every build and `t.sh lint`): no `.help(` / `toolTip =`; every `.sheet`/`.popover`
  content has `.tooltipRoot()`.
- `t.sh tooltips` (also in `tools/bench/gate.sh`): for every tooltip control on screen, the bubble box
  equals its text's box, it sits next to its control (gap at most 12 pt), never covers it, stays in the
  window; one tip is really shown and must be drawn where the geometry says; any system tooltip in the
  view tree fails. `t.sh tooltips show <text>` leaves a tip on screen for a snap; `t.sh tooltips why`
  lists every source with its window, visibility and anchor.

## Rejected

- Keeping `.help()` next to our bubble "for AX": it is what showed the misdrawn system bubble.
- A borderless child panel for tooltips (works in every window without roots): snaps of the test copy
  do not include child windows, so tooltips could not be checked visually; layers per window are enough.

## Stage 2: the feed's controls are AppKit, and tests run the owner's feed (2026-12-04)

- Message action bars (answer: copy, fork, quote, pin, time; user bubble: copy, edit, rewind, fork;
  a thought's copy), code block and step copy buttons and "Run in background" are AppKit
  (`AppKitControls.swift`: `CIconButton`, `CCopyButton`, `FeedActionBar`, `FeedRunInBackgroundButton`).
  No SwiftUI is left inside AppKit feed rows except whole hosted rows.
- Found on the way, same class of seam bug: the answer's action bar in the AppKit feed never showed,
  its hover lived in a SwiftUI @State that nothing set.
- The bar buttons stay in the accessibility tree while faded out (AppKit drops alpha-0 views; the web
  page keeps opacity-0 buttons), so VoiceOver and `t.sh press` reach them.
- Root cause of why such bugs reached the owner: test copies ran the classic SwiftUI feed while the
  owner's app runs the AppKit feed. Test copies now start on the AppKit feed
  (`CLAUDE_NATIVE_TEST_FEED=swiftui` for the classic one), the parity probes exist in the AppKit feed
  too (bubble, column), and `t.sh hover x y` drives every AppKit tracking area through `TestPointer`
  (enter, exit, move as the window server would), not only views wired to the test channel.
- `t.sh press` prefers an element whose name is exactly the text ("Edit" is not "edited: datetime").
- Checks after the change: height audit 285 rows differ=0 (answer bar slot rounded up like the hosted
  row), parity 1 skip of 51 on the AppKit feed, tooltips audit ok, Edit opens the editor via press.

## Stage 3 (2026-12-04): a behaviour contract any engine must keep

Problem: the owner wants the small interactions (hover, tooltips, click targets, bars, menus) fixed once
and impossible to break, through any rewrite (AppKit, Rust, GPUI). The checks so far (`t.sh tooltips`,
parity probes) read Swift internals, so a rewrite would lose them exactly when they matter.

Design: `tools/ax/contract.py` reads only what an accessibility client and the screen see. The element
tree comes from `axq dump` (external AX: SwiftUI builds its tree only for an outside client; the in-process
walk saw 6 elements, the external one 171), the click target from the in-process `axhit` hook (the test
window is off screen, so a system-wide hit test from outside lands on the menu bar), pixels from `snap`.

What it found on its first runs, all fixed at the root:
- "Quote in chat" wrapped onto two lines inside a one-line box. `CappedWidth` placed its text at the
  bounds the parent gave, rounded to pixels at a fractional position, a hair under the measured width.
  It now lays the text out at its own ideal width (no proposal) and only caps it past 240 pt, where the
  box keeps the full cap as Claude's CSS max-width box does. A mutation that takes 0.5 pt off the width
  fails the contract on every affected tooltip ("text wrapped to 44 pt inside a 66 pt box").
- The Search tooltip's accessibility frame included its shadow; the identifier now sits before it.
- Composer triggers had no accessible names; `CButton` names itself from its visible label or tooltip.
- Sidebar rows answered a hit test with their scroll area; the doc view returns the row part under the
  point. SwiftUI hosting views (header, tab strip, sidebar footer) answer with themselves, so `axhit`
  goes down the element tree to the frontmost element holding the point, as a click does.

Test-side rules that keep it from crying wolf, each general: the window's own traffic-light buttons are
the system's (skipped by subrole); a row with a nested chevron is pressed at a point off the chevron; a
row scrolled under the account footer counts as covered when the button on top (not its ancestor)
covers half of it; a live label (usage meter) is matched by frame.
