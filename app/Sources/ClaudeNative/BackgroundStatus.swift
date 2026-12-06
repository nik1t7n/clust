import SwiftUI

/// The line under an idle turn while the session still has background work (`wmf` in
/// ion/c7aa0f36a): running subagents first ("1 subagent working"), then the other running tasks
/// named by their kind when they share one ("1 background command running") or as tasks
/// otherwise, joined the way Intl's short unit list joins them ("a, b").
struct BackgroundStatusLine: View {
    @ObservedObject var store: BackgroundTaskStore
    let sessionId: String

    var body: some View {
        if let text = Self.text(store.tasks(sessionId)) {
            Text(text)
                .font(.claude(.footnote))
                .foregroundStyle(ClaudeTheme.accent)
                .padding(.horizontal, 6.z)
                .padding(.vertical, 2.z)
                .background(ClaudeTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 6.z))
                .padding(.leading, 4.z)
                .padding(.vertical, DT.L.cdsPadSm)
                .accessibilityAddTraits(.updatesFrequently)
        }
    }

    static func text(_ tasks: [BGTask]) -> String? {
        let running = tasks.filter { $0.status == .running }
        let subagents = running.filter { BGTaskKind(taskType: $0.taskType) == .agent }.count
        let others = running.map { BGTaskKind(taskType: $0.taskType) }.filter { $0 != .agent }
        var parts: [String] = []
        if subagents > 0 { parts.append(subagents == 1 ? "1 subagent working" : "\(subagents) subagents working") }
        if !others.isEmpty {
            let kinds = Set(others)
            let kind = kinds.count == 1 ? kinds.first! : .task
            let noun = kind == .shell ? "command" : kind.noun
            parts.append("\(others.count) background \(noun)\(others.count == 1 ? "" : "s") running")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

/// The second line of a subagent card. A background subagent's Agent call returns as soon as it
/// is launched, so its result says nothing about the subagent: the card follows the task instead
/// (the live task store, or the <task-notification> the transcript holds) and words it like
/// Claude.app's task events ("Background subagent completed").
struct SubagentStatusLabel: View {
    @Environment(AppState.self) private var state
    let tabId: String
    let toolUseId: String
    let isBackground: Bool
    let ended: BGTaskStatus?
    let result: String?
    let isError: Bool

    var body: some View {
        if isBackground {
            Inner(store: state.bgTasks, sessionId: state.tabs.first { $0.id == tabId }?.sessionId,
                  toolUseId: toolUseId, ended: ended, result: result, isError: isError)
        } else {
            Self.label(result == nil ? "Running subagent" : (isError ? "Failed to run subagent" : "Ran subagent"), danger: isError)
        }
    }

    static func label(_ text: String, danger: Bool) -> some View {
        Text(text)
            .font(.claude(.caption))
            .foregroundStyle(danger ? ClaudeTheme.danger : ClaudeTheme.textSecondary)
    }

    private struct Inner: View {
        @ObservedObject var store: BackgroundTaskStore
        let sessionId: String?
        let toolUseId: String
        let ended: BGTaskStatus?
        let result: String?
        let isError: Bool

        var body: some View {
            let status: BGTaskStatus = {
                if isError { return .failed }
                if let live = store.task(forToolUse: toolUseId, session: sessionId)?.status, live != .running { return live }
                return ended ?? .running
            }()
            switch status {
            case .running: SubagentStatusLabel.label("Running subagent", danger: false)
            case .completed: SubagentStatusLabel.label("Background subagent completed", danger: false)
            case .failed: SubagentStatusLabel.label("Background subagent failed", danger: true)
            case .stopped: SubagentStatusLabel.label("Background subagent stopped", danger: false)
            }
        }
    }
}
