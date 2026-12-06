import AppKit
import SwiftUI

// The app's half of Claude.app's host tools that act on the user's surroundings
// (docs/perf/host-mcp.md, "Surroundings"):
// - the Terminal panel, a view of the shells clauded keeps (terminals.rs), so a dev server a
//   session started survives the window and every install;
// - the `host_tool_call` events clauded hands the app (ccd_view panes, the folder picker of
//   ccd_directory, computer use), answered with `app_tool_result`;
// - a session that moved folders (change_directory).

struct TermTab: Equatable, Identifiable {
    let id: String
    var title: String
    var cwd: String
    var running: Bool?
    var exited: Bool
    var byAgent: Bool
    var lines: [String] = []
    var partial: String = ""

    /// Output as clauded sends it: text where "\r" rewrites the current line and "\u{8}" erases.
    mutating func feed(_ data: String) {
        for ch in data {
            switch ch {
            case "\n":
                lines.append(partial)
                partial = ""
            case "\r":
                partial = ""
            case "\u{8}":
                if !partial.isEmpty { partial.removeLast() }
            default:
                partial.append(ch)
            }
        }
        if lines.count > 5000 { lines.removeFirst(lines.count - 4000) }
    }

    var text: String {
        partial.isEmpty ? lines.joined(separator: "\n") : (lines + [partial]).joined(separator: "\n")
    }
}

struct SessionTerminals: Equatable {
    var tabs: [TermTab] = []
    var selected: String? = nil
    var loaded = false
}

private struct TermTabInfo: Decodable {
    let tab_id: String
    let title: String?
    let cwd: String?
    let running: Bool?
    let exited: Bool?
    let opened_by_agent: Bool?
    let lines: [String]?
    let partial: String?
}

private struct TermTabs: Decodable { let tabs: [TermTabInfo] }
private struct TermOpened: Decodable { let tab_id: String }

extension AppState {
    func terminalKey(for tab: OpenTab) -> String { tab.sessionId ?? tab.id }

    private func termRequest<T: Decodable>(_ key: String, _ action: String, _ args: sending [String: Any], as: T.Type) async throws -> T {
        try await client.request(["op": "terminal", "session_id": key, "action": action, "args": args], as: T.self)
    }

    /// The panel opens: every tab with its recent screen; a first shell when there is none.
    func loadTerminals(key: String, cwd: String) async {
        // The panel can appear twice before the first snapshot returns: one load at a time per
        // session, or both would see no tab and each open a shell.
        guard !terminalLoads.contains(key) else { return }
        terminalLoads.insert(key)
        defer { terminalLoads.remove(key) }
        do {
            let r = try await termRequest(key, "snapshot", [:], as: TermTabs.self)
            var st = terminals[key] ?? SessionTerminals()
            st.tabs = r.tabs.filter { $0.exited != true }.map { i in
                TermTab(id: i.tab_id, title: i.title ?? "shell", cwd: i.cwd ?? cwd, running: i.running, exited: i.exited ?? false,
                        byAgent: i.opened_by_agent ?? false, lines: i.lines ?? [], partial: i.partial ?? "")
            }
            st.loaded = true
            if st.selected == nil || !st.tabs.contains(where: { $0.id == st.selected }) {
                st.selected = st.tabs.first(where: { !$0.byAgent })?.id ?? st.tabs.first?.id
            }
            terminals[key] = st
            if st.tabs.isEmpty { await openTerminalTab(key: key, cwd: cwd) }
        } catch {
            var st = terminals[key] ?? SessionTerminals()
            st.loaded = true
            terminals[key] = st
        }
    }

    func openTerminalTab(key: String, cwd: String) async {
        if let r = try? await termRequest(key, "open", ["cwd": cwd, "by_agent": false, "show": true], as: TermOpened.self) {
            terminals[key, default: SessionTerminals()].selected = r.tab_id
        }
    }

    func terminalInput(key: String, tabId: String, _ text: String) {
        Task { _ = try? await termRequest(key, "input", ["tab_id": tabId, "data": text, "user": true], as: JSONValue.self) }
    }

