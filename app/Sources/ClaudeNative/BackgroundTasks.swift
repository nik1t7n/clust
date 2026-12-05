import Foundation
import SwiftUI

// Background tasks: what the CLI reports through `task_started` / `task_progress` /
// `task_updated` / `task_notification` stream events, kept per session, and the four control
// commands that act on them (`background_tasks`, `get_task_output`, `stop_task`,
// `send_task_message`). Why and where in Claude.app: docs/re/09-background-tasks.md.

/// Task kinds as Claude.app groups them (`HE` in ion/ce461fba7): the wire `task_type` maps to
/// one of five kinds, and the kind picks the wording ("Background command stopped").
enum BGTaskKind: String {
    case shell, agent, workflow, monitor, task

    init(taskType: String?) {
        switch taskType {
        case "local_bash": self = .shell
        case "local_agent", "remote_agent", "in_process_teammate": self = .agent
        case "local_workflow": self = .workflow
        case "monitor_mcp", "monitor_ws": self = .monitor
        default: self = .task
        }
    }

    var noun: String {
        switch self {
        case .shell: return "command"
        case .agent: return "subagent"
        case .workflow: return "workflow"
        case .monitor: return "monitor"
        case .task: return "task"
        }
    }
}

enum BGTaskStatus: String {
    case running, completed, failed, stopped

    /// The CLI's wire status of a `task_notification` / `task_updated` patch.
    init(wire: String?) {
        switch wire {
        case "completed": self = .completed
        case "failed", "error": self = .failed
        case "stopped", "killed", "cancelled", "canceled": self = .stopped
        default: self = .running
        }
    }
}

struct BGTask: Identifiable, Equatable {
    let id: String
    var taskType: String?
    var description: String
    var status: BGTaskStatus = .running
    var prompt: String?
    var summary: String?
    var outputFile: String?
    var toolUseId: String?
    var parentTaskId: String?
    var lastToolName: String?
    var startedAt: Date
    var completedAt: Date?
    var durationMs: Double?

    var kind: BGTaskKind { BGTaskKind(taskType: taskType) }

    /// "Background command started" ... (`GE` in ion/ce461fba7).
    var eventLabel: String { BGTask.eventLabel(kind: kind, status: status) }

    static func eventLabel(kind: BGTaskKind, status: BGTaskStatus) -> String {
        let what: String
        switch status {
        case .running: what = "started"
        case .completed: what = "completed"
        case .failed: what = "failed"
        case .stopped: what = "stopped"
        }
        return "Background \(kind.noun) \(what)"
    }
}

/// Live task list of every session, plus the tail of each task's output that the panel reads.
/// One store object (not part of `AppState.tabs`) so a task tick re-renders only the panel.
@MainActor
final class BackgroundTaskStore: ObservableObject {
    @Published private(set) var bySession: [String: [BGTask]] = [:]
    /// Finished tasks the person cleared from the panel ("Clear finished tasks").
    @Published private(set) var dismissed: Set<String> = []
    /// Task ids with a `stop_task` in flight (the row shows "Stopping...").
    @Published private(set) var stopping: Set<String> = []

    /// Read by the transcript builder (not on the main actor) to word a `<task-notification>`.
    nonisolated(unsafe) static var kindsByTaskId: [String: BGTaskKind] = [:]

    func tasks(_ sessionId: String?) -> [BGTask] {
        guard let sessionId else { return [] }
        return (bySession[sessionId] ?? []).filter { !dismissed.contains($0.id) }
    }

    func runningCount(_ sessionId: String?) -> Int {
        tasks(sessionId).filter { $0.status == .running }.count
    }

    /// Task backing a tool call (`tool_use_id` of the Bash / Agent call that started it).
    func task(forToolUse toolUseId: String, session sessionId: String?) -> BGTask? {
        tasks(sessionId).first { $0.toolUseId == toolUseId }
    }

