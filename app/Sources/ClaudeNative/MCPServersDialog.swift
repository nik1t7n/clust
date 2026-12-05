import AppKit
import SwiftUI

/// Claude.app's "MCP servers" dialog for a session (`SessionMcpServersDialogBody`, renderer chunk
/// cff0db614). Opened by sending `/mcp` in the composer and from the Connectors header of the
/// environment panel. List -> detail with the verbs of the server -> back. Notes and sources:
/// docs/re/10-mcp.md.
struct MCPServersDialog: View {
    @Environment(AppState.self) var state
    @Environment(\.dismiss) private var dismiss
    let tab: OpenTab
    @StateObject private var store: MCPSessionStore
    @State private var selected: String?
    @State private var confirmClear: String?

    init(tab: OpenTab, state: AppState) {
        self.tab = tab
        _store = StateObject(wrappedValue: MCPSessionStore(state: state, sessionId: tab.sessionId, cwd: tab.cwd))
    }

    private var turnInProgress: Bool { tab.status == .running || tab.status == .starting }
    private var detail: MCPServer? { selected.flatMap { n in store.servers.first { $0.name == n } } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Group {
                if let server = detail {
                    MCPServerDetail(server: server, store: store, turnInProgress: turnInProgress,
                                    onClear: { confirmClear = server.name })
                } else {
                    list
                }
            }
            .padding(.horizontal, 16.z)
            footer
        }
        .frame(width: 640.z)
        .background(ClaudeTheme.bgSurface)
        .task { await store.refresh() }
        .onDisappear { store.stop() }
        .onChange(of: store.servers) { _, now in
            if let s = selected, !now.contains(where: { $0.name == s }) { selected = nil }
        }
        .alert("Clear authentication for \(confirmClear ?? "")?", isPresented: Binding(
            get: { confirmClear != nil }, set: { if !$0 { confirmClear = nil } })) {
            Button("Cancel", role: .cancel) {}
            Button("Clear authentication", role: .destructive) {
                if let n = confirmClear, let s = store.servers.first(where: { $0.name == n }) { store.run(.clearAuth, on: s) }
            }
        } message: {
            Text("The stored credentials for this server are revoked and deleted. You can authenticate again afterwards.")
        }
    }

    // MARK: header / footer

    private var header: some View {
        HStack(spacing: 8.z) {
            if let server = detail {
                Button(action: { withAnimation(ClaudeMotion.snap) { selected = nil } }) {
                    HStack(spacing: 4.z) {
                        ClaudeIcon(glyph: .caretLeft, px: 16, fallback: "chevron.left")
                        Text("All servers").font(.claude(.body))
                    }
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .padding(.horizontal, 6.z)
                    .frame(height: DT.L.cdsHControlSm)
                }
                .buttonStyle(.claudeGhost)
                Text(server.name)
                    .font(.claude(.heading, weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .lineLimit(1)
            } else {
                Text("MCP servers")
                    .font(.claude(.heading, weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary)
            }
            Spacer()
            Button(action: { dismiss() }) {
                ClaudeIcon(glyph: .x, px: 16, fallback: "xmark")
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .frame(width: DT.L.cdsHControlSm, height: DT.L.cdsHControlSm)
            }
            .buttonStyle(.claudeGhost)
            .keyboardShortcut(.escape, modifiers: [])
        }
        .padding(.horizontal, 16.z)
        .padding(.top, 14.z)
        .padding(.bottom, 8.z)
    }

    private var footer: some View {
        HStack(spacing: 8.z) {
            Button("Manage connectors") { MCPConfigFile.reveal(cwd: tab.cwd) }
                .buttonStyle(ClaudeButtonStyle(primary: store.loaded && store.servers.isEmpty))
            // "Reload servers" (`wn` in the renderer chunk): secondary, disabled with a reason while a turn runs.
            Button(store.reloading ? "Reloading\u{2026}" : "Reload servers") { Task { await store.reloadAll() } }
                .buttonStyle(ClaudeButtonStyle(primary: false))
                .disabled(!store.loaded || store.reloading || turnInProgress)
                .claudeTooltip(turnInProgress ? "Available when the current turn finishes" : "")
            Spacer()
            Button("Done") { dismiss() }
                .buttonStyle(ClaudeButtonStyle(primary: !(store.loaded && store.servers.isEmpty)))
        }
        .padding(16.z)
    }

    // MARK: list

    @ViewBuilder private var list: some View {
        if store.loadFailed {
            VStack(spacing: 12.z) {
                Text("Couldn\u{2019}t show this session\u{2019}s MCP servers.")
                    .font(.claude(.body)).foregroundStyle(ClaudeTheme.textSecondary)
                Button("Try again") { Task { await store.refresh() } }.buttonStyle(ClaudeButtonStyle(primary: true))
            }
            .frame(maxWidth: .infinity).padding(.vertical, 26.z)
        } else if !store.loaded {
            VStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { _ in
                    HStack {
                        RoundedRectangle(cornerRadius: 4.z).fill(ClaudeTheme.bgHover).frame(width: 22.z, height: 22.z)
                        RoundedRectangle(cornerRadius: 4.z).fill(ClaudeTheme.bgHover).frame(width: 96.z, height: 12.z)
                        Spacer()
                    }
                    .frame(height: DT.L.cdsHControlLg)
                }
            }
        } else if store.servers.isEmpty {
            Text("Connect apps to give Claude more tools in this session.")
                .font(.claude(.body)).foregroundStyle(ClaudeTheme.textSecondary)
                .frame(maxWidth: .infinity).padding(.vertical, 26.z)
        } else {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Text("Server").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Type").frame(width: 120.z, alignment: .leading)
                    Text("Status").frame(width: 168.z, alignment: .leading)
                }
                .font(.claude(.footnote, weight: .medium))
                .foregroundStyle(ClaudeTheme.textMuted)
                .padding(.horizontal, 8.z)
                .frame(height: DT.L.cdsHControl)
                Rectangle().fill(ClaudeTheme.borderSubtle).frame(height: 1)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(store.ordered) { s in
                            MCPServerRow(server: s, store: store) { withAnimation(ClaudeMotion.snap) { selected = s.name } }
                        }
                    }
                }
                .frame(maxHeight: 360.z)
            }
        }
    }
}

