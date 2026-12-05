import AppKit
import SwiftUI

/// Rewind to a user message, the way Claude.app does it (docs/re/08-rewind-side-titles.md).
///
/// Flow: hover action on a user message -> dry-run `rewind_files` (which files would change) ->
/// dialog "Rewind to this message?" with a Restore choice -> on confirm `rewind_files` for real
/// (Code and conversation / Code only) and `rewind_conversation` (Code and conversation /
/// Conversation only) -> the message text goes back to the composer.

private extension JSONValue {
    var number: Double? { if case .number(let n) = self { return n }; return nil }
    var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
}

enum RewindMode: String, CaseIterable, Identifiable {
    case both, conversation, code
    var id: String { rawValue }
    var label: String {
        switch self {
        case .both: return "Code and conversation"
        case .conversation: return "Conversation only"
        case .code: return "Code only"
        }
    }
}

struct RewindFiles: Equatable {
    var files: [String]
    var insertions: Int
    var deletions: Int
    /// Files without a usable backup: they stay as they are.
    var leftAsIs: Int
}

enum RewindPreview: Equatable {
    case pending
    /// Nothing to restore: the files did not change after this message.
    case none
    /// The session cannot restore code (no checkpoints, disabled); only the conversation rewinds.
    case conversationOnly
    case files(RewindFiles)
}

struct RewindRequest: Identifiable, Equatable {
    let id = UUID()
    let tabId: String
    let sessionId: String
    let cwd: String
    let uuid: String
    let text: String
    /// Set for "Edit": the edited words that are sent once the conversation is rewound here.
    var resend: String? = nil
    var preview: RewindPreview = .pending
    var mode: RewindMode = .both
    var busy = false
    var failure: String? = nil
}

enum RewindOutcome {
    case done
    case failed(String)
}

@MainActor
final class RewindController: ObservableObject {
    static let shared = RewindController()
    @Published var request: RewindRequest?
    @Published var undoing = false

    func close() {
        request = nil
        EditController.shared.saving = false
    }
}

extension AppState {
    /// Text of a user message as the user wrote it (what goes back to the composer).
    static func promptText(_ m: TranscriptMessage) -> String {
        m.blocks.compactMap { b -> String? in
            if case .text(let t) = b { return t }
            return nil
        }.joined(separator: "\n\n")
    }

    private static func isPrompt(_ m: TranscriptMessage) -> Bool {
        m.role == "user" && !m.blocks.contains { if case .toolResult = $0 { return true }; return false }
    }

    /// "Rewind to here" on the user message with `messageId` of the active tab. With `resend` it is
    /// "Edit": the same rewind, then `resend` goes out as the next message (Claude.app asks first
    /// only when the rewind would restore changed files; otherwise it just does it).
    func requestRewind(messageId: String, resend: String? = nil) {
        guard let tab = activeTab, let sid = tab.sessionId else {
            ToastCenter.shared.show("Rewind isn\u{2019}t available for this session.", error: true)
            EditController.shared.saving = false
            return
        }
        if tab.status == .running || tab.status == .starting {
            ToastCenter.shared.show(resend == nil ? "Rewind is unavailable while Claude is working"
                                                  : "Edit is unavailable while Claude is working.", error: true)
            EditController.shared.saving = false
            return
        }
        guard let msg = tab.messages.first(where: { $0.id == messageId }) else { return }
        let text = Self.promptText(msg)
        let tabId = tab.id
        let cwd = tab.cwd
        let sentLocally = messageId.hasPrefix("local-") || messageId.isEmpty
        var req = RewindRequest(tabId: tabId, sessionId: sid, cwd: cwd, uuid: messageId, text: text, resend: resend)
        if resend == nil { RewindController.shared.request = req }
        Task {
            // A message sent in this run carries a local id; the CLI knows it by the uuid it wrote
            // to the transcript, so reload the transcript and find the same message there.
            if sentLocally {
                await loadTranscriptForTab(tabId: tabId, projectId: tab.projectId, sessionId: sid)
                guard let uuid = tabs.first(where: { $0.id == tabId })?.messages.last(where: {
                    Self.isPrompt($0) && Self.promptText($0) == text && !$0.id.hasPrefix("local-")
                })?.id else {
                    RewindController.shared.close()
                    ToastCenter.shared.show("Can\u{2019}t rewind to this message.", error: true)
                    return
                }
                req = RewindRequest(tabId: tabId, sessionId: sid, cwd: cwd, uuid: uuid, text: text, resend: resend)
                if resend == nil { RewindController.shared.request = req }
            }
            let preview = await rewindPreview(req)
            req.preview = preview
            if preview == .conversationOnly { req.mode = .conversation }
            if resend != nil {
                if case .files = preview {
                    RewindController.shared.request = req
                } else {
                    if case .failed(let why) = await runRewind(req) {
                        ToastCenter.shared.show(why, error: true)
                        EditController.shared.saving = false
                    }
                }
                return
            }
            guard RewindController.shared.request?.id == req.id else { return }
            RewindController.shared.request?.preview = preview
            if preview == .conversationOnly { RewindController.shared.request?.mode = .conversation }
        }
    }

