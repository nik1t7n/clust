import AppKit
import SwiftUI

/// One session, two apps: Clust and Claude.app (or a terminal) open the same session without
/// fighting over it (docs/perf/session-sync.md).
///
/// clauded watches the CLI's session registry and keeps one writer per session: it yields its own
/// process when another app opens the session, takes the session over when the person sends from
/// here (the other app's idle process ends cleanly, a busy one is waited for), and reports the
/// other app's writes so the feed follows them live. Remote Control rides along: every process,
/// Claude.app's or clauded's, reattaches the same claude.ai session, so the phone stays in one
/// conversation whichever app runs it.
extension AppState {
    func refreshHolders() async {
        struct Row: Decodable { let session_id: String; let holder: SessionHolder; let queued: Int }
        struct Resp: Decodable { let holders: [Row] }
        guard let r = try? await client.request(["op": "list_holders"], as: Resp.self) else { return }
        var next: [String: HolderState] = [:]
        for row in r.holders { next[row.session_id] = HolderState(holder: row.holder, queued: row.queued) }
        if next != holders { holders = next }
    }

    func applyHolder(sessionId sid: String, holder: SessionHolder?, queued: Int) {
        let before = holders[sid]
        if let holder {
            holders[sid] = HolderState(holder: holder, queued: queued)
        } else {
            holders.removeValue(forKey: sid)
        }
        guard let idx = tabIndex(for: sid) else { return }
        if holder != nil, before == nil {
            // The other app has it now: whatever this tab showed as live (a turn of ours that the
            // daemon just yielded) is over; the other app's writes come in as transcript changes.
            tabs[idx].streamingBlocks = []
            if tabs[idx].status == .running || tabs[idx].status == .starting { tabs[idx].status = .idle }
            reloadHeldTranscript(sessionId: sid)
        } else if holder == nil, before != nil {
            // It let go: pick up its last writes.
            reloadHeldTranscript(sessionId: sid)
        }
    }

    /// Another app wrote to a session it holds: re-read the tail (a cheap read of the end of the
    /// file) unless a turn of ours is live in this tab.
    func reloadHeldTranscript(sessionId sid: String) {
        guard let idx = tabIndex(for: sid), let realSid = tabs[idx].sessionId,
              tabs[idx].status != .running, tabs[idx].status != .waitingPermission else { return }
        let tabId = tabs[idx].id
        let projectId = tabs[idx].projectId
        let want = max(tabs[idx].messages.count, Self.transcriptPage)
        Task {
            guard let resp = try? await client.request([
                "op": "get_transcript", "project_id": projectId, "session_id": realSid, "tail_limit": want
            ], as: TranscriptResp.self),
                  let i = tabs.firstIndex(where: { $0.id == tabId }) else { return }
            // Keep messages sent here that the transcript does not have yet (waiting in the queue).
            let pending = tabs[i].messages.filter { $0.id.hasPrefix("local-") && $0.role == "user" }
                .filter { m in !resp.messages.contains { $0.role == "user" && Self.userText($0) == Self.userText(m) } }
            let next = resp.messages + pending
            if next.map(\.id) != tabs[i].messages.map(\.id) || next != tabs[i].messages {
                tabs[i].messages = next
            }
            tabs[i].hasOlderMessages = resp.has_more ?? false
        }
    }

    /// A user message the CLI echoed: ours replaces its local copy, anything else is appended.
    func acceptEchoedUserMessage(_ msg: TranscriptMessage, tabIndex idx: Int) {
        let text = Self.userText(msg)
        var all = tabs[idx].messages
        if all.suffix(60).contains(where: { $0.id == msg.id }) { return }
        if let local = all.lastIndex(where: { $0.id == "local-\(msg.id)" })
            ?? all.firstIndex(where: { $0.id.hasPrefix("local-") && $0.role == "user" && Self.userText($0) == text }) {
            all[local] = msg
            tabs[idx].messages = all
            return
        }
        tabs[idx].transcript.appendOrUpdate(msg)
    }

    nonisolated static func userText(_ m: TranscriptMessage) -> String {
        m.blocks.compactMap { if case .text(let t) = $0 { return t } else { return nil } }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Takes the session from the app that holds it and keeps it live here. `force` also stops a
    /// turn that app is in the middle of.
    func takeOver(tabId: String, force: Bool) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabId }), let sid = tabs[idx].sessionId else { return }
        let t = tabs[idx]
        let req: [String: Any] = [
            "op": "take_over", "session_id": sid, "cwd": t.cwd, "model": t.model, "effort": t.effort,
            "permission_mode": t.permissionMode, "fast_mode": t.fastMode, "force": force,
        ]
        Task {
            do { _ = try await client.request(req, as: JSONValue.self) } catch {
                if let i = tabs.firstIndex(where: { $0.id == tabId }) { tabs[i].errorBanner = error.localizedDescription }
            }
        }
    }

    /// Remote Control is on unless turned off for the session; a session nothing runs gets a
    /// process when it is turned on, so the phone reaches it right away.
    func remoteControlOn(sessionId sid: String) -> Bool {
        if let rc = remoteControl[sid] { return rc.isOn }
        return true
    }

    func setRemoteControl(tabId: String, on: Bool) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabId }), let sid = tabs[idx].sessionId else { return }
        let cwd = tabs[idx].cwd
        remoteControl[sid] = RemoteControlInfo(state: on ? "connecting" : "off", url: remoteControl[sid]?.url)
        Task {
            do {
                _ = try await client.request(["op": "set_remote_control", "session_id": sid, "enabled": on, "cwd": cwd], as: JSONValue.self)
            } catch {
                remoteControl[sid] = RemoteControlInfo(state: "error", error: error.localizedDescription)
                if let i = tabs.firstIndex(where: { $0.id == tabId }) {
                    tabs[i].errorBanner = on ? "Failed to turn on Remote Control" : "Failed to turn off Remote Control"
                }
            }
        }
    }
}

/// Above the composer while another app holds the session: who has it, whether it is answering,
/// how many messages sent here wait for it, and the way to take the session here.
struct HolderBanner: View {
    @Environment(AppState.self) var state
    let tab: OpenTab

    var body: some View {
        if let sid = tab.sessionId, let h = state.holders[sid] {
            HStack(spacing: 8.z) {
                ClaudeSymbol("laptopcomputer", px: 14)
                    .foregroundStyle(ClaudeTheme.textSecondary)
                Text(line(h))
                    .font(.claude(.footnote))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8.z)
                // Waiting (a turn or background work there) means taking over stops that work.
                let stops = h.holder.busy || h.queued > 0
                Button(stops ? "Take over now" : "Take over here") {
                    state.takeOver(tabId: tab.id, force: stops)
                }
                .buttonStyle(.claudeGhost)
                .font(.claude(.caption, weight: .medium))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .claudeTooltip(stops
                    ? "Stop what \(h.holder.appName) is doing and continue here"
                    : "Continue here; \(h.holder.appName) picks it up again when you write there")
            }
            .padding(.horizontal, 12.z)
            .padding(.vertical, 7.z)
            .background(ClaudeTheme.bgSurface)
            .clipShape(RoundedRectangle(cornerRadius: 10.z))
            .overlay(RoundedRectangle(cornerRadius: 10.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
        }
    }

    private func line(_ h: HolderState) -> String {
        let app = h.holder.appName
        if h.queued > 0 { return "Sends when \(app) is done" }
        return h.holder.busy ? "Open in \(app) · responding" : "Open in \(app)"
    }
}