// MARK: - row

private struct MCPServerRow: View {
    let server: MCPServer
    @ObservedObject var store: MCPSessionStore
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 0) {
                HStack(spacing: 8.z) {
                    MCPAvatar(name: server.name)
                    Text(server.name)
                        .font(.claude(.body)).foregroundStyle(ClaudeTheme.textPrimary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack { if let src = server.source { MCPBadge(text: src.badge) } }
                    .frame(width: 120.z, alignment: .leading)
                MCPStatusCell(server: server, phase: store.phases[server.name], onManage: onSelect)
                    .frame(width: 168.z, alignment: .leading)
            }
            .padding(.horizontal, 8.z)
            .frame(minHeight: DT.L.cdsHControlLg)
            .contentShape(Rectangle())
        }
        .buttonStyle(.claudeGhost)
    }
}

private struct MCPAvatar: View {
    let name: String
    var body: some View {
        Text(String(name.prefix(1)).uppercased())
            .font(.claude(.micro, weight: .medium))
            .foregroundStyle(ClaudeTheme.textSecondary)
            .frame(width: 22.z, height: 22.z)
            .overlay(RoundedRectangle(cornerRadius: 6.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
    }
}

private struct MCPBadge: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.claude(.caption, weight: .medium))
            .foregroundStyle(ClaudeTheme.textSecondary)
            .padding(.horizontal, 6.z)
            .frame(height: DT.L.cdsHControlXs * 0.8)
            .background(RoundedRectangle(cornerRadius: 5.z).fill(DT.C.cdsBgNeutral))
    }
}

