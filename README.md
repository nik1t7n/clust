<div align="center">

<img src="docs/assets/icon.png" width="128" alt="Clust icon">

# Clust

**The native home for Claude Code on your Mac.**

Everything you love about the Code tab in Claude.app, rebuilt from the ground up in Swift and Rust:
a tenth of the size, instant to open, and running the official Claude Code under your own account.

![macOS 15+](https://img.shields.io/badge/macOS-15%2B-black?logo=apple)
![Swift 6.2](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)
![Rust](https://img.shields.io/badge/daemon-Rust-B7410E?logo=rust&logoColor=white)
![Claude Code](https://img.shields.io/badge/runs-Claude%20Code-D97757)
![License: MIT](https://img.shields.io/badge/license-MIT-blue)

[Why Clust](#why-clust) · [Features](#features) · [How it works](#how-it-works) · [Compatibility](#compatibility) · [Testing](#how-we-test) · [Quick start](#quick-start) · [Roadmap](#roadmap)

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/hero-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/hero-light.png">
  <img src="docs/assets/hero-dark.png" alt="Clust showing a Claude Code session: a request, the steps Claude took, and the result" width="900">
</picture>

</div>

## Why Clust

Claude Code is the best coding agent there is, and the Code tab in Claude.app is a great place to
drive it. But the app around it is a full web browser: hundreds of megabytes on disk, a dozen
processes in memory, and a session list that slows down as your history grows.

Clust keeps the experience and replaces the engine. The interface is native SwiftUI and AppKit,
drawn by the system at your display's refresh rate. Sessions live in `clauded`, a small Rust daemon
that keeps your agents running when the window is closed, puts idle ones to sleep, and wakes them
the moment you type. Underneath it is the same official `claude` CLI that Claude.app uses, so your
subscription, settings, skills, hooks and history all just work.

| Measured on the same Mac, same sessions | Claude.app | **Clust** |
|---|---|---|
| Size on disk | 712 MB | **76 MB** |
| Memory of the app itself | 830 MB in 13 processes | **66 MB** UI + daemon* |
| An idle session's agent process | stays in memory | **sleeps at 0 MB**, resumes on your next message |
| Search across 3,600 past sessions (15 GB) | substring scan, about 33 s | **15 ms** (p95), by words and by meaning |
| Closing the window | ends the turn's UI | **agents keep working** in the daemon |

<sub>* The daemon uses about 200 MB with a full search index of every past session loaded; the
`claude` processes that do the actual work are the same in both apps. Numbers from 2026-12-05,
methods in <a href="docs/">docs/</a>.</sub>

## Features

**Everything from the Code tab.** Sessions and tabs, the sidebar with your sections, pins and
folds (read from Claude.app's own state, so both apps show the same thing), the composer with
model, effort and permission pickers, slash commands and `@` files, queued messages, plan usage,
rewind, side chat, export, and voice dictation through Claude Code's own voice mode.

**The full set of agent tools.** Clust serves the same 71 host tools Claude.app gives its sessions,
with the exact same names and instructions: starting and managing side sessions, the task list
and wrap-up box, inline visuals, pull requests with Auto-fix, terminals, folders, panes and
computer use. A session written for Claude.app behaves the same way in Clust.

**Search that knows your history.** <kbd>Cmd</kbd>+<kbd>K</kbd> finds any past conversation by its
words, by fragments of code and paths, or by what it was about in other words. Agents get the same
search as a tool and as the `clauded search` command, with SQL for questions like "which sessions
edited this file" or "how many tokens did this project use".

**Built to stay out of your way.** The feed is a native AppKit engine: smooth scrolling through
thousands of messages, text that streams without reflowing the page, Claude.app's own animation
curves. Every length follows your zoom level, every colour comes from Claude.app's design tokens.

**Safe by design.** Computer use follows Claude.app's rules (browsers view-only, terminals
click-only, a hit test before every click, focus checks before every keystroke). Shared state is
written under locks. The daemon socket is private to your user. See [SECURITY.md](SECURITY.md).

<table>
  <tr>
    <td width="33%"><img src="docs/assets/gallery-subagent.png" alt="A subagent run inside a session"></td>
    <td width="33%"><img src="docs/assets/gallery-mockup.png" alt="A rendered page and preview inside the chat"></td>
    <td width="33%"><img src="docs/assets/gallery-wrapup.png" alt="The wrap-up box with a question and buttons"></td>
  </tr>
  <tr>
    <td align="center"><sub>Subagents, with their model and result</sub></td>
    <td align="center"><sub>Pages, images and widgets inline</sub></td>
    <td align="center"><sub>The turn's recap and next step</sub></td>
  </tr>
</table>

## How it works

```mermaid
flowchart LR
  subgraph App["Clust.app (Swift)"]
    UI["SwiftUI shell<br/>AppKit feed"]
    CU["Computer use<br/>(macOS grants)"]
  end
  subgraph D["clauded (Rust)"]
    SM["Session manager<br/>hibernate / resume"]
    HT["Host tools<br/>sessions, PRs, terminals"]
    IX["History index<br/>words + meaning"]
  end
  CLI["claude CLI<br/>(official, your account)"]
  FS[("~/.claude<br/>projects, settings")]

  UI <-- "NDJSON over a<br/>private Unix socket" --> SM
  SM <-- "stream-json" --> CLI
  CLI <-- "MCP" --> HT
  HT -. "computer use" .-> CU
  CLI --> FS
  IX --> FS
```

- **`clauded`** owns every session. It starts the official CLI in its streaming mode, multiplexes
  many sessions over one socket, survives app restarts, and puts an idle session's process to
  sleep after two minutes (long conversations stay up for an hour so Claude Code can compact them
  while you are away). It also serves the host tools over MCP and keeps the search index.
- **The app** is a thin native client. It renders the transcript Claude Code writes, so whatever
  you did in the CLI or in Claude.app shows up in Clust, and the other way round.
- **The CLI** is the newest one installed on your Mac, including the one Claude.app keeps up to
  date. Clust never talks to Anthropic's API itself.

## Built by reading Claude.app, not by guessing

Clust matches Claude.app because it reads Claude.app. The scripts in [`tools/re/`](tools/re) unpack
the app installed on your Mac and extract what it is made of: design tokens and fonts, icon paths, UI strings,
animation curves, the CLI control protocol, slash commands, and the definitions and instructions
of every host tool. From those, Clust generates its Swift constants and the daemon's tool
catalog.

When Claude.app updates, one command (`tools/re/drift_check.py`, also run by a LaunchAgent)
re-extracts everything and writes a report of what changed: tokens, strings, protocol messages,
tools. And `tools/ax/t.sh parity all` measures the running Clust window against Claude.app's real
values in about three seconds, in light and dark, to a third of a pixel and three levels of colour.

## Compatibility

Clust runs the official Claude Code, so everything Claude Code reads works unchanged:

| You have | In Clust |
|---|---|
| Claude Pro, Max, Team or Enterprise sign-in | ✅ the CLI's own sign-in |
| `~/.claude/settings.json` (models, permissions, `autoCompactWindow`, `idleCompaction`, env) | ✅ read by the CLI as usual |
| `CLAUDE.md`, skills, hooks, plugins, output styles | ✅ |
| MCP servers (yours and your org's) | ✅ plus Claude.app's host tools |
| Subagents and their default model | ✅ |
| Session history in `~/.claude/projects` | ✅ the same sessions, in both apps |
| A session open in Claude.app or a terminal at the same time | ✅ Clust sees who holds it and waits, or takes over when you ask |
| Remote Control from your phone | ✅ |

Requirements: macOS 15 or later and Claude Code. With Claude.app installed, Clust also takes its
fonts and its host tools from it, and runs the Claude Code it bundles or a newer one you have.

## How we test

Clust is tested the way a person uses it, by a machine, without ever touching your own copy:

- **An invisible test copy.** `tools/ax/t.sh` builds your checkout and launches a copy that never
  takes focus, sits off screen and talks to its own daemon. You keep working while it is driven
  through accessibility: press, type, hover, scroll, snapshot.
- **Real sessions, no tokens spent.** Fixtures write realistic Claude Code transcripts (tools,
  subagents, compaction, errors, thinking, two thousand messages for paging) so every view can be
  checked without sending a prompt.
- **Parity with Claude.app.** Sizes and colours are measured from the live window and compared with
  values extracted from Claude.app. A behaviour contract checks that every button has a name, every
  click lands on its control and every tooltip sits where it should.
- **Benchmarks.** Scroll, stream, resize and open timings on heavy real sessions, with a gate that
  fails a change that makes them slower.
- **Unit tests** for the daemon (`cargo test`, 78 tests), and a crash check after every scenario.

The full protocol is in [docs/TESTING.md](docs/TESTING.md).

## Quick start

```bash
git clone https://github.com/nik1t7n/clust.git && cd clust
./app/build-app.sh        # builds clauded (Rust) and Clust.app (Swift) into dist/
./app/install-app.sh      # installs it as /Applications/Clust.app
```

You need Xcode 26 (Swift 6.2), a Rust toolchain, Node.js and Claude Code signed in (`claude` in a terminal
once). The design data Clust needs is in the repository, so it builds anywhere. Anthropic's own
text and artwork are not: with Claude.app installed, the first build takes its fonts and host tools
from your copy in under a minute, and they stay on your machine.

Later updates are one command, `app/update-app.sh`: it rebuilds, reinstalls and reopens Clust on
the session you were in, without stopping running agents.

## By the numbers

| | |
|---|---|
| Swift (app) | 40k lines in 99 files |
| Rust (daemon) | 19k lines in 38 files |
| Host tools served | 71, extracted from Claude.app |
| Built in | 3 days, 228 commits, by one engineer directing a team of Claude Code agents |

## Roadmap

- **Signed releases.** A notarized build and Homebrew cask, with updates in the app.
- **Your sessions on a server.** `clauded` already speaks the same protocol over TCP with a token;
  next is running agents on a remote machine and driving them from the Mac, so a closed laptop
  never stops a long job.
- **Linux and Windows.** The daemon is portable Rust; the next client could be GPUI or native.
- **Search everywhere.** Semantic search on by default with a local embedding model, so nothing
  leaves the machine.
- **Release-day parity.** Turn the drift report into automatic pull requests the day Claude.app
  ships an update.

## Contributing

Issues and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md): it covers the
build, the test loop and the house rules. Please report security problems privately as described
in [SECURITY.md](SECURITY.md).

## License

Clust's code is released under the [MIT License](LICENSE). Clust is an independent project, not
affiliated with or endorsed by Anthropic; "Claude" and "Claude Code" are trademarks of Anthropic,
PBC. The generated data that describes Claude.app (design values, the icon table, the CLI protocol)
is included for interoperability, belongs to its owner and is not covered by this license. See [NOTICE.md](NOTICE.md).
