# Same CLI, same settings, same behaviour as Claude.app (2026-12-05)

## Problem

The owner's Claude Code settings did not act in Clust the way they act in Claude.app:
`idleCompaction` never compacted an idle Clust session, and a session that another session
started came up in the user's `defaultMode` (`dontAsk`) instead of its parent's bypass mode.

## What was measured

| Fact | Claude.app | Clust before |
|---|---|---|
| CLI binary | its own download, `~/Library/Application Support/Claude/claude-code/2.1.336/` | first `claude` on PATH, Homebrew 2.1.308 (three weeks older) |
| Idle CLI process | kept alive while the session is open | ended after 120 s idle, at most 2 warm |
| Idle compaction in transcripts | 4 times in one session (memmap, 2026-11-21..23): `compact_boundary` with `precomputed: true`, then an `informational` notice | never |
| Child session's mode | its parent's own, or a lower one the call asks for (tool schema) | the parent's stored setting, empty for a new parent, so the user's default |

How idle compaction works, read from a real transcript: while the session sat idle, the live CLI
wrote a summary in the background (its timestamp is six hours before the person came back); on
the next message the CLI applied it in 13 ms (`durationMs`), recorded the boundary with
`precomputed: true` and the notice "Compacted using a summary written while you were away".
Claude.app labels that boundary "Compacted session while you were away · from 272.1K tokens"
(`Jv(e, pre, post, true)` in `ion/c80ec48f8`) and opens the notice under it.

## What changed

1. **The newest installed CLI** (`claude_proc::discover_claude_bin`, `current_bin`): Claude.app's
   downloads and every `claude` on PATH or in the usual places are compared by version; the
   newest runs, re-checked every five minutes so Claude.app's updates are picked up without a
   daemon restart. An explicit `--claude-bin` or `CLAUDE_NATIVE_BIN` still wins.
2. **Long idle conversations stay up** (`session_mgr`, `IDLE_COMPACT_MIN_TOKENS` 100k,
   `IDLE_COMPACT_WINDOW` 65 min): a worker whose last main-thread request had at least 100k
   tokens of context is kept past the 120 s idle timeout and the warm cap for an hour and five
   minutes (the longest prompt cache plus a margin), unless `idleCompaction` is false. The CLI
   compacts it on its own in that time; the boundary resets the count and the usual rules apply.
   Below 100k a resume is cheap and the process (150-300 MB) is not worth keeping.
3. **Children inherit the parent's mode** (`host_mcp::start`): the parent's live process mode
   (from `list_active_sessions`), else its transcript, else its stored setting; a requested mode
   above the parent's is refused, as Claude.app's schema says.
4. **The feed row** (`ToolSteps.swift`, `MessageListView.swift`, `TranscriptViews.swift`): a
   precomputed boundary reads "Compacted session while you were away · from N tokens", the CLI's
   notice right after it opens under the row's chevron, token counts keep one decimal (272.1K).

## Alternatives rejected

- Keeping every idle worker alive like Claude.app: 150-300 MB per session for sessions that
  would gain nothing from it.
- Passing settings through flags: the CLI reads `~/.claude/settings.json` itself; the problem was
  the binary, not the settings path.

## Verified (test copy, Haiku)

- Workers now run CLI 2.1.336 (process path and the transcript's `version`).
- A bypass parent started a child with no `permission_mode`: the child ran `bypassPermissions`
  (before the fix: `dontAsk`).
- A subagent with no model ran `claude-sonnet-5-5` (`CLAUDE_CODE_SUBAGENT_MODEL=sonnet`).
- The `away` fixture renders the row and opens the notice like Claude.app.
- `cargo test`: 78 passed. Not verified live: the hour-long idle wait itself.