private struct MCPStatusCell: View {
    let server: MCPServer
    let phase: MCPPhase?
    let onManage: () -> Void

    var body: some View {
        if let phase {
            Text(MCPText.phase(phase)).font(.claude(.body)).foregroundStyle(ClaudeTheme.textSecondary)
        } else {
            switch server.status {
            case .connected:
                ClaudeIcon(glyph: .check, px: 16, fallback: "checkmark").foregroundStyle(ClaudeTheme.success)
            case .pending:
                ProgressView().controlSize(.small).scaleEffect(0.7)
            case .needsAuth, .failed:
                Button("Manage", action: onManage).buttonStyle(ClaudeButtonStyle(primary: false))
            case .disabled:
                Text("Turned off").font(.claude(.body)).foregroundStyle(ClaudeTheme.textMuted)
            case .other:
                Text("\u{2013}").font(.claude(.body)).foregroundStyle(ClaudeTheme.textMuted)
            }
        }
    }
}

// MARK: - detail

private struct MCPServerDetail: View {
    let server: MCPServer
    @ObservedObject var store: MCPSessionStore
    let turnInProgress: Bool
    let onClear: () -> Void

    private var phase: MCPPhase? { store.phases[server.name] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8.z) {
            HStack(alignment: .center, spacing: 12.z) {
                HStack(alignment: .top, spacing: 8.z) {
                    statusGlyph
                    Text(MCPText.status(server, phase: phase))
                        .font(.claude(.body)).foregroundStyle(ClaudeTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                actions
            }
            .frame(minHeight: DT.L.cdsHControl)
            if let sentence = store.failures[server.name] {
                Text(sentence).font(.claude(.body)).foregroundStyle(ClaudeTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let src = MCPText.source(server) {
                Text(src).font(.claude(.body)).foregroundStyle(ClaudeTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let tools = server.tools, !tools.isEmpty, phase == nil {
                MCPToolList(tools: MCPTool.ordered(tools)).padding(.top, 8.z)
            }
        }
        .padding(.top, 4.z).padding(.bottom, 8.z)
        .frame(minHeight: 116.z, alignment: .top)
    }

    @ViewBuilder private var statusGlyph: some View {
        if phase != nil || server.status == .pending {
            ProgressView().controlSize(.small).scaleEffect(0.7).frame(height: DT.L.cdsLeadingBody)
        } else if server.status == .connected {
            ClaudeIcon(glyph: .check, px: 16, fallback: "checkmark").foregroundStyle(ClaudeTheme.success)
                .frame(height: DT.L.cdsLeadingBody)
        } else if server.status.needsAttention {
            ClaudeIcon(glyph: .warning, px: 16, fallback: "exclamationmark.triangle")
                .foregroundStyle(ClaudeTheme.warning).frame(height: DT.L.cdsLeadingBody)
        }
    }

    @ViewBuilder private var actions: some View {
        if phase == .awaitingCallback {
            Button("Cancel") { store.cancelSignIn() }.buttonStyle(ClaudeButtonStyle(primary: false))
        } else {
            HStack(spacing: 6.z) {
                ForEach(MCPVerb.actions(for: server), id: \.self) { verb in
                    let busyOther = phase != nil
                    Button(verb.label) {
                        if verb == .clearAuth { onClear() } else { store.run(verb, on: server) }
                    }
                    .buttonStyle(ClaudeButtonStyle(primary: verb == MCPVerb.primary(for: server)))
                    .disabled(busyOther || turnInProgress && verb != .authenticate && verb != .reauthenticate)
                    .claudeTooltip(turnInProgress ? "Available when the current turn finishes" : "")
                }
            }
        }
    }
}

// MARK: - tools

/// The tools a server exposes: name, one line of its description, and Claude.app's access tag.
/// Rows follow the connector tool list of the renderer (`ne`/`re` in chunk caa47d26c): caption
/// text, the tag at the end, "Write/delete" in the danger colour.
private struct MCPToolList: View {
    let tools: [MCPTool]
    @State private var open = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: { withAnimation(ClaudeMotion.snap) { open.toggle() } }) {
                HStack(spacing: 6.z) {
                    ClaudeIcon(glyph: .caretRight, px: 14, fallback: "chevron.right")
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .foregroundStyle(ClaudeTheme.textMuted)
                    Text("Tools").font(.claude(.body, weight: .medium)).foregroundStyle(ClaudeTheme.textPrimary)
                    Text("\(tools.count)").font(.claude(.caption)).foregroundStyle(ClaudeTheme.textMuted)
                    Spacer(minLength: 0)
                }
                .frame(height: DT.L.cdsHControl)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(tools) { t in
                            HStack(alignment: .firstTextBaseline, spacing: 8.z) {
                                Text(t.name).font(.claude(.caption, mono: true)).foregroundStyle(ClaudeTheme.textPrimary)
                                    .lineLimit(1).truncationMode(.middle)
                                    .layoutPriority(1)
                                if let d = t.description {
                                    Text(d.replacingOccurrences(of: "\n", with: " "))
                                        .font(.claude(.caption)).foregroundStyle(ClaudeTheme.textMuted).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                switch t.access {
                                case .readOnly:
                                    Text("Read-only").font(.claude(.caption)).foregroundStyle(ClaudeTheme.textSecondary)
                                case .write:
                                    Text("Write/delete").font(.claude(.caption)).foregroundStyle(ClaudeTheme.danger)
                                case .unknown: EmptyView()
                                }
                            }
                            .padding(.vertical, 4.z).padding(.leading, 20.z)
                            .claudeTooltip(t.description ?? t.name)
                        }
                    }
                }
                .frame(maxHeight: 200.z)
            }
        }
    }
}

// MARK: - words (Claude.app's i18n strings, en-US)

enum MCPText {
    static func phase(_ p: MCPPhase) -> String {
        switch p {
        case .authorizing: return "Opening sign-in\u{2026}"
        case .awaitingCallback: return "Complete sign-in in your browser\u{2026}"
        case .reconnecting: return "Reconnecting\u{2026}"
        case .clearing: return "Clearing authentication\u{2026}"
        case .turningOn: return "Turning on\u{2026}"
        }
    }

