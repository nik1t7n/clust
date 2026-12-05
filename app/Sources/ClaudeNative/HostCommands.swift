import Foundation
import SwiftUI

/// Slash commands that Claude.app answers itself instead of sending them to the CLI
/// (ion `cc183b3ab` registry, handlers in `ce21b32e2` and `c360a9e1c`; see docs/re/11).
/// `/status` adds a "Session info" card to the transcript, `/memory` and `/skills` open dialogs,
/// `/config` and `/sandbox` open Settings > Claude Code, `/permissions` opens the permission
/// picker, `/plan` switches to plan mode (and shows the plan, or sends the text after it).
enum HostCommand: String, CaseIterable {
    case status, memory, skills, config, sandbox, permissions, plan
}

enum HostDialog: Identifiable, Equatable {
    case memory(tabId: String)
    case skills(tabId: String)
    case plan(tabId: String)
    case advisor(tabId: String)
    case outputStyle(tabId: String)
    var id: String {
        switch self {
        case .memory(let t): return "memory-\(t)"
        case .skills(let t): return "skills-\(t)"
        case .plan(let t): return "plan-\(t)"
        case .advisor(let t): return "advisor-\(t)"
        case .outputStyle(let t): return "output-style-\(t)"
        }
    }
}

/// UI state of the host commands, kept out of `AppState`'s `@Published` set so that opening a
/// dialog does not invalidate the whole window.
@MainActor
final class HostUI: ObservableObject {
    static let shared = HostUI()
    @Published var dialog: HostDialog?
    /// Settings > Claude Code row to highlight when opened by `/sandbox`.
    @Published var highlightSettingsRow: String?
    @Published var permissionPickerTick = 0
    @Published var settingsTab: SettingsModalView.SettingsTab = .appearance
    /// A composer popup a slash command asks for (`/model`, `/effort`, `/usage`); see HostSlashSession.swift.
    @Published var composerRequest: ComposerRequest?
    /// Set by `/workflows`; the tasks panel unfolds its Finished section and clears it.
    @Published var expandFinishedTasks = false
    /// Text `/resume` hands to the session switcher.
    var switcherQuery = ""
}

extension AppState {
    /// Runs a dialog command; HostSlash decides which text is one.
    func runHostCommand(_ cmd: HostCommand, tabIndex idx: Int, arg: String, typed text: String) {
        let tab = tabs[idx]
        switch cmd {
        case .status: showStatusCard(tabId: tab.id, typed: text)
        case .memory: HostUI.shared.dialog = .memory(tabId: tab.id)
        case .skills: HostUI.shared.dialog = .skills(tabId: tab.id)
        case .config:
            HostUI.shared.settingsTab = .code
            showSettingsSheet = true
        case .sandbox:
            HostUI.shared.settingsTab = .code
            HostUI.shared.highlightSettingsRow = "local-sandbox"
            showSettingsSheet = true
        case .permissions: HostUI.shared.permissionPickerTick += 1
        case .plan: runPlanCommand(tabIndex: idx, arg: arg)
        }
    }

    /// `/plan` [open | text]: switch to plan mode; with text send it as the first plan message;
    /// otherwise show the plan when there is one (`get_plan`).
    private func runPlanCommand(tabIndex idx: Int, arg: String) {
        let tab = tabs[idx]
        if tab.permissionMode != "plan" { setPermissionModeForActiveTab("plan") }
        let isText = !arg.isEmpty && arg.lowercased() != "open" && arg.lowercased() != "share"
        if isText {
            dispatchMessage(tabIndex: idx, text: arg, images: [])
            return
        }
        guard tab.sessionId != nil else { return }
        let tid = tab.id
        Task {
            if let v = await self.cliTry(.getPlan, session: tab.sessionId, cwd: tab.cwd),
               v["exists"]?.asBool == true {
                HostUI.shared.dialog = .plan(tabId: tid)
            }
        }
    }

    // MARK: /status card

