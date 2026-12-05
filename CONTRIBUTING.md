# Contributing to Clust

Thanks for helping. Clust is a native macOS home for Claude Code: a SwiftUI and AppKit client
(`app/`) and a Rust daemon, `clauded` (`daemon/`), that runs the official `claude` CLI. This page is
everything you need to build it, test it and send a change.

## Set up

You need macOS 15 or later, Xcode 26 (Swift 6.2), a stable Rust toolchain, Python 3, Node.js and the
`claude` CLI signed in to your account. The generated design data is in the repository. Install
Claude.app too: the first build then takes its fonts and host tools from your copy
(`tools/re/ensure-generated.sh`), and `tools/re/update.sh` refreshes everything after Claude.app
updates. What is committed and what stays on your machine is explained in
[docs/CLAUDE_APP_DATA.md](docs/CLAUDE_APP_DATA.md).

```bash
git clone https://github.com/nik1t7n/clust.git
cd clust
./app/build-app.sh          # builds clauded and the app into dist/Clust.app
```

`app/install-app.sh` copies the build to `/Applications`. `app/update-app.sh` builds, installs and
restarts Clust without ending running sessions.

## Test

All UI testing goes through one command, `tools/ax/t.sh`. It runs an invisible copy of your
checkout that never takes focus, with its own daemon, so your own Clust keeps working while tests
run. The full guide is [docs/TESTING.md](docs/TESTING.md); the short loop is:

```bash
tools/ax/t.sh build                 # incremental Swift build, about 5 s after an edit
tools/ax/t.sh start                 # launch the invisible copy
tools/ax/t.sh fixture tools open    # a realistic recorded session, no prompt sent
tools/ax/t.sh snap /tmp/a.png       # a 2x render of the window
tools/ax/t.sh parity all            # Clust against Claude.app's real values, in seconds
tools/ax/t.sh crashes               # after every scenario
tools/ax/t.sh stop
```

The daemon has its own unit tests:

```bash
cd daemon && cargo test
```

Never drive your installed `/Applications/Clust.app` from a test, never kill processes by name and
never post global mouse or keyboard events. The test copy exists so none of that is needed.

## House rules

- Lengths in views follow the UI zoom (`.z`), and colours come from the extracted tokens
  (`ClaudeTheme`, `DT.C`). `tools/re/zoomlint.py` and `tools/re/colorlint.py` run in every build.
- Copy Claude.app from data, not by eye: when a value, string or list comes from Claude.app, add it
  to an extractor in `tools/re/` so the next Claude.app release updates it on its own.
- Fix the cause, not the case: no special cases fitted to one session, one string or one test.
- Write down why. A decision that is not obvious from the code gets a short note in `docs/perf/` or
  `docs/re/`: the problem and how it was measured, what was tried, what was chosen, the numbers.
- Use a plain hyphen "-" in code, comments, docs and UI text, never an em dash.
- Keep commits focused, with a message that says what changed and why.

## Pull requests

1. Fork, branch from `main`, make the change.
2. Run `tools/ax/t.sh build`, the scenarios your change touches, `t.sh crashes`, and `cargo test`
   when the daemon changed.
3. Open a pull request with what changed, why, and how you checked it (screenshots for UI).

## Reporting bugs and ideas

Use the issue templates. For a security problem, follow [SECURITY.md](SECURITY.md) instead of
opening a public issue.
