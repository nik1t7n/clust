# Composer on AppKit (stage 6, 2026-12-04)

## Problem

The composer was a SwiftUI view (`ComposerView`, 1084 lines) around one NSTextView. The draft lived in an
`ObservableObject` the view observed, so every keystroke re-evaluated the whole view (popup lists, footer,
send button, tooltips, menus) and re-ran SwiftUI layout. It also re-evaluated for every daemon event of
any session, because it read `AppState` (the `tab` it was handed changed with every message).

## Measured (fast build, test copy, `chat` fixture; machine under load from other agents, so read the ratios)

| What | Before | After |
|---|---|---|
| `t.sh typebench 120`, main-thread CPU per key | 6.8 - 8.9 ms | 2.0 - 2.5 ms (best runs 1.2 - 1.7) |
| composer SwiftUI body evaluations per key | 1 | 0 |
| `publishes event status 40`, process CPU per event | 19.9 ms (15.7 with the composer view removed) | 13.3 - 15.3 ms |
| `publishes event msg 40` | 16.0 ms (13.9 without composer) | 11.8 - 13.0 ms |
| composer body evaluations / event | 1 | 0 |
| composer views changed by an event of another session | all (SwiftUI diff) | 0 (`composer_applies=0`) |

So the composer's share of an event was about 4.2 ms (status) and 2.1 ms (msg) of main thread; it is now
0 applied changes. For a tool event in the open session the composer still re-reads its tab facts once
(`composer_facts=40` for 40 events, microseconds, nothing applied): `AppState.tabs` is one observed
property, so any tab mutation wakes the tracking closure; a per-tab observable would make that zero too.

## Design

One NSView (`ComposerHostView`) embedded through one `NSViewRepresentable` (`ComposerView`, which takes
only the tab id, so MainWindowView re-evaluates nothing for it). It observes exactly what it draws, each
through `Observe.values`:
- the open tab's model, effort, mode, status, cwd: compared as a small struct, applied only if different;
- plan / context usage for the ring; the CLI model list and catalog (pickers); `autocompleteFiles`;
- the tab's draft: `DraftStore` now hands out one `@Observable DraftBox` per tab (text, images). A typed
  key writes the box and remembers the string, so the echo is ignored; a rewind, quote, history, dictation
  or sent message writes the box from elsewhere and the field follows.
Dictation and the HostUI requests (`/model`, `/effort`, `/usage`, `/permissions`) are Combine sinks.

Views: layer-backed `CView` pieces (`ComposerKit.swift`): label, icon (the Anthropicons outline), hover /
pressed button with the shared tooltip layer, surface, virtual list (slash and @ menus draw only visible
rows). Menus (model with Effort / More flyouts and Fast mode, mode, usage card) are views in one overlay
layer over the window content (`CMenuLayer`), so they are not clipped by the composer; the + menu stays an
NSPopover. Every length goes through `.z`, colours through `ClaudeTheme.*NS` / `DT.C.*NS`, fonts through
`ClaudeFonts`; zoomlint, colorlint and prefslint pass in the build.

Per keystroke now: text view insert, one box write, autocomplete update (a string scan), placeholder /
send button only when they change, text height (`ensureLayout`) and a relayout only when the line count
changes. Draft saving is scheduled once per burst (it used to snapshot and re-encode on every key).

## Alternatives rejected

- Keep SwiftUI and split the view into smaller observers: still SwiftUI layout per key and per event;
  does not reach the 4 ms target and leaves two composer implementations to keep in parity.
- NSMenu for the model / mode pickers: no Claude.app chrome (rows with badges, numbers, flyouts), and the
  digit shortcuts and hover flyouts would need tracking loops; an overlay view keeps the extracted look.
- Child NSWindow for menus: not captured by `t.sh snap`, and per-window appearance / zoom to keep in sync.

## Parity checks done

Typed text, IME path (`hasMarkedText` guards kept), Return / Shift-Return / Cmd-Return and the
`cmdEnterSends` preference (same key handler), history Up / Down, slash and @ menus with their ranking
(moved verbatim to `ComposerAutocomplete`), Tab / Esc / arrows in menus, paste and drop of images and
files (`pasteimage`, private pasteboard), image chips with hover remove, model / effort / mode / ring
menus (screenshots against the old render), tab switch keeps focus and each tab's draft, `t.sh parity
composer` 0 off of 3, `t.sh crashes` clean.

## Left out / not verified

- Real send, stop, queue and dictation were not exercised (a test copy must not bill a prompt; the code
  paths are the old ones: `sendCurrentDraft`, `interruptActiveTab`, `Dictation.toggle`).
- Light theme, zoom changes with the composer focused, drag-and-drop from Finder, and the + popover were
  not checked visually.
- "Buy credits" is now clickable while fast mode needs credits (it was inside a disabled button before).
- Clicking the card outside the text now focuses the text (Claude.app does this; the SwiftUI one did not).
- `typebench` restores nothing (run `clear` between runs); text length raises the per-key cost.
