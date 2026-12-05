import AppKit
import SwiftUI

// MARK: - Views of the session plumbing (docs/re/12-session-plumbing.md)

/// The Remote Control row of the Environment panel (Claude.app: monitor icon, label, switch).
struct RemoteControlRow: View {
    @Environment(AppState.self) var state
    @ObservedObject private var store = PlumbingStore.shared
    let tab: OpenTab

    private var sid: String? { tab.sessionId.flatMap { $0.hasPrefix("tab-") ? nil : $0 } }
    private var rc: PlumbingStore.RC { sid.flatMap { store.rc[$0] } ?? .init() }
    private var busy: Bool { rc.phase == .connecting || rc.phase == .disconnecting }
    private var status: String? {
        switch rc.phase {
        case .connecting: return "Turning on Remote Control\u{2026}"
        case .disconnecting: return "Turning off Remote Control"
        default: return rc.error
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2.z) {
            HStack(spacing: 10.z) {
                ClaudeSymbol("display", px: 14)
                    .font(.claude(.footnote))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .frame(width: 18.z)
                Text("Remote Control")
                    .font(.claude(.body, weight: .regular))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                Spacer(minLength: 6.z)
                Toggle("", isOn: Binding(get: { rc.phase == .on || rc.phase == .connecting },
                                         set: { state.setRemoteControl(tabId: tab.id, enabled: $0) }))
                    .toggleStyle(.claude)
                    .labelsHidden()
                    .disabled(sid == nil || busy)
            }
            if let status {
                Text(status)
                    .font(.claude(.caption))
                    .foregroundStyle(rc.error != nil && !busy ? ClaudeTheme.danger : ClaudeTheme.textSecondary)
                    .padding(.leading, 28.z)
            }
        }
        .padding(.horizontal, 12.z)
        .padding(.vertical, 8.z)
        .padding(.horizontal, 6.z)
    }
}

/// Sheets, the confirm step of /ultrareview, the trust question of a folder move, and the
/// transient notice. One modifier on the main window keeps the edit to shared files small.
struct SessionPlumbingHost: ViewModifier {
    @Environment(AppState.self) var state
    @ObservedObject private var store = PlumbingStore.shared

