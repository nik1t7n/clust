# Claude.app data: what is committed and what stays local

Clust matches Claude.app by reading it (`tools/re/`). This page says which of the extracted data the
public repository carries, which stays on each machine, and why.

## Decision (2026-12-05)

Committed, so Clust builds and looks right on any Mac:

| Path | What it is | Size |
|---|---|---|
| `design/tokens.json`, `Generated/DesignTokens.swift` | colours, lengths, durations, easings | 212 KB |
| `design/icons.json`, `Generated/ClaudeIcons.swift` | icon name to glyph number of the icon font | 12 KB |
| `design/control-requests.json`, `design/protocol.json`, `Generated/CLICommands.swift` | CLI control protocol messages | 20 KB |
| `Generated/ComputerUseApps.swift` | which apps computer use treats as browsers or terminals | small |
| `design/host_slash.json` | slash command names | 8 KB |
| `docs/re/drift/`, `docs/re/snapshot/` | our change reports per Claude.app release | 44 KB |

Kept on each machine, extracted from the installed Claude.app on the first build
(`tools/re/ensure-generated.sh`) and git-ignored:

| Path | What it is | Size |
|---|---|---|
| `daemon/assets/` | the host instructions and the descriptions of 71 host tools, Anthropic's prose word for word | 548 KB |
| `~/.claude-native/fonts` | Claude.app's fonts and icon font | |
| `design/snapshot/` | every string, CSS rule and anchor of the app, the drift check's baseline | 14 MB |

Also never committed: the maintainer's working notes (`docs/history/`, `docs/reports/`) and the search
gold set (`tools/search/gold.jsonl`), which quotes the maintainer's own history. CI fails if any of
these paths is tracked.

## Why this line

The committed files are facts about Claude.app that a client needs to interoperate with it and to
look like it: numbers, names and protocol shapes. They are small, change with each release in ways
worth reviewing in git, and let anyone build Clust without Claude.app. NOTICE.md states that they
describe Anthropic's product, are not covered by the MIT license and are removed on request.

The local files are Anthropic's own creative work: long prose written by Anthropic, font files, and
a full copy of the app's text. Republishing them would be redistribution of the work itself, which a
disclaimer does not change, and a takedown notice against them would block the whole repository.
Keeping them local costs a contributor under a minute on the first build, and every user gets the
text and fonts of the Claude.app version they actually run.

## Alternatives rejected

- Commit everything with a disclaimer: the disclaimer does not license redistribution, and the risk
  is losing the repository, its stars and forks at once.
- Commit nothing extracted: Clust would not build without Claude.app, and Claude.app updates would
  no longer show up as a reviewable git diff. The facts carry no such risk.
- A private development repository next to a public one: two histories to keep in sync, and outside
  pull requests would land where development does not happen.

## Build without Claude.app

The app and the daemon build and run. The app uses system fonts and draws no icons (they are glyphs
of Claude.app's icon font), and the daemon serves no Claude.app host tools (sessions, task list,
visuals) until Claude.app is installed and the app is built again.

## Verification (2026-12-05)

- In a fresh export without `daemon/assets/`, `cargo test --release` passed 78 tests; the two tests of
  the extracted text skip themselves (`CLUST_CLAUDE_APP_ASSETS=0` from `build.rs`).
- Extraction in a fresh export reproduced all ten generated files byte for byte (Claude.app
  18.44023.0), and `app/build-app.sh` built `dist/Clust.app` (76 MB).
- The four CI lints pass in the export.
- gitleaks found one match, a UserDefaults key name (false positive). A search for the maintainer's
  name, e-mail, clients and private projects finds only the author line in `LICENSE`, the repository
  URL and the bundle identifier.
