# Auto-Resume on Limit Reset (Night Autopilot)

## Problem

When a long Claude Code session hits the 5-hour or weekly quota limit (especially overnight), the turn stops with a rate-limit error and sits idle until the user manually comes back after `resetsAt` to send `"Continue where you left off."`.

## Architecture & Decisions

### 1. Scheduler lives in `clauded`, not the SwiftUI app
- **Choice**: `daemon/src/auto_resume.rs` owns the schedule map, persistence (`<private_dir>/scheduled-resumes.json`), sleep assertion (`caffeinate`), and timer loop.
- **Why**: Closing or restarting `Clust.app` does not cancel an armed overnight resume. Even if `clauded` restarts, it reloads `scheduled-resumes.json` (dropping entries > 24h past due so ancient schedules never fire after a long shutdown) and re-arms the timer loop.
- **Alternatives rejected**:
  - Swift `Timer` inside `Clust.app`: dies if the UI is closed or updated.
  - External cron / launchd plist per session: pollutes user `LaunchAgents`, harder to cancel atomically, duplicates `SessionManager::send_message`.

### 2. Sleep assertion via `caffeinate -i -w <daemon_pid>`
- **Choice**: While >= 1 resume is armed on macOS (outside test sandbox), `AutoResumeManager` holds a single `/usr/bin/caffeinate -i -w <pid>` child process and terminates it immediately when the queue empties.
- **Why**: `-w <pid>` guarantees zero orphaned `caffeinate` processes even if `clauded` is killed with `SIGKILL`. The timer loop also caps each `tokio::time::sleep` slice at 30 seconds so wall-clock jumps (for example waking from lid sleep) fire promptly instead of overshooting.

### 3. Structural rate-limit detection (no text scraping)
- **Choice**: `daemon/src/session_mgr.rs` forwards both CLI `rate_limit_event` frames and synthetic rate-limit `assistant` records (`error == "rate_limit"` or `apiError == "usage_limit_reached"` carrying `apiErrorParams.rate_limit_info` / `quotaLimits`) as `DaemonEvent::RateLimit`.
- **Why**: Real Claude CLI transcripts carry structured `status: "rejected"`, `resetsAt` (unix epoch seconds), and `rateLimitType` (`five_hour` / `seven_day`). No hardcoded message-string matching is used.
- **Safety buffer**: Arming from a reset timestamp adds `+15s` (`AutoResumeStore.resetBufferSeconds`) so Anthropic's quota window is reliably open when `--resume` fires.
- **Collision guard**: Before firing, `AutoResumeManager` checks `SessionManager::status_map()`. If the session is already `Running` or `Starting`, it skips firing and emits `status: "skipped_running"` instead of double-prompting.

### 4. Protocol & Test Sandbox
- New `ClientRequest` ops (`daemon/src/protocol.rs`):
  - `schedule_resume`: arms or updates a session schedule (persisted atomically via `.json.tmp` + rename).
  - `cancel_scheduled_resume`: cancels and removes from disk.
  - `list_scheduled_resumes`: returns all armed schedules (called on connect in `AppState.refreshInitialState()`).
- New `DaemonEvent`:
  - `scheduled_resume_update` (`status`: `armed | cancelled | fired | skipped_running | failed`).
- Sandbox (`daemon/src/sandbox.rs`):
  - `schedule_resume` and `cancel_scheduled_resume` are refused for any session or `cwd` outside `/tmp` / `/private/tmp` in test daemon mode.
  - `DeleteSession` also cancels any armed schedule for that session.

### 5. Isolated SwiftUI / AppKit Observation
- **Choice**: `AutoResumeStore.shared` (`app/Sources/ClaudeNative/AutoResume.swift`) is an isolated `@MainActor @Observable` store with a granular `armedSessionIds: Set<String>` property.
- **Why**: Countdown ticks (`TimelineView`) stay inside `AutoResumeArmedCard` and never invalidate `FeedPane`, `ComposerHostView`, or `SidebarListController`. `SidebarListController` observes only `armedSessionIds`, so normal streaming and countdown ticks do zero sidebar work.
- **Entry points**:
  1. Automatic inline banner above the composer when a `status == "rejected"` rate limit hits (`Resume after reset` 1-click arm).
  2. Armed status pill above the composer (`Auto-resume at HH:MM · in Xh Ym · Awake`, with `Edit`, `Run now`, `Cancel`).
  3. One-click row inside the Usage ring popover (`UsageCardView` in `ComposerMenus.swift`).
  4. Sidebar session row clock badge (`CI.clock`, `DT.C.cdsTextAccentNS`) and session context menu item (`SidebarAppKit.swift`).
  5. Slash command `/auto-resume [cancel|off|+15m|+2h] [prompt]` (aliases `/autopilot`, `/resume-after-reset` in `HostSlash.swift`).

## Verification (2026-12-04)

- **Rust unit tests (`cargo test` in `daemon/`)**: 62 passed, 0 failed (`auto_resume::tests::persist_list_and_cancel`, `auto_resume::tests::fires_when_due_and_emits_event`, `auto_resume::tests::sandbox_rejects_non_tmp_schedule`).
- **Lints (`tools/ax/t.sh build full`)**: `zoomlint: ok`, `prefslint: ok`, `colorlint: ok` (0 warnings in Rust & Swift).
- **Live sandboxed E2E (`tools/ax/t.sh`)**:
  - `autoresume tryreal` refused by test daemon sandbox (`armed=[]`).
  - `autoresume limit 7200` rendered the rate-limit banner in both Dark and Light themes (inspected via `t.sh snap`).
  - `autoresume arm 3600 "..."` persisted to `/private/tmp/claude-native-test/d-*/scheduled-resumes.json` (leaving `~/.claude-native/` untouched) and survived a full UI test-copy restart.
  - `autoresume edit` and `autoresume cancel` verified cleanly with `0` crashes.
- **Quality gate (`tools/bench/gate.sh`)**: lint, closed-row height audit (`0/285 differ`), incremental rows equality, live event cost, `parity all`, and `crashes = 0`.