    func closeTerminalTab(key: String, tabId: String) {
        Task { _ = try? await termRequest(key, "stop", ["tab_id": tabId, "close": true], as: JSONValue.self) }
    }

    func restartTerminalTab(key: String, tabId: String, cwd: String) {
        Task {
            _ = try? await termRequest(key, "stop", ["tab_id": tabId, "close": true], as: JSONValue.self)
            await openTerminalTab(key: key, cwd: cwd)
        }
    }

    func resizeTerminal(key: String, tabId: String, rows: Int, cols: Int) {
        Task { _ = try? await termRequest(key, "resize", ["tab_id": tabId, "rows": rows, "cols": cols], as: JSONValue.self) }
    }

    /// Brings the Terminal pane up on a tab (a `show` event, show_pane, a #terminal/<id> link).
    func showTerminal(key: String, tabId: String?) {
        if let tabId { terminals[key, default: SessionTerminals()].selected = tabId }
        guard let t = activeTab, terminalKey(for: t) == key else { return }
        withAnimation(ClaudeMotion.panel) {
            if !openDrawerTabs.contains(.terminal) { openDrawerTabs.append(.terminal) }
            activeDrawerTool = .terminal
            showWorkspaceDrawer = true
            showEnvironmentPanel = false
        }
    }

    func applyTerminalEvent(sessionId: String, tabId: String?, data: String?, tabsJSON: String?, show: String?) {
        if let tabId, let data {
            guard var st = terminals[sessionId], let i = st.tabs.firstIndex(where: { $0.id == tabId }) else { return }
            st.tabs[i].feed(data)
            terminals[sessionId] = st
            return
        }
        guard let tabsJSON, let d = tabsJSON.data(using: .utf8),
              let infos = try? JSONDecoder().decode([TermTabInfo].self, from: d) else { return }
        var st = terminals[sessionId] ?? SessionTerminals()
        var next: [TermTab] = []
        for i in infos where i.exited != true {
            if var old = st.tabs.first(where: { $0.id == i.tab_id }) {
                old.title = i.title ?? old.title
                old.running = i.running
                old.exited = i.exited ?? false
                next.append(old)
            } else {
                next.append(TermTab(id: i.tab_id, title: i.title ?? "shell", cwd: i.cwd ?? "", running: i.running, exited: false,
                                    byAgent: i.opened_by_agent ?? false))
            }
        }
        st.tabs = next
        if let sel = st.selected, !next.contains(where: { $0.id == sel }) { st.selected = next.last?.id }
        if st.selected == nil { st.selected = next.first?.id }
        terminals[sessionId] = st
        if let show { showTerminal(key: sessionId, tabId: show) }
    }

    /// `#terminal/<tab_id>` links in the feed.
    func openTerminalLink(_ href: String) -> Bool {
        let bare = href.hasPrefix("#") ? String(href.dropFirst()) : href
        guard bare.hasPrefix("terminal/"), let t = activeTab else { return false }
        showTerminal(key: terminalKey(for: t), tabId: String(bare.dropFirst("terminal/".count)))
        return true
    }

    func applySessionMoved(sessionId: String, cwd: String, projectId: String, error: String?) {
        for i in tabs.indices where tabs[i].sessionId == sessionId {
            if let error {
                tabs[i].errorBanner = "The session could not move folders: \(error)"
            } else {
                tabs[i].cwd = cwd
                tabs[i].projectId = projectId
            }
        }
        Task { await refreshSessionsList() }
    }

    // MARK: host tool calls