    func apply(session sid: String, subtype: String, payload: JSONValue) {
        guard let taskId = payload["task_id"]?.stringValue, !taskId.isEmpty else { return }
        var list = bySession[sid] ?? []
        let now = Date()
        let idx = list.firstIndex { $0.id == taskId }
        var t = idx.map { list[$0] } ?? BGTask(id: taskId, taskType: nil, description: taskId, startedAt: now)

        switch subtype {
        case "task_started":
            t.taskType = payload["task_type"]?.stringValue ?? t.taskType
            if let d = payload["description"]?.stringValue, !d.isEmpty { t.description = d }
            if let p = payload["prompt"]?.stringValue, !p.isEmpty { t.prompt = p }
            t.toolUseId = payload["tool_use_id"]?.stringValue ?? t.toolUseId
            t.parentTaskId = payload["parent_task_id"]?.stringValue ?? t.parentTaskId
            if t.status != .running { t.status = .running; t.completedAt = nil }
        case "task_progress":
            if let d = payload["description"]?.stringValue, !d.isEmpty, t.description == t.id { t.description = d }
            t.lastToolName = payload["last_tool_name"]?.stringValue ?? t.lastToolName
            if let s = payload["summary"]?.stringValue, !s.isEmpty { t.summary = s }
            if case .number(let ms)? = payload["usage"]?["duration_ms"] { t.durationMs = ms }
        case "task_updated":
            if let st = payload["patch"]?["status"]?.stringValue {
                let s = BGTaskStatus(wire: st)
                if s != .running { t.status = s; t.completedAt = t.completedAt ?? now }
            }
        case "task_notification":
            t.status = BGTaskStatus(wire: payload["status"]?.stringValue)
            if t.status != .running { t.completedAt = t.completedAt ?? now }
            if let s = payload["summary"]?.stringValue, !s.isEmpty { t.summary = s }
            if let f = payload["output_file"]?.stringValue, !f.isEmpty { t.outputFile = f }
            if case .number(let ms)? = payload["usage"]?["duration_ms"] { t.durationMs = ms }
            t.toolUseId = payload["tool_use_id"]?.stringValue ?? t.toolUseId
        default:
            return
        }
        if let idx { list[idx] = t } else { list.append(t) }
        Self.kindsByTaskId[taskId] = t.kind
        bySession[sid] = list
    }

    /// The CLI process ended with tasks still marked running: they ended with it (Claude.app
    /// settles them as stopped with this summary, `settleBackgroundTasksForDeadCli`).
    func settleRunning(session sid: String) {
        guard var list = bySession[sid], list.contains(where: { $0.status == .running }) else { return }
        let now = Date()
        for i in list.indices where list[i].status == .running {
            list[i].status = .stopped
            list[i].completedAt = now
            list[i].summary = "Ended when the Claude Code process exited"
        }
        bySession[sid] = list
    }

    func clearFinished(session sid: String) {
        for t in bySession[sid] ?? [] where t.status != .running { dismissed.insert(t.id) }
    }

    /// A short failure line under the panel (Claude.app shows a toast); clears itself after 5 s.
    @Published private(set) var notice: String?

    func notify(_ text: String) {
        notice = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            if self?.notice == text { self?.notice = nil }
        }
    }

    func setStopping(_ taskId: String, _ on: Bool) {
        if on { stopping.insert(taskId) } else { stopping.remove(taskId) }
    }
}

// MARK: - Control commands

extension AppState {
    /// `stop_task`: end a background command, subagent or monitor. The task's own
    /// `task_notification` (status stopped) settles the row; "Stopping..." shows until then.
    func stopBackgroundTask(session sid: String, taskId: String) async {
        bgTasks.setStopping(taskId, true)
        defer { bgTasks.setStopping(taskId, false) }
        do {
            _ = try await cli(.stopTask, session: sid, body: ["task_id": taskId], timeout: 20)
            // The CLI answers before it emits the notification; settle the row ourselves when the
            // notification does not come, as the SDK's `stopTask` + task_updated patch would.
            bgTasks.apply(session: sid, subtype: "task_updated",
                          payload: .object(["task_id": .string(taskId), "patch": .object(["status": .string("stopped")])]))
        } catch {
            NSLog("[BackgroundTasks] stop_task failed: %@", error.localizedDescription)
            bgTasks.notify("Failed to stop task")
        }
    }

    /// `background_tasks`: move a running tool call (a long Bash, a subagent) to the background.
    /// Answer: `response.backgrounded` (true when it moved; `?? true` in Claude.app).
    @discardableResult
    func backgroundRunningTool(session sid: String, toolUseId: String) async -> Bool {
        do {
            let r = try await cli(.backgroundTasks, session: sid, body: ["tool_use_id": toolUseId], timeout: 20)
            if case .bool(let b)? = r["backgrounded"] { return b }
            return true
        } catch {
            NSLog("[BackgroundTasks] background_tasks failed: %@", error.localizedDescription)
            bgTasks.notify("Tool call couldn\u{2019}t be moved to the background. Try again.")
            return false
        }
    }

    /// `get_task_output`: the tail of a running shell task's output (`{output, truncated}`).
    func backgroundTaskOutput(session sid: String, taskId: String) async -> (text: String, truncated: Bool)? {
        guard let r = try? await cli(.getTaskOutput, session: sid, body: ["task_id": taskId], timeout: 15) else { return nil }
        guard let out = r["output"]?.stringValue else { return nil }
        if case .bool(let t)? = r["truncated"] { return (out, t) }
        return (out, false)
    }

    /// `send_task_message`: a message to a running subagent. True when the CLI accepted it.
    func messageBackgroundTask(session sid: String, taskId: String, text: String) async -> Bool {
        do {
            _ = try await cli(.sendTaskMessage, session: sid, body: ["task_id": taskId, "message": text], timeout: 20)
            return true
        } catch {
            NSLog("[BackgroundTasks] send_task_message failed: %@", error.localizedDescription)
            return false
        }
    }
}