    /// Dry run: which files `rewind_files` would restore.
    private func rewindPreview(_ r: RewindRequest) async -> RewindPreview {
        guard let v = try? await cli(.rewindFiles, session: r.sessionId, cwd: r.cwd,
                                      body: ["user_message_id": r.uuid, "dry_run": true], timeout: 30) else {
            return .conversationOnly
        }
        guard v["canRewind"]?.bool == true else { return .conversationOnly }
        let files = (v["filesChanged"]?.array ?? []).compactMap { $0.stringValue }
        if files.isEmpty { return .none }
        return .files(RewindFiles(files: files,
                                  insertions: Int(v["insertions"]?.number ?? 0),
                                  deletions: Int(v["deletions"]?.number ?? 0),
                                  leftAsIs: Int(v["skippedForFailedBackup"]?.number ?? 0)))
    }

    /// The dialog's confirm button.
    func confirmRewind() async {
        guard var r = RewindController.shared.request, !r.busy else { return }
        r.busy = true
        r.failure = nil
        RewindController.shared.request = r
        switch await runRewind(r) {
        case .done:
            RewindController.shared.close()
        case .failed(let why):
            RewindController.shared.request?.busy = false
            RewindController.shared.request?.failure = why
        }
    }

    /// Restore the code and/or rewind the conversation, then either hand the message back to the
    /// composer with an "Undo rewind" marker, or (Edit) send the edited words.
    private func runRewind(_ r: RewindRequest) async -> RewindOutcome {
        let mode: RewindMode = { if case .files = r.preview { return r.mode }; return .conversation }()

        if mode != .conversation {
            let v = try? await cli(.rewindFiles, session: r.sessionId, cwd: r.cwd,
                                   body: ["user_message_id": r.uuid], timeout: 120)
            guard v?["canRewind"]?.bool == true else {
                return .failed("Couldn\u{2019}t restore the code from this point. Try again.")
            }
        }
        guard mode != .code else {
            ToastCenter.shared.show("Code restored")
            return .done
        }
        let lastPrompt = tabs.first(where: { $0.id == r.tabId })?.messages.last(where: { Self.isPrompt($0) && !$0.id.hasPrefix("local-") })?.id ?? r.uuid
        let v = try? await cli(.rewindConversation, session: r.sessionId, cwd: r.cwd,
                               body: ["target_message_uuid": r.uuid, "last_seen_user_message_uuid": lastPrompt], timeout: 60)
        guard v?["rewound"]?.bool == true else {
            return .failed(mode == .both
                ? "Restored the code, but couldn\u{2019}t rewind the conversation. Try rewinding again."
                : "Couldn\u{2019}t rewind this session.")
        }
        // The messages from the target on are gone.
        guard let i = tabs.firstIndex(where: { $0.id == r.tabId }) else { return .done }
        if let at = tabs[i].messages.firstIndex(where: { $0.id == r.uuid }) {
            tabs[i].messages.removeSubrange(at...)
            tabs[i].streamingBlocks = []
        }
        if let words = r.resend {
            EditController.shared.finish()
            dispatchMessage(tabIndex: i, text: words, images: [])
        } else {
            // The target's words go back to the composer; the marker offers the way back.
            DraftStore.shared[r.tabId].text = r.text
            appendRewindMarker(tabIndex: i, variant: .pending, text: r.text)
        }
        return .done
    }
}

struct RewindDialog: View {
    @Environment(AppState.self) var state
    @ObservedObject private var ctl = RewindController.shared

    var body: some View {
        if let r = ctl.request {
            ClaudeDialog(title: r.resend == nil ? "Rewind to this message?" : "Rewind and send this edit?", onBackdrop: { if !r.busy { ctl.close() } }) {
                VStack(alignment: .leading, spacing: 12.z) {
                    if r.resend == nil { messageCard(r) } else { Text("Your edit replaces the original message and takes everything after it out of the conversation.").font(.claude(.body)).foregroundStyle(DT.C.cdsTextSecondary) }
                    if r.preview != .none, !isPending(r) { restoreRow(r) }
                    details(r)
                    if let f = r.failure {
                        Text(f).font(.claude(.body)).foregroundStyle(DT.C.cdsTextDanger)
                    }
                }
            } footer: {
                DialogButton(title: "Cancel", disabled: false) { ctl.close() }
                    .opacity(r.busy ? 0.5 : 1).allowsHitTesting(!r.busy)
                DialogButton(title: r.resend == nil ? "Rewind" : "Rewind and send", primary: true, disabled: isPending(r), busy: r.busy) {
                    Task { await state.confirmRewind() }
                }
            }
        }
    }

    private func isPending(_ r: RewindRequest) -> Bool { r.preview == .pending }

