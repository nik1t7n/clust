# Testing Clust

One command does all UI testing: `tools/ax/t.sh`. It builds this checkout, launches an invisible
copy of it, drives it in-process and stops it. Nothing here ever opens, drives, activates or
kills the owner's app.

## What to open, and what never to touch

| Open | Never touch |
|---|---|
| your checkout's `dist/Clust.app`, only through `t.sh start` | `/Applications/Clust.app` and the old `/Applications/ClaudeNative.app`: the owner's app |
| | any process you did not start with `t.sh` (pkill/killall by name, `open` by hand) |
| | screencapture, global mouse or keyboard events, computer use on Claude.app or Clust |

The test copy runs the same AppKit feed as the owner's app (`CLAUDE_NATIVE_TEST_FEED=swiftui` for the classic
SwiftUI feed). `t.sh hover x y` reaches every AppKit view with a tracking area and SwiftUI hover sites when the copy
was started with `CLAUDE_NATIVE_TEST_HOVER=1`. `t.sh tooltips` checks every tooltip in the window (docs/perf/tooltips.md).

`t.sh contract [names|targets|tooltips|actions|flows|images|update]` is the behaviour contract
(tools/ax/contract.py): what the window must do whatever draws it (SwiftUI, AppKit, a Rust or GPUI
rewrite). It reads only what any accessibility client and the screen see (elements, a click's hit
element, pixels) and drives only hover, click and keys, so it survives a rewrite unchanged. Every
button has a name, a press at a button lands on it, every tooltip shows next to its control inside the
window and hugs its text, message actions show on hover where Claude.app puts them and go on leave,
Edit and the model and permission menus open and close, and golden crops of the bars and a tooltip
match `tools/ax/contract_golden/` (`t.sh contract update` after an intended change). The gate runs it.
An engine port only has to answer the `axhit x y` and `ax` hooks (what a click at a point lands on,
the element tree) the way an accessibility client sees them.

The test copy is an accessory app: no Dock icon, it never becomes active, and its window is
transparent, ignores the mouse and sits past the right edge of the screens. The owner keeps
working; the copy keeps testing.

## The loop

```bash
tools/ax/t.sh build            # swift-only rebuild into dist/Clust.app, incremental and optimized (app/swift-build.sh: ~5 s after an edit); "build full" = app/build-app.sh
tools/ax/t.sh start            # stop the previous copy, launch, wait until it answers: "<pid> ready in 1s"
tools/ax/t.sh newtab /private/tmp/my-test   # a session tab of your own; answers "active=new cwd=... test=yes"
tools/ax/t.sh focus            # the visible composer ("focus x y" = the field at that point)
tools/ax/t.sh type "hello"     # answers "ok text=<the field's real text>"
tools/ax/t.sh snap /tmp/a.png  # 2x render of the window; crop with sips before reading
tools/ax/t.sh crashes          # crash reports since the last start; run after every scenario
tools/ax/t.sh stop
```

