# Notice

Clust is an independent open-source project. It is not affiliated with, endorsed by or sponsored
by Anthropic. "Claude", "Claude Code" and the Claude logo are trademarks of Anthropic, PBC, and are
used here only to say what Clust works with.

Clust does not ship Anthropic's software. It talks to the official `claude` CLI that you install
and sign in to yourself, and every request to Claude goes through that CLI under your own account
and Anthropic's terms.

## What the MIT license covers

The MIT license in [LICENSE](LICENSE) covers the code and documentation written for this project:
the Swift client (`app/`), the Rust daemon (`daemon/`), the tools (`tools/`) and the docs (`docs/`),
except the paths listed below.

## Data derived from Claude.app

Clust works with the Claude.app you already have and matches it. To do that, the scripts in
`tools/re/` read facts out of Claude.app: design values (colours, lengths, durations, animation
curves), the table that maps icon names to glyphs of its icon font, the messages of the CLI control
protocol, the lists of apps computer use treats as browsers or terminals, and the names of its
slash commands. This repository includes those generated facts so that Clust builds and looks right
out of the box:

- `design/tokens.json`, `design/icons.json`, `design/protocol.json`, `design/control-requests.json`,
  `design/host_slash.json`
- `app/Sources/ClaudeNative/Generated/`
- the change reports in `docs/re/drift/` and `docs/re/snapshot/`, which quote short identifiers

These files describe Claude.app for interoperability. Anthropic remains the owner of Claude.app and
of anything in them that belongs to Claude.app; this project claims no rights in it, and the MIT
license does not apply to it. They are provided as is, without warranty of any kind, and the
maintainers accept no liability for their use. Each of them can be regenerated from your own copy
of Claude.app with `tools/re/update.sh`.

Anthropic's own text and artwork are never committed. The host instructions and host tool
descriptions Clust serves to its sessions (`daemon/assets/`), Claude.app's fonts and icon font
(`~/.claude-native/fonts`) and the full snapshot of its strings and styles (`design/snapshot/`) are
extracted from the Claude.app installed on your Mac when you first build, and stay on your machine.

If you hold rights in any material in this repository and want it changed or removed, open an issue
or write to the maintainer through GitHub, and it will be handled promptly.

## Third-party libraries

The daemon's Rust dependencies are listed in `daemon/Cargo.toml` and `daemon/Cargo.lock`, each
under its own license (MIT, Apache-2.0 or compatible). `cargo license` prints the full list.
