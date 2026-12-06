import AppKit
import Combine
import Foundation

// MARK: - Session plumbing (docs/re/12-session-plumbing.md)
//
// The CLI control commands Claude.app sends around a session, apart from the composer pickers:
//   remote_control             Environment panel toggle and /remote-control
//   set_cwd                    /cd and the folder row of a started session
//   end_session                app quit, ahead of the close, for a session in mid-turn
//   set_message_waiting        a message is held (queued) while a turn runs
//   set_host_prompt_open       a permission prompt is open in a Remote Control session
//   prompt_draft_activity,
//   set_prompt_suggestions_paused   the person is typing a draft
//   ultrareview_launch         /ultrareview (confirm step first)
//   submit_feedback            /feedback and the account menu
//   get_chrome_dialog, get_chrome_browsers, select_chrome_browser   /chrome
//
// State lives here, not in `AppState`, so a keystroke or a Remote Control change never
// re-evaluates the transcript and the sidebar.

/// The CLI refuses a subtype it does not know with this text. Claude.app marks such a query and
/// never sends that subtype to it again; one refused round trip per run is the whole cost.
private func isUnsupportedSubtype(_ error: Error) -> Bool {
    (error as NSError).localizedDescription.contains("Unsupported control request")
}

// MARK: Observable state of the plumbing UI

@MainActor
final class PlumbingStore: ObservableObject {
    static let shared = PlumbingStore()

    enum RCPhase: Equatable { case off, connecting, on, disconnecting }
    struct RC: Equatable {
        var phase: RCPhase = .off
        var error: String? = nil
    }
    struct UltraConfirm: Identifiable {
        let id = UUID()
        let sessionId: String
        let args: String
        let lines: [String]
        let billingNote: String?
        let restoreText: String
    }
    struct Trust: Identifiable {
        let id = UUID()
        let tabId: String
        let directory: String
    }

    @Published var rc: [String: RC] = [:]
    @Published var ultraConfirm: UltraConfirm?
    @Published var trust: Trust?
    @Published var feedbackFor: String?          // tab id
    @Published var feedbackDraft = ""
    @Published var chromeFor: String?            // tab id
    @Published var notice: String?               // transient line at the bottom
    @Published var busyNotice: String?           // persistent while an operation runs
    private var noticeTask: Task<Void, Never>?

    func flash(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled { self?.notice = nil }
        }
    }
}

// MARK: Cheap signals (message waiting, prompt open, draft activity, suggestions paused)

@MainActor
final class SessionSignals {
    static let shared = SessionSignals()
    private weak var state: AppState?
    private var attached = false
    private var cancellables = Set<AnyCancellable>()
    private var unsupported = Set<String>()
    /// Last value sent per "subtype|session", so only changes go out.
    private var lastSent: [String: Bool] = [:]
    private var lastDraftPing: [String: Date] = [:]
    private var lastLive: [String: Bool] = [:]

    private struct Snap: Equatable {
        let tabId: String
        let sid: String?
        let live: Bool
        let waiting: Bool
        let promptOpen: Bool
    }

