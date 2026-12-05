import SwiftUI

/// "Rewound here" with "Undo rewind" and, after an undo, "Rewind undone" with "Redo rewind":
/// Claude.app's marker row at the end of the transcript (`FZe` in ion/c1c1ec7b9, strings
/// zsWxNXrClX, uZwjel6reg, 8l4p7Zweml, im2F2fpm1Z). The marker works until the next message is
/// sent. The CLI has no undo, so the daemon does it (daemon/src/rewind.rs): it stops the session's
/// process and appends a transcript marker naming the old leaf; the next send resumes from there.
/// Docs: docs/re/08-rewind-side-titles.md, "Edit, undo, picker".

enum NoticeAction: Equatable {
    case undoRewind, redoRewind

    var label: String { self == .redoRewind ? "Redo rewind" : "Undo rewind" }
    var tooltip: String {
        self == .redoRewind
            ? "Brings back the messages this rewind took out of the conversation. The ones from here on are set aside for Redo rewind. Your files stay as they are."
            : "Brings back the messages this rewind took out of the conversation. Your files stay as they are. Undo works until you send your next message."
    }
}

enum RewindMarkerVariant: String { case pending, forward }

extension AppState {
    /// The marker row as a local system message at the end of the transcript.
    func appendRewindMarker(tabIndex i: Int, variant: RewindMarkerVariant, text: String) {
        guard i < tabs.count else { return }
        let data: JSONValue = .object(["rewindMarker": .object([
            "variant": .string(variant.rawValue),
            "at": .number(Date().timeIntervalSince1970),
            "text": .string(text),
        ])])
        tabs[i].messages.append(TranscriptMessage(
            id: "local-rewind-marker-\(UUID().uuidString)", role: "system", timestamp: nil, model: nil,
            parentToolUseId: nil,
            blocks: [.notice(subtype: "rewind_marker", level: "info", text: "Rewound here", data: data)]))
    }

    /// The marker at the end of the active transcript, if the conversation still ends there.
    var liveRewindMarker: (variant: RewindMarkerVariant, text: String)? {
        guard let last = activeTab?.messages.last, last.role == "system",
              case .notice(_, _, _, let data)? = last.blocks.first,
              let m = data["rewindMarker"] else { return nil }
        return (RewindMarkerVariant(rawValue: m["variant"]?.stringValue ?? "") ?? .pending, m["text"]?.stringValue ?? "")
    }

    /// "Undo rewind" / "Redo rewind" on the marker.
    func undoRewind() async {
        guard let tab = activeTab, let sid = tab.sessionId, let marker = liveRewindMarker, !RewindController.shared.undoing else { return }
        let tabId = tab.id
        let redoing = marker.variant == .forward
        RewindController.shared.undoing = true
        defer { RewindController.shared.undoing = false }
        struct Answer: Decodable { var undone: Bool; var redo: Bool?; var refusal: String? }
        let a = try? await client.request(["op": "undo_rewind", "session_id": sid], as: Answer.self, timeoutSeconds: 30)
        guard let a, a.undone else {
            let verb = redoing ? "redo" : "undo"
            let msg: String
            switch a?.refusal {
            case "sent": msg = "Couldn\u{2019}t \(verb) this rewind because a message was sent after it."
            case "gone": msg = redoing
                ? "Couldn\u{2019}t redo this rewind because there\u{2019}s no usable copy of the messages sent after it."
                : "Couldn\u{2019}t undo this rewind because there\u{2019}s no usable copy of the messages it took out of the conversation."
            default: msg = "Couldn\u{2019}t \(verb) this rewind. Try again."
            }
            ToastCenter.shared.show(msg, error: true)
            return
        }
        // The transcript now shows (or hides again) what the marker cut.
        await loadTranscriptForTab(tabId: tabId, projectId: tab.projectId, sessionId: sid)
        guard let i = tabs.firstIndex(where: { $0.id == tabId }) else { return }
        let draft = DraftStore.shared[tabId].text
        if redoing {
            if draft.isEmpty { DraftStore.shared[tabId].text = marker.text }
        } else if draft.trimmingCharacters(in: .whitespacesAndNewlines) == marker.text.trimmingCharacters(in: .whitespacesAndNewlines) {
            DraftStore.shared[tabId].text = ""
        }
        appendRewindMarker(tabIndex: i, variant: redoing ? .pending : .forward, text: marker.text)
    }
}

/// The trailing ghost button of the marker row (disabled once the conversation moved on).
struct RewindMarkerButton: View {
    @Environment(AppState.self) var state
    let action: NoticeAction
    @ObservedObject private var ctl = RewindController.shared

    var body: some View {
        let live = state.liveRewindMarker != nil
        Button {
            Task { await state.undoRewind() }
        } label: {
            Text(action.label)
                .font(.claude(.footnote))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .padding(.horizontal, 8.z)
                .frame(height: DT.L.cdsHControlXs)
        }
        .buttonStyle(.claudeGhost)
        .disabled(!live || ctl.undoing)
        .opacity(live ? 1 : 0.5)
        .claudeTooltip(live ? action.tooltip : "")
    }
}