    static func status(_ s: MCPServer, phase: MCPPhase?) -> String {
        if let phase { return Self.phase(phase) }
        switch s.status {
        case .connected:
            guard let n = s.toolCount else { return "Connected" }
            return "Connected \u{00B7} \(n) \(n == 1 ? "tool" : "tools")"
        case .needsAuth:
            return "Needs authentication"
        case .failed:
            return s.error.map { "Failed to connect: \($0)" } ?? "Failed to connect"
        case .pending: return "Connecting\u{2026}"
        case .disabled: return "Turned off"
        case .other(let raw): return raw
        }
    }

    /// Where the server is configured (`yr` in the renderer).
    static func source(_ s: MCPServer) -> String? {
        switch s.source {
        case .project: return "Configured in this project\u{2019}s .mcp.json"
        case .user: return "Configured in your Claude Code user settings (~/.claude.json)"
        case .local: return "Configured for this project in your Claude Code settings (~/.claude.json)"
        case .managed: return "Managed by your organization"
        case .agent: return "Configured by the session\u{2019}s agent"
        case nil: return nil
        }
    }
}

/// "Manage connectors" has no page in Clust: the closest real thing is the file the servers
/// come from, the project's .mcp.json or, without one, Claude Code's user config.
enum MCPConfigFile {
    static func reveal(cwd: String) {
        let project = URL(fileURLWithPath: cwd).appendingPathComponent(".mcp.json")
        let user = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
        let target = FileManager.default.fileExists(atPath: project.path) ? project : user
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }
}