    func body(content: Content) -> some View {
        content
            .onAppear { SessionSignals.shared.attach(state) }
            .sheet(isPresented: Binding(get: { store.feedbackFor != nil }, set: { if !$0 { store.feedbackFor = nil } })) {
                if let id = store.feedbackFor { FeedbackSheet(tabId: id).environment(state).tooltipRoot() }
            }
            .sheet(isPresented: Binding(get: { store.chromeFor != nil }, set: { if !$0 { store.chromeFor = nil } })) {
                if let id = store.chromeFor { ChromeSheet(tabId: id).environment(state).tooltipRoot() }
            }
            .sheet(item: Binding(get: { store.ultraConfirm }, set: { store.ultraConfirm = $0 })) { c in
                UltrareviewConfirmSheet(confirm: c).environment(state).tooltipRoot()
            }
            .sheet(item: Binding(get: { store.trust }, set: { store.trust = $0 })) { t in
                TrustFolderSheet(trust: t).environment(state).tooltipRoot()
            }
            .overlay(alignment: .bottom) {
                if let text = store.busyNotice ?? store.notice {
                    Text(text)
                        .font(.claude(.footnote))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .padding(.horizontal, 14.z)
                        .padding(.vertical, 8.z)
                        .background(Capsule().fill(ClaudeTheme.bgSurface))
                        .overlay(Capsule().stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
                        .padding(.bottom, 24.z)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .animation(ClaudeMotion.fade, value: store.notice)
            .animation(ClaudeMotion.fade, value: store.busyNotice)
    }
}

extension View {
    func sessionPlumbing() -> some View { modifier(SessionPlumbingHost()) }
}

// MARK: Feedback

struct FeedbackSheet: View {
    @Environment(AppState.self) var state
    @ObservedObject private var store = PlumbingStore.shared
    let tabId: String
    @State private var sending = false
    @State private var message: String?
    @State private var sentId: String?

    private var unavailable: String? { state.feedbackUnavailableReason(tabId: tabId) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12.z) {
            Text("Send feedback").font(.claude(.heading, weight: .semibold))
            if let sentId {
                Text("Feedback sent. Reference ID: \(sentId)").font(.claude(.body))
                HStack { Spacer(); Button("Done") { store.feedbackFor = nil }.keyboardShortcut(.cancelAction) }
            } else if let unavailable {
                Text(unavailable).font(.claude(.body)).foregroundStyle(ClaudeTheme.textSecondary)
                HStack { Spacer(); Button("Close") { store.feedbackFor = nil }.keyboardShortcut(.cancelAction) }
            } else {
                TextEditor(text: $store.feedbackDraft)
                    .font(.claude(.body))
                    .frame(height: 120.z)
                    .overlay(RoundedRectangle(cornerRadius: 6.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
                    .disabled(sending)
                Text("Submitting this report will send your feedback and diagnostic logs to Anthropic for future improvements to our products and models.")
                    .font(.claude(.caption)).foregroundStyle(ClaudeTheme.textSecondary)
                if let message { Text(message).font(.claude(.caption)).foregroundStyle(ClaudeTheme.danger) }
                HStack {
                    Spacer()
                    Button("Cancel") { store.feedbackFor = nil }.keyboardShortcut(.cancelAction)
                    Button(sending ? "Sending feedback" : "Send feedback") { send() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(sending)
                }
            }
        }
        .padding(18.z)
        .frame(width: 420.z)
    }

    private func send() {
        let text = store.feedbackDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { message = "Write your feedback first."; return }
        sending = true; message = nil
        Task {
            let r = await state.submitFeedback(tabId: tabId, description: text)
            sending = false
            if let id = r.sentId { sentId = id; store.feedbackDraft = "" } else { message = r.failure }
        }
    }
}

// MARK: Ultrareview

struct UltrareviewConfirmSheet: View {
    @Environment(AppState.self) var state
    @ObservedObject private var store = PlumbingStore.shared
    let confirm: PlumbingStore.UltraConfirm

    var body: some View {
        VStack(alignment: .leading, spacing: 12.z) {
            Text("Run ultrareview in the cloud?").font(.claude(.heading, weight: .semibold))
            VStack(alignment: .leading, spacing: 6.z) {
                ForEach(Array(confirm.lines.enumerated()), id: \.offset) { i, l in
                    Text(l).font(.claude(i == 0 ? .body : .footnote))
                        .foregroundStyle(i == 0 ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                }
                Text("Finds and verifies bugs using a multi-agent review fleet. Runs in a cloud session.")
                    .font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
            }
            if let note = confirm.billingNote {
                Text(note).font(.claude(.footnote)).foregroundStyle(ClaudeTheme.warning)
            }
            HStack {
                Spacer()
                // Focus starts on Cancel, as in Claude.app: a billed action is never the default.
                Button("Cancel") {
                    DraftStore.shared[confirm.sessionId].text = confirm.restoreText
                    store.ultraConfirm = nil
                }
                .keyboardShortcut(.defaultAction)
                Button("Run ultrareview") {
                    store.ultraConfirm = nil
                    state.launchUltrareview(tabId: confirm.sessionId, args: confirm.args,
                                            restoreText: confirm.restoreText, confirm: true)
                }
            }
        }
        .padding(18.z)
        .frame(width: 420.z)
    }
}

// MARK: Folder trust (set_cwd needs_trust)

struct TrustFolderSheet: View {
    @Environment(AppState.self) var state
    @ObservedObject private var store = PlumbingStore.shared
    let trust: PlumbingStore.Trust

    var body: some View {
        VStack(alignment: .leading, spacing: 12.z) {
            Text("Trust this folder?").font(.claude(.heading, weight: .semibold))
            Text(trust.directory).font(.claude(.code, mono: true)).foregroundStyle(ClaudeTheme.textSecondary)
                .lineLimit(2).truncationMode(.middle)
            Text("Claude Code can read, edit and run files here once you trust it.")
                .font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
            HStack {
                Spacer()
                Button("Cancel") { store.trust = nil }.keyboardShortcut(.defaultAction)
                Button("Trust workspace") {
                    store.trust = nil
                    state.changeSessionFolder(tabId: trust.tabId, path: trust.directory, trustedDirectory: trust.directory)
                }
            }
        }
        .padding(18.z)
        .frame(width: 400.z)
    }
}

// MARK: Claude in Chrome (/chrome)

struct ChromeSheet: View {
    @Environment(AppState.self) var state
    @ObservedObject private var store = PlumbingStore.shared
    let tabId: String
    @State private var dialog: JSONValue?
    @State private var browsers: [JSONValue] = []
    @State private var listError: String?
    @State private var loading = true
    @State private var selected: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12.z) {
            Text("Claude in Chrome").font(.claude(.heading, weight: .semibold))
            if let d = dialog, let line = statusLine(d) {
                Text(line).font(.claude(.footnote)).foregroundStyle(ClaudeTheme.textSecondary)
            }
            Text("Connected browsers").font(.claude(.footnote, weight: .medium)).foregroundStyle(ClaudeTheme.textSecondary)
            if loading {
                ProgressView().controlSize(.small)
            } else if browsers.isEmpty {
                Text(listError == nil ? "No browsers connected" : "Can\u{2019}t reach Claude in Chrome")
                    .font(.claude(.body)).foregroundStyle(ClaudeTheme.textSecondary)
            } else {
                ForEach(Array(browsers.enumerated()), id: \.offset) { _, b in
                    let id = b["device_id"]?.stringValue ?? b["deviceId"]?.stringValue ?? ""
                    Button {
                        select(id)
                    } label: {
                        HStack {
                            ClaudeSymbol(selected == id || b["selected"] == .bool(true) ? "checkmark.circle.fill" : "circle", px: 16)
                            Text(b["name"]?.stringValue ?? b["device_name"]?.stringValue ?? id)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack {
                Button("Refresh browser list") { Task { await load() } }
                Spacer()
                Button("Close") { store.chromeFor = nil }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(18.z)
        .frame(width: 400.z)
        .task { await load() }
    }

    private func statusLine(_ d: JSONValue) -> String? {
        if d["installed"] == .bool(false) { return "The Claude in Chrome extension isn\u{2019}t installed." }
        if d["connected"] == .bool(true) { return "Connected." }
        return nil   // the list below says "Can\u{2019}t reach Claude in Chrome"
    }

    private var session: (sid: String?, cwd: String?) {
        guard let t = state.tabs.first(where: { $0.id == tabId }) else { return (nil, nil) }
        return (SessionSignals.isLive(t) ? t.sessionId : nil, t.cwd)
    }

    private func load() async {
        loading = true; listError = nil
        let s = session
        dialog = try? await state.cli(.getChromeDialog, session: s.sid, cwd: s.cwd)
        do {
            let r = try await state.cli(.getChromeBrowsers, session: s.sid, cwd: s.cwd)
            if case .array(let a)? = r["browsers"] { browsers = a }
            else if case .array(let a) = r { browsers = a } else { browsers = [] }
        } catch {
            browsers = []; listError = error.localizedDescription
        }
        loading = false
    }

    private func select(_ id: String) {
        guard !id.isEmpty else { return }
        let s = session
        Task {
            if (try? await state.cli(.selectChromeBrowser, session: s.sid, cwd: s.cwd, body: ["device_id": id])) != nil { selected = id }
        }
    }
}