    /// The message being rewound to: `rounded-card bg-neutral px-lg py-md text-heading`, two lines.
    private func messageCard(_ r: RewindRequest) -> some View {
        Text(r.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Image" : r.text)
            .font(.claude(.heading))
            .foregroundStyle(DT.C.cdsTextPrimary)
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DT.L.cdsPadLg)
            .padding(.vertical, DT.L.cdsPadMd)
            .background(DT.C.cdsBgNeutral, in: RoundedRectangle(cornerRadius: DT.L.radiusCard, style: .continuous))
    }

    private func restoreRow(_ r: RewindRequest) -> some View {
        let modes: [RewindMode] = r.preview == .conversationOnly ? [.conversation] : RewindMode.allCases.filter { r.resend == nil || $0 != .code }
        return HStack {
            Text("Restore").font(.claude(.body)).foregroundStyle(DT.C.cdsTextSecondary)
            Spacer()
            Menu {
                ForEach(modes) { m in
                    Button(m.label) { ctl.request?.mode = m }
                }
            } label: {
                HStack(spacing: 6.z) {
                    Text(r.preview == .conversationOnly ? RewindMode.conversation.label : r.mode.label)
                        .font(.claude(.body))
                        .foregroundStyle(DT.C.cdsTextPrimary)
                    ClaudeIcon(glyph: .caretDown, px: 14, fallback: "chevron.down")
                        .foregroundStyle(DT.C.cdsTextSecondary)
                }
                .padding(.horizontal, 10.z)
                .frame(height: DT.L.cdsHControlSm)
                .background(DT.C.cdsFillControl, in: RoundedRectangle(cornerRadius: DT.L.radiusMd, style: .continuous))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(r.busy || r.preview == .conversationOnly)
        }
    }

    @ViewBuilder
    private func details(_ r: RewindRequest) -> some View {
        switch r.preview {
        case .pending:
            VStack(alignment: .leading, spacing: 8.z) {
                Text("Checking for file changes\u{2026}").font(.claude(.body)).foregroundStyle(DT.C.cdsTextSecondary)
                ForEach(0..<3, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: DT.L.radiusSm).fill(DT.C.cdsFillCard).frame(height: 20.z)
                }
            }
        case .none:
            Text("Takes this message and everything after it out of the conversation.")
                .font(.claude(.body)).foregroundStyle(DT.C.cdsTextSecondary)
        case .conversationOnly:
            Text("This rewinds only the conversation, not your files.")
                .font(.claude(.body)).foregroundStyle(DT.C.cdsTextSecondary)
        case .files(let f):
            VStack(alignment: .leading, spacing: 12.z) {
                if r.mode != .conversation {
                    VStack(alignment: .leading, spacing: 6.z) {
                        HStack(spacing: 8.z) {
                            Text(f.files.count == 1 ? "1 file" : "\(f.files.count) files")
                                .font(.claude(.body)).foregroundStyle(DT.C.cdsTextPrimary)
                            Text("+\(f.insertions)").font(.claude(.body)).foregroundStyle(DT.C.cdsTextDiffAdded)
                            Text("\u{2212}\(f.deletions)").font(.claude(.body)).foregroundStyle(DT.C.cdsTextDanger)
                        }
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(f.files, id: \.self) { p in
                                    HStack(spacing: 6.z) {
                                        Text((p as NSString).lastPathComponent)
                                            .font(.claude(.body)).foregroundStyle(DT.C.cdsTextPrimary)
                                        Text(shortFolder(p, cwd: r.cwd))
                                            .font(.claude(.footnote)).foregroundStyle(DT.C.cdsTextSecondary)
                                            .lineLimit(1).truncationMode(.head)
                                        Spacer(minLength: 0)
                                    }
                                    .frame(height: 28.z)
                                }
                            }
                        }
                        .frame(maxHeight: 160.z)
                    }
                    .padding(10.z)
                    .overlay(RoundedRectangle(cornerRadius: DT.L.radiusLg, style: .continuous).stroke(DT.C.cdsBorderLine, lineWidth: 1))
                    Text("These files are replaced or deleted. Later changes to them are lost, including yours. Commits stay in place.")
                        .font(.claude(.body)).foregroundStyle(DT.C.cdsTextSecondary)
                    if f.leftAsIs > 0 {
                        Text("\(f.leftAsIs) other \(f.leftAsIs == 1 ? "file" : "files") will be left as \(f.leftAsIs == 1 ? "it is" : "they are") because there\u{2019}s no usable backup from this message.")
                            .font(.claude(.body)).foregroundStyle(DT.C.cdsTextSecondary)
                    }
                } else {
                    Text("This rewinds only the conversation, not your files.")
                        .font(.claude(.body)).foregroundStyle(DT.C.cdsTextSecondary)
                }
            }
        }
    }

    private func shortFolder(_ path: String, cwd: String) -> String {
        let dir = (path as NSString).deletingLastPathComponent
        if dir == cwd { return "" }
        if dir.hasPrefix(cwd + "/") { return String(dir.dropFirst(cwd.count + 1)) }
        return dir
    }
}
