import SwiftUI

/// "Run in background" on the row of a tool call that is executing right now (`jp` / `kp` in
/// ion/cb6930dae): a ghost xs button that sends `background_tasks` with the call's tool_use id.
/// Offered only while the session's turn is running and the call has not produced a result, for
/// the tools Claude.app lists (`Xd` in ion/ca6174065: shell, Task/Agent). The subagent card carries
/// it too (docs/re/08, "Subagents in the background"): the wire call is the same. After a click it shows
/// "Working..." until the CLI reports the task it started (`task_started` carries the same
/// tool_use id), at which point the button is gone: the call is a background task now.
struct RunInBackgroundButton: View {
    @Environment(AppState.self) var state
    let tabId: String
    let toolUseId: String

    @State private var busy = false

    var body: some View {
        let tab = state.tabs.first { $0.id == tabId }
        if let tab, let sid = tab.sessionId, Self.offered(state: state, tab: tab, toolUseId: toolUseId) {
            Button {
                guard !busy else { return }
                busy = true
                Task {
                    await state.backgroundRunningTool(session: sid, toolUseId: toolUseId)
                    busy = false
                }
            } label: {
                Text(busy ? "Working\u{2026}" : "Run in background")
                    .font(.claude(.footnote))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .padding(.horizontal, 8.z)
                    .frame(height: DT.L.cdsHControlXs)
            }
            .buttonStyle(.claudeGhost)
            .disabled(busy)
            .claudeTooltip("Run in background")
            .transition(.opacity)
        }
    }

}

extension RunInBackgroundButton {
    /// Whether the button is offered: the call is the running turn's and has no background task yet.
    @MainActor
    static func offered(state: AppState, tab: OpenTab, toolUseId: String) -> Bool {
        guard tab.status == .running, let sid = tab.sessionId else { return false }
        return inLiveTurn(tab, toolUseId: toolUseId) && state.bgTasks.task(forToolUse: toolUseId, session: sid) == nil
    }

    /// The call belongs to the turn that is running now (an interrupted call of an earlier turn
    /// also has no result, and must not offer the button).
    @MainActor
    static func inLiveTurn(_ tab: OpenTab, toolUseId: String) -> Bool {
        func has(_ blocks: [ContentBlock]) -> Bool {
            blocks.contains { if case .toolUse(let id, _, _) = $0 { return id == toolUseId }; return false }
        }
        if tab.streamingBlocks.contains(where: { $0.toolId == toolUseId }) { return true }
        for m in tab.messages.reversed() {
            if AppState.isUserPrompt(m) { return false }
            if has(m.blocks) { return true }
        }
        return false
    }
}
