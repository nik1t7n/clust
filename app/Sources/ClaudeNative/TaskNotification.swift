import Foundation

/// The `<task-notification>` user message the CLI writes when a background task ends. The
/// transcript shows it as a notice row worded like Claude.app's task event ("Background command
/// completed", `GE` in ion/ce461fba7); when the task is not one this process saw start, the
/// CLI's own `<summary>` is shown as is.
struct TaskNotification {
    var label: String
    var status: BGTaskStatus
    /// The tool call that started the task (the Agent or Bash call), when the CLI names it.
    var toolUseId: String? = nil

    static func parse(_ text: String) -> TaskNotification {
        func tag(_ name: String) -> String? {
            guard let a = text.range(of: "<\(name)>"), let b = text.range(of: "</\(name)>"), a.upperBound <= b.lowerBound else { return nil }
            return String(text[a.upperBound..<b.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let status = BGTaskStatus(wire: tag("status"))
        let toolUse = tag("tool-use-id")
        if let id = tag("task-id"), let kind = BackgroundTaskStore.kindsByTaskId[id] {
            return TaskNotification(label: BGTask.eventLabel(kind: kind, status: status), status: status, toolUseId: toolUse)
        }
        return TaskNotification(label: String((tag("summary") ?? "Background task update").prefix(120)), status: status, toolUseId: toolUse)
    }
}
