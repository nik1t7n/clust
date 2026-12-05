import AppKit
import SwiftUI

/// Side chat: ask a quick question about the session without adding to it. Claude.app's panel
/// (`TB` in ion/assets/v1/ca2ef848d): bottom-right card, 400 wide, header "Side chat" with Clear
/// and Close, answers rendered as prose, composer "Ask a quick question" / "Follow up".
/// The CLI side: `side_question {question, history[{question, response}]}`; the CLI answers from
/// the session's context and writes nothing to it (docs/re/08-rewind-side-titles.md).

private extension JSONValue {
    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
}

struct SideChatEntry: Identifiable, Equatable {
    let id = UUID()
    let question: String
    var answer: String?
    var failed = false
}

@MainActor
final class SideChatController: ObservableObject {
    static let shared = SideChatController()
    @Published var isOpen = false
    /// History per tab: each session has its own side conversation.
    @Published private(set) var entries: [String: [SideChatEntry]] = [:]
    @Published private(set) var busyTabs: Set<String> = []
    @Published var draft = ""

    func toggle() { isOpen.toggle() }
    func close() { isOpen = false }
    func clear(tab: String) { entries[tab] = [] }
    func entries(for tab: String) -> [SideChatEntry] { entries[tab] ?? [] }
    func isBusy(_ tab: String) -> Bool { busyTabs.contains(tab) }

    func ask(_ question: String, state: AppState) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let tab = state.activeTab, !busyTabs.contains(tab.id) else { return }
        guard let sid = tab.sessionId else {
            ToastCenter.shared.show("Side chat is available once this session starts. Send your first message to start it.", error: true)
            return
        }
        let tabId = tab.id
        let history: [[String: String]] = entries(for: tabId).compactMap { e in
            guard let a = e.answer, !e.failed else { return nil }
            return ["question": e.question, "response": a]
        }
        let entry = SideChatEntry(question: q)
        entries[tabId, default: []].append(entry)
        busyTabs.insert(tabId)
        Task {
            var answer: String?
            var failed = false
            do {
                var body: [String: Any] = ["question": q]
                if !history.isEmpty { body["history"] = history }
                let v = try await state.cli(.sideQuestion, session: sid, cwd: tab.cwd, body: body, timeout: 90)
                answer = v["response"]?.stringValue
                if answer == nil { failed = true }
            } catch {
                failed = true
            }
            if let i = entries[tabId]?.firstIndex(where: { $0.id == entry.id }) {
                entries[tabId]?[i].answer = failed
                    ? "No answer available for this side question. Try again, or ask in the main conversation."
                    : answer
                entries[tabId]?[i].failed = failed
            }
            busyTabs.remove(tabId)
        }
    }
}

extension AppState {
    /// "Ask in side chat" on a selection and `/btw`: open the panel; a selection becomes the
    /// first question's subject.
    func openSideChat(question: String? = nil) {
        SideChatController.shared.isOpen = true
        if let question, !question.isEmpty { SideChatController.shared.draft = question }
    }
}

struct SideChatPopover: View {
    @Environment(AppState.self) var state
    @ObservedObject private var dictation = Dictation.shared

    private var sideListening: Bool { dictation.owner == "side" && dictation.phase == .listening }

    private var sideTarget: Dictation.Target {
        let c = ctl
        return Dictation.Target(id: "side", cwd: state.activeTab?.cwd ?? NSHomeDirectory(),
                                get: { c.draft }, set: { c.draft = $0 })
    }
    @ObservedObject private var ctl = SideChatController.shared
    @FocusState private var focused: Bool

    private var tabId: String { state.activeTab?.id ?? "" }

