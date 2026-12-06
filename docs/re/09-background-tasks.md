# 09 - Background tasks (lane B)

Commands: `background_tasks`, `get_task_output`, `stop_task`, `send_task_message`. Sources: main process
`index.chunk-DR6-VtTC.js` (`cliTaskControls`: `stopBackgroundTask`, `messageAgent`, `taskOutputTail`,
`backgroundTasks`; IPC `LocalSessions_$_stopTask|getTaskOutput|backgroundTasks|wovenHeron`), renderer
`ion/assets/v1/c9bd7af9c` (pane `qK`/`uq`/`LK`/`SK`, tool-row button `ca6174065` `Xd`, `cb6930dae` `jp`/`kp`),
`ce461fba7` (task labels `GE`), `c8464a333` (event reducer). Strings: `ion/i18n/en-US.json`.

## What Claude.app does

- Events `task_started` (task_id, task_type, description, prompt, tool_use_id, parent_task_id), `task_progress`
  (usage.duration_ms, last_tool_name, summary), `task_updated` (patch.status), `task_notification` (status,
  summary, output_file) are reduced into a per-session task list. Kinds from `task_type` (`HE`): local_bash =
  command, local_agent/remote_agent = subagent, local_workflow, monitor_*, else task.
- Pane: "Running" and a collapsible "Finished" section (count in muted text, "N failed" while folded, trash
  "Clear finished tasks"), rows 36 px, `text-footnote text-secondary`, right side elapsed timer / "Failed" /
  "Stopped" / "Stopping...", an xs secondary icon button (StopFilled, "Stop this task") while running.
  Opened row: shell output in a `max-h-[200px]` code box (live: `get_task_output`, polled; ended: the output
  file), an agent's summary or prompt, "No output yet". Empty pane: "Background tasks appear here".
- Tool row of a running Bash/Task/Agent call (live turn, no result): ghost xs "Run in background" ->
  `background_tasks {tool_use_id}`, "Working..." while busy; gone once `task_started` names that tool_use_id.
- `stop_task {task_id}` via `stopBackgroundTask`; `send_task_message {task_id, message}` is the reply box of a
  running subagent's transcript pane (behind a flag, `wovenHeron`).
- Transcript: task event wording "Background command started|completed|failed|stopped" per kind.
- A session with live tasks keeps its CLI process; on CLI death running tasks settle as stopped ("Ended when
  the Claude Code process exited").

## What Clust does

- `daemon/src/session_mgr.rs`: `running_tasks` per worker from the same events; the idle reaper skips such a
  worker. Root cause found while reading: the 120 s / max-warm reaper would kill the CLI and its tasks.
- `BackgroundTasks.swift`: store (`AppState.bgTasks`, observed only by the pane), event reducer, the four
  commands through `state.cli(...)`. `DaemonClient` now passes the full event payload (it kept only a summary).
- `BackgroundTasksPanel.swift`: the pane (replaces the old "active workers" placeholder in the Tasks tab).
- `RunInBackgroundButton.swift`: on the activity row of the last run when its last Bash call has no result.
- `TaskNotification.swift`: `<task-notification>` rows worded like Claude.app when the task kind is known.
- Live rows: the CLI streams only `system/task_notification`; the `<task-notification>` message goes to the
  transcript file alone, so a live session showed no "Background command completed" row until reopened.
  `session_mgr.rs` now turns the event into the same message (`indexer::task_notification_message`); a reload
  replaces it with the file's record. In 600 local transcripts all 1535 such records belong to tasks that fire
  the event (background Bash and Agent, Bash moved to the background, Monitor, Workflow, SendMessage).

## Tests (2026-12-03)

The model was unusable in the test copy ("Failed to authenticate: OAuth session expired"); OAuth is not ours
to touch. So only UI and control paths that need no model were checked, on a tab made with `newtab`:
task events injected with the test hook `bgevent <subtype> <json>` (layout only, not a result claim):
Running/Finished sections, folded "1 failed", expanded agent row with reply field, Stop button -> `stop_task`
answered by the daemon and the row settled to "Stopped". No crash reports.

NOT tested live: real `task_started` shapes from the CLI, `get_task_output`, `background_tasks`,
`send_task_message`, the "Run in background" button, output viewer, notice wording. Rerun with a valid login:
prompt "run `sleep 60; echo done` in the background", open Tasks, expand the row, press Stop.

## Later

Subagent cards (`Agent` rows) do not carry the Run in background button yet; the task list is not rebuilt
from a resumed session's transcript; tooltip shortcut for `backgroundTasks` not wired.