Driving commands: `snap <png>`, `find <text>`, `press <text>`, `menu <title>`, `click x y`,
`move x y`, `hover x y`, `scroll x y dy` (moves the clip view directly, SwiftUI does not see it as a user scroll), `wheel x y dy [steps]` (real pixel wheel events handed to the scroll view under the point, never posted to the system; use it for anything that depends on SwiftUI's scroll state: paging, scrollPosition, scrollTo), `type <text>`, `clear` (empty the focused field), `key return|escape|tab|up|down|delete`,
`size w h`, `focus [x y]`, `newtab <tmp dir>`, `open <path>`, `session <id>`, `bench [steps]`, `perf ...` (boot, switch, stream, mem, rpc, hitch: docs/re/07-frontend-audit.md "Performance pass 4"), `info`.
Points are window points from the top-left. `status` shows the copy and its daemon; `gc`
removes dead test folders and, when no copy is alive, orphan test daemons.

Rules that keep runs fast and honest:

- `start` already waits for readiness; do not add sleeps for it.
- Check what a command answers. `type` returns the field's text, `press` the element it hit;
  an `err ...` answer is a failed step, not noise.
- Keep the copy warm between checks; restart only after `build`.
- One to three representative scenarios per change, then `crashes`.

## Sidebar (AppKit list)

`t.sh sbhover [n]` times n hover changes over the rows (main thread, display flush included), `t.sh sbmenu` prints the
session and section menus without showing them (a shown NSMenu blocks the copy's main thread), `t.sh sbench` drags
the width. `t.sh hover x y` reaches the AppKit rows only when the copy was started with `CLAUDE_NATIVE_TEST_HOVER=1`
(as for SwiftUI). `t.sh find` / `press` see each row as a group of buttons (open, nested fold, More options).
Why and numbers: docs/perf/appkit-shell.md.

## Fixtures: sessions to look at, without sending a prompt

```bash
tools/ax/t.sh fixture all            # chat tools todos subagent compact errors thinking long
tools/ax/t.sh fixture tools open     # write one and show it in the running copy
```

Each kind is a realistic Claude Code transcript (JSONL in the real 2.1.x shape: tool_use/tool_result
pairs with `toolUseResult`, `compact_boundary` and `api_error` notices, thinking blocks, the interrupt
turn, a Task call with nested steps) written to `~/.claude/projects/-private-tmp-clust-fx-<kind>/`
with its cwd under `/private/tmp/clust-fx/<kind>`, so the sandbox lets tests type into it. Ids are
fixed (uuid5 of the kind): running it again overwrites, never piles up. `long` has 2000 records for
paging and memory. Add a kind in `tools/ax/fixtures.py` (one function). Why: every agent used to
hand-write a transcript or type into a live session; shapes drifted and runs could not be compared.
The session list loads a moment after `start`; `fixture <kind> open` retries until the copy knows it.

## Parity: is Clust what Claude.app is, in seconds

```bash
tools/ax/t.sh parity all             # or feed | composer | sidebar | chrome | theme | strings
tools/ax/t.sh dump composer          # what the copy measures, as JSON, to add an item
```

`parity` opens the `chat` fixture in a wide window, measures the copy in dark and light, reads the
expected values from the extracted Claude.app (`tools/re/parity_data.py`: CSS variables resolved the way
a Mac renders them) and prints `area, item, Claude.app, Clust, ok|off` in about 3 seconds. Frames are
measured live from the view tree (views tagged `.parity("area.name")`, `ParityProbe.swift`); colours are
read from the rendered pixels and from the semantic colours in both appearances; a corner radius cannot
be measured, so the tag declares the constant the view uses. An item is one line in `ITEMS` in
`tools/ax/parity.py`; a measured thing needs its view tagged first. Tolerance: 0.3 CSS px, 3/255 per
colour channel.

Why a second extraction (2026-12-03): `design/tokens.json` is replayed with the iOS-only `@supports`
block (rem scale 16/17), so every length in it, and in `Generated/DesignTokens.swift`, is 6% smaller than
on a Mac (pad-lg 15.06 instead of 16, composer radius 13.18 instead of 14), and the dframe layer
(sidebar, header sizes) is missing. Parity compares against what Claude.app draws on a Mac, so
`parity_data.py` re-runs the same extractor without that block. Fixing `tokens.json` itself is a one-line
change in `iter_rules` (skip `@supports` containing `touch-callout`) that moves every `DT.L` length at once.

## Lint: colours come from tokens

`tools/re/colorlint.py` runs in every build (next to `zoomlint.py`; `t.sh lint` runs both). A hex string,
`Color(red:...)`, `NSColor(calibratedRed:...)` or `CGColor(red:...)` in a view file fails the build; views use
`ClaudeTheme.*` / `DT.C.*`. The exceptions that exist today are listed with reasons in
`tools/re/colorlint.allow` as a ratchet (counts only go down; `colorlint.py --update` after a clean-up).
A line ending in `// color:raw` is skipped on purpose.

## After a Claude.app update

`tools/re/drift_check.py` (one command, also run by the LaunchAgent) writes `docs/re/drift/<version>.md`.
Besides tokens, control requests, slash commands and the CLI shape it now reports changed UI strings
(en-US, all of them counted, the first 25 shown, tracked ones named when they vanish) and changed class
strings of the components parity tracks (`TRACKED_CLASSES` / `TRACKED_STRINGS` in `parity_data.py`, one line
each), compared with the previous version's extracted folder. Then `t.sh parity all` shows what to fix.

## Clicking

`click x y` reaches Buttons and AppKit controls. It does not reach a SwiftUI `.onTapGesture` (the session tabs):
use `tab` (list) and `tab <n>` (select) instead. Cause not found after four tries (the hit view is
SwiftUI's scroll container; queuing the events, delaying the up, making the window key all changed nothing).

## Real sessions are read-only to tests

The test copy lists the owner's real sessions. A test daemon (its socket is under /tmp) refuses
every request that sends a prompt, changes a session, runs a shell command or calls a non-read
control (anything but `get_*`, `list_*`, `mcp_status`) unless the session or folder lives under
/tmp; the answer is `sandbox: test daemon refuses ...`. Title and archive overrides go to the
test daemon's own folder. So: create your test sessions in a folder under /private/tmp, and
The copy reopens the owner's last session on launch, so `type` and `key return` refuse while
the active tab is not under /tmp (`info` ends with `test=yes|NO`). Treat a `sandbox:` error as "you are not in your own session", never as something to work around.

Why: on 2026-12-03 two agents ran `open <tmp folder>`, which did not switch the active tab, then
typed and sent test prompts into the owner's real session. Implementation: `daemon/src/sandbox.rs`.

## Why it works this way (2026-12-03)

Measured failures of the previous harness, from an audit agent's run:

| Problem | Effect | Fix |
|---|---|---|
| copy found as "the ClaudeNative pid that was not there before" | picked another agent's copy or the owner's app when two started together | a one-off launch token; the app writes its pid to `/private/tmp/claude-native-test/runs/<token>` once its command channel listens |
| pid kept in `$TMPDIR/pid`, shared by every agent | agents drove and killed each other's copies | pid kept per checkout in `.test/pid`; `t.sh` acts only on a live copy whose binary is this checkout's `dist/Clust.app` |
| fixed `sleep 2.5` as "ready" | flaky first commands | `start` repeats `info` until the window answers `ok` |
| rebuilt binary copied over the launched one | next launch killed: SIGKILL, Code Signature Invalid (9 reports in one hour) | `build` removes the file, then copies a new one |
| `App.init` set the regular policy and activated after test mode set accessory | the test window came to the front over the owner's apps | policy and activation only outside test mode |
| forgotten copies | 17 stale copies' folders, timers polling, Mac slows down | copies quit after 15 idle minutes (`CLAUDE_NATIVE_TEST_IDLE`), remove their folder on quit; `gc` |
| one test daemon socket for all checkouts | a worktree's copy served by a daemon built from other code | one socket per checkout; restarted when the bundled `clauded` is newer |
| `focus` took the first editable text view, `type` sent key events to a window that is never key and answered `ok` | text never landed while the test reported success | `focus` picks the visible field; `type` inserts like the input system and returns the field's text |

The `type` check also found a product bug: after switching tabs, the composer's coordinator kept
the first tab's binding, wrote keystrokes into that tab's draft and the field was reset to empty.
`ComposerTextView.updateNSView` now refreshes the coordinator.

Implementation: `tools/ax/t.sh` (launcher and state), `tools/ax/testctl.sh` (command file
channel), `tools/ax/axq.swift` (external accessibility for `find` and `press`),
`app/Sources/ClaudeNative/TestHooks.swift` (the in-app side).

## History-search UI without the real index

```bash
python3 tools/ax/searchfx.py     # 3 sessions under /private/tmp/clust-fx/search-* and the mock's unit list
CLAUDE_NATIVE_TEST_SEARCH_FIXTURE=/private/tmp/clust-fx/search-mock.json tools/ax/t.sh start
tools/ax/t.sh menu Search        # Cmd+Shift+K: Messages scope; type, `key down|return`; `menu "Find in Session"` for Cmd+F
```
`SearchMock.swift` answers `search`, `search_status` and `get_transcript` with `around_uuid` only when the copy was
started by t.sh (`CLAUDE_NATIVE_TEST_WINDOW=1`) AND the fixture variable is set; the owner's app has neither. A daemon
that has `search` is used as is (the first search probes it for 1.5 s). `CLAUDE_NATIVE_TEST_SEARCH_SEMANTIC=off|unavailable`
shows the "?" indicator.
