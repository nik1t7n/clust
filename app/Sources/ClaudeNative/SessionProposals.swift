import SwiftUI

/// Sessions a session starts or proposes with `mcp__ccd_session__start_session` (Claude.app's
/// side-session cards, docs/perf/host-mcp.md):
/// - "user_asked": already started; the card opens it.
/// - "own_initiative": a New task card; nothing runs until the user presses Start, which clauded
///   starts from the stored brief (`start_proposal`), the same path the model's own call takes.
/// - "offer": the "New session" / "Do it here" question, drawn as the turn's reply buttons.
struct SessionProposal: Equatable {
    let toolId: String
    let taskId: String?
    let title: String
    let brief: String
    let startedSessionId: String?
    let error: String?

    /// Reads the call and its result: the task id of a proposal, the session id of a started one.
    static func parse(toolId: String, input: JSONValue, result: (String, Bool)?) -> SessionProposal {
        let text = result?.0 ?? ""
        func after(_ key: String) -> String? {
            guard let r = text.range(of: key) else { return nil }
            let tail = text[r.upperBound...]
            let id = tail.prefix { !$0.isWhitespace && $0 != ")" && $0 != "," && $0 != "\"" }
            return id.isEmpty ? nil : String(id)
        }
        let isError = result?.1 ?? false
        return SessionProposal(
            toolId: toolId,
            taskId: isError ? nil : after("task_id: "),
            title: input["title"]?.stringValue ?? "",
            brief: (input["prompt"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            startedSessionId: isError ? nil : after("session_id: "),
            error: isError ? text : nil)
    }
}

extension AppState {
    /// Start a proposed session from its card; the feed shows it as started from then on.
    func startProposal(_ taskId: String, fromTab tabId: String) {
        let parent = tabs.first(where: { $0.id == tabId })?.sessionId
        proposalStarts[taskId] = "starting"
        Task {
            do {
                struct R: Decodable { let session_id: String }
                var req: [String: Any] = ["op": "start_proposal", "task_id": taskId]
                if let parent { req["parent_session_id"] = parent }
                let r = try await client.request(req, as: R.self)
                proposalStarts[taskId] = r.session_id
                await refreshSessionsList()
            } catch {
                proposalStarts[taskId] = nil
                if let i = tabs.firstIndex(where: { $0.id == tabId }) { tabs[i].errorBanner = error.localizedDescription }
            }
        }
    }

    /// The card's Dismiss: the brief is withdrawn in clauded too, so neither a later click nor the
    /// model's start_session with its proposal_id can start it.
    func dismissProposal(_ taskId: String) {
        proposalClosed[taskId] = "withdrawn"
        Task { _ = try? await client.request(["op": "dismiss_proposal", "task_id": taskId], as: JSONValue.self) }
    }

    /// The card asks clauded where its proposal stands: started from another card or by the model's
    /// own call, withdrawn with dismiss_task or the card's Dismiss (also before a restart), expired.
    func refreshProposal(_ taskId: String) async {
        struct R: Decodable { let state: String; let session_id: String? }
        guard let r = try? await client.request(["op": "proposal_state", "task_id": taskId], as: R.self) else { return }
        switch r.state {
        case "started": if let sid = r.session_id { proposalStarts[taskId] = sid }
        case "withdrawn", "expired": proposalClosed[taskId] = r.state
        default: break
        }
    }

    func openSessionById(_ sid: String) {
        if let s = sessions.first(where: { $0.sessionId == sid }) {
            openSession(s)
        } else {
            Task {
                await refreshSessionsList()
                if let s = sessions.first(where: { $0.sessionId == sid }) { openSession(s) }
            }
        }
    }
}

/// Claude.app's side-session card: the title, the first lines of the brief, and Start / Open.
struct SessionProposalCard: View {
    @Environment(AppState.self) var state
    let proposal: SessionProposal
    let tabId: String
    @State private var dismissed = false

    var body: some View {
        let closed = proposal.taskId.flatMap { state.proposalClosed[$0] }
        let feedLength = state.tabs.first(where: { $0.id == tabId })?.messages.count ?? 0
        Group {
            if !dismissed && closed != "withdrawn" { card(expired: closed == "expired") }
        }
        // Read again as the feed grows: a dismiss_task or a start by the model comes later in it.
        .task(id: "\(proposal.taskId ?? "")-\(feedLength)") {
            if let task = proposal.taskId, proposal.startedSessionId == nil { await state.refreshProposal(task) }
        }
    }

    @ViewBuilder private func card(expired: Bool) -> some View {
        let started = proposal.startedSessionId ?? proposal.taskId.flatMap { state.proposalStarts[$0] }.flatMap { $0 == "starting" ? nil : $0 }
        let starting = proposal.taskId.flatMap { state.proposalStarts[$0] } == "starting"
        VStack(alignment: .leading, spacing: DT.L.cdsGapSm) {
            HStack(alignment: .firstTextBaseline, spacing: DT.L.cdsGapSm) {
                ClaudeSymbol(started == nil ? "square.and.pencil" : "bubble.left", px: 14)
                    .foregroundStyle(ClaudeTheme.textSecondary)
                Text(started == nil ? "New task" : "Session started")
                    .font(.claude(.footnote, weight: .medium))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                Spacer(minLength: 0)
            }
            Text(proposal.title.isEmpty ? "Untitled session" : proposal.title)
                .font(.claude(.body, weight: .medium))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .lineLimit(2)
            if !proposal.brief.isEmpty {
                Text(proposal.brief)
                    .font(.claude(.footnote))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
            HStack(spacing: DT.L.cdsGapSm) {
                if let sid = started {
                    Button("Open") { state.openSessionById(sid) }
                        .buttonStyle(ClaudeButtonStyle(.secondary))
                } else if expired {
                    Text("Expired")
                        .font(.claude(.footnote))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                } else if let task = proposal.taskId {
                    Button(starting ? "Starting..." : "Start") { state.startProposal(task, fromTab: tabId) }
                        .buttonStyle(ClaudeButtonStyle(.primary))
                        .disabled(starting)
                    if !starting {
                        Button("Dismiss") {
                            withAnimation(ClaudeMotion.reveal) { dismissed = true }
                            state.dismissProposal(task)
                        }
                        .buttonStyle(ClaudeButtonStyle(.secondary))
                    }
                }
            }
        }
        .padding(DT.L.cdsPadLg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: DT.L.radiusCard, style: .continuous)
            .strokeBorder(DT.C.cdsRingColor, lineWidth: 1))
        .padding(.vertical, DT.L.cdsGapXs)
    }
}