    func attach(_ state: AppState) {
        guard !attached else { return }
        attached = true
        self.state = state
        // Claude.app tells the CLI when a message is held and when the held set empties, and
        // when a permission prompt opens or closes; both follow state changes, so one debounced
        // pipe over the tab list covers them without a call site per queue or permission path.
        Observe.debounced(0.2, { [weak state] in
            (state?.tabs ?? []).map { Snap(tabId: $0.id, sid: $0.sessionId, live: SessionSignals.isLive($0),
                                           waiting: !$0.queuedMessages.isEmpty, promptOpen: !$0.pendingPermissions.isEmpty) }
        }) { [weak self] snaps in self?.apply(snaps) }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { if !UpdateRelaunch.keepSessions { SessionSignals.shared.endSessionsOnQuit() } }
            ClaudeVoiceBridge.shared.stopNow()
        }
    }

    /// A real session with a running CLI process. Signals never start a probe process.
    static func isLive(_ tab: OpenTab) -> Bool {
        guard let sid = tab.sessionId, !sid.hasPrefix("tab-") else { return false }
        return tab.status != .hibernated
    }

    /// Test copies append what they sent to /private/tmp/claude-native-test/signals-<pid>.log.
    nonisolated static func trace(_ line: String) {
        guard ProcessInfo.processInfo.environment["CLAUDE_NATIVE_TEST_WINDOW"] == "1" else { return }
        let path = "/private/tmp/claude-native-test/signals-\(getpid()).log"
        if let h = FileHandle(forWritingAtPath: path) ?? { FileManager.default.createFile(atPath: path, contents: nil); return FileHandle(forWritingAtPath: path) }() {
            h.seekToEndOfFile(); h.write(Data((line + "\n").utf8)); try? h.close()
        }
    }

    private func apply(_ snaps: [Snap]) {
        for s in snaps {
            guard let sid = s.sid else { continue }
            let wasLive = lastLive[sid] ?? false
            lastLive[sid] = s.live
            if !s.live {
                if wasLive { forget(sid) }   // a new process knows nothing of the old values
                continue
            }
            sendChanged(.setMessageWaiting, sid, key: "waiting", value: s.waiting, sendFalseFirst: false)
            // Claude.app tells only Remote Control sessions that a prompt is open.
            if PlumbingStore.shared.rc[sid]?.phase == .on {
                sendChanged(.setHostPromptOpen, sid, key: "open", value: s.promptOpen, sendFalseFirst: false)
            }
        }
    }

    private func forget(_ sid: String) {
        lastSent = lastSent.filter { !$0.key.hasSuffix("|" + sid) }
        lastDraftPing[sid] = nil
    }

    private func sendChanged(_ cmd: CC, _ sid: String, key: String, value: Bool, sendFalseFirst: Bool) {
        guard !unsupported.contains(cmd.rawValue) else { return }
        let k = cmd.rawValue + "|" + sid
        let prior = lastSent[k] ?? (sendFalseFirst ? nil : false)
        guard prior != value else { return }
        lastSent[k] = value
        fire(cmd, sid, [key: value])
    }

    private func fire(_ cmd: CC, _ sid: String, _ body: [String: Any]) {
        guard let state else { return }
        nonisolated(unsafe) let body = body
        Task { [weak self] in
            do {
                _ = try await state.cli(cmd, session: sid, body: body, timeout: 10)
                SessionSignals.trace("\(cmd.rawValue) sent")
            } catch {
                if isUnsupportedSubtype(error) {
                    self?.unsupported.insert(cmd.rawValue)
                    SessionSignals.trace("\(cmd.rawValue) unsupported by this Claude Code; not sent again")
                }
            }
        }
    }

    /// Called by the draft store on every edit: O(1) unless a signal is due.
    /// Claude Code is told the person is typing (once per 5 s at most) and suggestions are paused
    /// while a draft exists, resumed when it is empty.
    func draftEdited(tabId: String, isEmpty: Bool) {
        guard let state, let tab = state.tabs.first(where: { $0.id == tabId }), SessionSignals.isLive(tab),
              let sid = tab.sessionId else { return }
        sendChanged(.setPromptSuggestionsPaused, sid, key: "paused", value: !isEmpty, sendFalseFirst: false)
        guard !isEmpty, !unsupported.contains(CC.promptDraftActivity.rawValue) else { return }
        let now = Date()
        if let last = lastDraftPing[sid], now.timeIntervalSince(last) < 5 { return }
        lastDraftPing[sid] = now
        fire(.promptDraftActivity, sid, [:])
    }

    /// Claude.app, quitting while a turn runs: `end_session` (reason desktop_app_quit) goes ahead
    /// of the close so the CLI can finish its transcript. Bounded wait, all sessions in parallel.
    func endSessionsOnQuit() {
        guard let state else { return }
        let sids = state.tabs.compactMap { t -> String? in
            guard SessionSignals.isLive(t), t.status == .running || t.status == .starting
                    || t.status == .waitingPermission else { return nil }
            return t.sessionId
        }
        guard !sids.isEmpty else { return }
        nonisolated(unsafe) var pending = sids.count
        for sid in sids {
            Task {
                _ = await state.cliTry(.endSession, session: sid, body: ["reason": "desktop_app_quit"], timeout: 2)
                _ = try? await state.client.request(["op": "hibernate_session", "session_id": sid, "force": true], as: JSONValue.self)
                pending -= 1
            }
        }
        let deadline = Date().addingTimeInterval(1.5)
        while pending > 0 && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }
}

// MARK: Actions on AppState

extension AppState {
    func tabIndex(id: String) -> Int? { tabs.firstIndex(where: { $0.id == id }) }

    // MARK: Remote Control

    /// The per-session toggle. Claude.app passes the session title as the connection name.
    func setRemoteControl(tabId: String, enabled: Bool) {
        guard let idx = tabIndex(id: tabId), let sid = tabs[idx].sessionId, !sid.hasPrefix("tab-") else { return }
        let store = PlumbingStore.shared
        let title = tabs[idx].title
        store.rc[sid] = .init(phase: enabled ? .connecting : .disconnecting, error: nil)
        Task {
            var body: [String: Any] = ["enabled": enabled]
            if enabled, !title.isEmpty { body["name"] = title }
            do {
                _ = try await cli(.remoteControl, session: sid, body: body, timeout: 60)
                store.rc[sid] = .init(phase: enabled ? .on : .off, error: nil)
            } catch {
                store.rc[sid] = .init(phase: enabled ? .off : .on,
                                      error: enabled ? "Failed to turn on Remote Control"
                                                     : "Failed to update Remote Control setting. You can try again.")
            }
        }
    }

    // MARK: Folder of a started session

