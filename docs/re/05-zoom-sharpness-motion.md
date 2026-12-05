# 05. Zoom, sharpness and motion

## Problem (2026-12-03)

The owner saw the clone as "soapy" next to Claude.app, with animations that felt off.

Claude.app runs at the user's zoom: `windowControlsZoomFactor: 1.2` in
`~/Library/Application Support/Claude/config.json`. The clone copied that zoom by putting
`.scaleEffect(1.2)` on the whole window.

## Measurement

A test harness rendered the same SwiftUI text four ways and dumped the Core Animation layer
tree. In every case the text and symbol layers (`CGDrawingLayer`, `ColorShapeLayer`) kept
`contentsScale = 2.0`.

| variant | transform on text layers | result |
|---|---|---|
| native size (16.8 pt) | 1.0 | sharp |
| `scaleEffect(1.2)` (old clone) | 1.2 | 2 px/pt bitmap stretched over 2.4 device px, blurry |
| `scaleEffect` + `.environment(\.displayScale, 2.4)` | 1.2 | same, contentsScale stays 2.0 |
| AppKit bounds scaling of the hosting view | 1.2 on the parent | same |

So no transform-based zoom is sharp. The zoom has to be a layout zoom, the way Chromium does it.

## Decision

- `UIZoom.factor` (Zoom.swift) holds the zoom. Every CSS px length in a view is written `12.z`.
  `DT.L` tokens are generated as `px * UIZoom.factor`, and `ClaudeType` font sizes come from
  `DT.L`, so fonts, SF Symbols, paddings and radii are all laid out at the real size.
- Hairlines (<= 1 px) stay unscaled, as in Chromium, which snaps 1 px borders to the device.
- The window root has `.id(uiZoom)`, so a zoom change rebuilds the tree with the new sizes.
  The render caches key on the zoom, and inline web views use `WKWebView.pageZoom`.
- `tools/re/zoomlint.py` runs inside `app/build-app.sh`. It fails on any raw layout literal;
  `--fix` rewrites them, and the codemod converted 832 sites. A line ending in `// zoom:raw`
  is an explicit exception.
- Self-check: `tools/ax/render_audit.sh` launches the app with `CLAUDE_NATIVE_RENDER_AUDIT`.
  The app walks its own layer tree and reports stretched bitmaps. This works even when the
  window is on another Space, where screenshots fail.

Rejected alternatives:

- Forcing `contentsScale` on layers after layout. SwiftUI recreates layers, and the walk on
  every update would cost a lot.
- Overriding `NSWindow.backingScaleFactor`. This breaks AppKit text views and conversions.
- Dropping the zoom to 1.0. The clone would then be smaller than the user's Claude.app.

Result: at zoom 1.2, 189 drawing layers and 0 stretched (`render_audit.sh`), and the window
capture shows Retina-sharp glyphs.

## Motion

Claude.app uses CSS transitions only, no springs. Counted in bundle 18.21953.0:

- `ease-out` / `--cds-ease-out`: x831
- `duration-fast` (60 ms): x238
- `duration-base` (200 ms): x211
- `duration-snap` (120 ms, `--cds-ease-snap`): x46
- `slow`: x17
- `sheet`: x9

The sidebar and panels use `transition-[width] duration-base ease-out`.

`ClaudeMotion` (Interaction.swift) maps these to roles: `panel`, `reveal`, `snap`, `fade`, and
`messageActions(visible:)` with Claude's own reveal-in delay. Every animation in the app uses
a role. The roles read `DT.T` / `DT.E`, so a token change arrives through `tools/re/update.sh`.

## Window minimum follows zoom (2026-12-03)

The window minimum was a fixed 840 pt, so at zoom 1.5 the sidebar plus the 420 px main column no longer fit and the content was cut off. `App.swift` now uses 700 x 480 CSS px times the zoom (840 x 580 pt at 1.2). Checked at zoom 0.8 and 1.5 with a 700 pt request: window clamps, nothing clipped. `render_audit.sh`: 162 layers, 0 stretched.
