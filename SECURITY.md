# Security policy

Clust runs Claude Code on your Mac and gives it real reach: shells, files, pull requests, other
sessions and, when you grant it, control of other apps. We treat a hole in any of that as a
serious bug.

## Reporting a vulnerability

Please report privately through GitHub: open the repository's **Security** tab and choose
**Report a vulnerability**. Do not open a public issue for it. Include what you found, how to
reproduce it and what an attacker could do with it.

You will get an answer within 72 hours, a fix or a plan within 14 days for anything serious, and
credit in the release notes if you want it.

## Scope

In scope: the `clauded` daemon and its socket protocol, the host tools it serves to sessions
(terminals, folders, pull requests, sessions, computer use), the app's handling of transcripts,
permissions and stored files, and the extraction scripts in `tools/re/`.

Out of scope: the `claude` CLI and Anthropic's services (report those to Anthropic), and attacks
that already need full control of your user account.

## How Clust is built to be safe

- The daemon listens on a Unix socket readable only by your user. The optional TCP listener is off
  unless you turn it on and needs a token.
- Computer use follows Claude.app's rules: per-app grants with tiers (browsers view-only, terminals
  and IDEs click-only), a hit test before every click so input lands only on a granted window,
  focus checks before every chunk of typing, and one session at a time.
- Shared state files are written under a lock and never rewritten from a failed read.
- History search masks long high-entropy strings (keys, tokens) before any text leaves the
  machine for embeddings, and that feature is off unless you add a key.

The design notes and the audits behind these rules are in [docs/perf/host-mcp.md](docs/perf/host-mcp.md).