    func handleHostToolCall(callId: String, sessionId: String?, server: String, tool: String, argsJSON: String, timeoutSecs: Int) {
        let args = (argsJSON.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        Task { @MainActor in
            let (ok, text): (Bool, String)
            switch server {
            case "ccd_view": (ok, text) = viewTool(sessionId: sessionId, tool: tool, args: args)
            case "ccd_directory": (ok, text) = await pickDirectory(args: args)
            case "consent" where tool == "delete_sessions": (ok, text) = (true, await approveDelete(args: args))
            case "consent" where tool == "permission_mode": (ok, text) = (true, await approveMode(args: args))
            case "computer":
                let title = tabs.first(where: { $0.sessionId == sessionId })?.title
                (ok, text) = await ComputerUse.shared.call(tool: tool, args: args, sessionId: sessionId ?? "", sessionTitle: title, timeoutSecs: timeoutSecs)
            default: (ok, text) = (false, "Clust has no \(server) tools.")
            }
            _ = try? await client.request(["op": "app_tool_result", "call_id": callId, "ok": ok, "text": text], as: JSONValue.self)
        }
    }

    /// The approval card of delete_session, shown in every permission mode as Claude.app shows it:
    /// every session by title, the reason, and the worktree flag. Answers "approved" or "denied".
    private func approveDelete(args: [String: Any]) async -> String {
        let titles = args["titles"] as? [String] ?? []
        guard !titles.isEmpty else { return "denied" }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = titles.count == 1 ? "Delete this session?" : "Delete \(titles.count) sessions?"
        var info = titles.map { "\u{2022} \($0)" }.joined(separator: "\n")
        if let reason = args["reason"] as? String, !reason.isEmpty { info += "\n\n\(reason)" }
        if args["force_worktree_cleanup"] as? Bool == true { info += "\n\nUncommitted changes in their worktrees will be lost." }
        info += "\n\nTranscripts are removed and cannot be recovered."
        alert.informativeText = info
        let delete = alert.addButton(withTitle: "Delete")
        delete.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return await present(alert) == .alertFirstButtonReturn ? "approved" : "denied"
    }

    /// The approval card of set_session_permission_mode: a switch to a mode that does more without
    /// asking, or any switch of a session the caller did not start. Answers "approved" or "denied".
    private func approveMode(args: [String: Any]) async -> String {
        let names = ["default": "Manual", "acceptEdits": "Accept edits", "plan": "Plan", "auto": "Auto",
                     "bypassPermissions": "Bypass permissions", "dontAsk": "Don\u{2019}t ask"]
        let name = { (m: String) in names[m] ?? m }
        let title = args["title"] as? String ?? "this session"
        let to = args["to"] as? String ?? ""
        let alert = NSAlert()
        alert.alertStyle = to == "bypassPermissions" ? .critical : .warning
        alert.messageText = "Switch \u{201C}\(title)\u{201D} to \(name(to))?"
        var info = "Claude asks to change this session\u{2019}s permission mode from \(name(args["from"] as? String ?? "default")) to \(name(to))."
        if args["other_session"] as? Bool == true { info += " This session was not started by the session asking." }
        alert.informativeText = info
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Deny")
        return await present(alert) == .alertFirstButtonReturn ? "approved" : "denied"
    }

    /// A card as a sheet on the front window, or modal when no window is open.
    private func present(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        if let win = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) {
            return await withCheckedContinuation { c in alert.beginSheetModal(for: win) { c.resume(returning: $0) } }
        }
        return alert.runModal()
    }

    private func pickDirectory(args: [String: Any]) async -> (Bool, String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Grant Access"
        panel.message = "Choose a folder for this session to work in"
        if let cwd = args["cwd"] as? String { panel.directoryURL = URL(fileURLWithPath: cwd) }
        let r = await withCheckedContinuation { (c: CheckedContinuation<NSApplication.ModalResponse, Never>) in
            panel.begin { c.resume(returning: $0) }
        }
        guard r == .OK, let url = panel.url else { return (true, "") }
        return (true, url.path)
    }

    private func sessionOnScreen(_ sid: String?) -> Bool {
        // A call without a session id cannot say whose panes it means: never the tab on screen.
        guard let t = activeTab, let sid else { return false }
        return t.sessionId == sid || t.id == sid
    }