    private func showStatusCard(tabId: String, typed: String) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabId }) else { return }
        let tab = tabs[idx]
        guard tab.sessionId != nil else {
            tabs[idx].errorBanner = "Session info is available once the session starts."
            return
        }
        if tab.status == .running || tab.status == .starting {
            tabs[idx].errorBanner = "Session info is available when Claude finishes this turn."
            return
        }
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let ts = ISO8601DateFormatter().string(from: Date())
        tabs[idx].messages.append(TranscriptMessage(
            id: "client-status-u-\(stamp)", role: "user", timestamp: ts, model: nil,
            parentToolUseId: nil, blocks: [.text(typed)]))
        let cardId = "client-status-\(stamp)"
        let sid = tab.sessionId
        Task {
            let data = await self.buildStatusCard(tab: tab, session: sid)
            guard let i = self.tabs.firstIndex(where: { $0.id == tabId }) else { return }
            self.tabs[i].messages.append(TranscriptMessage(
                id: cardId, role: "system", timestamp: ts, model: nil, parentToolUseId: nil,
                blocks: [.notice(subtype: "host_card", level: "info", text: "Session info", data: data)]))
        }
    }

    /// Groups Session, Environment, Account (`kB` in ion `c1c1ec7b9`). Facts the app already has
    /// come from the tab; the CLI adds version, MCP servers, sandbox and the account rows.
    private func buildStatusCard(tab: OpenTab, session: String?) async -> JSONValue {
        async let statusV = cliTry(.getStatus, session: session, cwd: tab.cwd)
        async let versionV = cliTry(.getBinaryVersion, session: session, cwd: tab.cwd)
        async let sandboxV = cliTry(.getSandboxDialog, session: session, cwd: tab.cwd)
        let (status, version, sandbox) = await (statusV, versionV, sandboxV)

        func cliRow(_ label: String) -> String? {
            for s in status?["sections"]?.asArray ?? [] {
                for r in s["rows"]?.asArray ?? [] where r["label"]?.stringValue == label {
                    return r["value"]?.stringValue
                }
            }
            return nil
        }
        var sessionRows: [(String, String, Bool)] = []
        if let v = version?["version"]?.stringValue ?? cliRow("Version") {
            sessionRows.append(("Claude Code", v.split(separator: " ").first.map(String.init) ?? v, false))
        }
        var model = selectedPickerModel(for: tab)?.name ?? tab.model
        if let eff = ComposerEffortLabel.label(tab.effort) { model += " \u{00B7} \(eff)" }
        if tab.fastMode { model += " \u{00B7} Fast" }
        sessionRows.append(("Model", model, false))
        let modes = ComposerPicker.permissionModes(current: tab.permissionMode, model: selectedPickerModel(for: tab), bypassAllowed: true)
        if let m = modes.first(where: { $0.id == tab.permissionMode }) { sessionRows.append(("Permissions", m.label, false)) }
        if let sid = tab.sessionId { sessionRows.append(("Session ID", sid, true)) }

        var envRows: [(String, String, Bool)] = [("Folder", (tab.cwd as NSString).abbreviatingWithTildeInPath, false)]
        if let mcp = cliRow("MCP servers"), !mcp.isEmpty { envRows.append(("MCP servers", mcp, false)) }
        if let sb = sandbox?["enabled"]?.asBool { envRows.append(("Sandbox", sb ? "On" : "Off", false)) }

        var accRows: [(String, String, Bool)] = []
        if let e = cliRow("Email") { accRows.append(("Signed in as", e, false)) }
        if let o = cliRow("Organization") { accRows.append(("Organization", o, false)) }

        func group(_ id: String, _ label: String, _ rows: [(String, String, Bool)]) -> JSONValue {
            let rowValues: [JSONValue] = rows.map { r in
                JSONValue.object(["label": .string(r.0), "value": .string(r.1), "copyable": .bool(r.2)])
            }
            return JSONValue.object(["id": .string(id), "label": .string(label), "rows": .array(rowValues)])
        }
        var groups: [JSONValue] = []
        if !sessionRows.isEmpty { groups.append(group("session", "Session", sessionRows)) }
        if !envRows.isEmpty { groups.append(group("environment", "Environment", envRows)) }
        if !accRows.isEmpty { groups.append(group("account", "Account", accRows)) }
        return .object(["kind": .string("status"), "groups": .array(groups)])
    }
}

extension JSONValue {
    var asArray: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    var asBool: Bool? { if case .bool(let b) = self { return b }; return nil }
}

enum ComposerEffortLabel {
    /// Effort ids to the labels of ion `c41507aab` (docs/re/02 section 3).
    static func label(_ id: String) -> String? {
        ["low": "Low", "medium": "Medium", "high": "High", "xhigh": "Extra high", "max": "Max"][id]
    }
}

/// The parsed card the feed row draws.
struct HostCard: Equatable {
    struct Row: Equatable, Identifiable { var id: String { label }; let label: String; let value: String; let copyable: Bool }
    struct Group: Equatable, Identifiable { let id: String; let label: String; let rows: [Row] }
    let groups: [Group]

    init(data: JSONValue) {
        groups = (data["groups"]?.asArray ?? []).map { g in
            Group(id: g["id"]?.stringValue ?? "", label: g["label"]?.stringValue ?? "",
                  rows: (g["rows"]?.asArray ?? []).map {
                      Row(label: $0["label"]?.stringValue ?? "", value: $0["value"]?.stringValue ?? "",
                          copyable: $0["copyable"]?.asBool ?? false)
                  })
        }
    }
}
