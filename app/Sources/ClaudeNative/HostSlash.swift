import Foundation

/// One table of the slash commands Clust answers itself instead of sending them to the CLI, as
/// Claude.app's HOST_SLASH_COMMANDS registry does (ion `cc183b3ab`).
///
/// Why one table (2026-12-03): four lanes added host commands in parallel and each grew its own
/// matcher (`/mcp` in ComposerStore, HostCommand.parse, interceptHostSlash, handleAppSlashCommand)
/// with its own alias list, argument rule and call site, and the slash menu listed the names a
/// fifth time. A command added or renamed after a Claude.app update now changes one row here: the
/// row gives the name and aliases, the menu text, whether it takes an argument, and the action.
@MainActor
struct HostSlashCommand {
    enum Args { case none, optional }
    let name: String
    var aliases: [String] = []
    let description: String
    var args: Args = .none
    let run: (AppState, _ tabIndex: Int, _ arg: String, _ typed: String) -> Void
}

@MainActor
enum HostSlash {
    static let all: [HostSlashCommand] = [
        // Rewind, side chat, titles, export (Titles.swift, docs/re/08)
        .init(name: "btw", aliases: ["side"], description: "Ask a quick side question without adding to the session", args: .optional) { s, _, arg, _ in
            s.openSideChat()
            if !arg.isEmpty { SideChatController.shared.ask(arg, state: s) }
        },
        .init(name: "export", description: "Export this session\u{2019}s transcript") { s, _, _, _ in s.exportActiveConversation() },
        .init(name: "rename", aliases: ["name"], description: "Rename this session") { s, _, _, _ in s.startInlineRename() },
        .init(name: "rewind", description: "Rewind the session to an earlier message") { s, _, _, _ in
            s.openRewindPicker()
        },
        // MCP (MCPServersDialog.swift, docs/re/10)
        .init(name: "mcp", description: "Manage this session\u{2019}s MCP servers") { s, _, _, _ in s.showMCPDialog = true },
        // Settings and dialogs (HostCommands.swift, docs/re/11)
        .init(name: "status", description: "Show this session\u{2019}s version, model, environment, and account") { s, idx, _, typed in
            s.runHostCommand(.status, tabIndex: idx, arg: "", typed: typed)
        },
        .init(name: "memory", description: "Edit CLAUDE.md files") { s, idx, _, typed in s.runHostCommand(.memory, tabIndex: idx, arg: "", typed: typed) },
        .init(name: "skills", description: "Browse and manage your skills") { s, idx, _, typed in s.runHostCommand(.skills, tabIndex: idx, arg: "", typed: typed) },
        .init(name: "config", aliases: ["settings"], description: "Open Claude Code settings") { s, idx, _, typed in
            s.runHostCommand(.config, tabIndex: idx, arg: "", typed: typed)
        },
        .init(name: "sandbox", description: "Open Claude Code sandbox settings") { s, idx, _, typed in s.runHostCommand(.sandbox, tabIndex: idx, arg: "", typed: typed) },
        .init(name: "permissions", aliases: ["allowed-tools"], description: "Change the permission mode") { s, idx, _, typed in
            s.runHostCommand(.permissions, tabIndex: idx, arg: "", typed: typed)
        },
        .init(name: "plan", description: "Switch to plan mode or view this session\u{2019}s plan", args: .optional) { s, idx, arg, typed in
            s.runHostCommand(.plan, tabIndex: idx, arg: arg, typed: typed)
        },
        // Composer pickers and session actions (HostSlashSession.swift, docs/re/13)
        .init(name: "model", description: "Set the model for this session", args: .optional) { s, idx, arg, _ in s.hostModel(tabIndex: idx, arg: arg) },
        .init(name: "effort", description: "Set the effort level for this session", args: .optional) { s, idx, arg, typed in
            s.hostEffort(tabIndex: idx, arg: arg, typed: typed)
        },
        .init(name: "fork", description: "Fork this session into a new one", args: .optional) { s, idx, arg, _ in s.hostFork(tabIndex: idx, arg: arg) },
        .init(name: "copy", description: "Copy Claude\u{2019}s latest reply, or /copy 2 or higher for an earlier one", args: .optional) { s, idx, arg, _ in
            s.hostCopy(tabIndex: idx, arg: arg)
        },
        .init(name: "help", description: "Get help and support") { s, _, _, _ in s.hostHelp() },
        .init(name: "usage", aliases: ["stats", "cost"], description: "Show plan usage and rate limits") { s, idx, _, _ in s.hostUsage(tabIndex: idx) },
        .init(name: "auto-resume", aliases: ["autopilot", "resume-after-reset"], description: "Automatically resume this session after the usage limit resets", args: .optional) { s, idx, arg, _ in
            s.hostAutoResume(tabIndex: idx, arg: arg)
        },
        .init(name: "context", description: "Show this session\u{2019}s context usage and breakdown") { s, idx, _, _ in s.hostUsage(tabIndex: idx) },
        .init(name: "autocompact", description: "Show context usage or set when auto-compact runs", args: .optional) { s, idx, arg, typed in
            s.hostAutocompact(tabIndex: idx, arg: arg, typed: typed)
        },
        .init(name: "plugin", aliases: ["plugins", "marketplace"], description: "Browse installed skills and plugins") { s, idx, _, typed in
            s.runHostCommand(.skills, tabIndex: idx, arg: "", typed: typed)
        },
        .init(name: "logs", description: "Reveal Clust daemon and update logs in Finder") { s, _, _, _ in s.hostLogs() },
        .init(name: "theme", description: "Set the appearance (system, light, or dark)", args: .optional) { s, _, arg, _ in s.hostTheme(arg: arg) },
        .init(name: "diff", description: "Show or hide this session\u{2019}s changes") { s, _, _, _ in s.hostDrawer(.changes) },
        .init(name: "tasks", aliases: ["bashes"], description: "Show this session\u{2019}s background tasks") { s, _, _, _ in s.hostDrawer(.tasks) },
        .init(name: "workflows", aliases: ["workflow"], description: "Browse workflow history (running and completed)") { s, _, _, _ in
            HostUI.shared.expandFinishedTasks = true
            s.hostDrawer(.tasks, onlyOpen: true)
        },
        .init(name: "resume", aliases: ["continue"], description: "Search and continue a Claude Code session from this computer", args: .optional) { s, _, arg, _ in
            s.hostResume(arg: arg)
        },
        .init(name: "add-dir", description: "Add another folder to this session", args: .optional) { s, idx, arg, _ in s.hostAddDir(tabIndex: idx, arg: arg) },
        .init(name: "output-style", description: "Set the output style for this session", args: .optional) { s, idx, arg, _ in
            s.hostOutputStyle(tabIndex: idx, arg: arg)
        },
        .init(name: "advisor", description: "Let Claude consult a stronger model at key moments", args: .optional) { s, idx, arg, typed in
            s.hostAdvisor(tabIndex: idx, arg: arg, typed: typed)
        },
        // Session plumbing (SessionPlumbing.swift, docs/re/12)
        .init(name: "ultrareview", description: "Launch a remote Ultrareview session for this repository", args: .optional) { s, idx, arg, typed in
            s.launchUltrareview(tabId: s.tabs[idx].id, args: arg, restoreText: typed)
        },
        .init(name: "feedback", aliases: ["bug", "share"], description: "Send feedback, report a bug, or share your session", args: .optional) { s, idx, arg, _ in
            PlumbingStore.shared.feedbackDraft = arg
            PlumbingStore.shared.feedbackFor = s.tabs[idx].id
        },
        .init(name: "cd", description: "Move this session to a new working directory", args: .optional) { s, idx, arg, _ in
            let tabId = s.tabs[idx].id
            if arg.isEmpty { s.chooseFolderForSession(tabId: tabId) }
            else { s.changeSessionFolder(tabId: tabId, path: (arg as NSString).expandingTildeInPath) }
        },
        .init(name: "chrome", description: "Claude in Chrome") { s, idx, _, _ in PlumbingStore.shared.chromeFor = s.tabs[idx].id },
        .init(name: "remote-control", aliases: ["rc"], description: "Remote Control") { s, idx, _, _ in
            let sid = s.tabs[idx].sessionId ?? ""
            s.setRemoteControl(tabId: s.tabs[idx].id, enabled: PlumbingStore.shared.rc[sid]?.phase != .on)
        },
    ]

    /// The command and its argument when `text` is a host command. A command that takes no
    /// argument but got one goes to the CLI, as Claude.app's `noArgs` rows do.
    static func match(_ text: String) -> (HostSlashCommand, arg: String)? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("/") else { return nil }
        let body = t.dropFirst()
        let name = body.prefix { !$0.isWhitespace }.lowercased()
        let arg = body.dropFirst(name.count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cmd = all.first(where: { $0.name == name || $0.aliases.contains(name) }) else { return nil }
        if cmd.args == .none && !arg.isEmpty { return nil }
        return (cmd, arg)
    }
}

extension AppState {
    /// True when `text` was a host command; it has then run and must not reach the model.
    func runHostSlash(_ text: String, tabIndex idx: Int) -> Bool {
        guard idx < tabs.count, let (cmd, arg) = HostSlash.match(text) else { return false }
        cmd.run(self, idx, arg, text)
        return true
    }
}