    private func viewTool(sessionId: String?, tool: String, args: [String: Any]) -> (Bool, String) {
        let paneOf: [String: RightDrawerTool] = ["diff": .changes, "file": .files, "terminal": .terminal, "tasks": .tasks, "preview": .browser]
        let nameOf: [RightDrawerTool: String] = [.changes: "diff", .files: "file", .terminal: "terminal", .tasks: "tasks", .browser: "preview"]
        switch tool {
        case "show_pane":
            let pane = args["pane"] as? String ?? ""
            guard let d = paneOf[pane] else {
                return (false, "Clust has no \(pane) pane; the panes here are diff, file, terminal, tasks and preview.")
            }
            guard sessionOnScreen(sessionId) else { return (true, "This session is not on screen, so nothing was shown.") }
            if d == .terminal, let t = activeTab {
                showTerminal(key: terminalKey(for: t), tabId: args["tab_id"] as? String)
                return (true, "Shown: terminal pane.")
            }
            if d == .files, let path = args["path"] as? String, !path.isEmpty {
                openFileInDrawer(path)
                return (true, "Shown: \(path) in the file pane.")
            }
            withAnimation(ClaudeMotion.panel) {
                if !openDrawerTabs.contains(d) { openDrawerTabs.append(d) }
                activeDrawerTool = d
                showWorkspaceDrawer = true
                showEnvironmentPanel = false
            }
            return (true, "Shown: \(pane) pane.")
        case "close_pane":
            let pane = args["pane"] as? String ?? ""
            guard sessionOnScreen(sessionId) else { return (true, "This session is not on screen; nothing to close.") }
            if pane == "all" {
                withAnimation(ClaudeMotion.panel) { showWorkspaceDrawer = false }
                return (true, "The side panel is hidden; show_pane brings it back.")
            }
            guard let d = paneOf[pane] else { return (true, "No \(pane) pane is open.") }
            closeDrawerTab(d)
            if openDrawerTabs.isEmpty { withAnimation(ClaudeMotion.panel) { showWorkspaceDrawer = false } }
            return (true, "Closed the \(pane) pane.")
        case "get_layout":
            var out: [String: Any] = [:]
            let on = sessionOnScreen(sessionId)
            out["views"] = on ? ["main window"] : []
            out["open_panes"] = openDrawerTabs.compactMap { nameOf[$0] }
            out["panes_hidden"] = !showWorkspaceDrawer
            var tabsOut: [[String: Any]] = []
            if on, let t = activeTab {
                let key = terminalKey(for: t)
                for tt in terminals[key]?.tabs ?? [] {
                    tabsOut.append(["pane": "terminal", "tab_id": tt.id, "title": tt.title,
                                    "shown": showWorkspaceDrawer && activeDrawerTool == .terminal && terminals[key]?.selected == tt.id])
                }
                if showWorkspaceDrawer, let shown = nameOf[activeDrawerTool], shown != "terminal" {
                    tabsOut.append(["pane": shown, "shown": true])
                }
            }
            out["tabs"] = tabsOut
            out["transcript_view"] = transcriptViewMode == .verbose ? "verbose" : transcriptViewMode == .thinking ? "thinking" : "normal"
            let data = (try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])) ?? Data()
            return (true, String(data: data, encoding: .utf8) ?? "{}")
        case "set_transcript_view":
            let v = args["view"] as? String ?? "normal"
            let mode: TranscriptViewMode = v == "verbose" ? .verbose : v == "thinking" ? .thinking : .normal
            transcriptViewMode = mode
            return (true, "Transcript view: \(v).")
        default:
            return (false, "Clust has no \(tool) tool.")
        }
    }
}

/// The Terminal pane: the session's shell tabs (kept by clauded), the selected tab's screen and a
/// line to type into it.
struct SessionTerminalView: View {
    @Environment(AppState.self) var state
    let sessionKey: String
    let cwd: String
    @State private var inputLine = ""
    @State private var history: [String] = []
    @State private var historyIdx = -1