    var body: some View {
        let list = ctl.entries(for: tabId)
        let busy = ctl.isBusy(tabId)
        VStack(spacing: 0) {
            header(hasEntries: !list.isEmpty)
            Divider().overlay(DT.C.cdsBorderLine)
            if list.isEmpty {
                Text("Ask on the side without touching the main chat. Claude sees the full context, and nothing here is added to it.")
                    .font(.claude(.caption))
                    .foregroundStyle(DT.C.cdsTextSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280.z)
                    .padding(.horizontal, 16.z)
                    .padding(.vertical, 24.z)
                    .frame(maxWidth: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12.z) {
                            ForEach(list) { e in entryView(e).id(e.id) }
                            if busy {
                                Text("Thinking\u{2026}")
                                    .font(.claude(.caption))
                                    .foregroundStyle(DT.C.cdsTextSecondary)
                                    .padding(.horizontal, 4.z)
                            }
                            Color.clear.frame(height: 1).id("bottom")
                        }
                        .padding(12.z)
                    }
                    .frame(maxHeight: 420.z)
                    .onChange(of: list) { _, _ in withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
                    .onChange(of: busy) { _, _ in withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
                }
            }
            composer(hasEntries: !list.isEmpty, busy: busy)
        }
        .frame(width: 400.z)
        .background(DT.C.cdsSurfacePopover, in: RoundedRectangle(cornerRadius: DT.L.radius2xl, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DT.L.radius2xl, style: .continuous).stroke(DT.C.cdsBorderLine, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: DT.L.radius2xl, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 30.z, y: 12.z)
        .onAppear { focused = true }
    }

    private func header(hasEntries: Bool) -> some View {
        HStack(spacing: 4.z) {
            Text("Side chat")
                .font(.claude(.body, weight: .medium))
                .foregroundStyle(DT.C.cdsTextPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if hasEntries {
                Button { ctl.clear(tab: tabId) } label: {
                    ClaudeIcon(glyph: .trash, px: 14, fallback: "trash")
                }
                .buttonStyle(ClaudeIconButtonStyle(size: DT.L.cdsHControlSm, radius: DT.L.radiusMd))
                .claudeTooltip("Clear side chat")
            }
            Button { ctl.close() } label: {
                ClaudeIcon(glyph: .x, px: 14, fallback: "xmark")
            }
            .buttonStyle(ClaudeIconButtonStyle(size: DT.L.cdsHControlSm, radius: DT.L.radiusMd))
            .claudeTooltip("Close side chat")
        }
        .padding(.horizontal, 12.z)
        .padding(.vertical, 8.z)
    }

    @ViewBuilder
    private func entryView(_ e: SideChatEntry) -> some View {
        HStack {
            Spacer(minLength: 40.z)
            Text(e.question)
                .font(.claude(.body))
                .foregroundStyle(DT.C.cdsTextPrimary)
                .padding(.horizontal, 12.z)
                .padding(.vertical, 8.z)
                .background(DT.C.cdsBgNeutral, in: RoundedRectangle(cornerRadius: DT.L.radiusXl, style: .continuous))
        }
        if let a = e.answer {
            SideAnswer(text: a, failed: e.failed, key: e.id.uuidString)
        }
    }

    private func composer(hasEntries: Bool, busy: Bool) -> some View {
        VStack(spacing: 0) {
            Divider().overlay(DT.C.cdsBorderLine)
            HStack(alignment: .bottom, spacing: 8.z) {
                TextField(sideListening ? "Listening\u{2026}" : hasEntries ? "Follow up\u{2026}" : "Ask a quick question\u{2026}", text: $ctl.draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.claude(.body))
                    .lineLimit(1...5)
                    .focused($focused)
                    .disabled(busy)
                    .padding(.vertical, 6.z)
                    .onSubmit { send() }
                    .onExitCommand { if dictation.owner == "side" { dictation.cancel() } }
                DictationMeter(id: "side").padding(.bottom, 8.z)
                DictationButton(target: { sideTarget }, id: "side")
                Button(action: send) {
                    ClaudeIcon(glyph: .arrowUp, px: 14, fallback: "arrow.up")
                        .foregroundStyle(Color(nsColor: DT.C.cdsOnBrandNS))
                        .frame(width: DT.L.cdsHControlSm, height: DT.L.cdsHControlSm)
                        .background(DT.C.cdsFillBrandIconOnly, in: Circle())
                }
                .buttonStyle(.claudeBare)
                .disabled(busy || ctl.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity(ctl.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? DT.N.cdsOpacityDisabled : 1)
                .accessibilityLabel("Send")
            }
            .padding(.horizontal, 12.z)
            .padding(.vertical, 4.z)
            .background(DT.C.cdsSurface3, in: RoundedRectangle(cornerRadius: DT.L.radius2xl, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DT.L.radius2xl, style: .continuous).stroke(DT.C.cdsBorderStrong, lineWidth: 1))
            .padding(.horizontal, 12.z)
            .padding(.top, 8.z)
            .padding(.bottom, 12.z)
        }
    }

    private func send() {
        let q = ctl.draft
        ctl.draft = ""
        ctl.ask(q, state: state)
    }
}

private struct SideAnswer: View {
    let text: String
    let failed: Bool
    let key: String
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4.z) {
            if failed {
                Text(text).font(.claude(.body)).foregroundStyle(DT.C.cdsTextSecondary).padding(.horizontal, 4.z)
            } else {
                SelectableProse(
                    text: RenderedTextCache.shared.prose(key: "side-\(key)-\(colorScheme == .dark ? "d" : "l")", text: text,
                                                         isDark: colorScheme == .dark, isStreaming: false),
                    onSettle: { _ in }
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4.z)
                HStack(spacing: 2.z) {
                    ClaudeCopyButton(label: "Copy answer", compact: true, visible: hovering) { text }
                }
                .frame(height: DT.L.cdsHControlXs)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}
