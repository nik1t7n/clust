# Icons, ink and the sidebar title row (2026-12-05)

## Icons are Claude.app's own

Problem: the owner saw icons that did not match Claude.app (the composer plus and microphone, the header
buttons, the plus menu). Claude.app draws every icon with its Anthropicons variable font; Clust still had
about 70 SF Symbols (12 in AppKit views, 61 in the remaining SwiftUI views), with other shapes and strokes.

What was read: Claude.app's CDS Button (`shared-frame-*.js`, `ol`/`sl` variant maps) and its press CSS
(`.cds-btn-press-ghost`). A ghost or secondary Button inks its content `text-primary`, `aria-pressed` turns
it `text-accent`; hover and an open menu fill `--cds-fill-button-ghost-hover`; a press adds a
`--cds-fill-ghost-hover` layer on top. A tally of every icon-only Button in the bundle (X 86, DotsHorizontal
34, Trash 25, ...) shows `text-secondary` only where a call site adds it (a tab's close, some row actions).
The composer's plus (`chat-input-attach`) and dictate button add nothing, so they are text-primary.

Change: AppKit `CIcon` has no SF initializer any more (the SF path is only the font-missing fallback);
SwiftUI views draw `ClaudeSymbol(name)`, one table from the names those views pass around to the Claude
glyph of the same meaning (`ClaudeSymbols.swift`), a missing name is logged and drawn as a placeholder.
`CIconButton.quiet` separates Claude's plain ghost button (primary ink) from the `text-secondary
hover:text-primary` ones. Plus menu glyphs are Claude's: Attachment, FolderPlus, SlashShortcutCommand,
Plugin. In dark mode the hover and press fills already matched; only the ink and the shapes were off.

Guard: uilint rule 4 refuses `Image(systemName:)`, `systemImage:` and `NSImage(systemSymbolName:)` outside
a line marked `uilint:fallback`.

## The sidebar title row never overlaps the window buttons

Problem: at the owner's sidebar width (230 css px) the title row (window-button inset, toggle, back,
forward, search, new session, Code: about 272 css px at 109.5% zoom) did not fit. SwiftUI centred the
overflow, so the toggle slid onto the window buttons and Code was cut at the sidebar edge.

Change: the sidebar's minimum width is Claude.app's 200 or the title row's measured width, whichever is
larger (`SidebarGeometry.titleRowWidth`, from the window-button spacer, the control size and the gaps, so
zoom and full screen move it), applied when the width is read as well as when it is dragged. The row is
anchored at its leading edge, so anything that still does not fit runs off the trailing edge, as Claude.app's
`shrink-0` flex row does, never back over the window buttons.

Guard: `t.sh contract fit` sets the sidebar to 200 and fails when two title-row buttons overlap, the window's
own buttons included. On the old code: "Hide sidebar and AXMinimizeButton overlap"; on the new code it passes.

The contract now pins the sidebar width (`t.sh sidebar 288`, never saved): the test copies share the
owner's prefs, so the header images used to change size whenever the owner dragged the sidebar.

## Feed: bottom jitter and step-collapse overlap (2026-12-05)

Problem, from the owner's screen recording (120 fps, frame-by-frame row-profile matching): pulling
the feed past its end during a live turn made it shake. The per-frame shifts interleaved the
elastic return (22, 19, 17 px) with one-frame snaps back to the end (-4 px): every batch of live
tokens re-ran `update(rows:)`, which put a pinned feed at its end with `setOffset`, and the clamp
cut the rubber band that AppKit was animating. Fix: the feed tracks the live scroll
(`willStartLiveScroll` / `didEndLiveScroll`); while the reader's gesture holds the view past
either end, `setOffset` leaves the position to the band, and at gesture end a pinned feed goes
back to its end. A synthetic check was tried and dropped: setting the clip's bounds by hand is
clamped by NSClipView itself, so only a real trackpad gesture produces the band.

Second glitch: closing a "Run command" step drew "Thought process" and the next steps over the
closing command's text. The close animation shows a snapshot of the old row clipped from the
old height to the new one, but the snapshot is transparent between glyphs and the row's new,
shorter content under it showed through. Fix: the clipping layer is opaque in the canvas colour
(`ClaudeTheme.bg100NS`, resolved in the row's appearance), so only the old look is visible until
the clip reaches the new height.