    private var st: SessionTerminals { state.terminals[sessionKey] ?? SessionTerminals() }
    private var current: TermTab? {
        let s = st
        return s.tabs.first(where: { $0.id == s.selected }) ?? s.tabs.first
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4.z) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4.z) {
                        ForEach(st.tabs) { t in
                            let sel = t.id == current?.id
                            HStack(spacing: 6.z) {
                                Circle()
                                    .fill(t.running == true ? ClaudeTheme.success : ClaudeTheme.textSecondary.opacity(0.4))
                                    .frame(width: 6.z, height: 6.z)
                                Text(t.title)
                                    .font(.claude(.caption, weight: .medium, mono: true))
                                    .foregroundStyle(sel ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
                                    .lineLimit(1)
                                Button { state.closeTerminalTab(key: sessionKey, tabId: t.id) } label: {
                                    ClaudeSymbol("xmark", px: 9).foregroundStyle(ClaudeTheme.textSecondary)
                                }
                                .buttonStyle(.claudeGhost)
                                .claudeTooltip("Close tab")
                            }
                            .padding(.horizontal, 8.z)
                            .padding(.vertical, 4.z)
                            .background(sel ? ClaudeTheme.bgHover : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 5.z))
                            .contentShape(Rectangle())
                            .onTapGesture { state.terminals[sessionKey, default: SessionTerminals()].selected = t.id }
                        }
                    }
                }
                Button { Task { await state.openTerminalTab(key: sessionKey, cwd: cwd) } } label: {
                    ClaudeSymbol("plus", px: 12).foregroundStyle(ClaudeTheme.textSecondary).frame(width: 22.z, height: 22.z)
                }
                .buttonStyle(.claudeGhost)
                .claudeTooltip("New terminal tab")
                if let t = current {
                    Button("Ctrl+C") { state.terminalInput(key: sessionKey, tabId: t.id, "\u{03}") }
                        .buttonStyle(.claudeGhost)
                        .font(.claude(.caption, mono: true))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .padding(.horizontal, 6.z)
                        .padding(.vertical, 2.z)
                        .background(ClaudeTheme.bgHover)
                        .clipShape(RoundedRectangle(cornerRadius: 4.z))
                    Button { state.restartTerminalTab(key: sessionKey, tabId: t.id, cwd: t.cwd.isEmpty ? cwd : t.cwd) } label: {
                        ClaudeSymbol("arrow.clockwise", px: 12).foregroundStyle(ClaudeTheme.textSecondary)
                    }
                    .buttonStyle(.claudeGhost)
                    .claudeTooltip("Restart shell")
                }
            }
            .padding(.horizontal, 10.z)
            .padding(.vertical, 6.z)
            .background(ClaudeTheme.bgCode)

            Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(current.map { $0.text.isEmpty ? "Starting shell in \($0.cwd)..." : $0.text } ?? (st.loaded ? "" : "Starting shell in \(cwd)..."))
                            .font(.claude(.code, mono: true))
                            .foregroundStyle(ClaudeTheme.textBody)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12.z)
                        Color.clear.frame(height: 1).id("__term_bottom__")
                    }
                }
                .onChange(of: current?.lines.count) { _, _ in proxy.scrollTo("__term_bottom__", anchor: .bottom) }
                .onChange(of: current?.partial) { _, _ in proxy.scrollTo("__term_bottom__", anchor: .bottom) }
                .onChange(of: current?.id) { _, _ in proxy.scrollTo("__term_bottom__", anchor: .bottom) }
            }
            .background(ClaudeTheme.bgCode)

            Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)

            HStack(spacing: 8.z) {
                Text("%")
                    .font(.claude(.code, weight: .bold, mono: true))
                    .foregroundStyle(ClaudeTheme.accent)
                TextField("Type a command", text: $inputLine)
                    .textFieldStyle(.plain)
                    .font(.claude(.code, mono: true))
                    .onSubmit {
                        guard let t = current else { return }
                        let cmd = inputLine
                        inputLine = ""
                        if !cmd.trimmingCharacters(in: .whitespaces).isEmpty {
                            history.append(cmd)
                            historyIdx = history.count
                        }
                        state.terminalInput(key: sessionKey, tabId: t.id, cmd + "\r")
                    }
                    .onKeyPress(.upArrow) {
                        guard !history.isEmpty else { return .ignored }
                        historyIdx = max(0, historyIdx - 1)
                        inputLine = history[min(historyIdx, history.count - 1)]
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        guard !history.isEmpty else { return .ignored }
                        historyIdx = min(history.count, historyIdx + 1)
                        inputLine = historyIdx < history.count ? history[historyIdx] : ""
                        return .handled
                    }
            }
            .padding(.horizontal, 12.z)
            .padding(.vertical, 10.z)
            .background(ClaudeTheme.bgCode)
        }
        .task(id: sessionKey) {
            await state.loadTerminals(key: sessionKey, cwd: cwd)
        }
    }
}
