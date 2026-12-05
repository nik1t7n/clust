# Changelog

All notable changes to Clust. The project follows [Semantic Versioning](https://semver.org/);
until 1.0 the minor version marks a feature release.

## [Unreleased]

### Added
- Idle compaction as in Claude.app: long idle conversations stay up for the CLI to compact them
  ("Compacted session while you were away"), with Claude.app's row and note.
- The newest installed Claude Code CLI is used, including the one Claude.app downloads, so every
  Claude Code setting behaves the same in both apps.
- Sessions started by another session inherit its permission mode; a higher one is refused.
- Open-source project files: license, notice, contributing guide, security policy, templates, CI.

### Security
- The daemon socket is readable only by its user; the optional TCP listener requires a token.

## [0.4.0] - 2026-12-05

### Added
- Claude.app's full set of host tools for sessions, served with its exact names and schemas:
  sessions and side sessions, session management, turn wrap-up and task list, visualize,
  folders, pull requests with Auto-fix, panes, terminals and computer use (71 tools).
- History search across every local coding agent (Claude Code, Codex, Qwen Code).

### Security
- Safety audit of the host tools: computer-use input lands only on granted windows at their tier,
  shared stores are locked, proposal ids are validated, one CLI process per session.

## [0.3.0] - 2026-12-04

### Added
- History search over every session: words and trigrams (Tantivy) fused with meaning
  (embeddings), p95 under 20 ms, with SQL over tool calls, tokens and files.
- AppKit feed engine: native text, steps, images and animations at 120 Hz.

## [0.2.0] - 2026-12-03

### Added
- Sidebar sections, pins, folds and nesting read from Claude.app's own state.
- Composer pickers, permission modes, queue, context and plan usage, dictation through the CLI.
- Rewind, side chat, titles, export, background tasks.
- One test command (`tools/ax/t.sh`), fixtures, the parity check against Claude.app's values.

## [0.1.0] - 2026-12-03

### Added
- `clauded`, the Rust session daemon, and the native SwiftUI and AppKit client.
