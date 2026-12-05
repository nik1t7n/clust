import SwiftUI

/// The `/rewind` picker: Claude.app's "Rewind" popup with "Restore the session to an earlier
/// message." and the session's user messages, oldest first, the latest selected (`Qi`/`ia` in
/// ion/ce21b32e2; strings O8rEfJhp62, Oh8plICBtw, ew8PW2k7VZ "Nothing to rewind to yet"). Arrow keys
/// move, Enter or a click picks, Escape closes. Picking opens the same "Rewind to this message?"
/// dialog as the hover action. The list is the feed's own user rows, so a message the transcript
/// does not draw as the user's (task notices, harness context) is not offered either.
struct RewindTurn: Identifiable, Equatable {
    let id: String
    let label: String
}

@MainActor
final class RewindPickerController: ObservableObject {
    static let shared = RewindPickerController()
    @Published var turns: [RewindTurn]?
    @Published var selected = 0

    func close() { turns = nil }
}

extension AppState {
    /// `/rewind`: busy sessions ignore it (as Claude.app), a session without a CLI id cannot rewind.
    func openRewindPicker() {
        guard let tab = activeTab, tab.sessionId != nil else {
            ToastCenter.shared.show("Rewind isn\u{2019}t available for this session.", error: true)
            return
        }
        if tab.status == .running || tab.status == .starting {
            ToastCenter.shared.show("Rewind is unavailable while Claude is working", error: true)
            return
        }
        let feed = FeedRowsCache.shared.rows(tabId: tab.id, messages: tab.messages, streaming: StreamText.shared.merged(tabId: tab.id, tab.streamingBlocks), viewMode: transcriptViewMode)
        let turns: [RewindTurn] = feed.rows.compactMap { row in
            guard case .userMessage(let id, let prompt, let images) = row else { return nil }
            let words = prompt.plainText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let label = words.isEmpty ? (images.isEmpty ? "" : "Image") : (words.count > 80 ? String(words.prefix(80)) + "\u{2026}" : words)
            return RewindTurn(id: id, label: label)
        }
        RewindPickerController.shared.selected = max(turns.count - 1, 0)
        RewindPickerController.shared.turns = turns
    }
}

struct RewindPickerDialog: View {
    @Environment(AppState.self) var state
    @ObservedObject private var ctl = RewindPickerController.shared
    @FocusState private var focused: Bool

    var body: some View {
        if let turns = ctl.turns {
            ClaudeDialog(title: "Rewind", width: 512.z, onBackdrop: { ctl.close() }) {
                VStack(alignment: .leading, spacing: 12.z) {
                    Text("Restore the session to an earlier message.")
                        .font(.claude(.body)).foregroundStyle(DT.C.cdsTextSecondary)
                    if turns.isEmpty {
                        Text("Nothing to rewind to yet")
                            .font(.claude(.body)).italic().foregroundStyle(DT.C.cdsTextSecondary)
                            .padding(.horizontal, 8.z).padding(.vertical, 5.z)
                    } else {
                        list(turns)
                    }
                }
                .focusable()
                .focusEffectDisabled()
                .focused($focused)
                .onAppear { focused = true }
                .onKeyPress(.upArrow) { move(-1, turns.count); return .handled }
                .onKeyPress(.downArrow) { move(1, turns.count); return .handled }
                .onKeyPress(.return) { pick(turns, ctl.selected); return .handled }
                .onKeyPress(.escape) { ctl.close(); return .handled }
            } footer: {
                EmptyView()
            }
        }
    }

    private func list(_ turns: [RewindTurn]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 3.z) {
                    ForEach(Array(turns.enumerated()), id: \.element.id) { i, t in
                        Text(t.label)
                            .font(.claude(.body))
                            .foregroundStyle(DT.C.cdsTextPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8.z)
                            .padding(.vertical, 5.z)
                            .background(ctl.selected == i ? DT.C.cdsFillGhostSelected : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 5.z, style: .continuous))
                            .contentShape(Rectangle())
                            .id(i)
                            .onHover { if $0 { ctl.selected = i } }
                            .onTapGesture { pick(turns, i) }
                    }
                }
            }
            .frame(maxHeight: 360.z)
            .onAppear { proxy.scrollTo(ctl.selected, anchor: .bottom) }
            .onChange(of: ctl.selected) { _, i in proxy.scrollTo(i) }
        }
    }

    private func move(_ d: Int, _ count: Int) {
        guard count > 0 else { return }
        ctl.selected = min(max(ctl.selected + d, 0), count - 1)
    }

    private func pick(_ turns: [RewindTurn], _ i: Int) {
        guard turns.indices.contains(i) else { return }
        let id = turns[i].id
        ctl.close()
        state.requestRewind(messageId: id)
    }
}