    /// `set_cwd`. A folder the CLI does not trust yet comes back as `needs_trust`; the person is
    /// asked, and the same call is repeated with the trust echoed, as Claude.app does.
    func changeSessionFolder(tabId: String, path: String, trustedDirectory: String? = nil) {
        guard let idx = tabIndex(id: tabId), let sid = tabs[idx].sessionId, !sid.hasPrefix("tab-") else {
            PlumbingStore.shared.flash("Choose a folder for this session first.")
            return
        }
        let store = PlumbingStore.shared
        Task {
            var body: [String: Any] = ["path": path]
            if let trustedDirectory { body["trust_accepted"] = true; body["trusted_directory"] = trustedDirectory }
            do {
                let r = try await cli(.setCwd, session: sid, body: body, timeout: 30)
                switch r["status"]?.stringValue {
                case "ok":
                    guard let i = tabIndex(id: tabId) else { return }
                    let newCwd = r["cwd"]?.stringValue ?? path
                    tabs[i].cwd = newCwd
                    await refreshEnvironment(tabId: tabId, cwd: newCwd, projectId: tabs[i].projectId)
                    await refreshGitStatus(tabId: tabId, cwd: newCwd)
                case "needs_trust":
                    store.trust = .init(tabId: tabId, directory: r["directory"]?.stringValue ?? path)
                case "rejected":
                    store.flash(r["message"]?.stringValue ?? "The session can't be moved to that folder.")
                default:
                    store.flash(r["message"]?.stringValue ?? "Changing the session directory failed. Try again.")
                }
            } catch {
                store.flash(error.localizedDescription)
            }
        }
    }

    func chooseFolderForSession(tabId: String) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose folder"
        if panel.runModal() == .OK, let url = panel.url { changeSessionFolder(tabId: tabId, path: url.path) }
    }

    // MARK: Ultrareview

    /// `/ultrareview args`: first without `confirm`; the CLI answers `needs-confirm` with the text
    /// of the dialog, `launched`, `blocked` or `error`.
    func launchUltrareview(tabId: String, args: String, restoreText: String, confirm: Bool = false) {
        guard let idx = tabIndex(id: tabId), let sid = tabs[idx].sessionId, !sid.hasPrefix("tab-") else {
            PlumbingStore.shared.flash("No active Claude Code session. Send a message first, then try again.")
            DraftStore.shared[tabId].text = restoreText
            return
        }
        let store = PlumbingStore.shared
        store.busyNotice = "Launching Ultrareview\u{2026}"
        let cwd = tabs[idx].cwd
        Task {
            defer { store.busyNotice = nil }
            do {
                let r = try await cli(.ultrareviewLaunch, session: sid, cwd: cwd,
                                      body: ["args": args, "confirm": confirm], timeout: 120)
                switch r["status"]?.stringValue {
                case "needs-confirm", "needs_confirm", "needs_confirmation":
                    let body = r["body"]?.stringValue ?? ""
                    store.ultraConfirm = .init(
                        sessionId: tabId, args: args,
                        lines: body.split(separator: "\n").map(String.init).filter { !$0.isEmpty },
                        billingNote: (r["billingNote"] ?? r["billing_note"])?.stringValue, restoreText: restoreText)
                case "launched":
                    store.flash((r["title"]?.stringValue).map { "Ultrareview launched: \($0)" } ?? "Ultrareview launched")
                default:
                    DraftStore.shared[tabId].text = restoreText
                    if r["reason"]?.stringValue == "not_git_repo" {
                        store.flash("Ultrareview needs a Git repository. Choose a folder inside one.")
                    } else {
                        store.flash(r["message"]?.stringValue ?? "Ultrareview couldn't start.")
                    }
                }
            } catch {
                DraftStore.shared[tabId].text = restoreText
                store.flash(error.localizedDescription)
            }
        }
    }

    // MARK: Feedback

    /// Why feedback can't be sent right now, in Claude.app's words; nil when it can.
    func feedbackUnavailableReason(tabId: String) -> String? {
        guard let idx = tabIndex(id: tabId) else { return "Open a session to send feedback." }
        let t = tabs[idx]
        guard let sid = t.sessionId, !sid.hasPrefix("tab-") else {
            return "Feedback works once this session starts. Send your first message to start it."
        }
        _ = sid
        if t.status == .hibernated { return "This session isn\u{2019}t running, so feedback can\u{2019}t be sent. Send a message to start it again." }
        return nil
    }

    struct FeedbackResult { var sentId: String?; var failure: String? }

    /// `submit_feedback` with surface "ccd". Reaches Anthropic: only the person's own Send does this.
    func submitFeedback(tabId: String, description: String) async -> FeedbackResult {
        if let why = feedbackUnavailableReason(tabId: tabId) { return .init(sentId: nil, failure: why) }
        guard let idx = tabIndex(id: tabId), let sid = tabs[idx].sessionId else { return .init(sentId: nil, failure: "Feedback can\u{2019}t be sent for this session.") }
        do {
            let r = try await cli(.submitFeedback, session: sid, body: ["description": description, "surface": "ccd"], timeout: 60)
            if let id = r["feedback_id"]?.stringValue { return .init(sentId: id, failure: nil) }
            if let why = r["unavailable_reason"]?.stringValue { return .init(sentId: nil, failure: why) }
            return .init(sentId: nil, failure: "Couldn\u{2019}t send feedback. Try again.")
        } catch {
            return .init(sentId: nil, failure: "Couldn\u{2019}t send feedback. Try again.")
        }
    }

}
