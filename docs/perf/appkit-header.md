# The header in AppKit (2026-12-04)

## Problem

The centre column's header (title row, disconnect banner, fork breadcrumbs, tab strip) was a SwiftUI
tree in one hosting view inside the AppKit shell. Three seams kept producing small bugs that no check
could see:

- Its hover lived in SwiftUI, out of reach of the test pointer that drives every AppKit tracking area,
  so no test could ever see a hover state of the title or a tab.
- Its accessibility hit test answered with the hosting view instead of the button under the point (the
  behaviour contract's "a press lands on its button" failed for the tab strip's Close and Add).
- Its height reached the shell through `ShellMetrics.headerHeight`, set from `onGeometryChange`.

One rendering surprise came out of the port as well: the Share menu's label was handed by SwiftUI to
AppKit's borderless menu button, which ignored the declared secondary ink and 28 pt frame, so the icon
was drawn white and off its slot. The AppKit header draws it as declared.

## Design

`AppKitHeader.swift`: `HeaderBarView` is a plain AppKit view built from the shared controls (`CButton`,
`CIconButton`, `CLabel`, `CIcon`). It observes one `HeaderModel` value (Observation) and lays out only
when that value changes; it reports its own height. Menus are `NSMenu`s built on click (the same menus
SwiftUI's `Menu` produced). Tabs are real buttons in the accessibility tree, named by their title.

New shared pieces: `CButton.Style.title` (the title row's ghost icon buttons), `CIconButton(symbol:)`,
`CIcon.symbolWeight`, `CLabel.lineHeight`, `centred(_:_:)` (centring on the device pixel grid, rounded as
SwiftUI rounds, not floored), `NSColor.faded(_:)` (SwiftUI's `.opacity`: multiplies the token's alpha;
`withAlphaComponent` replaced it and turned the translucent hover fill near-opaque), `CStarburst`.

The SwiftUI header (`CenterHeader`, `UnifiedHeaderBar`, `SessionBreadcrumbsBar`, `CompactTabStripBar`,
`TabPill`, `InlineTitleField`) was deleted.

## Verification

Before the port, the contract recorded the SwiftUI header (`t.sh contract header`): at rest, a hovered
title, the sidebar folded, two tabs, a hovered tab. Against those images the AppKit header matched in
size and layout. The differences that remained, each checked by eye on a zoomed crop:

- Share icon: drawn as declared (see above). Intended.
- Title text: one device pixel lower and 0.5 % wider. This is the difference between the two text
  rasterisers; centring on the exact line height with or without leading lands on the same pixel.
- Second tab title: SwiftUI truncated it although it fit (173 pt in a 175 pt cap); AppKit shows it whole.
- Hover states: now visible to the test pointer (the SwiftUI goldens had none).

Goldens were then recorded from the AppKit header. Gate: lints ok, height audit 0 of 285, rows equal,
parity 1 skip of 51, tooltips 26 of 26, contract 7 of 7, 0 crashes. Inline rename was checked through
the new `rename` hook: the field takes focus with the title selected, Escape cancels.

## Contract hardening made on the way

- Image comparison is blurred by 1.5 device px and takes the best of the shifts within 2 px. Measured:
  sub-point drift after a resize 0.0 to 0.12 %, one icon swapped 0.44 %, a bar gone 5 %; threshold 0.25 %.
- The image check reopens the fixture and scrolls to the end, and picks the last message of each kind,
  so earlier checks (tab switching, scrolling) do not change what it photographs.
- The contract closes every tab but the fixture first (a test copy restores the owner's last session).

## Later

- After a resize to the same width the feed lays out 0.1 to 0.3 pt off its fresh layout (seen as the
  drift above). Invisible, but a sign some width-dependent value is kept from the wider layout.
- The sidebar's own nav buttons (`TitleNavCluster` in `SidebarView`) are still SwiftUI; they go with the
  sidebar's title row.
- The Environment panel and the workspace drawer are still SwiftUI (next stage).

## Invisible composer menus (found after the install, same day)

The owner's composer triggers (model, permission mode) "did not click". A click trace (`ClickTrace.swift`,
on only while `~/.claude-native/trace-clicks` exists, writes `~/.claude-native/clicks.log`) showed every
press landing on its `CButton` and every menu opening and closing on schedule: the menus were there and
never seen. `CMenuLayer` was added into the window's content view, which is SwiftUI's hosting view; it
owns the order of its layers and composited the AppKit shell over the foreign view. Test copies missed it
because the snapshot hook painted the menu layer on top by hand (the hosting view's cached display skipped
it), so the test showed exactly what the screen did not.

Fix: the layer lives in the window's frame view, right above the content view. The snapshot no longer
paints anything by hand, so an overlay that is not drawn by the real path is missing from the test image
too, and uilint rule 3 refuses any subview added into a window's content view.

## Jumping "More models" flyout (2026-12-05)

Problem: pointing at "More models" made the model menu jump up and down without end. The flyout (11
rows) is taller than the main column, the menu view grew to hold it, and the menu was placed by its
whole frame's bottom edge, so the main column moved up by the difference (134 pt measured). The row
slid out from under the pointer, the row now under it closed the flyout, the menu shrank back, the
row returned under the pointer, and so on. Hovering also rebuilt every row, which reset their hover.

Change: a menu has an anchor (`ComposerMenuView.anchor`, the main column) that hangs from the trigger
and never moves; a flyout grows the menu around it, level with its row, upward when it would pass the
main column's bottom, downward only when the window ends above (`headroom`). Hovering swaps only the
flyout. Rejected: a separate flyout view in the menu layer (the outside-click monitor and closing
would have to track two views for no gain).

Guard: `t.sh contract steady` points at every row of the model and permission menus and fails when the
row under the pointer moves, when the window keeps changing while the pointer stands still, or when a
flyout row lands outside the window. On the old code it failed with "moved it from 804,773 to 804,639"
and "the menu kept changing"; on the new code it passes, as does the whole contract.
